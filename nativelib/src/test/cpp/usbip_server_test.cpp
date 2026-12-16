// Linux host integration test: real USB/IP sockets and production Server,
// injected DDK functions (no physical USB device or HarmonyOS SDK required).
#include "usbip_server.h"
#include <arpa/inet.h>
#include <sys/socket.h>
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
                                                       {{0x85, 2, 512, 0}}, {{0x06, 2, 512, 0}}};
        static UsbDdkInterfaceDescriptor alts[] = {{{0, 0, 3, 0, 0, 1}, &endpoints[0]},
                                                   {{3, 0, 3, 0, 0, 1}, &endpoints[1]},
                                                   {{4, 0, 8, 6, 0x50, 2}, &endpoints[2]}};
        static UsbDdkInterface ifaces[] = {{1, &alts[0]}, {1, &alts[1]}, {1, &alts[2]}};
        static UsbDdkConfigDescriptor config = {{3}, ifaces};
        *out = &config; return 0;
    };
    ddk->FreeConfigDescriptor = [](UsbDdkConfigDescriptor *) {};
    ddk->ClaimInterface = [](uint64_t, uint8_t iface, uint64_t *h) -> int32_t {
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
        return h == 103 && s->bmRequestType == 0x21 && s->bRequest == 9 &&
               s->wValue == 0x0205 && s->wIndex == 3 && s->wLength == 2 &&
               len == 2 && data[0] == 5 && data[1] == 0xaa ? 0 : -1;
    };
    ddk->SendPipeRequest = [](const UsbRequestPipe *p, UsbDeviceMemMap *m) -> int32_t {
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
            if (m->size == 65536) return 27400004; // idle endpoint for pending-queue tests
            m->address[0] = 0x01; m->address[1] = 0x7f; m->transferedLength = 2; return 0;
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
    usbip::Server server{mockDdk()};
    int fd = -1;
    Fixture() {
        std::string error;
        const int port = server.Start(&error);
        require(port > 0, "server start failed");
        require(server.AddDevice(2, 2, "DualSense", &error), "device registration failed");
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
    void sendSubmit(uint32_t seqnum, uint32_t direction, uint32_t ep, uint32_t length,
                    std::array<uint8_t, 8> setup = {}) {
        std::array<uint8_t, 48> pdu{};
        be32(pdu.data(), 1); be32(pdu.data() + 4, seqnum);
        be32(pdu.data() + 8, 0x00020002); be32(pdu.data() + 12, direction);
        be32(pdu.data() + 16, ep); be32(pdu.data() + 24, length);
        be32(pdu.data() + 32, 0xffffffff);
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
