// Host integration test for the N-API glue between the USB/IP server, the
// reverse tunnel and JS: the production usbip_napi.cpp and usbip_server.cpp
// run unchanged against a fake N-API runtime, a test double of the TLS
// tunnel (a socketpair stands in for the host) and an injected DDK.
#include "usbip_napi.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <future>
#include <functional>
#include <iostream>
#include <map>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "usbip_server.h"
#include "usbip_tunnel.h"

namespace usbip {
extern std::shared_ptr<DdkApi> (*g_ddkLoader)();
} // namespace usbip

namespace {

void require(bool ok, const char *message) {
    if (!ok) throw std::runtime_error(message);
}

// ============================================================
// Fake N-API runtime
// ============================================================

struct JsValue {
    enum class Kind { Undefined, Object, Number, String, Function } kind = Kind::Undefined;
    int64_t number = 0;
    std::string text;
    std::map<std::string, JsValue *> props;
    // Function values carry either a module method or a JS state callback.
    napi_callback method = nullptr;
    std::function<void(const std::string &, const std::string &)> jsFunction;
};

// Values are never freed: one run creates a few dozen.
JsValue *newValue(JsValue::Kind kind) {
    auto *value = new JsValue;
    value->kind = kind;
    return value;
}
JsValue &deref(napi_value value) { return *static_cast<JsValue *>(value); }
JsValue &undefined() {
    static JsValue value;
    return value;
}

thread_local std::vector<JsValue *> g_callArgs;
napi_env fakeEnv() {
    static char token;
    return &token;
}

// One JS thread, as on the platform: state callbacks never run concurrently.
struct JsCall {
    napi_threadsafe_function_call_js callJs = nullptr; // null: flush marker
    JsValue *function = nullptr;
    void *data = nullptr;
    std::promise<void> *done = nullptr;
};
struct Tsfn {
    JsValue *function = nullptr;
    napi_threadsafe_function_call_js callJs = nullptr;
    bool closing = false;
};
std::mutex g_jsMutex;
std::condition_variable g_jsWake;
std::deque<JsCall> g_jsQueue;
bool g_jsStopping = false;

void jsThread() {
    while (true) {
        JsCall call;
        {
            std::unique_lock<std::mutex> lock(g_jsMutex);
            g_jsWake.wait(lock, [] { return !g_jsQueue.empty() || g_jsStopping; });
            if (g_jsQueue.empty()) return;
            call = g_jsQueue.front();
            g_jsQueue.pop_front();
        }
        if (call.callJs == nullptr) {
            call.done->set_value();
            continue;
        }
        call.callJs(fakeEnv(), call.function, nullptr, call.data);
    }
}

// Returns once every event queued before this call has run on the JS thread.
void flushJs() {
    JsCall marker;
    std::promise<void> done;
    marker.done = &done;
    auto finished = done.get_future();
    {
        std::lock_guard<std::mutex> lock(g_jsMutex);
        g_jsQueue.push_back(marker);
    }
    g_jsWake.notify_all();
    if (finished.wait_for(std::chrono::seconds(5)) != std::future_status::ready) {
        throw std::runtime_error("JS thread stalled");
    }
}

} // namespace

napi_status napi_create_object(napi_env, napi_value *result) {
    *result = newValue(JsValue::Kind::Object);
    return napi_ok;
}

napi_status napi_create_string_utf8(napi_env, const char *str, size_t length, napi_value *result) {
    JsValue *value = newValue(JsValue::Kind::String);
    value->text.assign(str, length == NAPI_AUTO_LENGTH ? std::strlen(str) : length);
    *result = value;
    return napi_ok;
}

napi_status napi_create_int64(napi_env, int64_t v, napi_value *result) {
    JsValue *value = newValue(JsValue::Kind::Number);
    value->number = v;
    *result = value;
    return napi_ok;
}

napi_status napi_get_undefined(napi_env, napi_value *result) {
    *result = &undefined();
    return napi_ok;
}

napi_status napi_get_named_property(napi_env, napi_value object, const char *name,
                                    napi_value *result) {
    JsValue &obj = deref(object);
    const auto it = obj.props.find(name);
    *result = it == obj.props.end() ? &undefined() : it->second;
    return napi_ok;
}

