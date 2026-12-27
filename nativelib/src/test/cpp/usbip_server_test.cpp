// Linux host integration test: real USB/IP sockets and production Server,
// injected DDK functions (no physical USB device or HarmonyOS SDK required).
#include "usbip_server.h"
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <array>
#include <chrono>
#include <cstring>
#include <future>
#include <iostream>
#include <stdexcept>
#include <string>
#include <type_traits>

namespace {
void require(bool ok, const char *message) {
    if (!ok) throw std::runtime_error(message);
}
void be32(uint8_t *p, uint32_t v) {
    for (int i = 3; i >= 0; --i) { p[i] = v & 255; v >>= 8; }
}
uint32_t read32(const uint8_t *p) {
    return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
}
void sendBytes(int fd, const uint8_t *p, size_t n) {
    while (n) {
        const auto sent = send(fd, p, n, MSG_NOSIGNAL);
        require(sent > 0, "socket write failed");
        p += sent; n -= sent;
    }
}
void recvBytes(int fd, uint8_t *p, size_t n) {
    while (n) {
        const auto got = recv(fd, p, n, 0);
        require(got > 0, "socket read failed/timed out");
        p += got; n -= got;
    }
}
// Claim status injected into mockDdk()'s ClaimInterface (capture-less
// lambdas are the only ones that convert to the DDK function-pointer type).
std::atomic<int32_t> g_claimStatus{0};
std::atomic<int> g_readsInFlight{0};
std::atomic<bool> g_outputInFlight{false}, g_overlap{false};
std::atomic<unsigned> g_pipeCalls{0};
std::atomic<unsigned> g_nonHidCalls{0};
std::atomic<unsigned> g_liveSequence{0};
std::atomic<unsigned> g_audioClaims{0};

std::shared_ptr<usbip::DdkApi> mockDdk(int32_t claimStatus = 0) {
    g_claimStatus.store(claimStatus);
    auto ddk = std::make_shared<usbip::DdkApi>();
    ddk->Init = []() -> int32_t { return 0; };
    ddk->GetDeviceDescriptor = [](uint64_t, UsbDeviceDescriptor *d) -> int32_t {
        *d = {0x054c, 0x0ce6, 0x100, 0, 0, 0, 1}; return 0;
    };
    ddk->GetConfigDescriptor = [](uint64_t, uint8_t, UsbDdkConfigDescriptor **out) -> int32_t {
        // A second interface ensures endpoint ownership, not just its direction,
        // is checked. IN 4 belongs to interface 3, OUT 3 to interface 0.
        static UsbDdkEndpointDescriptor endpoints[] = {{{0x03, 3, 64, 1}}, {{0x84, 3, 64, 1}},
                                                       {{0x85, 2, 512, 0}}, {{0x06, 2, 512, 0}},
                                                       {{0x01, 9, 384, 1}}, {{0x82, 5, 96, 1}}};
        static UsbDdkInterfaceDescriptor alts[] = {{{0, 0, 3, 0, 0, 1}, &endpoints[0]},
                                                   {{3, 0, 3, 0, 0, 1}, &endpoints[1]},
                                                   {{4, 0, 8, 6, 0x50, 2}, &endpoints[2]},
                                                   {{1, 0, 1, 2, 0, 0}, nullptr},
                                                   {{1, 1, 1, 2, 0, 1}, &endpoints[4]},
                                                   {{2, 0, 1, 2, 0, 0}, nullptr},
                                                   {{2, 1, 1, 2, 0, 1}, &endpoints[5]}};
        static UsbDdkInterface ifaces[] = {{1, &alts[0]}, {1, &alts[1]}, {1, &alts[2]}, {2, &alts[3]}, {2, &alts[5]}};
        static UsbDdkConfigDescriptor config = {{5}, ifaces};
        *out = &config; return 0;
    };
    ddk->FreeConfigDescriptor = [](UsbDdkConfigDescriptor *) {};
    ddk->ClaimInterface = [](uint64_t, uint8_t iface, uint64_t *h) -> int32_t {
        if (iface == 1) ++g_audioClaims;
        const int32_t status = g_claimStatus.load();
        if (status != 0) return status;
        *h = 100 + iface; return 0;
    };
    ddk->ReleaseInterface = [](uint64_t) -> int32_t { return 0; };
    ddk->CreateDeviceMemMap = [](uint64_t, size_t size, UsbDeviceMemMap **out) -> int32_t {
        *out = new UsbDeviceMemMap{new uint8_t[size], size, 0, 0, 0}; return 0;
    };
    ddk->DestroyDeviceMemMap = [](UsbDeviceMemMap *m) { delete[] m->address; delete m; };
    ddk->SendControlReadRequest = [](uint64_t h, const UsbControlRequestSetup *s,
                                    uint32_t, uint8_t *data, uint32_t *len) -> int32_t {
        if (h != 100 || s->bmRequestType != 0x80 || s->bRequest != 6 ||
            s->wValue != 0x0100 || s->wIndex != 0 || s->wLength != 18 || *len < 18) return -1;
        const uint8_t descriptor[] = {18,1,0,2,0,0,0,64,0x4c,0x05,0xe6,0x0c,0,1,1,2,0,1};
        std::memcpy(data, descriptor, 18); *len = 18; return 0;
    };
    ddk->SendControlWriteRequest = [](uint64_t h, const UsbControlRequestSetup *s,
                                     uint32_t, const uint8_t *data, uint32_t len) -> int32_t {
        if (h == 101 && s->bmRequestType == 1 && s->bRequest == 11 && s->wIndex == 1 && !len) return 0;
        return h == 103 && s->bmRequestType == 0x21 && s->bRequest == 9 &&
               s->wValue == 0x0205 && s->wIndex == 3 && s->wLength == 2 &&
               len == 2 && data[0] == 5 && data[1] == 0xaa ? 0 : -1;
    };
    ddk->SendPipeRequest = [](const UsbRequestPipe *p, UsbDeviceMemMap *m) -> int32_t {
        ++g_pipeCalls;
        if (p->endpoint != 0x84) ++g_nonHidCalls;
        // HarmonyOS can transfer the whole mapping regardless of bufferLength.
        if (p->endpoint == 0x85 && p->interfaceHandle == 104) {
            m->transferedLength = m->size;
            std::memset(m->address, m->size == 65536 ? 0x11 : 0x22, m->size);
            return 0;
        }
        if (p->endpoint == 0x06 && p->interfaceHandle == 104) {
            if (m->address[0] == 0x33) {
                m->transferedLength = 512;
                return 0;
            }
            const uint8_t expected = m->size == 65536 ? 0x11 : 0x22;
            for (size_t i = 0; i < m->size; ++i) {
                if (m->address[i] != expected) return -1;
            }
            m->transferedLength = m->size;
            return 0;
        }
        if (p->endpoint == 0x84 && p->interfaceHandle == 103) {
            if (g_liveSequence && m->size == 64) {
                ++g_readsInFlight;
                if (g_outputInFlight) g_overlap = true;
                const unsigned n = g_liveSequence++;
                if (n >= 3000 && n < 3100) {
                    // W2: replay a delayed press, a duplicate and its release.
                    const uint8_t seq[] = {144, 148, 147, 148, 149};
                    const uint32_t ticks[] = {90693117, 90741861, 90729675, 90741861, 90753109};
                    const unsigned i = std::min(4u, n - 3000);
                    usleep(1000);
                    std::memset(m->address, 0, 64);
                    m->address[0] = 1;
                    m->address[7] = seq[i];
                    m->address[8] = i == 2 ? 0x20 : 0;
                    std::memcpy(m->address + 28, ticks + i, 4);
                    --g_readsInFlight;
                    m->transferedLength = 64;
                    return 0;
                }
                // Delay the one-report press past its release. Cross the sensor clock wrap.
                usleep(n % 3 == 2 ? 5000 : 1000);
                const uint32_t sensor = uint32_t(n - 3) * 12000;
                std::memset(m->address, 0, 64);
                m->address[0] = 1;
                m->address[7] = n;
                std::memcpy(m->address + 28, &sensor, sizeof(sensor));
                if (n == 2001) m->address[1] = 127;
                if (n == 2003) m->address[6] = 255;
                if (n == 2005) m->address[33] = 1;
                if (n == 2007) m->address[37] = 2;
                m->address[8] = n < 1000 && n % 3 == 2 ? 0x20 : 0x00;
                --g_readsInFlight;
                m->transferedLength = 64;
                return 0;
            }
            if (m->size == 65536) return 27400004; // idle endpoint for pending-queue tests
            m->address[0] = 0x01; m->address[1] = 0x7f; m->transferedLength = 2; return 0;
        }
        if (p->endpoint == 3 && p->interfaceHandle == 100 && m->size == 48 && m->address[0] == 2) {
            g_outputInFlight = true;
            if (g_readsInFlight) g_overlap = true;
            usleep(3000);
            g_outputInFlight = false;
            m->transferedLength = 48;
            return 0;
        }
        if (p->endpoint == 0x03 && p->interfaceHandle == 100 &&
            m->size == 2 && m->address[0] == 0x02 && m->address[1] == 0xaa) {
            m->transferedLength = 2; return 0;
        }
        return -1;
    };
    return ddk;
}
struct ImportOutcome {
    bool ok = false;
    std::string detail;
    uint64_t session = 0;
};

// Runs one OP_REQ_IMPORT against a fresh server and returns the wire status
// (0 = ST_OK, 1 = ST_NA) together with what the import listener reported.
int importWithListener(const std::shared_ptr<usbip::DdkApi> &ddk, uint64_t session,
                       ImportOutcome *outcome) {
    usbip::Server server{ddk};
    std::string error;
    const int port = server.Start(&error);
    require(port > 0, "server start failed");
    require(server.AddDevice(2, 2, "DualSense", &error), "device registration failed");
    std::promise<ImportOutcome> promise;
    auto reported = promise.get_future();
    server.SetImportListener([&](uint64_t s, bool ok, const std::string &detail) {
        ImportOutcome outcome;
        outcome.ok = ok;
        outcome.detail = detail;
        outcome.session = s;
        promise.set_value(outcome);
    });
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    require(fd >= 0, "socket failed");
    timeval timeout{2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    sockaddr_in local{};
    local.sin_family = AF_INET;
    local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    require(bind(fd, reinterpret_cast<sockaddr *>(&local), sizeof(local)) == 0, "bind failed");
    socklen_t size = sizeof(local);
    require(getsockname(fd, reinterpret_cast<sockaddr *>(&local), &size) == 0, "getsockname failed");
    server.AuthorizePort(ntohs(local.sin_port), session);
    local.sin_port = htons(port);
    require(connect(fd, reinterpret_cast<sockaddr *>(&local), sizeof(local)) == 0, "connect failed");
    std::array<uint8_t, 40> request{};
    request[0] = 1; request[1] = 0x11; request[2] = 0x80; request[3] = 3;
    std::memcpy(request.data() + 8, "1-2", 3);
    sendBytes(fd, request.data(), request.size());
    // ST_NA is just the 8-byte header; ST_OK is followed by the device entry.
    std::array<uint8_t, 320> reply{};
    recvBytes(fd, reply.data(), 8);
    const int status = static_cast<int>(read32(reply.data() + 4));
    if (status == 0) recvBytes(fd, reply.data() + 8, reply.size() - 8);
    require(reported.wait_for(std::chrono::seconds(2)) == std::future_status::ready,
            "import listener not called");
    *outcome = reported.get();
    shutdown(fd, SHUT_RDWR);
    close(fd);
    server.Stop();
    return status;
}

struct Fixture {
    usbip::Server server;
    int fd = -1;
    explicit Fixture(usbip::IsoDispatch bridge = {}, int32_t claimStatus = 0, usbip::IsoDispatch mic = {},
                     std::shared_ptr<usbip::DdkApi> api = mockDdk()) : server(api) {
        g_claimStatus.store(claimStatus);
        std::string error;
        const int port = server.Start(&error);
        require(port > 0, "server start failed");
        require(server.AddDevice(2, 2, "DualSense", &error), "device registration failed");
        if (bridge) {
            require(!server.BindIso("1-2", 3, bridge), "HID claimed as audio");
            require(server.BindIso("1-2", 1, bridge), "bind ISO failed");
        }
        if (mic) require(server.BindIso("1-2", 2, mic), "bind ISO IN failed");
        fd = socket(AF_INET, SOCK_STREAM, 0);
        require(fd >= 0, "socket failed");
        timeval timeout{2, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        sockaddr_in local{}; local.sin_family = AF_INET; local.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        require(bind(fd, reinterpret_cast<sockaddr *>(&local), sizeof(local)) == 0, "bind failed");
        socklen_t size = sizeof(local);
        require(getsockname(fd, reinterpret_cast<sockaddr *>(&local), &size) == 0, "getsockname failed");
        server.AuthorizePort(ntohs(local.sin_port));
        local.sin_port = htons(port);
        require(connect(fd, reinterpret_cast<sockaddr *>(&local), sizeof(local)) == 0, "connect failed");
        std::array<uint8_t, 40> request{};
        request[0] = 1; request[1] = 0x11; request[2] = 0x80; request[3] = 3;
        std::memcpy(request.data() + 8, "1-2", 3);
        sendBytes(fd, request.data(), request.size());
        std::array<uint8_t, 320> reply{};
        recvBytes(fd, reply.data(), reply.size());
        require(read32(reply.data() + 4) == 0, "import failed");
    }
    ~Fixture() { if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); } server.Stop(); }
    void selectAudio(uint8_t alt) {
        submit(0, 0, 0, {1,11,alt,0,1,0,0,0});
    }
    void sendAudio(uint32_t seq, bool unequal = false) {
        sendSubmit(seq, 0, 1, 384, {}, 2);
        std::array<uint8_t, 384 + 32> data{};
        std::memset(data.data(), seq & 255, 384);
        be32(data.data() + 388, unequal ? 191 : 192);
        be32(data.data() + 400, unequal ? 191 : 192);
        be32(data.data() + 404, unequal ? 193 : 192);
        sendBytes(fd, data.data(), data.size());
    }
    void audioReply(uint32_t seq, int32_t status = 0, int32_t second = 192) {
        std::array<uint8_t, 80> data{};
        recvBytes(fd, data.data(), data.size());
        const auto field = [&](int off) { return static_cast<int32_t>(read32(data.data() + off)); };
        require(field(0) == 3 && read32(data.data() + 4) == seq && field(20) == status &&
                field(24) == (status ? 0 : 192 + std::max(0, second)) && field(32) == 2 &&
                field(36) == (status ? 2 : (second < 0 ? 1 : 0)), "bad ISO completion");
        require(field(56) == (status ? 0 : 192) && field(60) == status &&
                field(72) == (status ? 0 : std::max(0, second)) &&
                field(76) == (status ? status : std::min(0, second)), "bad per-packet result");
    }
    void sendHaptics(uint32_t seq, uint8_t amplitude) {
        sendSubmit(seq, 0, 1, 3840, {0x44,0x53,0x35,0x01,0,0,0,0}, 10);
        std::array<uint8_t, 3840 + 160> bytes{};
        for (size_t i = 0; i < 3840; i += 8) {
            std::memset(bytes.data() + i, seq, 4);
            std::memset(bytes.data() + i + 4, amplitude, 4);
        }
        for (unsigned i = 0; i < 10; ++i) {
            be32(bytes.data() + 3840 + i * 16, i * 384);
            be32(bytes.data() + 3844 + i * 16, 384);
        }
        sendBytes(fd, bytes.data(), bytes.size());
    }
    void sendUnlink(uint32_t seq) {
        std::array<uint8_t, 48> data{};
        be32(data.data(), 2);
        be32(data.data() + 4, 1000 + seq);
        be32(data.data() + 20, seq);
        sendBytes(fd, data.data(), data.size());
    }
    void expectUnlink(uint32_t seq, int32_t expected) {
        std::array<uint8_t, 48> data{};
        recvBytes(fd, data.data(), data.size());
        require(read32(data.data()) == 4 && read32(data.data() + 4) == 1000 + seq &&
                static_cast<int32_t>(read32(data.data() + 20)) == expected, "bad ISO unlink reply");
    }
    void unlink(uint32_t seq, int32_t expected = -104) {
        sendUnlink(seq);
        expectUnlink(seq, expected);
    }
    void sendSubmit(uint32_t seqnum, uint32_t direction, uint32_t ep, uint32_t length,
                    std::array<uint8_t, 8> setup = {}, uint32_t packets = 0xffffffff) {
        std::array<uint8_t, 48> pdu{};
        be32(pdu.data(), 1); be32(pdu.data() + 4, seqnum);
        be32(pdu.data() + 8, 0x00020002); be32(pdu.data() + 12, direction);
        be32(pdu.data() + 16, ep); be32(pdu.data() + 24, length);
        be32(pdu.data() + 32, packets);
        std::memcpy(pdu.data() + 40, setup.data(), setup.size());
        sendBytes(fd, pdu.data(), pdu.size());
    }
    std::vector<uint8_t> submit(uint32_t direction, uint32_t ep, uint32_t length,
                               std::array<uint8_t, 8> setup = {}, std::vector<uint8_t> payload = {},
                               int32_t expectedOutLength = -1) {
        sendSubmit(42, direction, ep, length, setup);
        std::array<uint8_t, 48> pdu{};
        if (!payload.empty()) sendBytes(fd, payload.data(), payload.size());
        recvBytes(fd, pdu.data(), pdu.size());
        require(read32(pdu.data()) == 3 && read32(pdu.data() + 4) == 42, "bad reply header");
        const int32_t status = static_cast<int32_t>(read32(pdu.data() + 20));
        if (status) throw std::runtime_error("RET_SUBMIT status=" + std::to_string(status));
        const uint32_t actual = read32(pdu.data() + 24);
        require(actual <= length, "reply exceeds requested length");
        if (direction == 0) {
            require(actual == (expectedOutLength < 0 ? length : static_cast<uint32_t>(expectedOutLength)),
                    "incorrect OUT byte count");
        }
        std::vector<uint8_t> data(direction == 1 ? actual : 0);
        if (!data.empty()) recvBytes(fd, data.data(), data.size());
        return data;
    }
};

void checkIso(Fixture &f, bool in, uint32_t count, uint32_t packetSize) {
    const unsigned before = g_nonHidCalls.load();
    const uint32_t length = count * packetSize;
    f.sendSubmit(41, in ? 1 : 0, in ? 2 : 1, length, {}, count);
    if (!in && length) {
        const std::vector<uint8_t> body(length, 0xaa);
        sendBytes(f.fd, body.data(), body.size());
    }
    std::vector<uint8_t> descriptors(count * 16, 0);
    for (uint32_t i = 0; i < count; ++i) {
        be32(descriptors.data() + 16 * i, i * packetSize);
        be32(descriptors.data() + 16 * i + 4, packetSize);
    }
    sendBytes(f.fd, descriptors.data(), descriptors.size());
    // Pipelined HID header immediately follows the final descriptor.
    f.sendSubmit(42, 1, 4, 64);
    std::array<uint8_t, 48> reply{};
    recvBytes(f.fd, reply.data(), reply.size());
    require(read32(reply.data()) == 3 && read32(reply.data() + 4) == 41 &&
            static_cast<int32_t>(read32(reply.data() + 20)) == -5 && read32(reply.data() + 24) == 0 &&
            read32(reply.data() + 32) == count && read32(reply.data() + 36) == count,
            "incorrect ISO rejection header");
    recvBytes(f.fd, descriptors.data(), descriptors.size());
    for (uint32_t i = 0; i < count; ++i) {
        const auto *p = descriptors.data() + 16 * i;
        require(read32(p) == i * packetSize && read32(p + 4) == packetSize &&
                read32(p + 8) == 0 && static_cast<int32_t>(read32(p + 12)) == -5,
                "incorrect ISO packet status");
    }
    recvBytes(f.fd, reply.data(), reply.size());
    require(read32(reply.data()) == 3 && read32(reply.data() + 4) == 42 &&
            read32(reply.data() + 20) == 0 && read32(reply.data() + 24) == 2, "HID reply lost");
    uint8_t report[2];
    recvBytes(f.fd, report, sizeof(report));
    require(report[0] == 1 && report[1] == 0x7f && g_nonHidCalls.load() == before,
            "unexpected DDK call or HID payload");
}
} // namespace
int main() {
    int failures = 0;
    const auto test = [&](const char *name, auto run) {
        try {
            if constexpr (std::is_invocable_v<decltype(run), Fixture &>) {
                Fixture f;
                run(f);
            } else {
                run();
            }
            std::cout << "PASS " << name << '\n';
        } catch (const std::exception &e) {
            ++failures;
            std::cout << "FAIL " << name << ": " << e.what() << '\n';
        }
    };
    auto expectSelectFailure = [](Fixture &f, uint8_t iface, uint8_t alt) {
        f.sendSubmit(87, 0, 0, 0, {1, 11, alt, 0, iface, 0, 0, 0});
        std::array<uint8_t, 48> reply{};
        recvBytes(f.fd, reply.data(), reply.size());
        require(read32(reply.data()) == 3 && read32(reply.data() + 4) == 87 &&
                static_cast<int32_t>(read32(reply.data() + 20)) == -5, "expected failed SET_INTERFACE");
        // A duplicate reply would be consumed in place of this HID response.
        require(f.submit(1, 4, 64).size() == 2, "HID route lost after failed select");
    };
    test("unknown alternate does not reach DDK control write", [&](Fixture &f) {
        expectSelectFailure(f, 1, 9);
    });
    test("DDK selector and control fallback both fail", [&] {
        auto api = mockDdk();
        api->SelectInterfaceSetting = [](uint64_t, uint8_t) -> int32_t { return -1; };
        Fixture f({}, 0, {}, api);
        expectSelectFailure(f, 2, 1);
    });
    test("failed bridge select leaves ISO disabled", [&] {
        std::atomic<unsigned> submissions{0};
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Submit) ++submissions;
            r->Complete(r->op == usbip::IsoRequest::Select ? -5 : 0);
            return true;
        });
        expectSelectFailure(f, 1, 1);
        f.sendAudio(88);
        f.audioReply(88, -5);
        require(submissions.load() == 0, "audio dispatched after failed alternate selection");
    });
    test("playback binding preserves DDK control fallback for HID", [] {
        auto api = mockDdk();
        api->SendControlWriteRequest = [](uint64_t h, const UsbControlRequestSetup *s,
                                         uint32_t, const uint8_t *, uint32_t len) -> int32_t {
            return h == 103 && s->bmRequestType == 1 && s->bRequest == 11 &&
                   s->wIndex == 3 && s->wValue == 0 && !len ? 0 : -1;
        };
        Fixture f([](const std::shared_ptr<usbip::IsoRequest> &r) {
            r->Complete(-5);
            return true;
        }, 0, {}, api);
        f.submit(0, 0, 0, {1, 11, 0, 0, 3, 0, 0, 0});
        require(f.submit(1, 4, 64).size() == 2, "lost DDK-owned HID route");
    });
    test("DDK control writes select alternates without a selector", [](Fixture &f) {
        f.selectAudio(1);
        f.selectAudio(0);
    });
    test("DualSense continuous ISO OUT, alternate settings and HID interleaving", [] {
        const auto claims = g_audioClaims.load();
        std::atomic<unsigned> transfers{0};
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Select) {
                r->Complete(0);
            } else if (r->op == usbip::IsoRequest::Submit) {
                ++transfers;
                if (r->endpoint != 1 || r->packets != 2 || r->data != std::vector<uint8_t>(384, r->seq & 255))
                    return false;
                r->Complete(0, {192, r->seq == 9 ? -5 : 192});
            }
            return true;
        });
        require(g_audioClaims.load() == claims, "DDK double claimed audio");
        f.sendAudio(1);
        f.audioReply(1, -5);
        f.selectAudio(1);
        f.submit(0, 0, 0, {2,1,0,0,1,0,0,0}); // CLEAR_FEATURE after selecting ISO OUT
        for (uint32_t seq = 2; seq < 66; seq += 8) {
            for (uint32_t i = seq; i < seq + 8; ++i) f.sendAudio(i);
            for (uint32_t i = seq; i < seq + 8; ++i) f.audioReply(i, 0, i == 9 ? -5 : 192);
            require(f.submit(1, 4, 64).size() == 2, "HID interrupted");
        }
        f.sendAudio(70, true);
        f.audioReply(70, -5);
        checkIso(f, true, 2, 96);
        f.selectAudio(0);
        f.sendAudio(71);
        f.audioReply(71, -5);
        require(transfers == 64, "unsupported packet reached bridge");
    });
    test("tagged haptics retain exact batch positions across UNLINK", [] {
        for (unsigned cancel : {4u, 5u, 0u}) {
            using Request = std::shared_ptr<usbip::IsoRequest>;
            std::promise<Request> first, fourth;
            auto a = first.get_future();
            auto b = fourth.get_future();
            Fixture f([&](const Request &r) {
                if (r->op == usbip::IsoRequest::Select) r->Complete(0);
                if (r->op == usbip::IsoRequest::Submit) {
                    if (r->seq == 1) first.set_value(r);
                    if (r->seq == (cancel == 4 ? 5u : 4u)) fourth.set_value(r);
                }
                return true;
            });
            f.selectAudio(1);
            for (unsigned seq = 1; seq <= 5; ++seq) f.sendHaptics(seq, seq == 5 ? 77 : 0);
            require(f.submit(1, 4, 64).size() == 2, "HID barrier failed");
            if (cancel) f.unlink(cancel);
            require(a.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "no first batch");
            a.get()->Complete(0, std::vector<int32_t>(10, 384));
            std::array<uint8_t, 208> reply{};
            recvBytes(f.fd, reply.data(), reply.size());
            require(read32(reply.data() + 4) == 1, "first batch failed");
            require(b.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "no fourth batch");
            auto req = b.get();
            for (size_t i = 0; i < req->data.size(); ++i) {
                const auto expected = i % 8 < 4 ? req->seq : (req->seq == 5 ? 77u : 0u);
                require(req->data[i] == expected, "wrong speaker or haptic content");
            }
            if (!cancel) {
                f.unlink(4);
                f.unlink(5);
            }
        }
    });
    test("tagged bursts preserve speakers and every non-silent haptic batch", [] {
        using Request = std::shared_ptr<usbip::IsoRequest>;
        std::array<std::promise<Request>, 10> pending;
        Fixture f([&](const Request &r) {
            if (r->op == usbip::IsoRequest::Select) r->Complete(0);
            if (r->op == usbip::IsoRequest::Submit) pending.at(r->seq - 1).set_value(r);
            return true;
        });
        f.selectAudio(1);
        for (unsigned n = 1; n <= 10; ++n) f.sendHaptics(n, n == 6 || n == 8 || n == 9 ? n : 0);
        require(f.submit(1, 4, 64).size() == 2, "HID barrier failed");
        std::vector<uint8_t> played;
        for (auto &promise : pending) {
            auto ready = promise.get_future();
            require(ready.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "transfer stalled");
            auto req = ready.get();
            uint8_t actuator = req->data.at(4);
            require(actuator == (req->seq == 6 || req->seq == 8 || req->seq == 9 ? req->seq : 0),
                    "haptics moved into a silent batch");
            if (actuator) played.push_back(actuator);
            for (size_t i = 0; i < req->data.size(); ++i)
                require(req->data[i] == (i % 8 < 4 ? req->seq : actuator), "haptic or speaker corruption");
            req->Complete(0, std::vector<int32_t>(10, 384));
            std::array<uint8_t, 208> reply{};
            recvBytes(f.fd, reply.data(), reply.size());
            require(read32(reply.data() + 4) == req->seq && read32(reply.data() + 24) == 3840, "bad batch reply");
        }
        require(played == std::vector<uint8_t>({6, 8, 9}), "haptic order or content changed");
    });
    test("DualSense HID writes exclude both input workers and resume polling", [] {
        struct Reset { ~Reset() { g_liveSequence = 0; } } reset;
        g_liveSequence = 1;
        g_overlap = false;
        Fixture f([](const std::shared_ptr<usbip::IsoRequest> &) { return true; });
        for (unsigned i = 0; i < 20; ++i) {
            require(f.submit(1, 4, 64).size() == 64, "poll stalled after HID write");
            std::vector<uint8_t> out(48);
            out[0] = 2;
            f.submit(0, 3, 48, {}, out);
        }
        require(!g_overlap, "DDK IN overlapped HID OUT");
    });
    test("slow polling retains transient sticks, triggers and touches", [] {
        struct Reset { ~Reset() { g_liveSequence = 0; } } reset;
        g_liveSequence = 2000;
        Fixture f([](const std::shared_ptr<usbip::IsoRequest> &) { return true; });
        require(f.submit(1, 4, 64).size() == 64, "missing initial report");
        usleep(24000);
        for (unsigned n = 2001; n <= 2008; ++n) {
            auto report = f.submit(1, 4, 64);
            require(report.size() == 64 && report[7] == uint8_t(n), "lost transient input");
            require(report[1] == (n == 2001 ? 127 : 0) && report[6] == (n == 2003 ? 255 : 0) &&
                    report[33] == (n == 2005 ? 1 : 0) && report[37] == (n == 2007 ? 2 : 0),
                    "transient field changed");
        }
    });
    test("DualSense gap reorders W2 and removes exact duplicates", [] {
        struct Reset { ~Reset() { g_liveSequence = 0; } } reset;
        g_liveSequence = 3000;
        Fixture f([](const std::shared_ptr<usbip::IsoRequest> &) { return true; });
        for (unsigned n : {144u, 147u, 148u, 149u}) {
            const auto data = f.submit(1, 4, 64);
            require(data.size() == 64 && data[7] == n && data[8] == (n == 147 ? 0x20 : 0),
                    "reordered or missing one-report press/release");
        }
    });
    test("slow continuous polling skips stale motion", [] {
        struct Reset { ~Reset() { g_liveSequence = 0; } } reset;
        g_liveSequence = 1000;
        Fixture f([](const std::shared_ptr<usbip::IsoRequest> &) { return true; });
        const auto first = f.submit(1, 4, 64);
        usleep(24000);
        const auto next = f.submit(1, 4, 64);
        require(first.size() == 64 && next.size() == 64 &&
                uint8_t(next[7] - first[7]) > 1, "replayed stale motion");
    });
    test("DualSense live reports keep button edges, stop on idle and discard stale input", [] {
        struct Reset { ~Reset() { g_liveSequence = 0; } } reset;
        g_liveSequence = 1;
        Fixture f([](const std::shared_ptr<usbip::IsoRequest> &) { return true; });
        const auto read = [&](unsigned length = 64) {
            auto data = f.submit(1, 4, length);
            require(data.size() == 64 && data[0] == 1, "bad live report");
            return data;
        };
        require(read()[8] == 0 && read(128)[8] == 0x20 && read()[8] == 0, "button edge lost");
        for (unsigned n = 4; n <= 600; ++n) {
            auto data = read(n % 2 ? 64 : 128);
            require(data[7] == uint8_t(n), "out-of-order sequence or dropped report");
            require(data[8] == (n % 3 == 2 ? 0x20 : 0), "short press lost");
        }
        usleep(80000);
        const unsigned next = g_liveSequence;
        usleep(20000);
        require(next == g_liveSequence, "polling continued without demand");
        require(uint8_t(read()[7] - next) < 8, "stale data after idle");
    });
    test("mixed claim failure retries the same import without ISO", [] {
        std::atomic<unsigned> releases{0};
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op != usbip::IsoRequest::Release) return false;
            ++releases;
            g_claimStatus.store(0);
            r->Complete(0);
            return true;
        }, 27400002);
        require(releases == 1, "wrong rollback count");
        checkIso(f, false, 3, 192);
    });
    test("async completion advances the queue without more socket input", [] {
        std::promise<std::shared_ptr<usbip::IsoRequest>> first, second;
        auto a = first.get_future();
        auto b = second.get_future();
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Select) r->Complete(0);
            if (r->op == usbip::IsoRequest::Submit) (r->seq == 1 ? first : second).set_value(r);
            return true;
        });
        f.selectAudio(1);
        f.sendAudio(1);
        f.sendAudio(2);
        require(a.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "first not submitted");
        require(b.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "pipeline stalled");
        b.get()->Complete(0, {192, 96});
        a.get()->Complete(0, {192, 192});
        f.audioReply(1);
        f.audioReply(2, 0, 96);
    });
    test("queued and active UNLINK, stale callback and disconnect", [] {
        std::atomic<unsigned> cancels{0};
        std::promise<std::shared_ptr<usbip::IsoRequest>> started;
        auto first = started.get_future();
        {
            Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
                if (r->op == usbip::IsoRequest::Select) r->Complete(0);
                else if (r->op == usbip::IsoRequest::Cancel) ++cancels;
                else if (r->seq == 1) started.set_value(r);
                else if (r->seq == 3) r->Complete(0, {192, 192});
                return true;
            });
            f.selectAudio(1);
            f.sendAudio(1);
            f.sendAudio(2);
            f.sendAudio(5);
            f.sendAudio(6);
            f.sendAudio(7);
            f.unlink(7);
            require(cancels == 0, "queued cancel touched hardware");
            f.unlink(6);
            f.unlink(5);
            f.unlink(2);
            f.unlink(1);
            require(cancels == 4, "active transfer not canceled");
            require(first.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "submit missing");
            first.get()->Complete(0, {192, 192});
            f.sendAudio(3);
            f.audioReply(3);
            f.sendAudio(4);
            require(f.submit(1, 4, 64).size() == 2, "pending ISO blocked HID");
        }
        require(cancels == 5, "disconnect leaked transfer");
    });
    test("queue saturation rejects excess URBs and alternate reset drains the rest", [] {
        std::atomic<unsigned> cancels{0};
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Select) r->Complete(0);
            if (r->op == usbip::IsoRequest::Cancel) ++cancels;
            return true;
        });
        f.selectAudio(1);
        for (uint32_t i = 1; i <= 17; ++i) f.sendAudio(i);
        f.audioReply(17, -5);
        f.sendSubmit(18, 0, 0, 0, {1,11,0,0,1,0,0,0});
        for (uint32_t i = 1; i <= 16; ++i) f.audioReply(i, -104);
        std::array<uint8_t, 48> reply{};
        recvBytes(f.fd, reply.data(), reply.size());
        require(read32(reply.data() + 4) == 18 && read32(reply.data() + 20) == 0 && cancels == 4,
                "alternate switch did not drain pending ISO");
        require(f.submit(1, 4, 64).size() == 2, "HID interrupted by queue overflow");
    });
    test("ISO callback timeout disables output but preserves HID", [] {
        std::atomic<unsigned> submitted{0};
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Select) r->Complete(0);
            if (r->op == usbip::IsoRequest::Submit) ++submitted;
            return true;
        });
        f.selectAudio(1);
        f.sendAudio(1);
        f.audioReply(1, -5);
        f.sendAudio(2);
        f.audioReply(2, -5);
        require(submitted == 1 && f.submit(1, 4, 64).size() == 2, "timeout fallback failed");
    });
    test("ISO IN packs short successes without padding and runs independently of OUT", [] {
        std::promise<std::shared_ptr<usbip::IsoRequest>> playback;
        auto pending = playback.get_future();
        Fixture f([&](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Select) r->Complete(0);
            if (r->op == usbip::IsoRequest::Submit) playback.set_value(r);
            return true;
        }, 0, [](const std::shared_ptr<usbip::IsoRequest> &r) {
            if (r->op == usbip::IsoRequest::Select) r->Complete(0);
            if (r->op == usbip::IsoRequest::Submit) {
                if (r->endpoint != 0x82 || r->data != std::vector<uint8_t>(12, 0)) return false;
                r->Complete(0, {2, -5, 3}, {1,2,99,99,99,99,99,99,3,4,5,99});
            }
            return true;
        });
        f.selectAudio(1);
        f.submit(0, 0, 0, {1,11,1,0,2,0,0,0});
        f.sendAudio(7);
        f.sendSubmit(8, 1, 2, 12, {}, 3);
        std::array<uint8_t, 48> descriptors{};
        for (int i = 0; i < 3; ++i) {
            be32(descriptors.data() + i * 16, i * 4);
            be32(descriptors.data() + i * 16 + 4, 4);
        }
        sendBytes(f.fd, descriptors.data(), descriptors.size());
        std::array<uint8_t, 101> reply{};
        recvBytes(f.fd, reply.data(), reply.size());
        require(read32(reply.data() + 4) == 8 && read32(reply.data() + 24) == 5 &&
                read32(reply.data() + 36) == 1 && read32(reply.data() + 53 + 32) == 8 &&
                read32(reply.data() + 53 + 40) == 3, "invalid mic header or descriptor");
        for (int i = 0; i < 5; ++i) require(reply[48 + i] == i + 1, "padding leaked into audio");
        require(pending.wait_for(std::chrono::seconds(1)) == std::future_status::ready, "no OUT request");
        pending.get()->Complete(0, {192,192});
        f.audioReply(7);
        require(f.submit(1, 4, 64).size() == 2, "lost HID after mic");
    });
    test("ISO on alternate setting detected without exporting duplicate interfaces", [](Fixture &f) {
        const auto devices = f.server.devices();
        require(devices.size() == 1 && devices[0].hasIsochronous && devices[0].interfaces.size() == 5 &&
                devices[0].isoInInterface == 2 &&
                devices[0].interfaces.back().endpoints.empty(), "incorrect audio interface enumeration");
    });
    test("ISO OUT leaves pipelined HID aligned", [](Fixture &f) {
        for (uint32_t n : {1, 3, 8, 1024}) checkIso(f, false, n, 192);
    });
    test("ISO IN and empty ISO OUT still consume descriptors", [](Fixture &f) {
        checkIso(f, true, 8, 96);
        checkIso(f, false, 3, 0);
    });
    test("invalid ISO counts close before reading a body", [] {
        for (uint32_t count : {1025u, 0xfffffffeu}) {
            Fixture f;
            f.sendSubmit(41, 0, 1, 192, {}, count);
            uint8_t byte;
            require(recv(f.fd, &byte, 1, 0) == 0, "invalid count did not close promptly");
        }
    });
    test("truncated ISO descriptors close without a partial reply", [](Fixture &f) {
        f.sendSubmit(41, 1, 2, 288, {}, 3);
        std::array<uint8_t, 47> truncated{};
        sendBytes(f.fd, truncated.data(), truncated.size());
        shutdown(f.fd, SHUT_WR);
        uint8_t byte;
        require(recv(f.fd, &byte, 1, 0) == 0, "truncated ISO request accepted");
    });
    test("unknown endpoints never reach DDK and OUT is drained", [](Fixture &f) {
        const unsigned before = g_pipeCalls.load();
        std::vector<uint8_t> body(65537, 0xcc);
        f.sendSubmit(11, 0, 7, body.size(), {}, 0);
        sendBytes(f.fd, body.data(), body.size());
        f.sendSubmit(12, 1, 3, 64); // EP03 exists only in the OUT direction.
        for (uint32_t seq : {11, 12}) {
            std::array<uint8_t, 48> reply{};
            recvBytes(f.fd, reply.data(), reply.size());
            require(read32(reply.data() + 4) == seq && static_cast<int32_t>(read32(reply.data() + 20)) == -5 &&
                    read32(reply.data() + 24) == 0, "missing unknown endpoint rejection");
        }
        require(g_pipeCalls.load() == before, "unknown endpoint routed to DDK");
        require(f.submit(1, 4, 64).size() == 2, "HID lost after unknown endpoint");
    });
    test("oversized control OUT drains before HID", [](Fixture &f) {
        std::vector<uint8_t> body(4097, 0xaa);
        f.sendSubmit(9, 0, 0, body.size(), {0x21,9,5,2,3,0,1,16});
        sendBytes(f.fd, body.data(), body.size());
        std::array<uint8_t, 48> reply{};
        recvBytes(f.fd, reply.data(), reply.size());
        require(static_cast<int32_t>(read32(reply.data() + 20)) == -75, "expected control overflow");
        require(f.submit(1, 4, 64).size() == 2, "HID lost after control overflow");
    });
    test("GET_DESCRIPTOR 18-byte little-endian setup", [](Fixture &f) {
        const auto data = f.submit(1, 0, 18, {0x80,6,0,1,0,0,18,0});
        require(data.size() == 18 && data[0] == 18 && data[1] == 1 && data[8] == 0x4c,
                "incorrect device descriptor");
    });
    test("SET_REPORT value/index/length and interface routing", [](Fixture &f) {
        f.submit(0, 0, 2, {0x21,9,5,2,3,0,2,0}, {5,0xaa});
    });
    test("interrupt IN endpoint 4 routes to address 0x84/interface 3", [](Fixture &f) {
        const auto data = f.submit(1, 4, 64);
        require(data == std::vector<uint8_t>({1,0x7f}), "input report lost");
    });
    test("interrupt OUT endpoint 3 stays address 0x03", [](Fixture &f) {
        f.submit(0, 3, 2, {}, {2,0xaa});
    });
    test("mass-storage bulk IN and OUT span multiple mmap chunks", [](Fixture &f) {
        std::vector<uint8_t> expected(65536, 0x11);
        expected.resize(65536 + 512, 0x22);
        const auto data = f.submit(1, 5, expected.size());
        require(data == expected, "storage read truncated or corrupted");
        f.submit(0, 6, expected.size(), {}, expected);
    });
    test("bulk OUT over 1 MiB preserves the connection", [](Fixture &f) {
        std::vector<uint8_t> data(1024 * 1024, 0x11);
        data.resize(data.size() + 512, 0x22);
        f.submit(0, 6, data.size(), {}, data);
        require(f.submit(1, 4, 64).size() == 2, "next request lost");
    });
    test("bulk IN over 1 MiB returns every byte including the tail", [](Fixture &f) {
        std::vector<uint8_t> expected(1024 * 1024, 0x11);
        expected.resize(expected.size() + 512, 0x22);
        require(f.submit(1, 5, expected.size()) == expected, "incomplete bulk read");
    });
    test("IN limits apply to individual requests and the total pending length", [](Fixture &f) {
        constexpr uint32_t maxRead = 32 * 1024 * 1024;
        const auto expectOverflow = [&](uint32_t seqnum) {
            std::array<uint8_t, 48> reply{};
            recvBytes(f.fd, reply.data(), reply.size());
            require(read32(reply.data()) == 3 && read32(reply.data() + 4) == seqnum &&
                    static_cast<int32_t>(read32(reply.data() + 20)) == -75 &&
                    read32(reply.data() + 24) == 0, "expected an overflow for this request");
        };
        f.sendSubmit(1, 1, 4, maxRead + 1);
        expectOverflow(1);
        f.sendSubmit(2, 1, 4, maxRead);
        f.sendSubmit(3, 1, 4, maxRead);
        f.sendSubmit(4, 1, 4, 512);
        expectOverflow(4);
    });
    test("short bulk OUT drains the remaining body before the next request", [](Fixture &f) {
        std::vector<uint8_t> data(2 * 65536 + 512, 0x33);
        f.submit(0, 6, data.size(), {}, data, 512);
        require(f.submit(1, 4, 64).size() == 2, "next request lost");
    });
    test("import listener reports ST_OK with the authorized session", [] {
        ImportOutcome outcome;
        require(importWithListener(mockDdk(), 7, &outcome) == 0, "expected ST_OK");
        require(outcome.ok, "listener did not report success");
        require(outcome.session == 7, "authorized session not reported");
    });
    test("import refusal reports the failing interface and DDK code", [] {
        ImportOutcome outcome;
        require(importWithListener(mockDdk(27400002), 9, &outcome) == 1, "expected ST_NA");
        require(!outcome.ok, "listener did not report refusal");
        require(outcome.session == 9, "authorized session not reported");
        require(outcome.detail.find("ClaimInterface(0)") != std::string::npos,
                "failing interface missing from the reason");
        require(outcome.detail.find("27400002") != std::string::npos,
                "DDK error code missing from the reason");
    });
    return failures ? 1 : 0;
}
