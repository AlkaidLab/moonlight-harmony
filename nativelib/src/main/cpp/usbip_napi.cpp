/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2025 Moonlight/AlkaidLab
 *
 * usbip_napi.cpp - NAPI glue for the USB/IP server + reverse tunnel.
 */

#define LOG_TAG "UsbIpNapi"
#include "usbip_napi.h"

#include <cstring>
#include <memory>
#include <mutex>
#include <string>

#include <hilog/log.h>
#include <napi/native_api.h>

#include "usbip_server.h"
#include "usbip_tunnel.h"

#define LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)

namespace usbip {

namespace {

enum class TunnelState : int {
    kIdle = 0,
    kConnecting = 1,
    kReady = 2,
    kClosed = 3,
    kError = 4,
};

const char *tunnelStateName(TunnelState s) {
    switch (s) {
        case TunnelState::kIdle: return "idle";
        case TunnelState::kConnecting: return "connecting";
        case TunnelState::kReady: return "ready";
        case TunnelState::kClosed: return "closed";
        case TunnelState::kError: return "error";
    }
    return "idle";
}

std::mutex g_mutex;
std::shared_ptr<DdkApi> g_ddk;
std::unique_ptr<Server> g_server;
std::unique_ptr<Tunnel> g_tunnel;
napi_threadsafe_function g_tunnelTsfn = nullptr;
std::vector<napi_threadsafe_function> g_isoTsfns;
// Written from the tunnel thread, read from JS threads querying status.
// Guarded by its own lock: g_mutex may be held while joining the tunnel
// thread (Stop*), so taking it from the callback would deadlock.
std::mutex g_stateMutex;
TunnelState g_tunnelState = TunnelState::kIdle;
std::string g_tunnelMessage;
// Advanced by every startTunnel() and captured by that session's import
// listener, so a replaced tunnel cannot report into its successor.
uint64_t g_tunnelSession = 0; // guarded by g_mutex

struct TunnelEvent {
    char state[16];
    char *message; // malloc'd; ownership passes to the JS callback
};

void tunnelEventOnJs(napi_env env, napi_value jsCallback, void * /*context*/, void *rawData) {
    auto *event = static_cast<TunnelEvent *>(rawData);
    if (env != nullptr && jsCallback != nullptr) {
        napi_value stateVal, msgVal, undefined;
        napi_create_string_utf8(env, event->state, NAPI_AUTO_LENGTH, &stateVal);
        napi_create_string_utf8(env, event->message ? event->message : "", NAPI_AUTO_LENGTH, &msgVal);
        napi_get_undefined(env, &undefined);
        napi_value argv[2] = { stateVal, msgVal };
        napi_call_function(env, undefined, jsCallback, 2, argv, nullptr);
    }
    if (event->message) free(event->message);
    delete event;
}

// Updates the pollable state snapshot and queues the JS callback. Called from
// the tunnel thread and from the USB/IP server's accept thread.
void postTunnelEvent(const char *state, const char *message) {
    std::string messageCopy = message ? message : "";
    // Publishing, posting and releasing the tsfn all happen under this lock,
    // so a post can never race StopTunnel()/StopServer()'s release.
    std::lock_guard<std::mutex> stateLock(g_stateMutex);
    if (strcmp(state, "connecting") == 0) g_tunnelState = TunnelState::kConnecting;
    else if (strcmp(state, "ready") == 0) g_tunnelState = TunnelState::kReady;
    else if (strcmp(state, "closed") == 0) g_tunnelState = TunnelState::kClosed;
    else g_tunnelState = TunnelState::kError;
    g_tunnelMessage = messageCopy;

    auto *event = new (std::nothrow) TunnelEvent{};
    if (event == nullptr) return;
    strncpy(event->state, state, sizeof(event->state) - 1);
    event->message = static_cast<char *>(malloc(messageCopy.size() + 1));
    if (event->message != nullptr) {
        memcpy(event->message, messageCopy.c_str(), messageCopy.size() + 1);
    }
    // On queue-full/closing the call fails and ownership of the data
    // stays with us.
    if (g_tunnelTsfn == nullptr ||
        napi_call_threadsafe_function(g_tunnelTsfn, event, napi_tsfn_nonblocking) != napi_ok) {
        if (event->message) free(event->message);
        delete event;
    }
}

void setFieldInt(napi_env env, napi_value obj, const char *name, int64_t v) {
    napi_value val;
    napi_create_int64(env, v, &val);
    napi_set_named_property(env, obj, name, val);
}

void setFieldStr(napi_env env, napi_value obj, const char *name, const char *v) {
    napi_value val;
    napi_create_string_utf8(env, v ? v : "", NAPI_AUTO_LENGTH, &val);
    napi_set_named_property(env, obj, name, val);
}

std::string getStringArg(napi_env env, napi_value value) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok || len > 64 * 1024) {
        return {};
    }
    std::string out(len, '\0');
    size_t copied = 0;
    napi_get_value_string_utf8(env, value, out.data(), out.size() + 1, &copied);
    out.resize(copied);
    return out;
}

