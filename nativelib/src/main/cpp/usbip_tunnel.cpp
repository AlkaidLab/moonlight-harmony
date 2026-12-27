/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2025 Moonlight/AlkaidLab
 *
 * usbip_tunnel.cpp - Reverse tunnel client, native port from moonlight-qt.
 */

#define LOG_TAG "UsbIpTunnel"
#include "usbip_tunnel.h"

#include <chrono>
#include <cstring>
#include <cstdio>
#include <thread>

#include <dlfcn.h>
#include <fcntl.h>
#include <hilog/log.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <arpa/inet.h>

#include <cerrno>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#define LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)

namespace usbip {

namespace {

constexpr int kConnectTimeoutSec = 10;
constexpr int kHandshakeTimeoutSec = 15;
constexpr size_t kMaxHandshakeBytes = 4096;
constexpr size_t kIoBufferSize = 64 * 1024;

// One fixed buffer per direction. Keep SSL_write arguments stable across
// WANT_READ/WANT_WRITE and do not read another TLS record during a write retry.
template<class Active>
void PumpDualSense(int localFd, int remoteFd, SSL *ssl, Active active) {
    const int flags = fcntl(remoteFd, F_GETFL, 0);
    if (flags < 0 || fcntl(remoteFd, F_SETFL, flags | O_NONBLOCK) < 0) return;
    struct Buffer {
        uint8_t data[16384];
        int pos = 0, end = 0;
        bool empty() const { return pos == end; }
    } up, down;
    auto retry = [] { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR; };
    short readWait = POLLIN, writeWait = 0;
    // A reset may arrive with readable data. Drain from that side only,
    // including short writes to its peer, without extending shutdown forever.
    using Clock = std::chrono::steady_clock;
    auto deadline = Clock::time_point::max();
    bool localEnd = false, remoteEnd = false;
    constexpr short terminal = POLLHUP | POLLERR;
    while (active() && Clock::now() < deadline) {
        const bool canRead = !localEnd && down.empty() && !writeWait;
        const bool buffered = canRead && readWait == POLLIN && SSL_pending(ssl) > 0;
        pollfd fds[2]{};
        fds[0].fd = localFd;
        fds[1].fd = remoteFd;
        if (!remoteEnd && up.empty()) fds[0].events |= POLLIN;
        if (!down.empty()) fds[0].events |= POLLOUT;
        if (canRead) fds[1].events |= readWait;
        if (writeWait) fds[1].events |= writeWait;
        const bool immediate = buffered || (!remoteEnd && !up.empty() && !writeWait && readWait != POLLOUT);
        // poll reports HUP/ERR even with events=0. Ignore that descriptor
        // while its last chunk is blocked on the surviving peer.
        if (remoteEnd && !down.empty()) fds[1].fd = -1;
        if (localEnd && !up.empty()) fds[0].fd = -1;
        const int rc = ::poll(fds, 2, immediate ? 0 : (localEnd || remoteEnd ? 20 : 500));
        if (rc < 0 && errno == EINTR) continue;
        if (rc < 0 || ((fds[0].revents | fds[1].revents) & POLLNVAL)) return;
        if (!rc && !immediate) continue;
        if ((fds[0].revents | fds[1].revents) & terminal) {
            if (!localEnd && !remoteEnd) deadline = Clock::now() + std::chrono::milliseconds(100);
            localEnd |= (fds[0].revents & terminal) != 0;
            remoteEnd |= (fds[1].revents & terminal) != 0;
            if (localEnd && (remoteEnd || readWait == POLLOUT)) return;
        }
        if (!remoteEnd && up.empty() && (fds[0].revents & (POLLIN | terminal))) {
            const auto n = ::recv(localFd, up.data, sizeof(up.data), MSG_DONTWAIT);
            if (!n || (n < 0 && (localEnd || !retry()))) return;
            if (n > 0) {
                up.pos = 0;
                up.end = static_cast<int>(n);
            }
        }
        if (remoteEnd && writeWait) return; // TLS write retry cannot be replaced by a read.
        if (!remoteEnd && !up.empty() && readWait != POLLOUT && (!writeWait || (fds[1].revents & writeWait))) {
            ERR_clear_error();
            const int n = SSL_write(ssl, up.data + up.pos, up.end - up.pos);
            if (n > 0) {
                up.pos += n;
                writeWait = 0;
            } else {
                const int error = SSL_get_error(ssl, n);
                if (error == SSL_ERROR_WANT_WRITE) writeWait = POLLOUT;
                else if (error == SSL_ERROR_WANT_READ) writeWait = POLLIN;
                else return;
            }
        }
        if (!localEnd && down.empty() && !writeWait && (buffered || remoteEnd || (fds[1].revents & readWait))) {
            ERR_clear_error();
            const int n = SSL_read(ssl, down.data, sizeof(down.data));
            if (n > 0) {
                down.pos = 0;
                down.end = n;
                readWait = POLLIN;
            } else {
                const int error = SSL_get_error(ssl, n);
                if (remoteEnd) return; // No further input can satisfy a TLS retry.
                if (error == SSL_ERROR_WANT_READ) readWait = POLLIN;
                else if (error == SSL_ERROR_WANT_WRITE) readWait = POLLOUT;
                else return;
            }
        }
        if (!down.empty() && (canRead || (fds[0].revents & POLLOUT))) {
            const auto n = ::send(localFd, down.data + down.pos, down.end - down.pos, MSG_DONTWAIT | MSG_NOSIGNAL);
            if (!n || (n < 0 && (localEnd || !retry()))) return;
            if (n > 0) down.pos += static_cast<int>(n);
        }
    }
}

bool WriteAllPlain(int fd, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        const ssize_t n = ::write(fd, data + off, len - off);
        if (n <= 0) return false;
        off += static_cast<size_t>(n);
    }
    return true;
}

bool ReadAllPlain(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        const ssize_t n = ::read(fd, buf + off, len - off);
        if (n <= 0) return false;
        off += static_cast<size_t>(n);
    }
    return true;
}