napi_status napi_set_named_property(napi_env, napi_value object, const char *name, napi_value value) {
    deref(object).props[name] = static_cast<JsValue *>(value);
    return napi_ok;
}

napi_status napi_get_value_int32(napi_env, napi_value value, int32_t *result) {
    *result = static_cast<int32_t>(deref(value).number);
    return napi_ok;
}

napi_status napi_get_value_string_utf8(napi_env, napi_value value, char *buf, size_t bufsize,
                                       size_t *result) {
    const std::string &text = deref(value).text;
    if (buf == nullptr) {
        *result = text.size();
        return napi_ok;
    }
    const size_t copied = bufsize == 0 ? 0 : text.size() < bufsize ? text.size() : bufsize - 1;
    std::memcpy(buf, text.data(), copied);
    if (bufsize != 0) buf[copied] = '\0';
    *result = copied;
    return napi_ok;
}

napi_status napi_get_cb_info(napi_env, napi_callback_info, size_t *argc, napi_value *argv,
                             napi_value *, void **) {
    const size_t count = *argc < g_callArgs.size() ? *argc : g_callArgs.size();
    for (size_t i = 0; i < count; ++i) argv[i] = g_callArgs[i];
    *argc = count;
    return napi_ok;
}

napi_status napi_call_function(napi_env, napi_value, napi_value func, size_t argc,
                               const napi_value *argv, napi_value *result) {
    JsValue &fn = deref(func);
    if (fn.kind != JsValue::Kind::Function || !fn.jsFunction) return napi_generic_failure;
    fn.jsFunction(argc > 0 ? deref(argv[0]).text : "", argc > 1 ? deref(argv[1]).text : "");
    if (result != nullptr) *result = &undefined();
    return napi_ok;
}

napi_status napi_define_properties(napi_env, napi_value object, size_t count,
                                   const napi_property_descriptor *properties) {
    for (size_t i = 0; i < count; ++i) {
        JsValue *fn = newValue(JsValue::Kind::Function);
        fn->method = properties[i].method;
        deref(object).props[properties[i].utf8name] = fn;
    }
    return napi_ok;
}

napi_status napi_create_threadsafe_function(napi_env, napi_value func, napi_value, napi_value,
                                            size_t, size_t, void *, napi_finalize, void *,
                                            napi_threadsafe_function_call_js callJsCb,
                                            napi_threadsafe_function *result) {
    JsValue &fn = deref(func);
    if (fn.kind != JsValue::Kind::Function || !fn.jsFunction) return napi_generic_failure;
    std::lock_guard<std::mutex> lock(g_jsMutex);
    *result = new Tsfn{&fn, callJsCb, false};
    return napi_ok;
}

napi_status napi_call_threadsafe_function(napi_threadsafe_function tsfn, void *data,
                                          napi_threadsafe_function_call_mode) {
    std::lock_guard<std::mutex> lock(g_jsMutex);
    Tsfn *function = static_cast<Tsfn *>(tsfn);
    if (function->closing) return napi_closing;
    g_jsQueue.push_back(JsCall{function->callJs, function->function, data, nullptr});
    g_jsWake.notify_all();
    return napi_ok;
}

napi_status napi_release_threadsafe_function(napi_threadsafe_function tsfn,
                                             napi_threadsafe_function_release_mode) {
    std::lock_guard<std::mutex> lock(g_jsMutex);
    static_cast<Tsfn *>(tsfn)->closing = true;
    return napi_ok;
}