// ============================================================
// Server
// ============================================================

using IsoTicket = std::weak_ptr<IsoRequest>;

// JS receives a completion function bound to exactly one request. No global
// seqnum lookup: the host may reuse a seqnum after disconnect or UNLINK.
napi_value completeIso(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3]{};
    void *raw = nullptr;
    if (napi_get_cb_info(env, info, &argc, args, nullptr, &raw) != napi_ok || !raw) return nullptr;
    auto req = static_cast<IsoTicket *>(raw)->lock();
    if (!req) return nullptr;
    int32_t status = -5;
    if (!argc || napi_get_value_int32(env, args[0], &status) != napi_ok || status > 0) status = -5;
    std::vector<int32_t> values;
    std::vector<uint8_t> captured;
    if (status == 0 && req->packets) {
        // The bridge passes exact-size backing stores, never typed-array
        // views. Validate both capacities before copying microphone bytes.
        size_t size = 0;
        void *data = nullptr;
        if (argc < 2 || napi_get_arraybuffer_info(env, args[1], &data, &size) != napi_ok ||
            !data || size != req->packets * sizeof(int32_t)) {
            status = -5;
        } else {
            values.resize(req->packets);
            std::memcpy(values.data(), data, size);
            if (req->endpoint & 0x80) {
                if (argc != 3 || napi_get_arraybuffer_info(env, args[2], &data, &size) != napi_ok ||
                    !data || size != req->data.size()) {
                    status = -5;
                } else {
                    captured.resize(size);
                    std::memcpy(captured.data(), data, size);
                }
            }
        }
        if (status != 0) {
            OH_LOG_WARN(LOG_APP, "ISO invalid completion seq=%{public}u ep=%{public}u argc=%{public}u bytes=%{public}u",
                        req->seq, req->endpoint, unsigned(argc), unsigned(size));
        }
    }
    req->Complete(status, std::move(values), std::move(captured));
    return nullptr;
}

struct IsoEvent {
    IsoTicket ticket;
    std::shared_ptr<IsoRequest> cancel; // cancellation survives removal from the queue
};

// A deferred JS select may outlive the native wait. Check the same
// monotonic deadline immediately before touching the USB interface.
napi_value canSelectIso(napi_env env, napi_callback_info info) {
    void *raw = nullptr;
    size_t argc = 0;
    if (napi_get_cb_info(env, info, &argc, nullptr, nullptr, &raw) != napi_ok || !raw) return nullptr;
    auto req = static_cast<IsoTicket *>(raw)->lock();
    napi_value result;
    return napi_get_boolean(env, req && req->CanSelect(), &result) == napi_ok ? result : nullptr;
}

bool bindIsoCallback(napi_env env, const std::shared_ptr<IsoRequest> &req, const char *name,
                     napi_callback callback, napi_value *result) {
    auto ticket = std::make_unique<IsoTicket>(req);
    if (napi_create_function(env, name, NAPI_AUTO_LENGTH, callback, ticket.get(), result) != napi_ok ||
        napi_add_finalizer(env, *result, ticket.get(), [](napi_env, void *p, void *) {
            delete static_cast<IsoTicket *>(p);
        }, nullptr, nullptr) != napi_ok) return false;
    ticket.release();
    return true;
}

void isoOnJs(napi_env env, napi_value callback, void *, void *raw) {
    std::unique_ptr<IsoEvent> event(static_cast<IsoEvent *>(raw));
    auto req = event->ticket.lock();
    if (!req || !env || !callback) return;
    napi_value obj, buffer, bytes, done, receiver;
    void *data = nullptr;
    const size_t size = req->data.size();
    if (napi_create_object(env, &obj) != napi_ok ||
        napi_create_arraybuffer(env, size ? size : 1, &data, &buffer) != napi_ok ||
        napi_create_typedarray(env, napi_uint8_array, size, buffer, 0, &bytes) != napi_ok) {
        req->Complete(-5);
        return;
    }
    if (size) std::memcpy(data, req->data.data(), size);
    setFieldStr(env, obj, "op", req->op == IsoRequest::Select ? "select" :
                req->op == IsoRequest::Cancel ? "cancel" :
                req->op == IsoRequest::Release ? "release" : "submit");
    setFieldInt(env, obj, "seq", req->seq);
    setFieldInt(env, obj, "endpoint", req->endpoint);
    setFieldInt(env, obj, "setting", req->setting);
    setFieldInt(env, obj, "packets", req->packets);
    napi_set_named_property(env, obj, "data", bytes);
    napi_value guard;
    if (!bindIsoCallback(env, req, "completeIso", completeIso, &done) ||
        (req->op == IsoRequest::Select &&
         (!bindIsoCallback(env, req, "canSelect", canSelectIso, &guard) ||
          napi_set_named_property(env, obj, "canSelect", guard) != napi_ok))) {
        req->Complete(-5);
        return;
    }
    napi_get_undefined(env, &receiver);
    napi_value argv[] = {obj, done};
    if (napi_call_function(env, receiver, callback, 2, argv, nullptr) != napi_ok) req->Complete(-5);
}