// Resolves hostnames and IPv4/IPv6 literals, then connects with a timeout.
// Tries each resolved address until one connects.
int ConnectTcp(const std::string &host, uint16_t port, int timeoutSec) {
    char portStr[8] = {};
    snprintf(portStr, sizeof(portStr), "%u", static_cast<unsigned>(port));

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo *list = nullptr;
    if (getaddrinfo(host.c_str(), portStr, &hints, &list) != 0 || list == nullptr) {
        return -1;
    }

    int fd = -1;
    for (addrinfo *ai = list; ai != nullptr; ai = ai->ai_next) {
        fd = ::socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;

        const int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        const int rc = ::connect(fd, ai->ai_addr, ai->ai_addrlen);
        bool connected = false;
        if (rc == 0) {
            connected = true;
        } else if (errno == EINPROGRESS) {
            pollfd pfd{fd, POLLOUT, 0};
            if (::poll(&pfd, 1, timeoutSec * 1000) > 0) {
                int err = 0;
                socklen_t errLen = sizeof(err);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &errLen);
                connected = (err == 0);
            }
        }

        if (connected) {
            fcntl(fd, F_SETFL, flags); // back to blocking
            int nodelay = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
            break;
        }
        ::close(fd);
        fd = -1;
    }
    freeaddrinfo(list);
    return fd;
}

// Extracts "reason":"..." from a compact JSON error line (no parser needed
// for this fixed contract; result is truncated for the UI).
std::string extractReason(const std::string &line) {
    const size_t key = line.find("\"reason\"");
    if (key == std::string::npos) return line.substr(0, 120);
    const size_t colon = line.find(':', key);
    if (colon == std::string::npos) return line.substr(0, 120);
    size_t start = line.find('"', colon);
    if (start == std::string::npos) return line.substr(0, 120);
    ++start;
    const size_t end = line.find('"', start);
    return line.substr(start, (end == std::string::npos ? line.size() : end) - start);
}

} // namespace