namespace {

// ============================================================
// Injected DDK
// ============================================================

std::atomic<bool> g_failClaims{false};  // interface 3 cannot be claimed
std::atomic<bool> g_blockClaims{false}; // a claim of interface 3 parks until cleared
std::atomic<int> g_claimsEntered{0};

int32_t MockInit() { return 0; }
int32_t MockGetDeviceDescriptor(uint64_t, UsbDeviceDescriptor *descriptor) {
    *descriptor = {0x054c, 0x0ce6, 0x100, 0, 0, 0, 1};
    return 0;
}
int32_t MockGetConfigDescriptor(uint64_t, uint8_t, UsbDdkConfigDescriptor **out) {
    // HID on interface 3 (IN 0x84), one interrupt OUT endpoint on interface 0.
    static UsbDdkEndpointDescriptor endpoints[] = {{{0x03, 3, 64, 1}}, {{0x84, 3, 64, 1}}};
    static UsbDdkInterfaceDescriptor alts[] = {{{0, 0, 3, 0, 0, 1}, &endpoints[0]},
                                               {{3, 0, 3, 0, 0, 1}, &endpoints[1]}};
    static UsbDdkInterface interfaces[] = {{1, &alts[0]}, {1, &alts[1]}};
    static UsbDdkConfigDescriptor config = {{2}, interfaces};
    *out = &config;
    return 0;
}
void MockFreeConfigDescriptor(UsbDdkConfigDescriptor *) {}
int32_t MockClaimInterface(uint64_t, uint8_t iface, uint64_t *handle) {
    *handle = 100 + iface;
    if (iface != 3) return 0;
    if (g_blockClaims.load()) {
        g_claimsEntered.fetch_add(1);
        while (g_blockClaims.load()) usleep(5000);
    }
    return g_failClaims.load() ? 27400002 : 0;
}
int32_t MockReleaseInterface(uint64_t) { return 0; }
int32_t MockSendControlReadRequest(uint64_t, const UsbControlRequestSetup *, uint32_t, uint8_t *,
                                   uint32_t *length) {
    *length = 0;
    return -1;
}
int32_t MockSendControlWriteRequest(uint64_t, const UsbControlRequestSetup *, uint32_t,
                                    const uint8_t *, uint32_t) {
    return -1;
}
int32_t MockSendPipeRequest(const UsbRequestPipe *pipe, UsbDeviceMemMap *map) {
    // The host's first request: one 2-byte interrupt OUT report.
    if (pipe->endpoint != 0x03 || pipe->interfaceHandle != 100 || map->size != 2 ||
        map->address[0] != 0x02 || map->address[1] != 0xaa) {
        return -1;
    }
    map->transferedLength = 2;
    return 0;
}
int32_t MockCreateDeviceMemMap(uint64_t, size_t size, UsbDeviceMemMap **out) {
    *out = new UsbDeviceMemMap{new uint8_t[size], size, 0, 0, 0};
    return 0;
}
void MockDestroyDeviceMemMap(UsbDeviceMemMap *map) {
    delete[] map->address;
    delete map;
}

std::shared_ptr<usbip::DdkApi> mockDdk() {
    auto ddk = std::make_shared<usbip::DdkApi>();
    ddk->Init = MockInit;
    ddk->GetDeviceDescriptor = MockGetDeviceDescriptor;
    ddk->GetConfigDescriptor = MockGetConfigDescriptor;
    ddk->FreeConfigDescriptor = MockFreeConfigDescriptor;
    ddk->ClaimInterface = MockClaimInterface;
    ddk->ReleaseInterface = MockReleaseInterface;
    ddk->SendControlReadRequest = MockSendControlReadRequest;
    ddk->SendControlWriteRequest = MockSendControlWriteRequest;
    ddk->SendPipeRequest = MockSendPipeRequest;
    ddk->CreateDeviceMemMap = MockCreateDeviceMemMap;
    ddk->DestroyDeviceMemMap = MockDestroyDeviceMemMap;
    return ddk;
}

// ============================================================
// Tunnel test double's hand-off: the host side of the wire
// ============================================================

std::mutex g_hostMutex;
std::deque<int> g_hostEnds;
std::atomic<int> g_hostFd{-1};

int takeHostEnd() {
    for (int i = 0; i < 1000; ++i) {
        {
            std::lock_guard<std::mutex> lock(g_hostMutex);
            if (!g_hostEnds.empty()) {
                const int fd = g_hostEnds.front();
                g_hostEnds.pop_front();
                timeval timeout{3, 0};
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
                return fd;
            }
        }
        usleep(5000);
    }
    throw std::runtime_error("tunnel did not expose its host side");
}

} // namespace