napi_value BindIso(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3], result, name;
    napi_get_boolean(env, false, &result);
    int32_t iface = -1;
    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_server || g_isoTsfns.size() >= 2 || napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok ||
        argc != 3 || napi_get_value_int32(env, args[1], &iface) != napi_ok) return result;
    napi_create_string_utf8(env, "UsbIpIso", NAPI_AUTO_LENGTH, &name);
    napi_threadsafe_function tsfn = nullptr;
    if (napi_create_threadsafe_function(env, args[2], nullptr, name, 32, 1, nullptr, nullptr,
                                        nullptr, isoOnJs, &tsfn) != napi_ok) return result;
    if (!g_server->BindIso(getStringArg(env, args[0]), iface, [tsfn](const std::shared_ptr<IsoRequest> &req) {
        auto event = std::make_unique<IsoEvent>();
        event->ticket = req;
        if (req->op == IsoRequest::Cancel) event->cancel = req;
        if (napi_call_threadsafe_function(tsfn, event.get(), napi_tsfn_nonblocking) != napi_ok) return false;
        event.release();
        return true;
    })) {
        napi_release_threadsafe_function(tsfn, napi_tsfn_release);
        return result;
    }
    g_isoTsfns.push_back(tsfn);
    napi_get_boolean(env, true, &result);
    return result;
}

napi_value StartServer(napi_env env, napi_callback_info info) {
    napi_value result;
    napi_create_object(env, &result);
    std::lock_guard<std::mutex> lock(g_mutex);

    if (g_server && g_server->IsRunning()) {
        setFieldInt(env, result, "code", 0);
        setFieldInt(env, result, "port", g_server->BoundPort());
        return result;
    }
    if (g_ddk == nullptr) {
        g_ddk = LoadDdk();
        if (g_ddk == nullptr) {
            setFieldInt(env, result, "code", -1);
            setFieldStr(env, result, "error", "USB DDK unavailable");
            return result;
        }
    }
    g_server = std::make_unique<Server>(g_ddk);
    std::string error;
    const int port = g_server->Start(&error);
    if (port < 0) {
        g_server.reset();
        setFieldInt(env, result, "code", -1);
        setFieldStr(env, result, "error", error.c_str());
        return result;
    }
    setFieldInt(env, result, "code", 0);
    setFieldInt(env, result, "port", port);
    return result;
}

napi_value StopServer(napi_env env, napi_callback_info info) {
    napi_value result;
    napi_create_object(env, &result);
    std::lock_guard<std::mutex> lock(g_mutex);

    // Blocks until an in-flight import notification has returned, so the
    // accept thread cannot post through the tsfn released below.
    if (g_server) g_server->SetImportListener(nullptr);
    if (g_tunnel) {
        g_tunnel->Stop();
        g_tunnel.reset();
    }
    napi_threadsafe_function tsfn = nullptr;
    {
        std::lock_guard<std::mutex> stateLock(g_stateMutex);
        tsfn = g_tunnelTsfn;
        g_tunnelTsfn = nullptr;
        g_tunnelState = TunnelState::kIdle;
        g_tunnelMessage.clear();
    }
    if (tsfn != nullptr) {
        napi_release_threadsafe_function(tsfn, napi_tsfn_release);
    }
    if (g_server) {
        g_server->Stop();
        g_server.reset();
    }
    for (auto iso : g_isoTsfns) napi_release_threadsafe_function(iso, napi_tsfn_release);
    g_isoTsfns.clear();
    setFieldInt(env, result, "code", 0);
    return result;
}

