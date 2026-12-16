// Linux host integration test: real USB/IP sockets and production Server,
// injected DDK functions (no physical USB device or HarmonyOS SDK required).
#include "usbip_server.h"
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <array>
#include <cstring>
#include <iostream>
#include <mutex>
#include <stdexcept>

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
std::shared_ptr<usbip::DdkApi> mockDdk() {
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
// Counters for failingClaimDdk: the stub lambdas must stay captureless to
// convert to the plain C function pointers in DdkApi.
int g_failingClaimAttempts = 0;
int g_failingClaimReleases = 0;
int g_failingClaimRc = 0;

// Mock DDK whose ClaimInterface succeeds for the first interface (0) and
// always fails with rc afterwards, so the test exercises the partial-failure
// rollback path in ServeImport.
std::shared_ptr<usbip::DdkApi> failingClaimDdk(int rc) {
    g_failingClaimAttempts = 0;
    g_failingClaimReleases = 0;
    g_failingClaimRc = rc;
    auto ddk = mockDdk();
    ddk->ClaimInterface = [](uint64_t, uint8_t iface, uint64_t *h) -> int32_t {
        ++g_failingClaimAttempts;
        *h = 100 + iface;
        return iface == 0 ? 0 : g_failingClaimRc;
    };
    ddk->ReleaseInterface = [](uint64_t) -> int32_t {
        ++g_failingClaimReleases;
        return 0;
    };
    return ddk;
}
struct FixtureOptions {
    int claimFailureRc = 0;    // interface 3 always fails with this code
    bool unknownBusId = false; // import a busid that was never registered
    uint64_t session = 0;
};
struct Fixture {
    // Attach events arrive on the accept thread; the mutex keeps the test's
    // cross-thread reads race-free instead of merely lucky.
    std::mutex attachMutex;
    int attachEvents = 0;
    bool attachOk = false;
    std::string attachDetail;
    uint64_t attachSession = 0;
    // Refusals only: whether ST_NA was already queued when the listener fired.
    bool replyQueuedWhenReported = false;
    int claimAttempts = 0;
    int releaseCalls = 0;
    usbip::Server server;
    int fd = -1;

    explicit Fixture(FixtureOptions options = {})
        : server{options.claimFailureRc ? failingClaimDdk(options.claimFailureRc) : mockDdk()} {
        // The header contract requires the listener before Start(): the
        // accept thread reads it without a lock.
        server.SetAttachListener([this](uint64_t session, const std::string &, bool ok,
                                        const std::string &detail) {
            std::lock_guard<std::mutex> lock(attachMutex);
            ++attachEvents;
            attachSession = session;
            attachOk = ok;
            attachDetail = detail;
            if (!ok) {
                // A refusal must be reported after its ST_NA reply is queued.
                // The main thread reads the reply only once waitAttach() has
                // returned, so the bytes stay here for this blocking peek.
                uint8_t reply[8];
                replyQueuedWhenReported = recv(fd, reply, sizeof(reply), MSG_PEEK) == 8;
            }
        });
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
        server.AuthorizePort(ntohs(local.sin_port), options.session);
        local.sin_port = htons(port);
        require(connect(fd, reinterpret_cast<sockaddr *>(&local), sizeof(local)) == 0, "connect failed");
        std::array<uint8_t, 40> request{};
        request[0] = 1; request[1] = 0x11; request[2] = 0x80; request[3] = 3;
        const std::string busId = options.unknownBusId ? "1-9" : "1-2";
        std::memcpy(request.data() + 8, busId.c_str(), busId.size() + 1);
        sendBytes(fd, request.data(), request.size());
        std::array<uint8_t, 8> header{};
        if (options.claimFailureRc || options.unknownBusId) {
            require(waitAttach(), "refusal not reported");
            recvBytes(fd, header.data(), header.size());
            require(read32(header.data() + 4) == 1, "expected ST_NA after a refused import");
            // Join the accept thread: the rollback it runs after the listener
            // is then ordered before the counter reads below, whatever order
            // ServeImport uses.
            server.Stop();
            std::lock_guard<std::mutex> lock(attachMutex);
            require(attachEvents == 1 && !attachOk, "refusal not reported as an attach failure");
            require(replyQueuedWhenReported, "refusal reported before the ST_NA reply was queued");
            claimAttempts = g_failingClaimAttempts;
            releaseCalls = g_failingClaimReleases;
            return;
        }
        recvBytes(fd, header.data(), header.size());
        require(read32(header.data() + 4) == 0, "import failed");
        std::array<uint8_t, 312> entry{};
        recvBytes(fd, entry.data(), entry.size());
    }
    ~Fixture() { if (fd >= 0) { shutdown(fd, SHUT_RDWR); close(fd); } server.Stop(); }
    // The success event follows the host's first request (or one idle
    // slice), so it lands on the accept thread after ST_OK was received.
    bool waitAttach() {
        for (int i = 0; i < 400; ++i) {
            {
                std::lock_guard<std::mutex> lock(attachMutex);
                if (attachEvents > 0) return true;
            }
            usleep(5000);
        }
        return false;
    }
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
    std::cout << std::unitbuf; // flush every PASS/FAIL so a late crash still shows progress
    int failures = 0;
    const auto run = [&](const char *name, FixtureOptions options, auto body) {
        try {
            Fixture f{options};
            body(f);
            std::cout << "PASS " << name << '\n';
        } catch (const std::exception &e) {
            ++failures;
            std::cout << "FAIL " << name << ": " << e.what() << '\n';
        }
    };
    const auto test = [&](const char *name, auto body) { run(name, {}, body); };
    run("attach waits for the host's first request and carries its session", {0, false, 7},
        [](Fixture &f) {
            {
                std::lock_guard<std::mutex> lock(f.attachMutex);
                require(f.attachEvents == 0, "attach reported before the host reacted to ST_OK");
            }
            f.submit(0, 3, 2, {}, {2, 0xaa});
            // The listener runs before the request is answered, so this is
            // checked without polling: the idle-slice fallback must not be
            // what reports attach here.
            std::lock_guard<std::mutex> lock(f.attachMutex);
            require(f.attachEvents == 1 && f.attachOk, "attach not reported on the host's first request");
            require(f.attachDetail.empty(), "unexpected attach detail");
            require(f.attachSession == 7, "attach reported under the wrong session");
        });
    test("a silent host is reported attached after one idle slice", [](Fixture &f) {
        {
            std::lock_guard<std::mutex> lock(f.attachMutex);
            require(f.attachEvents == 0, "attach reported before the idle slice elapsed");
        }
        require(f.waitAttach() && f.attachOk, "attach not reported for a silent host");
    });
    test("a host that leaves before its first request is never reported attached", [](Fixture &f) {
        shutdown(f.fd, SHUT_RDWR);
        // Outlive the idle slice that reports a silent host.
        usleep(700 * 1000);
        std::lock_guard<std::mutex> lock(f.attachMutex);
        require(f.attachEvents == 0, "attach reported after the host had gone");
    });
    run("claim failure answers ST_NA, reports the refusal, releases earlier handles", {27400002, false, 9},
        [](Fixture &f) {
            // Interface 0 claims, interface 3 fails: 1 successful
            // claim + 1 try + 3 retries, and the handle claimed
            // before the failure must be rolled back.
            if (f.claimAttempts != 5) {
                throw std::runtime_error("expected 5 claim attempts (1 ok + 1 try + 3 retries), got " +
                                         std::to_string(f.claimAttempts));
            }
            require(f.releaseCalls == 1, "the claimed interface was not released");
            require(f.attachDetail.find("ClaimInterface(3)") != std::string::npos, "missing claim detail");
            require(f.attachSession == 9, "refusal reported under the wrong session");
        });
    run("an unregistered busid is refused and reported", {0, true}, [](Fixture &f) {
        require(f.attachDetail.find("1-9") != std::string::npos, "refusal does not name the busid");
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
    return failures ? 1 : 0;
}