Tunnel::Tunnel(TunnelConfig config) : config_(std::move(config)) {}

Tunnel::~Tunnel() {
    Stop();
}

bool Tunnel::IsValid() const {
    return !config_.host.empty() && config_.port != 0 &&
           !config_.sessionToken.empty() && !config_.clientCertPem.empty() &&
           !config_.clientKeyPem.empty() && !config_.serverCertPem.empty() &&
           !config_.localBusId.empty() && config_.localPort != 0;
}

void Tunnel::Start(StateCallback onState) {
    onState_ = std::move(onState);
    running_.store(true);
    finished_.store(false);
    localFd_.store(-1);
    remoteFd_.store(-1);
    thread_ = std::thread([this]() { Run(); });
}

void Tunnel::Stop() noexcept {
    running_.store(false);
    WakeSockets();
    if (thread_.joinable()) {
        thread_.join();
    }
    if (sslCtx_ != nullptr) {
        SSL_CTX_free(reinterpret_cast<SSL_CTX *>(sslCtx_));
        sslCtx_ = nullptr;
    }
}

void Tunnel::WakeSockets() noexcept {
    // shutdown() is idempotent; it turns any blocking connect/read/write on
    // these sockets into an error so Run() unwinds promptly. Run() owns the
    // close() calls on its own copies.
    const int local = localFd_.load();
    const int remote = remoteFd_.load();
    if (local >= 0) ::shutdown(local, SHUT_RDWR);
    if (remote >= 0) ::shutdown(remote, SHUT_RDWR);
}

void Tunnel::Fail(const std::string &msg) {
    LOGE("[%{public}s] %{public}s", LOG_TAG, msg.c_str());
    if (finished_.exchange(true)) return;
    if (onState_) onState_("error", msg.c_str());
}