napi_value AddDevice(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value args[3];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    napi_value result;
    napi_create_object(env, &result);
    setFieldInt(env, result, "code", -1);

    int32_t busNum = 0, devAddr = 0;
    std::string name;
    if (argc >= 2) {
        napi_get_value_int32(env, args[0], &busNum);
        napi_get_value_int32(env, args[1], &devAddr);
    }
    if (argc >= 3) {
        name = getStringArg(env, args[2]);
    }
    if (busNum <= 0 || devAddr <= 0) {
        setFieldStr(env, result, "error", "invalid busNum/devAddress");
        return result;
    }

    std::lock_guard<std::mutex> lock(g_mutex);
    if (!g_server || !g_server->IsRunning()) {
        setFieldStr(env, result, "error", "server not running");
        return result;
    }
    std::string error;
    if (!g_server->AddDevice(static_cast<uint32_t>(busNum), static_cast<uint32_t>(devAddr),
                             name, &error)) {
        setFieldStr(env, result, "error", error.c_str());
        return result;
    }
    const std::vector<DeviceInfo> list = g_server->devices();
    for (const auto &dev : list) {
        if (dev.busNum == static_cast<uint32_t>(busNum) &&
            dev.devAddress == static_cast<uint32_t>(devAddr)) {
            setFieldInt(env, result, "code", 0);
            setFieldStr(env, result, "busId", dev.busId.c_str());
            setFieldInt(env, result, "vendorId", dev.vendorId);
            setFieldInt(env, result, "productId", dev.productId);
            setFieldInt(env, result, "interfaces", static_cast<int64_t>(dev.interfaces.size()));
            setFieldInt(env, result, "hasIsochronous", dev.hasIsochronous ? 1 : 0);
            setFieldInt(env, result, "isoOutInterface", dev.isoOutInterface);
            setFieldInt(env, result, "isoInInterface", dev.isoInInterface);
            break;
        }
    }
    return result;
}

napi_value RemoveDevice(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    napi_value result;
    napi_create_object(env, &result);
    if (argc < 1) {
        setFieldInt(env, result, "code", -1);
        return result;
    }
    const std::string busId = getStringArg(env, args[0]);
    std::lock_guard<std::mutex> lock(g_mutex);
    if (g_server) {
        g_server->RemoveDevice(busId);
    }
    setFieldInt(env, result, "code", 0);
    return result;
}

// ============================================================
// Tunnel
// ============================================================

napi_value StartTunnel(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2];
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    napi_value result;
    napi_create_object(env, &result);
    setFieldInt(env, result, "code", -1);
    if (argc < 2 || args[0] == nullptr) {
        setFieldStr(env, result, "error", "invalid arguments");
        return result;
    }

    TunnelConfig config;
    {
        napi_value v;
        if (napi_get_named_property(env, args[0], "host", &v) == napi_ok) config.host = getStringArg(env, v);
        if (napi_get_named_property(env, args[0], "token", &v) == napi_ok) config.sessionToken = getStringArg(env, v);
        if (napi_get_named_property(env, args[0], "dualSense", &v) == napi_ok) {
            napi_get_value_bool(env, v, &config.dualSense);
        }
        if (napi_get_named_property(env, args[0], "busId", &v) == napi_ok) config.localBusId = getStringArg(env, v);
        if (napi_get_named_property(env, args[0], "clientCertPem", &v) == napi_ok) config.clientCertPem = getStringArg(env, v);
        if (napi_get_named_property(env, args[0], "clientKeyPem", &v) == napi_ok) config.clientKeyPem = getStringArg(env, v);
        if (napi_get_named_property(env, args[0], "serverCertPem", &v) == napi_ok) config.serverCertPem = getStringArg(env, v);
        int32_t port = 0;
        if (napi_get_named_property(env, args[0], "port", &v) == napi_ok) {
            napi_get_value_int32(env, v, &port);
            if (port > 0) config.port = static_cast<uint16_t>(port);
        }
    }

    std::lock_guard<std::mutex> lock(g_mutex);

    if (!g_server || !g_server->IsRunning()) {
        setFieldStr(env, result, "error", "USB/IP server not running");
        return result;
    }
    if (g_tunnel) {
        setFieldStr(env, result, "error", "tunnel already running");
        return result;
    }
    config.localPort = static_cast<uint16_t>(g_server->BoundPort());
    const bool valid = !config.host.empty() && config.port != 0 &&
                       !config.sessionToken.empty() && !config.clientCertPem.empty() &&
                       !config.clientKeyPem.empty() && !config.serverCertPem.empty() &&
                       !config.localBusId.empty() && config.localPort != 0;
    if (!valid) {
        setFieldStr(env, result, "error", "tunnel configuration incomplete");
        return result;
    }

    // A replaced tunnel must not report its import outcome into the new
    // session's callback: detach the old listener before publishing the new
    // tsfn. The setter returns only once an in-flight notification is done.
    if (g_server) g_server->SetImportListener(nullptr);

    // JS state callback (threadsafe; the tunnel and the USB/IP server report
    // from their own threads).
    napi_threadsafe_function oldTsfn = nullptr;
    {
        std::lock_guard<std::mutex> stateLock(g_stateMutex);
        oldTsfn = g_tunnelTsfn;
        g_tunnelTsfn = nullptr;
    }
    if (oldTsfn != nullptr) {
        napi_release_threadsafe_function(oldTsfn, napi_tsfn_release);
    }
    napi_value resName;
    napi_create_string_utf8(env, "UsbIpTunnelState", NAPI_AUTO_LENGTH, &resName);
    napi_threadsafe_function tsfn = nullptr;
    if (napi_create_threadsafe_function(env, args[1], nullptr, resName, 16, 1,
                                        nullptr, nullptr, nullptr,
                                        tunnelEventOnJs, &tsfn) != napi_ok) {
        setFieldStr(env, result, "error", "failed to create state callback");
        return result;
    }
    {
        std::lock_guard<std::mutex> stateLock(g_stateMutex);
        g_tunnelTsfn = tsfn;
        g_tunnelState = TunnelState::kConnecting;
        g_tunnelMessage.clear();
    }

    Server *server = g_server.get();
    const uint64_t session = ++g_tunnelSession;
    config.onLocalBound = [server, session](uint16_t port) { server->AuthorizePort(port, session); };
    // The server decides the outcome: ST_OK means every interface was claimed
    // and the reply is queued, ST_NA carries the refusal reason.
    server->SetImportListener([session](uint64_t reported, bool ok, const std::string &detail) {
        if (reported != session) return; // import of a replaced tunnel
        postTunnelEvent(ok ? "ready" : "error", detail.c_str());
    });

    g_tunnel = std::make_unique<Tunnel>(std::move(config));
    g_tunnel->Start([](const char *state, const char *message) {
        // Runs on the tunnel thread: update the pollable snapshot and
        // forward to JS.
        postTunnelEvent(state, message);
    });

    setFieldInt(env, result, "code", 0);
    return result;
}