namespace usbip {

// Test double for usbip::Tunnel: same lifecycle and position on the wire
// (loopback socket bound first, then connected to the local server), with a
// socketpair in place of the TLS connection. The test holds the other end
// and acts as the host.
Tunnel::Tunnel(TunnelConfig config) : config_(std::move(config)) {}
Tunnel::~Tunnel() { Stop(); }
bool Tunnel::IsValid() const { return config_.localPort != 0; }

void Tunnel::Start(StateCallback onState) {
    (void)sslCtx_; // only the TLS implementation this double replaces needs it
    onState_ = std::move(onState);
    running_.store(true);
    finished_.store(false);
    thread_ = std::thread([this]() { Run(); });
}

void Tunnel::Stop() noexcept {
    running_.store(false);
    WakeSockets();
    if (thread_.joinable()) thread_.join();
}

void Tunnel::WakeSockets() noexcept {
    const int local = localFd_.load();
    const int remote = remoteFd_.load();
    if (local >= 0) ::shutdown(local, SHUT_RDWR);
    if (remote >= 0) ::shutdown(remote, SHUT_RDWR);
}

void Tunnel::Fail(const std::string &message) {
    if (finished_.exchange(true)) return;
    if (onState_) onState_("error", message.c_str());
}

void Tunnel::Run() {
    if (onState_) onState_("connecting", "");
    const int localFd = ::socket(AF_INET, SOCK_STREAM, 0);
    localFd_.store(localFd);
    int pair[2] = {-1, -1};
    sockaddr_in bindAddr{};
    bindAddr.sin_family = AF_INET;
    bindAddr.sin_addr.s_addr = inet_addr(config_.localHost.c_str());
    sockaddr_in bound{};
    socklen_t boundLen = sizeof(bound);
    if (localFd < 0 ||
        ::bind(localFd, reinterpret_cast<sockaddr *>(&bindAddr), sizeof(bindAddr)) < 0 ||
        ::getsockname(localFd, reinterpret_cast<sockaddr *>(&bound), &boundLen) < 0) {
        Fail("local bind failed");
        localFd_.store(-1);
        ::close(localFd);
        return;
    }
    // The server only accepts the connection whose source port is this one.
    if (config_.onLocalBound) config_.onLocalBound(ntohs(bound.sin_port));
    if (::socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
        Fail("socketpair failed");
        localFd_.store(-1);
        ::close(localFd);
        return;
    }
    remoteFd_.store(pair[0]);
    {
        std::lock_guard<std::mutex> lock(g_hostMutex);
        g_hostEnds.push_back(pair[1]);
    }
    sockaddr_in localAddr{};
    localAddr.sin_family = AF_INET;
    localAddr.sin_addr.s_addr = inet_addr(config_.localHost.c_str());
    localAddr.sin_port = htons(config_.localPort);
    if (::connect(localFd, reinterpret_cast<sockaddr *>(&localAddr), sizeof(localAddr)) < 0) {
        Fail("local USB/IP server connect failed");
        localFd_.store(-1);
        remoteFd_.store(-1);
        ::close(localFd);
        ::close(pair[0]);
        return;
    }
    if (onState_) onState_("ready", "");

    Pump(localFd, reinterpret_cast<void *>(static_cast<intptr_t>(pair[0])));

    localFd_.store(-1);
    remoteFd_.store(-1);
    ::close(localFd);
    ::close(pair[0]);
    if (!finished_.exchange(true) && onState_) onState_("closed", "");
}

// Relays bytes between the local server and the host until either side closes.
void Tunnel::Pump(int localFd, void *remoteEnd) {
    const int remote = static_cast<int>(reinterpret_cast<intptr_t>(remoteEnd));
    uint8_t buf[64 * 1024];
    while (running_.load()) {
        pollfd fds[2]{{localFd, POLLIN, 0}, {remote, POLLIN, 0}};
        if (::poll(fds, 2, 500) < 0) return;
        const auto relay = [&](int from, int to, bool readable) {
            if (!readable) return true;
            const ssize_t n = ::read(from, buf, sizeof(buf));
            if (n <= 0) return false;
            size_t off = 0;
            while (off < static_cast<size_t>(n)) {
                const ssize_t sent = ::send(to, buf + off, static_cast<size_t>(n) - off, MSG_NOSIGNAL);
                if (sent <= 0) return false;
                off += static_cast<size_t>(sent);
            }
            return true;
        };
        if (!relay(localFd, remote, (fds[0].revents & (POLLIN | POLLHUP)) != 0)) return;
        if (!relay(remote, localFd, (fds[1].revents & (POLLIN | POLLHUP)) != 0)) return;
    }
}

} // namespace usbip