void Tunnel::Run() {
    if (onState_) onState_("connecting", "");

    // Reserve the loopback source port first so the USB DDK server can lock
    // its listener to exactly this tunnel before any bytes flow.
    const int localFd = ::socket(AF_INET, SOCK_STREAM, 0);
    if (localFd < 0) {
        Fail("local socket creation failed");
        return;
    }
    localFd_.store(localFd);
    {
        sockaddr_in bindAddr{};
        bindAddr.sin_family = AF_INET;
        bindAddr.sin_addr.s_addr = inet_addr(config_.localHost.c_str());
        bindAddr.sin_port = 0;
        if (::bind(localFd, reinterpret_cast<sockaddr *>(&bindAddr), sizeof(bindAddr)) < 0) {
            Fail("local bind failed");
            localFd_.store(-1);
            ::close(localFd);
            return;
        }
        sockaddr_in bound{};
        socklen_t boundLen = sizeof(bound);
        ::getsockname(localFd, reinterpret_cast<sockaddr *>(&bound), &boundLen);
        if (config_.onLocalBound) {
            config_.onLocalBound(ntohs(bound.sin_port));
        }
    }

    const int remoteFd = ConnectTcp(config_.host, config_.port, kConnectTimeoutSec);
    if (remoteFd < 0) {
        Fail("Sunshine connect failed: " + config_.host + ":" + std::to_string(config_.port));
        localFd_.store(-1);
        ::close(localFd);
        return;
    }
    remoteFd_.store(remoteFd);

    // Bound read timeout for the whole startup phase (TLS + JSON + attach).
    timeval tv{ kHandshakeTimeoutSec, 0 };
    setsockopt(remoteFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (ctx == nullptr) {
        Fail("SSL_CTX_new failed");
        localFd_.store(-1);
        remoteFd_.store(-1);
        ::close(localFd);
        ::close(remoteFd);
        return;
    }
    sslCtx_ = ctx;

    // Paired client identity.
    {
        BIO *certBio = BIO_new_mem_buf(config_.clientCertPem.data(),
                                       static_cast<int>(config_.clientCertPem.size()));
        BIO *keyBio = BIO_new_mem_buf(config_.clientKeyPem.data(),
                                      static_cast<int>(config_.clientKeyPem.size()));
        X509 *cert = certBio ? PEM_read_bio_X509(certBio, nullptr, nullptr, nullptr) : nullptr;
        EVP_PKEY *key = keyBio ? PEM_read_bio_PrivateKey(keyBio, nullptr, nullptr, nullptr) : nullptr;
        if (cert == nullptr || key == nullptr ||
            SSL_CTX_use_certificate(ctx, cert) != 1 ||
            SSL_CTX_use_PrivateKey(ctx, key) != 1) {
            if (cert) X509_free(cert);
            if (key) EVP_PKEY_free(key);
            if (certBio) BIO_free(certBio);
            if (keyBio) BIO_free(keyBio);
            Fail("failed to load paired client certificate/key");
            localFd_.store(-1);
            remoteFd_.store(-1);
            ::close(localFd);
            ::close(remoteFd);
            return;
        }
        X509_free(cert);
        EVP_PKEY_free(key);
        BIO_free(certBio);
        BIO_free(keyBio);
    }

    // Chain/hostname verification cannot express "trust exactly this paired
    // self-signed certificate" (mirrors nvhttp and the qt/Android tunnels):
    // verify manually by comparing DER below.
    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, nullptr);

    X509 *pinned = nullptr;
    {
        BIO *pinBio = BIO_new_mem_buf(config_.serverCertPem.data(),
                                      static_cast<int>(config_.serverCertPem.size()));
        pinned = pinBio ? PEM_read_bio_X509(pinBio, nullptr, nullptr, nullptr) : nullptr;
        if (pinBio) BIO_free(pinBio);
    }
    if (pinned == nullptr) {
        Fail("failed to load pinned server certificate");
        localFd_.store(-1);
        remoteFd_.store(-1);
        ::close(localFd);
        ::close(remoteFd);
        return;
    }

    SSL *ssl = SSL_new(ctx);
    SSL_set_fd(ssl, remoteFd);

    bool ok = true;
    if (SSL_connect(ssl) != 1) {
        unsigned long err = ERR_get_error();
        char buf[256];
        ERR_error_string_n(err, buf, sizeof(buf));
        Fail(std::string("TLS handshake failed: ") + buf);
        ok = false;
    } else {
        X509 *peer = SSL_get1_peer_certificate(ssl);
        if (peer == nullptr) {
            Fail("TLS peer did not present a certificate");
            ok = false;
        } else if (X509_cmp(peer, pinned) != 0) {
            X509_free(peer);
            Fail("server certificate does not match the pairing pin");
            ok = false;
        } else {
            X509_free(peer);
        }
    }
    X509_free(pinned);
    if (!ok) {
        SSL_free(ssl);
        localFd_.store(-1);
        remoteFd_.store(-1);
        ::close(localFd);
        ::close(remoteFd);
        return;
    }
    LOGI("[%{public}s] TLS established with %{public}s:%{public}u", LOG_TAG,
         config_.host.c_str(), config_.port);

    // One-line JSON handshake, then opaque USB/IP bytes.
    {
        const std::string line = "{\"op\":\"forward\",\"token\":\"" + config_.sessionToken +
                                 "\",\"busid\":\"" + config_.localBusId +
                                 (config_.dualSense ? "\",\"dualsense_v1\":true}\n" : "\"}\n");
        if (SSL_write(ssl, line.data(), static_cast<int>(line.size())) <= 0) {
            Fail("failed to send the USB tunnel handshake");
            SSL_free(ssl);
            localFd_.store(-1);
            remoteFd_.store(-1);
            ::close(localFd);
            ::close(remoteFd);
            return;
        }
    }
    {
        std::string buf;
        buf.reserve(128);
        char c;
        while (buf.size() < kMaxHandshakeBytes) {
            const int n = SSL_read(ssl, &c, 1);
            if (n <= 0) {
                Fail("tunnel closed during handshake");
                SSL_free(ssl);
                localFd_.store(-1);
                remoteFd_.store(-1);
                ::close(localFd);
                ::close(remoteFd);
                return;
            }
            if (c == '\n') break;
            buf += c;
        }
        // The only success reply is {"op":"ready"}; anything else carries a
        // reason. A substring scan is enough for this fixed contract.
        if (buf.find("\"op\":\"ready\"") == std::string::npos &&
            buf.find("\"op\": \"ready\"") == std::string::npos) {
            Fail("Sunshine refused: " + extractReason(buf));
            SSL_free(ssl);
            localFd_.store(-1);
            remoteFd_.store(-1);
            ::close(localFd);
            ::close(remoteFd);
            return;
        }
    }

    // Attach the reserved local connection and start pumping.
    {
        sockaddr_in localAddr{};
        localAddr.sin_family = AF_INET;
        localAddr.sin_addr.s_addr = inet_addr(config_.localHost.c_str());
        localAddr.sin_port = htons(config_.localPort);
        if (::connect(localFd, reinterpret_cast<sockaddr *>(&localAddr), sizeof(localAddr)) < 0) {
            Fail("local USB/IP server connect failed");
            SSL_free(ssl);
            localFd_.store(-1);
            remoteFd_.store(-1);
            ::close(localFd);
            ::close(remoteFd);
            return;
        }
    }

    // Disable Nagle on the local half too. Otherwise a short header can
    // stall the next HID request or the body of an ISO transfer.
    const int noDelay = 1;
    setsockopt(localFd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
    // Handshake phase over: pump pacing is poll-driven from here on.
    tv.tv_sec = 0;
    setsockopt(remoteFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    // Not "ready": the host has only acknowledged the tunnel. Whether the
    // device actually attaches is decided by the USB/IP import that follows,
    // and reported by Server::SetImportListener.
    if (onState_) onState_("connecting", "");
    LOGI("[%{public}s] forwarding busid %{public}s", LOG_TAG, config_.localBusId.c_str());

    Pump(localFd, ssl);

    SSL_shutdown(ssl);
    SSL_free(ssl);
    localFd_.store(-1);
    remoteFd_.store(-1);
    ::close(localFd);
    ::close(remoteFd);
    if (!finished_.exchange(true) && onState_) {
        onState_("closed", "");
    }
}

void Tunnel::Pump(int localFd, void *sslPtr) {
    SSL *ssl = static_cast<SSL *>(sslPtr);
    const int remoteFd = SSL_get_fd(ssl);
    if (config_.dualSense) {
        PumpDualSense(localFd, remoteFd, ssl, [this] { return running_.load() && !finished_.load(); });
        return;
    }
    uint8_t buf[kIoBufferSize];

    while (running_.load() && !finished_.load()) {
        // SSL may have buffered a record beyond the last poll.
        if (SSL_pending(ssl) > 0) {
            const int n = SSL_read(ssl, buf, sizeof(buf));
            if (n <= 0) return;
            if (!WriteAllPlain(localFd, buf, static_cast<size_t>(n))) return;
            continue;
        }
        pollfd fds[2]{};
        fds[0].fd = localFd;
        fds[0].events = POLLIN;
        fds[1].fd = remoteFd;
        fds[1].events = POLLIN;
        const int rc = ::poll(fds, 2, 500);
        if (rc < 0) return;
        if (rc == 0) continue; // timeout: loop re-checks running_

        if (fds[0].revents & (POLLIN | POLLHUP)) {
            const ssize_t n = ::read(localFd, buf, sizeof(buf));
            if (n <= 0) return;
            size_t off = 0;
            while (off < static_cast<size_t>(n)) {
                const int written = SSL_write(ssl, buf + off, static_cast<int>(n - off));
                if (written <= 0) return;
                off += static_cast<size_t>(written);
            }
        }
        if (fds[1].revents & (POLLIN | POLLHUP)) {
            const int n = SSL_read(ssl, buf, sizeof(buf));
            if (n <= 0) return;
            if (!WriteAllPlain(localFd, buf, static_cast<size_t>(n))) return;
        }
    }
}

} // namespace usbip