napi_value StopTunnel(napi_env env, napi_callback_info info) {
    napi_value result;
    napi_create_object(env, &result);
    std::lock_guard<std::mutex> lock(g_mutex);
    // Blocks until an in-flight import notification has returned, so the
    // accept thread cannot post through the tsfn released below.
    if (g_server) g_server->SetImportListener(nullptr);
    if (g_tunnel) {
        g_tunnel->Stop(); // joins the tunnel thread, which may report state
        g_tunnel.reset();
    }
    napi_threadsafe_function tsfn = nullptr;
    {
        std::lock_guard<std::mutex> stateLock(g_stateMutex);
        tsfn = g_tunnelTsfn;
        g_tunnelTsfn = nullptr;
        g_tunnelState = TunnelState::kIdle;
        g_tunnelMessage.clear();
    }
    if (tsfn != nullptr) {
        napi_release_threadsafe_function(tsfn, napi_tsfn_release);
    }
    setFieldInt(env, result, "code", 0);
    return result;
}

napi_value TunnelStateQuery(napi_env env, napi_callback_info info) {
    napi_value result;
    napi_create_object(env, &result);
    std::lock_guard<std::mutex> stateLock(g_stateMutex);
    setFieldStr(env, result, "state", tunnelStateName(g_tunnelState));
    setFieldStr(env, result, "message", g_tunnelMessage.c_str());
    return result;
}

} // namespace

void UsbIpNapi_Init(napi_env env, napi_value exports) {
    napi_value obj;
    napi_create_object(env, &obj);

    napi_property_descriptor methods[] = {
        { "startServer", nullptr, StartServer, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "stopServer", nullptr, StopServer, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "addDevice", nullptr, AddDevice, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "bindIso", nullptr, BindIso, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "removeDevice", nullptr, RemoveDevice, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "startTunnel", nullptr, StartTunnel, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "stopTunnel", nullptr, StopTunnel, nullptr, nullptr, nullptr, napi_default, nullptr },
        { "tunnelState", nullptr, TunnelStateQuery, nullptr, nullptr, nullptr, napi_default, nullptr },
    };

    napi_define_properties(env, obj, sizeof(methods) / sizeof(methods[0]), methods);
    napi_set_named_property(env, exports, "UsbIp", obj);

    LOGI("[%{public}s] UsbIp NAPI registered", LOG_TAG);
}

} // namespace usbip