namespace {

// ============================================================
// Test scaffolding
// ============================================================

JsValue *call(JsValue *module, const char *name, std::vector<JsValue *> args = {}) {
    g_callArgs = std::move(args);
    return static_cast<JsValue *>(module->props.at(name)->method(nullptr, nullptr));
}
JsValue *numValue(int64_t v) {
    JsValue *value = newValue(JsValue::Kind::Number);
    value->number = v;
    return value;
}
JsValue *strValue(const std::string &text) {
    JsValue *value = newValue(JsValue::Kind::String);
    value->text = text;
    return value;
}
JsValue *fnValue(std::function<void(const std::string &, const std::string &)> jsFunction) {
    JsValue *value = newValue(JsValue::Kind::Function);
    value->jsFunction = std::move(jsFunction);
    return value;
}
int64_t numField(JsValue *object, const char *name) { return deref(object).props.at(name)->number; }
std::string strField(JsValue *object, const char *name) { return deref(object).props.at(name)->text; }

// What JS observed through one tunnel's state callback.
struct EventLog {
    std::mutex mutex;
    std::condition_variable wake;
    std::vector<std::pair<std::string, std::string>> events;
    // Scenario hook, run on the JS thread for every event.
    std::function<void(const std::string &state)> onEvent;
    JsValue *callback = nullptr;

    EventLog() {
        callback = fnValue([this](const std::string &state, const std::string &message) {
            {
                std::lock_guard<std::mutex> lock(mutex);
                events.emplace_back(state, message);
            }
            wake.notify_all();
            if (onEvent) onEvent(state);
        });
    }
    // Waits until `count` events have arrived.
    bool wait(size_t count) {
        std::unique_lock<std::mutex> lock(mutex);
        return wake.wait_for(lock, std::chrono::seconds(5), [&] { return events.size() >= count; });
    }
    std::vector<std::string> states() {
        std::lock_guard<std::mutex> lock(mutex);
        std::vector<std::string> out;
        for (const auto &event : events) out.push_back(event.first);
        return out;
    }
    std::vector<std::string> messages() {
        std::lock_guard<std::mutex> lock(mutex);
        std::vector<std::string> out;
        for (const auto &event : events) out.push_back(event.second);
        return out;
    }
};

// The UsbIp module. Declare it after the EventLogs of a scenario so that
// its cleanup, which can still emit events, runs before they go away.
struct Glue {
    JsValue *exports = newValue(JsValue::Kind::Object);
    JsValue *usbIp = nullptr;

    Glue() {
        usbip::UsbIpNapi_Init(fakeEnv(), exports);
        usbIp = deref(exports).props.at("UsbIp");
    }
    // Leaves nothing running for the next scenario.
    ~Glue() {
        call(usbIp, "stopServer");
        call(usbIp, "stopTunnel");
        try {
            flushJs();
        } catch (const std::exception &e) {
            std::cout << "FAIL glue cleanup: " << e.what() << '\n';
        }
    }
    void startDevice() {
        require(numField(call(usbIp, "startServer"), "code") == 0, "startServer failed");
        require(numField(call(usbIp, "addDevice", {numValue(1), numValue(2), strValue("DualSense")}),
                         "code") == 0, "addDevice failed");
    }
    int64_t startTunnel(EventLog &log) {
        JsValue *config = newValue(JsValue::Kind::Object);
        deref(config).props = {{"host", strValue("127.0.0.1")}, {"port", numValue(47996)},
                               {"token", strValue("token")}, {"busId", strValue("1-2")},
                               {"clientCertPem", strValue("cert")}, {"clientKeyPem", strValue("key")},
                               {"serverCertPem", strValue("pin")}};
        return numField(call(usbIp, "startTunnel", {config, log.callback}), "code");
    }
};

// ---- host side of the USB/IP wire ----

void be32(uint8_t *p, uint32_t v) {
    for (int i = 3; i >= 0; --i) {
        p[i] = v & 255;
        v >>= 8;
    }
}
uint32_t read32(const uint8_t *p) {
    return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | uint32_t(p[3]);
}
void sendBytes(int fd, const uint8_t *p, size_t n) {
    while (n) {
        const auto sent = send(fd, p, n, MSG_NOSIGNAL);
        require(sent > 0, "host socket write failed");
        p += sent;
        n -= static_cast<size_t>(sent);
    }
}
void recvBytes(int fd, uint8_t *p, size_t n) {
    while (n) {
        const auto got = recv(fd, p, n, 0);
        require(got > 0, "host socket read failed/timed out");
        p += got;
        n -= static_cast<size_t>(got);
    }
}

std::array<uint8_t, 40> importRequest() {
    std::array<uint8_t, 40> request{};
    request[0] = 1;
    request[1] = 0x11;
    request[2] = 0x80; // OP_REQ_IMPORT
    request[3] = 3;
    std::memcpy(request.data() + 8, "1-2", 4);
    return request;
}
void submitInterruptOut(int fd) {
    std::array<uint8_t, 48> pdu{};
    be32(pdu.data(), 1); // CMD_SUBMIT
    be32(pdu.data() + 4, 42);
    be32(pdu.data() + 8, 0x00020002);
    be32(pdu.data() + 12, 0); // OUT
    be32(pdu.data() + 16, 3); // endpoint 3
    be32(pdu.data() + 24, 2);
    be32(pdu.data() + 32, 0xffffffff);
    sendBytes(fd, pdu.data(), pdu.size());
    const uint8_t payload[] = {0x02, 0xaa};
    sendBytes(fd, payload, sizeof(payload));
}
int32_t readReplyStatus(int fd) {
    uint8_t pdu[48] = {};
    recvBytes(fd, pdu, sizeof(pdu));
    require(read32(pdu) == 3 && read32(pdu + 4) == 42, "bad RET_SUBMIT header");
    return static_cast<int32_t>(read32(pdu + 20));
}
// Reads the OP_REP_IMPORT common header; the caller consumes the 312-byte
// device entry only when the status is ST_OK.
uint32_t readImportStatus(int fd) {
    uint8_t header[8] = {};
    recvBytes(fd, header, sizeof(header));
    return read32(header + 4);
}

} // namespace

int main() {
    std::cout << std::unitbuf; // flush every PASS/FAIL so a late crash still shows progress
    usbip::g_ddkLoader = [] { return mockDdk(); };
    std::thread js(jsThread);
    int failures = 0;
    const auto test = [&](const char *name, auto run) {
        g_failClaims = false;
        g_blockClaims = false;
        g_claimsEntered = 0;
        try {
            run();
            std::cout << "PASS " << name << '\n';
        } catch (const std::exception &e) {
            ++failures;
            std::cout << "FAIL " << name << ": " << e.what() << '\n';
        }
    };

    test("attach reaches JS only after the host's first request", [] {
        EventLog js;
        Glue g;
        g.startDevice();
        require(g.startTunnel(js) == 0, "startTunnel failed");
        const int host = takeHostEnd();
        require(js.wait(2), "tunnel did not report ready");
        const auto request = importRequest();
        sendBytes(host, request.data(), request.size());
        require(readImportStatus(host) == 0, "import was refused");
        uint8_t entry[312] = {};
        recvBytes(host, entry, sizeof(entry));
        flushJs();
        require(js.states() == std::vector<std::string>{"connecting", "ready"},
                "ST_OK alone was reported as an attach");
        submitInterruptOut(host);
        require(readReplyStatus(host) == 0, "the host's request failed");
        require(js.wait(3) && js.states()[2] == "attached",
                "attach not reported on the host's first request");
        require(strField(call(g.usbIp, "tunnelState"), "state") == "ready",
                "pollable state is not ready after the attach");
        require(numField(call(g.usbIp, "stopServer"), "code") == 0, "stopServer failed");
        require(js.wait(4) && js.states()[3] == "closed", "tunnel end not reported after stopServer");
        ::close(host);
    });

    test("a refused import reaches the host before JS hears about it", [] {
        // JS tears the tunnel down the moment it sees "error", so the reject
        // reply must already be on the host's side of the wire by then.
        g_failClaims = true;
        EventLog js;
        Glue g;
        g.startDevice();
        std::atomic<bool> replyCarried{false};
        js.onEvent = [&](const std::string &state) {
            if (state != "error") return;
            uint8_t peek[8] = {};
            replyCarried = ::recv(g_hostFd.load(), peek, sizeof(peek), MSG_PEEK | MSG_DONTWAIT) == 8;
        };
        require(g.startTunnel(js) == 0, "startTunnel failed");
        g_hostFd = takeHostEnd();
        require(js.wait(2), "tunnel did not report ready");
        const auto request = importRequest();
        sendBytes(g_hostFd.load(), request.data(), request.size());
        require(js.wait(3), "refusal not reported");
        require(replyCarried.load(), "JS was told about the refusal before ST_NA reached the host");
        require(js.states() == std::vector<std::string>{"connecting", "ready", "error"},
                "unexpected events around the refusal");
        require(js.messages()[2].find("ClaimInterface(3)") != std::string::npos,
                "the refusal does not name the failing interface");
        require(readImportStatus(g_hostFd.load()) == 1, "host did not receive ST_NA");
        flushJs();
        require(js.states().size() == 3, "a closed event followed the refusal");
        ::close(g_hostFd.exchange(-1));
    });

    test("an import that outlives its tunnel is not reported to the next one", [] {
        // The first import parks inside ClaimInterface; only the tunnel is
        // restarted, and the still-running server keeps serving that import.
        g_blockClaims = true;
        g_failClaims = true;
        EventLog first;
        EventLog second;
        Glue g;
        g.startDevice();
        require(g.startTunnel(first) == 0, "startTunnel failed");
        const int host = takeHostEnd();
        require(first.wait(2), "tunnel did not report ready");
        const auto request = importRequest();
        sendBytes(host, request.data(), request.size());
        for (int i = 0; g_claimsEntered.load() == 0 && i < 600; ++i) usleep(5000);
        require(g_claimsEntered.load() > 0, "import never reached the DDK");
        require(numField(call(g.usbIp, "stopTunnel"), "code") == 0, "stopTunnel failed");
        require(g.startTunnel(second) == 0, "second startTunnel failed");
        const int host2 = takeHostEnd();
        require(second.wait(2), "second tunnel did not report ready");
        g_blockClaims = false; // the first import now fails and is refused
        require(numField(call(g.usbIp, "stopServer"), "code") == 0, "stopServer failed");
        flushJs();
        require(second.states() == std::vector<std::string>{"connecting", "ready", "closed"},
                "the first session's refusal surfaced in the second session");
        require(first.states() == std::vector<std::string>{"connecting", "ready", "closed"},
                "unexpected events in the first session");
        ::close(host);
        ::close(host2);
    });

    test("a host that leaves before its first request is never reported attached", [] {
        EventLog js;
        Glue g;
        g.startDevice();
        require(g.startTunnel(js) == 0, "startTunnel failed");
        const int host = takeHostEnd();
        require(js.wait(2), "tunnel did not report ready");
        const auto request = importRequest();
        sendBytes(host, request.data(), request.size());
        require(readImportStatus(host) == 0, "import was refused");
        uint8_t entry[312] = {};
        recvBytes(host, entry, sizeof(entry));
        flushJs();
        ::shutdown(host, SHUT_RDWR);
        ::close(host);
        require(js.wait(3), "tunnel end not reported after the host left");
        // Give a late attach a chance to show up before judging the sequence.
        usleep(300 * 1000);
        flushJs();
        require(js.states() == std::vector<std::string>{"connecting", "ready", "closed"},
                "a host that left before its first request was reported attached or failed");
    });

    {
        std::lock_guard<std::mutex> lock(g_jsMutex);
        g_jsStopping = true;
    }
    g_jsWake.notify_all();
    js.join();
    return failures ? 1 : 0;
}
