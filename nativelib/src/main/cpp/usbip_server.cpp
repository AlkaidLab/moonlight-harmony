/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2025 Moonlight/AlkaidLab
 *
 * usbip_server.cpp - USB/IP server over the HarmonyOS USB DDK.
 *
 * USB/IP 1.1.1 wire protocol constants and framing are ported from the
 * Linux kernel usbip protocol (Documentation/usb/usbip_protocol.rst) and
 * cross-checked against Sunshine's loopback_usbip_bridge.
 */

#define LOG_TAG "UsbIpServer"
#include "usbip_server.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cerrno>
#include <cstring>
#include <deque>
#include <mutex>
#include <thread>

#include <dlfcn.h>
#include <hilog/log.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <arpa/inet.h>

#define LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#define LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)

namespace usbip {

// ============================================================
// USB/IP wire constants (all big-endian on the wire)
// ============================================================

namespace wire {

constexpr uint16_t kVersion = 0x0111;
constexpr uint16_t kOpReqDevlist = 0x8005;
constexpr uint16_t kOpRepDevlist = 0x0005;
constexpr uint16_t kOpReqImport = 0x8003;
constexpr uint16_t kOpRepImport = 0x0003;
constexpr int kOpCommonSize = 8;            // version + code + status
constexpr int kUsbDeviceStructSize = 0x138; // 312 bytes
constexpr int kPduHeaderSize = 48;
constexpr int kBusIdSize = 32;

constexpr uint32_t kCmdSubmit = 0x00000001;
constexpr uint32_t kCmdUnlink = 0x00000002;
constexpr uint32_t kRetSubmit = 0x00000003;
constexpr uint32_t kRetUnlink = 0x00000004;

constexpr int32_t kUsbErrIo = -5;        // -EIO
constexpr int32_t kUsbErrNoent = -2;     // -ENOENT
constexpr int32_t kUsbErrConnreset = -104; // -ECONNRESET (URB canceled before completion)
constexpr int32_t kUsbErrOverflow = -75; // -EOVERFLOW
constexpr int32_t kUsbErrTimedout = -110;// -ETIMEDOUT

// DDK error codes (usb_ddk_types.h)
constexpr int32_t kDdkTimeout = 27400004;

// 312-byte usbip_usb_device layout offsets
constexpr int kBusidOffset = 0x100;      // busid[32]
constexpr int kBusnumOffset = 0x120;
constexpr int kDevnumOffset = 0x124;
constexpr int kSpeedOffset = 0x128;
constexpr int kIdVendorOffset = 0x12C;
constexpr int kIdProductOffset = 0x12E;
constexpr int kBcdDeviceOffset = 0x130;
constexpr int kClassOffset = 0x132;
constexpr int kSubclassOffset = 0x133;
constexpr int kProtocolOffset = 0x134;
constexpr int kConfigValueOffset = 0x135;
constexpr int kNumConfigsOffset = 0x136;
constexpr int kNumInterfacesOffset = 0x137;

// 48-byte PDU header offsets. The payload is a union per direction:
// [20] transfer_flags / status / unlink target, [24] transfer_buffer_length
// / actual_length, [36] interval / error_count.
constexpr int kCmdOffset = 0;
constexpr int kSeqnumOffset = 4;
constexpr int kDirectionOffset = 12;
constexpr int kEpOffset = 16;
constexpr int kFlagsOrUnlinkTargetOffset = 20;
constexpr int kLenOrActualOffset = 24;
constexpr int kStartFrameOffset = 28;
constexpr int kNumPacketsOffset = 32;
constexpr int32_t kMaxIsoPackets = 1024; // Linux USBIP_MAX_ISO_PACKETS
constexpr size_t kIsoDescriptorSize = 16;
constexpr int kErrorCountOffset = 36;
constexpr int kSetupOffset = 40;         // setup[8]

void appendU16(std::vector<uint8_t> &out, uint16_t v) {
    out.push_back((v >> 8) & 0xFF);
    out.push_back(v & 0xFF);
}
void appendU32(std::vector<uint8_t> &out, uint32_t v) {
    out.push_back((v >> 24) & 0xFF);
    out.push_back((v >> 16) & 0xFF);
    out.push_back((v >> 8) & 0xFF);
    out.push_back(v & 0xFF);
}

uint16_t readU16(const uint8_t *p) {
    return (uint16_t(p[0]) << 8) | uint16_t(p[1]);
}
// USB/IP headers use network byte order, but setup[8] contains the original
// USB setup packet. Its three 16-bit fields retain USB little-endian order.
uint16_t readUsbU16(const uint8_t *p) {
    return uint16_t(p[0]) | (uint16_t(p[1]) << 8);
}
uint32_t readU32(const uint8_t *p) {
    return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) |
           (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}
int32_t readI32(const uint8_t *p) {
    return static_cast<int32_t>(readU32(p));
}

// Big-endian store at a fixed offset. PDU reply headers are pre-sized
// buffers; appendU32 would push fields past the end of the header.
void storeU32(uint8_t *p, int off, uint32_t v) {
    p[off] = (v >> 24) & 0xFF;
    p[off + 1] = (v >> 16) & 0xFF;
    p[off + 2] = (v >> 8) & 0xFF;
    p[off + 3] = v & 0xFF;
}
void storeI32(uint8_t *p, int off, int32_t v) {
    storeU32(p, off, static_cast<uint32_t>(v));
}

bool writeAll(int fd, const uint8_t *data, size_t len) {
    size_t off = 0;
    while (off < len) {
        const ssize_t n = ::write(fd, data + off, len - off);
        if (n <= 0) return false;
        off += static_cast<size_t>(n);
    }
    return true;
}

bool writeVec(int fd, const std::vector<uint8_t> &v) {
    return writeAll(fd, v.data(), v.size());
}

// Blocking exact read. Only call after poll() reported readability (the
// tunnel peer never trickles, so this cannot wedge).
bool readAll(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        const ssize_t n = ::read(fd, buf + off, len - off);
        if (n <= 0) return false;
        off += static_cast<size_t>(n);
    }
    return true;
}

bool discardBytes(int fd, size_t remaining) {
    uint8_t scratch[4096];
    while (remaining > 0) {
        const size_t chunk = std::min(remaining, sizeof(scratch));
        if (!readAll(fd, scratch, chunk)) return false;
        remaining -= chunk;
    }
    return true;
}

// Keep the wire descriptors with the URB until completion. No DDK pipe
// request can represent the individual packet lengths or completion status.
struct IsoUrb {
    bool pipeline = false;
    bool hasHaptics = false;
    bool committed = false;
    std::vector<uint32_t> lateUnlinks;
    bool Finish(int fd, int32_t status) {
        if (!Reply(fd, status)) return false;
        // A committed transfer must reach the importer before RET_UNLINK.
        for (uint32_t seq : lateUnlinks) {
            std::vector<uint8_t> ret(kPduHeaderSize, 0);
            storeU32(ret.data(), kCmdOffset, kRetUnlink);
            storeU32(ret.data(), kSeqnumOffset, seq);
            storeI32(ret.data(), kFlagsOrUnlinkTargetOffset, kUsbErrNoent);
            if (!writeVec(fd, ret)) return false;
        }
        return true;
    }
    std::shared_ptr<IsoRequest> request = std::make_shared<IsoRequest>();
    std::vector<uint8_t> reply;
    std::chrono::steady_clock::time_point deadline;
    bool submitted = false;

    bool Read(int fd, const uint8_t *pdu, uint32_t packets, size_t outBytes, uint32_t maxPacket) {
        request->seq = readU32(pdu + kSeqnumOffset);
        const bool in = readU32(pdu + kDirectionOffset) == 1;
        request->endpoint = static_cast<uint8_t>(readU32(pdu + kEpOffset) | (in ? 0x80 : 0));
        request->packets = packets;
        const size_t length = readU32(pdu + kLenOrActualOffset);
        const size_t stride = length / packets;
        if (stride && stride <= maxPacket && length % packets == 0) {
            request->data.resize(length);
            if (!in && !readAll(fd, request->data.data(), outBytes)) return false;
        } else if (!discardBytes(fd, outBytes)) {
            return false;
        }
        const size_t bytes = packets * kIsoDescriptorSize;
        reply.resize(kPduHeaderSize + bytes);
        auto *desc = reply.data() + kPduHeaderSize;
        if (!readAll(fd, desc, bytes)) return false;
        storeU32(reply.data(), kCmdOffset, kRetSubmit);
        storeU32(reply.data(), kSeqnumOffset, request->seq);
        storeU32(reply.data(), kStartFrameOffset, readU32(pdu + kStartFrameOffset));
        storeU32(reply.data(), kNumPacketsOffset, packets);
        // usbManager splits the entire buffer evenly. Never silently change
        // pacing by combining unequal, padded, overlapping or missing packets.
        for (size_t i = 0; i < packets; ++i, desc += kIsoDescriptorSize) {
            if (readU32(desc) != stride * i || readU32(desc + 4) != stride) {
                request->data.clear();
                break;
            }
        }
        return true;
    }

    bool Reply(int fd, int32_t status) {
        const auto count = request->packets;
        const bool in = (request->endpoint & 0x80) != 0;
        if (status == 0 && in && request->captured.size() != request->data.size()) status = kUsbErrIo;
        if (status == 0 && request->results.size() != count) status = kUsbErrIo;
        uint32_t actual = 0;
        uint32_t errors = 0;
        auto *desc = reply.data() + kPduHeaderSize;
        for (size_t i = 0; i < count; ++i, desc += kIsoDescriptorSize) {
            int32_t value = status == 0 ? request->results[i] : status;
            if (value > 0 && static_cast<uint32_t>(value) > readU32(desc + 4)) value = kUsbErrOverflow;
            if (value < 0) ++errors;
            else actual += value;
            storeI32(desc, 8, value < 0 ? 0 : value);
            storeI32(desc, 12, value < 0 ? value : 0);
        }
        storeI32(reply.data(), kFlagsOrUnlinkTargetOffset, status);
        storeU32(reply.data(), kLenOrActualOffset, actual);
        storeU32(reply.data(), kErrorCountOffset, errors);
        if (!in || !actual) return writeVec(fd, reply);
        // USB/IP packs successful IN bytes without padding, then appends
        // descriptors with the original host offsets. Never send unused slots.
        std::vector<uint8_t> packed(reply.begin(), reply.begin() + kPduHeaderSize);
        packed.reserve(reply.size() + actual);
        for (size_t pos = kPduHeaderSize; pos < reply.size(); pos += kIsoDescriptorSize) {
            const auto length = readU32(reply.data() + pos + 8);
            if (!length) continue;
            const auto start = request->captured.begin() + readU32(reply.data() + pos);
            packed.insert(packed.end(), start, start + length);
        }
        packed.insert(packed.end(), reply.begin() + kPduHeaderSize, reply.end());
        return writeVec(fd, packed);
    }
};

// Each DDK request owns a separate mapping. A completion cannot overtake an
// overlapping read: wait until both readers have crossed its capture time,
// or the sensor sequence proves that this is the immediate successor.
class PadReader {
    using Clock = std::chrono::steady_clock;
    struct Sample {
        uint8_t data[64]{};
        uint32_t sensor = 0;
        Clock::time_point captured;
        size_t length = 0;
        int32_t status = 0;
        bool Full() const { return !status && length == sizeof(data) && data[0] == 1; }
    };
    std::mutex mutex;
    std::condition_variable cv;
    std::thread workers[2];
    Clock::time_point started[2]{Clock::time_point::max(), Clock::time_point::max()};
    Clock::time_point demand{};
    unsigned generation = 0;
    std::deque<Sample> samples;
    Sample previous;
    bool stop = false;
    static constexpr size_t kCapacity = 12;

    static bool Before(const Sample &a, const Sample &b) {
        if (a.sensor != b.sensor) return int32_t(a.sensor - b.sensor) < 0;
        return int8_t(a.data[7] - b.data[7]) < 0;
    }

    bool Available() const {
        if (samples.empty()) return false;
        const auto &s = samples.front();
        if (s.Full() && previous.Full() && uint8_t(s.data[7] - previous.data[7]) == 1 &&
            int32_t(s.sensor - previous.sensor) > 0) return true;
        return s.captured < std::min(started[0], started[1]);
    }

    void Run(DdkApi &api, UsbRequestPipe pipe, UsbDeviceMemMap *raw, unsigned index) {
        using namespace std::chrono;
        std::unique_ptr<UsbDeviceMemMap, decltype(api.DestroyDeviceMemMap)> map(raw, api.DestroyDeviceMemMap);
        pipe.timeout = 32;
        std::unique_lock<std::mutex> lock(mutex);
        while (!stop) {
            cv.wait(lock, [&] {
                return stop || (samples.size() < kCapacity - 1 &&
                    Clock::now() - demand < milliseconds(32) &&
                    (samples.empty() || samples.back().Full()));
            });
            if (stop) break;
            started[index] = Clock::now();
            const auto epoch = generation;
            lock.unlock();
            raw->offset = 0;
            raw->bufferLength = 64;
            raw->transferedLength = 0;
            Sample s;
            s.status = api.SendPipeRequest(&pipe, raw);
            s.captured = Clock::now();
            s.length = s.status ? 0 : raw->transferedLength;
            if (s.length && s.length <= sizeof(s.data)) std::memcpy(s.data, raw->address, s.length);
            if (s.Full()) std::memcpy(&s.sensor, s.data + 28, sizeof(s.sensor));
            lock.lock();
            started[index] = Clock::time_point::max();
            if (stop) break;
            if (epoch != generation) {
                cv.notify_all();
                continue;
            }
            auto pos = samples.end();
            if (s.Full()) {
                while (pos != samples.begin() && (pos - 1)->Full() && Before(s, *(pos - 1))) --pos;
            }
            samples.insert(pos, s);
            cv.notify_all();
        }
    }

public:
    ~PadReader() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            stop = true;
        }
        cv.notify_all();
        for (auto &worker : workers) if (worker.joinable()) worker.join();
    }

    int32_t Read(DdkApi &api, uint64_t device, UsbRequestPipe pipe, UsbDeviceMemMap *out) {
        using namespace std::chrono;
        std::unique_lock<std::mutex> lock(mutex);
        if (!workers[0].joinable()) {
            for (unsigned i = 0; i < 2; ++i) {
                UsbDeviceMemMap *raw = nullptr;
                if (api.CreateDeviceMemMap(device, 64, &raw)) break;
                if (!raw || !raw->address || raw->size != 64) {
                    if (raw) api.DestroyDeviceMemMap(raw);
                    break;
                }
                workers[i] = std::thread(&PadReader::Run, this, std::ref(api), pipe, raw, i);
            }
            if (!workers[0].joinable()) return api.SendPipeRequest(&pipe, out);
        }
        const auto now = Clock::now();
        if (now - demand >= milliseconds(32)) {
            ++generation;
            samples.clear();
            previous = {};
        }
        demand = now;
        cv.notify_all();
        // Keep servicing ISO and UNLINK while overlapping transfers finish.
        const auto deadline = now + microseconds(400);
        for (;;) {
            if (!cv.wait_until(lock, deadline, [&] { return Available(); })) return kDdkTimeout;
            const auto &head = samples.front();
            // Coalesce old sensor-only updates. Preserve both sticks, analog
            // triggers, buttons and both touch contacts, even for one report.
            if (!head.Full() || !previous.Full() ||
                std::memcmp(head.data + 1, previous.data + 1, 6) != 0 ||
                std::memcmp(head.data + 8, previous.data + 8, 4) != 0 ||
                std::memcmp(head.data + 33, previous.data + 33, 8) != 0 ||
                Clock::now() - head.captured <= milliseconds(12)) break;
            samples.pop_front();
            cv.notify_all();
            if (Clock::now() >= deadline) return kDdkTimeout;
        }
        const auto sample = samples.front();
        samples.pop_front();
        cv.notify_all();
        if (sample.length > sizeof(sample.data)) return -1;
        out->transferedLength = sample.length;
        std::memcpy(out->address, sample.data, sample.length);
        previous = sample;
        return sample.status;
    }
};

// Pipeline short URBs to keep the device scheduled during JS/IPC latency.
// Replies remain FIFO. Cancellation retires a ticket, never a whole endpoint.
struct IsoQueue {
    int fd;
    IsoDispatch dispatch;
    std::deque<IsoUrb> pending;
    bool disabled = false;
    static constexpr size_t kWindow = 4;
    static constexpr size_t kCapacity = 16;
    using Clock = std::chrono::steady_clock;
    Clock::time_point lastCompletion{}, recoverUntil{};
    // Keep a third transfer scheduled across jitter, but leave the third
    // slot editable during the first part of a healthy 10 ms interval.
    size_t Window(bool pipeline) {
        using namespace std::chrono;
        if (!pipeline) return kWindow;
        const auto now = Clock::now();
        // Leave silent batches editable until late in the frame. Keep three
        // posted across a real underrun, but do not extend recovery on each poll.
        if (pending.size() <= 3 || now < recoverUntil) return 3;
        return now - lastCompletion >= microseconds(7600) ? 3 : 2;
    }

    // 48 kHz stereo speakers and two signed 16-bit actuator channels.
    // Only move across a silent suffix. Never edit an in-flight buffer.
    void ClassifyHaptics(IsoUrb &urb) {
        auto &data = urb.request->data;
        if (data.size() != 3840 || urb.request->endpoint != 1 || urb.request->packets != 10) return;
        for (size_t i = 0; i < 10; ++i) {
            const auto *desc = urb.reply.data() + kPduHeaderSize + i * kIsoDescriptorSize;
            if (readU32(desc) != i * 384 || readU32(desc + 4) != 384) return;
        }
        urb.pipeline = true;
        for (size_t i = 4; i < data.size(); i += 8) {
            if (data[i] | data[i+1] | data[i+2] | data[i+3]) {
                urb.hasHaptics = true;
                break;
            }
        }
    }

    // Until dispatch each URB owns its original samples, so queued UNLINKs
    // need no undo log. Once dispatched neither participant can be retracted.
    void FillSilentSlot(size_t index) {
        auto &slot = pending[index];
        if (!slot.pipeline || slot.hasHaptics) return;
        for (size_t i = index + 1; i < pending.size(); ++i) {
            auto &source = pending[i];
            if (source.submitted || !source.pipeline) break;
            if (!source.hasHaptics) continue;
            auto &data = source.request->data;
            auto &dest = slot.request->data;
            for (size_t offset = 4; offset < data.size(); offset += 8)
                std::swap_ranges(data.begin() + offset, data.begin() + offset + 4, dest.begin() + offset);
            slot.hasHaptics = true;
            source.hasHaptics = false;
            slot.committed = source.committed = true;
            break;
        }
    }

    IsoQueue(int socket, IsoDispatch post) : fd(socket), dispatch(std::move(post)) {}
    ~IsoQueue() {
        CancelAll();
    }

    void CancelAll() {
        for (auto &urb : pending) Cancel(urb);
    }

    void Cancel(IsoUrb &urb) {
        if (!urb.submitted || urb.request->done.load()) return;
        auto cancel = std::make_shared<IsoRequest>();
        cancel->op = IsoRequest::Cancel;
        cancel->seq = urb.request->seq;
        cancel->endpoint = urb.request->endpoint;
        if (!dispatch(cancel)) disabled = true;
    }

    bool Drain() {
        CancelAll();
        while (!pending.empty()) {
            if (!pending.front().Finish(fd, kUsbErrConnreset)) return false;
            pending.pop_front();
        }
        return true;
    }

    enum class UnlinkResult { Absent, Cancelled, Deferred, Overflow };
    UnlinkResult Unlink(uint32_t target, uint32_t seq) {
        for (auto it = pending.begin(); it != pending.end(); ++it) {
            if (it->request->seq != target) continue;
            if (it->committed) {
                if (it->lateUnlinks.size() >= kCapacity) return UnlinkResult::Overflow;
                it->lateUnlinks.push_back(seq);
                return UnlinkResult::Deferred;
            }
            Cancel(*it);
            pending.erase(it);
            return UnlinkResult::Cancelled;
        }
        return UnlinkResult::Absent;
    }

    bool Pump() {
        using namespace std::chrono;
        while (!pending.empty()) {
            auto &urb = pending.front();
            auto &req = urb.request;
            const char *failure = nullptr;
            if (!disabled && !(urb.pipeline && req->done.load())) {
                size_t depth = 0;
                for (auto &next : pending) {
                    if (++depth > Window(next.pipeline)) break;
                    if (next.submitted) continue;
                    next.deadline = steady_clock::now() + milliseconds(500);
                    FillSilentSlot(depth - 1);
                    next.submitted = dispatch(next.request);
                    if (!next.submitted) {
                        failure = "dispatch";
                        break;
                    }
                }
            }
            if (!disabled && !failure && !req->done.load()) {
                if (steady_clock::now() < urb.deadline) break;
                failure = "deadline";
            }
            if (!disabled && !failure && req->status != 0) failure = "completion";
            if (failure) {
                CancelAll();
                disabled = true;
                LOGW("[%{public}s] ISO disabled ep=%{public}u seq=%{public}u reason=%{public}s, keeping HID active",
                     LOG_TAG, req->endpoint, req->seq, failure);
            }
            if (urb.pipeline && !disabled) {
                const auto now = steady_clock::now();
                if (now - lastCompletion > microseconds(12500)) recoverUntil = now + milliseconds(60);
                lastCompletion = now;
            }
            if (!urb.Finish(fd, disabled ? kUsbErrIo : req->status)) return false;
            pending.pop_front();
        }
        return true;
    }
};

// SET_INTERFACE and claim rollback are ordering barriers. StopServer may
// run on the JS thread, so never wait for JS once shutdown has started.
bool waitForIso(const IsoDispatch &dispatch, const std::shared_ptr<IsoRequest> &req,
                const std::atomic<bool> &running) {
    const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(500);
    req->deadline = until;
    if (!dispatch(req)) return false;
    while (!req->done.load() && running.load() && std::chrono::steady_clock::now() < until) {
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    return req->done.load();
}

// True when the socket has data within timeoutMs (0 = non-blocking probe).
bool waitReadable(int fd, int timeoutMs) {
    pollfd pfd{fd, POLLIN, 0};
    return ::poll(&pfd, 1, timeoutMs) > 0 && (pfd.revents & (POLLIN | POLLHUP | POLLERR));
}

// The 312-byte usbip_usb_device struct for a registered device.
std::vector<uint8_t> buildDeviceEntry(const DeviceInfo &dev) {
    std::vector<uint8_t> entry(kUsbDeviceStructSize, 0);
    const std::string busid = dev.busId.substr(0, kBusIdSize - 1);
    std::memcpy(entry.data() + kBusidOffset, busid.c_str(), busid.size());
    const auto putU16 = [&](int off, uint16_t v) {
        entry[off] = (v >> 8) & 0xFF;
        entry[off + 1] = v & 0xFF;
    };
    const auto putU32 = [&](int off, uint32_t v) {
        entry[off] = (v >> 24) & 0xFF;
        entry[off + 1] = (v >> 16) & 0xFF;
        entry[off + 2] = (v >> 8) & 0xFF;
        entry[off + 3] = v & 0xFF;
    };
    putU32(kBusnumOffset, dev.busNum);
    putU32(kDevnumOffset, dev.devAddress);
    putU32(kSpeedOffset, dev.speed);
    putU16(kIdVendorOffset, dev.vendorId);
    putU16(kIdProductOffset, dev.productId);
    putU16(kBcdDeviceOffset, dev.bcdDevice);
    entry[kClassOffset] = dev.klass;
    entry[kSubclassOffset] = dev.subclass;
    entry[kProtocolOffset] = dev.protocol;
    entry[kConfigValueOffset] = 1;
    entry[kNumConfigsOffset] = dev.numConfigurations;
    entry[kNumInterfacesOffset] = static_cast<uint8_t>(dev.interfaces.size());
    return entry;
}

} // namespace wire

// ============================================================
// DDK loader
// ============================================================

std::shared_ptr<DdkApi> LoadDdk() {
    auto api = std::make_shared<DdkApi>();
    api->handle = dlopen("libusb_ndk.z.so", RTLD_LAZY);
    if (api->handle == nullptr) {
        LOGE("[%{public}s] dlopen libusb_ndk.z.so failed: %{public}s", LOG_TAG, dlerror());
        return nullptr;
    }
    auto load = [&](const char *name) -> void * {
        return dlsym(api->handle, name);
    };
    api->Init = reinterpret_cast<int32_t (*)(void)>(load("OH_Usb_Init"));
    api->GetDeviceDescriptor = reinterpret_cast<int32_t (*)(uint64_t, UsbDeviceDescriptor *)>(
        load("OH_Usb_GetDeviceDescriptor"));
    api->GetConfigDescriptor =
        reinterpret_cast<int32_t (*)(uint64_t, uint8_t, UsbDdkConfigDescriptor **)>(
            load("OH_Usb_GetConfigDescriptor"));
    api->FreeConfigDescriptor =
        reinterpret_cast<void (*)(UsbDdkConfigDescriptor *)>(load("OH_Usb_FreeConfigDescriptor"));
    api->ClaimInterface =
        reinterpret_cast<int32_t (*)(uint64_t, uint8_t, uint64_t *)>(load("OH_Usb_ClaimInterface"));
    api->ReleaseInterface =
        reinterpret_cast<int32_t (*)(uint64_t)>(load("OH_Usb_ReleaseInterface"));
    api->SelectInterfaceSetting =
        reinterpret_cast<int32_t (*)(uint64_t, uint8_t)>(load("OH_Usb_SelectInterfaceSetting"));
    api->SendControlReadRequest = reinterpret_cast<int32_t (*)(
        uint64_t, const UsbControlRequestSetup *, uint32_t, uint8_t *, uint32_t *)>(
        load("OH_Usb_SendControlReadRequest"));
    api->SendControlWriteRequest = reinterpret_cast<int32_t (*)(
        uint64_t, const UsbControlRequestSetup *, uint32_t, const uint8_t *, uint32_t)>(
        load("OH_Usb_SendControlWriteRequest"));
    api->SendPipeRequest = reinterpret_cast<int32_t (*)(const UsbRequestPipe *, UsbDeviceMemMap *)>(
        load("OH_Usb_SendPipeRequest"));
    api->CreateDeviceMemMap =
        reinterpret_cast<int32_t (*)(uint64_t, size_t, UsbDeviceMemMap **)>(
            load("OH_Usb_CreateDeviceMemMap"));
    api->DestroyDeviceMemMap =
        reinterpret_cast<void (*)(UsbDeviceMemMap *)>(load("OH_Usb_DestroyDeviceMemMap"));

    // The server drives control transfers and walks config descriptors, so
    // those entry points are load-bearing. GetConfigDescriptor and
    // FreeConfigDescriptor form a pair: a torn table (exactly one present)
    // would crash at first use, reject it outright.
    const bool configPairOk =
        (api->GetConfigDescriptor == nullptr) == (api->FreeConfigDescriptor == nullptr);
    if (api->GetDeviceDescriptor == nullptr || api->ClaimInterface == nullptr ||
        api->SendPipeRequest == nullptr || api->CreateDeviceMemMap == nullptr ||
        api->DestroyDeviceMemMap == nullptr || api->SendControlReadRequest == nullptr ||
        api->SendControlWriteRequest == nullptr || !configPairOk) {
        LOGE("[%{public}s] USB DDK function table incomplete", LOG_TAG);
        dlclose(api->handle);
        return nullptr;
    }
    return api;
}

namespace {

// The DDK requires OH_Usb_Init before any other call. It may already have
// been called by usb_ddk_poller in this process; tolerate that by probing a
// read-only call afterwards. Init is never released here — another module
// may still hold DDK resources.
bool ensureDdkInited(const std::shared_ptr<DdkApi> &ddk) {
    static std::once_flag once;
    static bool ok = false;
    std::call_once(once, [&] {
        if (ddk->Init == nullptr) {
            ok = true; // old DDK without explicit init requirement
            return;
        }
        const int32_t rc = ddk->Init();
        if (rc == 0) {
            ok = true;
            return;
        }
        // Already-initialized (or another quirk): accept when descriptors
        // are still readable. deviceId 0 is never valid, so any result other
        // than INVALID_OPERATION means the DDK layer is up.
        UsbDeviceDescriptor probe{};
        ok = ddk->GetDeviceDescriptor != nullptr &&
             ddk->GetDeviceDescriptor(0, &probe) != 27400002;
        LOGW("[%{public}s] OH_Usb_Init rc=%{public}d, probe-ok=%{public}d", LOG_TAG, rc, ok ? 1 : 0);
    });
    return ok;
}

} // namespace

// ============================================================
// Server
// ============================================================

Server::Server(std::shared_ptr<DdkApi> ddk) : ddk_(std::move(ddk)) {}

Server::~Server() {
    Stop();
}

std::vector<DeviceInfo> Server::devices() const {
    std::lock_guard<std::mutex> lock(devicesMutex_);
    return devices_;
}

void Server::AuthorizePort(uint16_t port, uint64_t session) noexcept {
    std::lock_guard<std::mutex> lock(lifecycleMutex_);
    authorizedSession_ = session;
    authorizedPort_.store(port);
}

void Server::SetImportListener(ImportListener listener) {
    std::lock_guard<std::mutex> lock(listenerMutex_);
    listener_ = std::move(listener);
}

void Server::NotifyImport(uint64_t session, bool ok, const std::string &detail) {
    // The lock is held across the call on purpose: once
    // SetImportListener(nullptr) returns, no notification is still running,
    // so the caller may release the resources the callback posts to.
    std::lock_guard<std::mutex> lock(listenerMutex_);
    if (listener_) listener_(session, ok, detail);
}

int Server::Start(std::string *error) {
    if (ddk_ == nullptr) {
        if (error) *error = "USB DDK unavailable";
        return -1;
    }
    if (!ensureDdkInited(ddk_)) {
        if (error) *error = "OH_Usb_Init failed";
        return -1;
    }

    listenFd_ = ::socket(AF_INET, SOCK_STREAM, 0);
    if (listenFd_ < 0) {
        if (error) *error = "socket() failed";
        return -1;
    }
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = inet_addr("127.0.0.1");
    addr.sin_port = 0; // ephemeral
    if (::bind(listenFd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) < 0) {
        if (error) *error = "bind() failed";
        ::close(listenFd_);
        listenFd_ = -1;
        return -1;
    }
    if (::listen(listenFd_, 1) < 0) {
        if (error) *error = "listen() failed";
        ::close(listenFd_);
        listenFd_ = -1;
        return -1;
    }
    sockaddr_in bound{};
    socklen_t boundLen = sizeof(bound);
    ::getsockname(listenFd_, reinterpret_cast<sockaddr *>(&bound), &boundLen);
    boundPort_ = ntohs(bound.sin_port);

    running_.store(true);
    acceptThread_ = std::thread([this]() { AcceptLoop(); });
    LOGI("[%{public}s] listening on 127.0.0.1:%{public}d", LOG_TAG, boundPort_);
    return boundPort_;
}

void Server::Stop() noexcept {
    if (!running_.exchange(false)) return;
    {
        // Lifecycle lock: whoever holds it either tears the listener down or
        // publishes the accepted client. If AcceptLoop is past the gate it
        // has already published clientFd_, so the exchange below sees it.
        std::lock_guard<std::mutex> lock(lifecycleMutex_);
        if (listenFd_ >= 0) {
            ::shutdown(listenFd_, SHUT_RDWR);
            ::close(listenFd_);
            listenFd_ = -1;
        }
        // Unblock the handler thread: it may be parked in a blocking read on
        // the accepted connection (half a PDU from a stalled remote peer).
        const int client = clientFd_.exchange(-1);
        if (client >= 0) {
            ::shutdown(client, SHUT_RDWR);
        }
    }
    // join outside the lock: the accept thread takes it only around the
    // gate/publish points, never around accept() or HandleConnection().
    if (acceptThread_.joinable()) {
        acceptThread_.join();
    }
    authorizedPort_.store(-1);
}

bool Server::AddDevice(uint32_t busNum, uint32_t devAddress, const std::string &name,
                       std::string *error) {
    // Official encoding (usb_ddk_types.h, Usb_NonRootHubArray).
    const uint64_t deviceId = (uint64_t(busNum) << 32) | uint64_t(devAddress);

    DeviceInfo info;
    info.deviceId = deviceId;
    info.busNum = busNum;
    info.devAddress = devAddress;
    info.busId = "1-" + std::to_string(devAddress);
    info.name = name;
    if (!ReadDescriptors(&info, error)) {
        return false;
    }

    std::lock_guard<std::mutex> lock(devicesMutex_);
    for (auto it = devices_.begin(); it != devices_.end();) {
        if (it->deviceId == deviceId || it->busId == info.busId) {
            it = devices_.erase(it);
        } else {
            ++it;
        }
    }
    devices_.push_back(info);
    LOGI("[%{public}s] registered %{public}s (%{public}s) vid=%{public}04x pid=%{public}04x "
         "ifaces=%{public}zu iso=%{public}d",
         LOG_TAG, info.busId.c_str(), info.name.c_str(), info.vendorId, info.productId,
         info.interfaces.size(), info.hasIsochronous ? 1 : 0);
    return true;
}

void Server::RemoveDevice(const std::string &busId) {
    std::lock_guard<std::mutex> lock(devicesMutex_);
    if (isoBusId_ == busId) {
        isoBusId_.clear();
        isoDispatch_ = nullptr;
        micDispatch_ = nullptr;
    }
    for (auto it = devices_.begin(); it != devices_.end();) {
        if (it->busId == busId) {
            LOGI("[%{public}s] unregistered %{public}s", LOG_TAG, busId.c_str());
            it = devices_.erase(it);
        } else {
            ++it;
        }
    }
}

bool Server::BindIso(const std::string &busId, int iface, IsoDispatch dispatch) {
    std::lock_guard<std::mutex> lock(devicesMutex_);
    if (!dispatch || iface < 0 || (!isoBusId_.empty() && isoBusId_ != busId)) return false;
    for (const auto &dev : devices_) {
        if (dev.busId != busId) continue;
        if (!isoDispatch_ && dev.isoOutInterface == iface) {
            isoBusId_ = busId;
            isoDispatch_ = std::move(dispatch);
            return true;
        }
        if (!micDispatch_ && dev.isoInInterface == iface && iface != dev.isoOutInterface) {
            isoBusId_ = busId;
            micDispatch_ = std::move(dispatch);
            return true;
        }
    }
    return false;
}

bool Server::ReadDescriptors(DeviceInfo *info, std::string *error) {
    UsbDeviceDescriptor desc{};
    if (ddk_->GetDeviceDescriptor(info->deviceId, &desc) != 0) {
        if (error) {
            *error = "GetDeviceDescriptor failed (USB permission not granted or device unplugged)";
        }
        return false;
    }
    info->vendorId = desc.idVendor;
    info->productId = desc.idProduct;
    info->bcdDevice = desc.bcdDevice;
    info->klass = desc.bDeviceClass;
    info->subclass = desc.bDeviceSubClass;
    info->protocol = desc.bDeviceProtocol;
    info->numConfigurations = desc.bNumConfigurations ? desc.bNumConfigurations : 1;

    if (ddk_->GetConfigDescriptor == nullptr) {
        return true;
    }
    UsbDdkConfigDescriptor *config = nullptr;
    if (ddk_->GetConfigDescriptor(info->deviceId, 0, &config) != 0 || config == nullptr) {
        // The host cannot attach without the interface list; fail loudly
        // instead of exporting a ghost device.
        if (error) *error = "GetConfigDescriptor failed";
        return false;
    }
    for (uint32_t ii = 0; ii < config->configDescriptor.bNumInterfaces; ++ii) {
        const UsbDdkInterface &ddkIface = config->interface[ii];
        if (ddkIface.numAltsetting == 0 || ddkIface.altsetting == nullptr) {
            continue;
        }
        for (uint32_t a = 0; a < ddkIface.numAltsetting; ++a) {
            const auto &alt = ddkIface.altsetting[a];
            const auto &desc = alt.interfaceDescriptor;
            DeviceInterface iface{};
            iface.number = desc.bInterfaceNumber;
            iface.altSetting = desc.bAlternateSetting;
            iface.klass = desc.bInterfaceClass;
            iface.subclass = desc.bInterfaceSubClass;
            iface.protocol = desc.bInterfaceProtocol;
            for (uint32_t j = 0; j < desc.bNumEndpoints; ++j) {
                const auto &ep = alt.endPoint[j].endpointDescriptor;
                iface.endpoints.push_back({ep.bEndpointAddress, ep.bmAttributes, ep.wMaxPacketSize, ep.bInterval});
                if ((ep.bmAttributes & 3) != 1) continue;
                info->hasIsochronous = true;
                if (iface.klass == 1 && iface.subclass == 2 && !(ep.bEndpointAddress & 0x80) &&
                    info->isoOutInterface < 0) info->isoOutInterface = iface.number;
                // Exclude feedback endpoints on the playback interface.
                if (iface.klass == 1 && iface.subclass == 2 && (ep.bEndpointAddress & 0x80) &&
                    (ep.bmAttributes & 0x30) == 0 && info->isoInInterface < 0) info->isoInInterface = iface.number;
            }
            if (iface.altSetting == 0) info->interfaces.push_back(iface);
            info->settings.push_back(std::move(iface));
        }
    }
    ddk_->FreeConfigDescriptor(config);
    return true;
}

void Server::AcceptLoop() {
    while (running_.load()) {
        sockaddr_in peer{};
        socklen_t peerLen = sizeof(peer);
        const int fd = ::accept(listenFd_, reinterpret_cast<sockaddr *>(&peer), &peerLen);
        if (fd < 0) break;

        // Loopback + pre-authorized source port only: the exported device
        // must not be reachable by unrelated local processes.
        // Small, bidirectional HID replies must not wait for delayed ACKs.
        const int noDelay = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay));
        const uint16_t peerPort = ntohs(peer.sin_port);
        const bool fromLoopback = (ntohl(peer.sin_addr.s_addr) >> 24) == 127;
        const int authorized = authorizedPort_.load();
        if (!fromLoopback || authorized < 0 || peerPort != static_cast<uint16_t>(authorized)) {
            LOGW("[%{public}s] rejected connection from 127.0.0.1:%{public}u (authorized=%{public}d)",
                 LOG_TAG, peerPort, authorized);
            ::close(fd);
            continue;
        }

        // Publish under the lifecycle lock, paired with Stop(): if teardown
        // already began, close the fd here instead of handing it a stale
        // clientFd_ that Stop's exchange would miss (join would then hang
        // until the connection ends on its own).
        uint64_t session = 0;
        {
            std::lock_guard<std::mutex> lock(lifecycleMutex_);
            if (!running_.load()) {
                ::close(fd);
                break;
            }
            authorizedPort_.store(-1); // one shot: this connection is the tunnel
            session = authorizedSession_;
            // Publish so Stop() can shutdown() the socket out from under a
            // blocking read; retract before close to avoid fd-reuse races.
            clientFd_.store(fd);
        }
        HandleConnection(fd, session);
        clientFd_.store(-1);
        ::close(fd);
    }
}

void Server::HandleConnection(int fd, uint64_t session) {
    using namespace wire;

    // Expect OP_REQ_DEVLIST first (the tunnel's bridge imports directly).
    uint8_t header[kOpCommonSize];
    if (!readAll(fd, header, sizeof(header))) return;
    if (readU16(header) != kVersion) return;
    const uint16_t code = readU16(header + 2);
    if (code == kOpReqDevlist) {
        std::vector<DeviceInfo> list = devices();
        std::vector<uint8_t> reply;
        appendU16(reply, kVersion);
        appendU16(reply, kOpRepDevlist);
        appendU32(reply, 0); // status OK
        appendU32(reply, static_cast<uint32_t>(list.size()));
        for (const auto &dev : list) {
            const std::vector<uint8_t> entry = buildDeviceEntry(dev);
            reply.insert(reply.end(), entry.begin(), entry.end());
            // usbip_usb_interface: class/subclass/protocol + pad.
            for (const auto &iface : dev.interfaces) {
                uint8_t ifaceEntry[4] = { iface.klass, iface.subclass, iface.protocol, 0 };
                reply.insert(reply.end(), ifaceEntry, ifaceEntry + 4);
            }
        }
        if (!writeVec(fd, reply)) return;

        if (!waitReadable(fd, 1000)) return; // list-only client hangs up
        if (!readAll(fd, header, sizeof(header))) return;
        if (readU16(header) != kVersion || readU16(header + 2) != kOpReqImport) return;
    } else if (code != kOpReqImport) {
        return;
    }

    // OP_REQ_IMPORT: 8-byte op_common + 32-byte busid.
    uint8_t busidBuf[kBusIdSize] = {};
    if (!readAll(fd, busidBuf, sizeof(busidBuf))) return;
    const std::string busid(reinterpret_cast<char *>(busidBuf),
                            ::strnlen(reinterpret_cast<char *>(busidBuf), sizeof(busidBuf)));

    DeviceInfo selected{};
    bool found = false;
    for (const auto &dev : devices()) {
        if (dev.busId == busid) {
            selected = dev;
            found = true;
            break;
        }
    }

    if (!found) {
        std::vector<uint8_t> reply;
        appendU16(reply, kVersion);
        appendU16(reply, kOpRepImport);
        appendU32(reply, 1); // ST_NA
        writeVec(fd, reply);
        NotifyImport(session, false, "busid 未注册: " + busid);
        return;
    }

    ServeImport(fd, selected, session);
}

bool Server::ServeImport(int clientFd, const DeviceInfo &device, uint64_t session) {
    using namespace wire;

    IsoDispatch iso, mic;
    {
        std::lock_guard<std::mutex> lock(devicesMutex_);
        if (device.busId == isoBusId_) {
            iso = isoDispatch_;
            mic = micDispatch_;
        }
    }
    std::map<uint8_t, uint64_t> handles;
    for (const auto &iface : device.interfaces) {
        if (iso && iface.number == device.isoOutInterface) continue; // already claimed by usbManager
        if (mic && iface.number == device.isoInInterface) continue;
        uint64_t handle = 0;
        int32_t rc = ddk_->ClaimInterface(device.deviceId, iface.number, &handle);
        for (int attempt = 1; rc != 0 && attempt <= 3; ++attempt) {
            // usbManager may still be releasing the interface (same race the
            // DDK poller works around).
            usleep(100 * 1000);
            rc = ddk_->ClaimInterface(device.deviceId, iface.number, &handle);
        }
        if (rc != 0) {
            LOGE("[%{public}s] ClaimInterface(%{public}u) failed: %{public}d", LOG_TAG,
                 iface.number, rc);
            for (const auto &entryHandle : handles) {
                if (ddk_->ReleaseInterface) ddk_->ReleaseInterface(entryHandle.second);
            }
            if ((iso || mic) && running_.load()) {
                // Some firmware may reject mixed ownership. Clear the binding
                // before retrying so the all-DDK import can run only once.
                {
                    std::lock_guard<std::mutex> lock(devicesMutex_);
                    isoDispatch_ = nullptr;
                    micDispatch_ = nullptr;
                    isoBusId_.clear();
                }
                bool released = true;
                for (const auto &dispatch : {iso, mic}) {
                    if (!dispatch) continue;
                    auto release = std::make_shared<IsoRequest>();
                    release->op = IsoRequest::Release;
                    if (!waitForIso(dispatch, release, running_) || release->status != 0) released = false;
                }
                if (released && running_.load()) {
                    LOGW("[%{public}s] retrying import with DDK only", LOG_TAG);
                    return ServeImport(clientFd, device, session);
                }
            }
            std::vector<uint8_t> reply;
            appendU16(reply, kVersion);
            appendU16(reply, kOpRepImport);
            appendU32(reply, 1); // ST_NA
            writeVec(clientFd, reply);
            NotifyImport(session, false, "ClaimInterface(" + std::to_string(iface.number) +
                                             ") 失败: " + std::to_string(rc));
            return false;
        }
        handles.emplace(iface.number, handle);
    }
    if (handles.empty()) {
        // Descriptor-less device: nothing the host can drive.
        std::vector<uint8_t> reply;
        appendU16(reply, kVersion);
        appendU16(reply, kOpRepImport);
        appendU32(reply, 1);
        writeVec(clientFd, reply);
        NotifyImport(session, false, "设备没有可声明的接口");
        return false;
    }

    std::vector<uint8_t> reply;
    appendU16(reply, kVersion);
    appendU16(reply, kOpRepImport);
    appendU32(reply, 0); // ST_OK
    const std::vector<uint8_t> entry = buildDeviceEntry(device);
    reply.insert(reply.end(), entry.begin(), entry.end());
    if (!writeVec(clientFd, reply)) {
        for (const auto &entryHandle : handles) {
            if (ddk_->ReleaseInterface) ddk_->ReleaseInterface(entryHandle.second);
        }
        NotifyImport(session, false, "导入应答发送失败");
        return false;
    }
    LOGI("[%{public}s] %{public}s imported (%{public}zu interfaces)", LOG_TAG,
         device.busId.c_str(), handles.size());
    // ST_OK alone only proves this side claimed the interfaces and queued the
    // reply; it is the last signal USB/IP offers before the host starts
    // driving the device.
    NotifyImport(session, true, "");

    PumpUrbLoop(clientFd, device, handles, iso, mic);

    for (const auto &entryHandle : handles) {
        if (ddk_->ReleaseInterface) ddk_->ReleaseInterface(entryHandle.second);
    }
    LOGI("[%{public}s] %{public}s released", LOG_TAG, device.busId.c_str());
    return true;
}

void Server::PumpUrbLoop(int clientFd, const DeviceInfo &device,
                         const std::map<uint8_t, uint64_t> &handles, const IsoDispatch &iso, const IsoDispatch &mic) {
    using namespace wire;

    // An interrupt/bulk IN URB can wait on the device indefinitely while the
    // host may still send control/OUT traffic. DDK reads run in bounded
    // slices; between slices we answer UNLINK for the head URB or suspend it
    // to service queued PDUs, then resume.
    constexpr int kInSliceMs = 200;
    constexpr int kIdlePollMs = 500;
    constexpr uint32_t kControlTimeoutMs = 5000;
    constexpr size_t kMaxControlData = 4096;
    constexpr size_t kMaxPendingIn = 16;
    // Windows supports SuperSpeed bulk URBs up to 32 MiB. Allow two
    // such reads in flight while bounding the total advertised queue length.
    constexpr int32_t kMaxInTransfer = 32 * 1024 * 1024;
    constexpr size_t kMaxPendingInBytes = 2 * kMaxInTransfer;
    constexpr int32_t kMaxDiscardBytes = 32 * 1024 * 1024;
    constexpr size_t kChunkSize = 64 * 1024;

    // SendPipeRequest can transfer the entire mapped size even when bufferLength
    // is smaller. Reuse one exact-size mapping for repeated packets or chunks.
    std::unique_ptr<UsbDeviceMemMap, decltype(ddk_->DestroyDeviceMemMap)> buffer(
        nullptr, ddk_->DestroyDeviceMemMap);
    // Alternating HID reports and output commands often use different
    // sizes. Avoid destroying and remapping both DDK buffers every cycle.
    decltype(buffer) inputBuffer(nullptr, ddk_->DestroyDeviceMemMap);
    const auto mapChunk = [&](size_t size, bool input) -> UsbDeviceMemMap * {
        auto &mapping = input ? inputBuffer : buffer;
        if (!mapping || mapping->size != size) {
            mapping.reset();
            UsbDeviceMemMap *allocated = nullptr;
            if (ddk_->CreateDeviceMemMap(device.deviceId, size, &allocated) != 0) return nullptr;
            mapping.reset(allocated);
            if (!mapping || mapping->size != size || !mapping->address) return nullptr;
        }
        mapping->offset = 0;
        mapping->bufferLength = static_cast<uint32_t>(size);
        mapping->transferedLength = 0;
        return mapping.get();
    };

    // Endpoint address / interface number -> owning interface handle (pipe
    // and class-control requests address a claimed interface, not the device).
    std::map<uint8_t, uint64_t> epHandles;
    IsoQueue audio(clientFd, iso);
    IsoQueue capture(clientFd, mic);
    const auto isoIdle = [&] { return audio.pending.empty() && capture.pending.empty(); };
    std::map<uint8_t, const DeviceInterface *> active;
    std::map<uint8_t, uint32_t> isoRoutes;
    for (const auto &iface : device.interfaces) active[iface.number] = &iface;
    const auto rebuildRoutes = [&]() {
        epHandles.clear();
        isoRoutes.clear();
        for (const auto &[number, iface] : active) {
            const auto owner = handles.find(number);
            for (const auto &ep : iface->endpoints) {
                const auto type = ep.attributes & 3;
                if (owner != handles.end() && (type == 2 || type == 3)) {
                    epHandles[ep.address] = owner->second;
                }
                const bool playback = iso && number == device.isoOutInterface && !(ep.address & 0x80);
                const bool recording = mic && number == device.isoInInterface && (ep.address & 0x80);
                if ((playback || recording) && type == 1 && (ep.attributes & 0x30) == 0) {
                    isoRoutes[ep.address] = (ep.maxPacketSize & 0x7ffu) * (1 + ((ep.maxPacketSize >> 11) & 3));
                }
            }
        }
    };
    rebuildRoutes();
    const auto handleForIface = [&](uint8_t iface) -> uint64_t {
        const auto it = handles.find(iface);
        return it != handles.end() ? it->second : handles.begin()->second;
    };

    const auto sendRetSubmit = [&](uint32_t seqnum, int32_t status, int32_t actual,
                                   const uint8_t *data = nullptr) {
        // usbip_header: command[0] seqnum[4] ... status[20] actual_length[24]
        // start_frame[28] number_of_packets[32] error_count[36]; rest zero.
        // The header reports actual_length regardless; payload bytes exist
        // only when data is provided (OUT replies carry no payload).
        const size_t payloadSize = data && actual > 0 ? static_cast<size_t>(actual) : 0;
        const bool separatePayload = payloadSize > kChunkSize;
        std::vector<uint8_t> ret(kPduHeaderSize + (separatePayload ? 0 : payloadSize), 0);
        storeU32(ret.data(), kCmdOffset, kRetSubmit);
        storeU32(ret.data(), kSeqnumOffset, seqnum);
        storeI32(ret.data(), kFlagsOrUnlinkTargetOffset, status);
        storeI32(ret.data(), kLenOrActualOffset, actual);
        storeI32(ret.data(), kStartFrameOffset, 0);
        storeI32(ret.data(), kNumPacketsOffset, -1); // not isochronous
        storeI32(ret.data(), kErrorCountOffset, 0);
        if (separatePayload) {
            return writeVec(clientFd, ret) && writeAll(clientFd, data, payloadSize);
        }
        if (payloadSize > 0) {
            std::memcpy(ret.data() + kPduHeaderSize, data, payloadSize);
        }
        return writeVec(clientFd, ret);
    };
    const auto sendRetUnlink = [&](uint32_t seqnum, int32_t status) {
        std::vector<uint8_t> ret(kPduHeaderSize, 0);
        storeU32(ret.data(), kCmdOffset, kRetUnlink);
        storeU32(ret.data(), kSeqnumOffset, seqnum);
        storeI32(ret.data(), kFlagsOrUnlinkTargetOffset, status);
        return writeVec(clientFd, ret);
    };

    struct PendingIn {
        uint32_t seqnum = 0;
        uint32_t endpoint = 0;
        uint64_t handle = 0;
        int32_t length = 0;
        std::vector<uint8_t> received;
    };
    std::deque<PendingIn> pendingIn;

    enum class Drive { Completed, Suspended, Closed };

    // Executes the head IN URB to completion (or suspension). Only called
    // between DDK slices, so pendingIn mutations by the caller are safe.
    PadReader pad;
    const auto runHeadInUrb = [&]() -> Drive {
        PendingIn &p = pendingIn.front();
        int deviceErrors = 0;
        while (running_.load()) {
            UsbRequestPipe pipe{};
            pipe.interfaceHandle = p.handle;
            /* DualSense polls slower than 2 ms. On hardware the DDK maps
             * libusb timeout (-7) to INVALID_OPERATION, not kDdkTimeout.
             * Allow a full report interval plus scheduling jitter. */
            pipe.timeout = isoIdle() ? kInSliceMs : 32;
            pipe.endpoint = static_cast<uint8_t>(p.endpoint & 0xFF);
            const size_t remaining = static_cast<size_t>(p.length) - p.received.size();
            const size_t chunk = std::min(remaining, kChunkSize);
            UsbDeviceMemMap *mmap = mapChunk(chunk, true);
            if (!mmap) return Drive::Closed;
            const bool livePad = iso && device.vendorId == 0x054c && device.productId == 0x0ce6 &&
                                 pipe.endpoint == 0x84 && chunk >= 64;
            const int32_t rc = livePad ? pad.Read(*ddk_, device.deviceId, pipe, mmap)
                                       : ddk_->SendPipeRequest(&pipe, mmap);

            if (rc == 0) {
                const size_t got = mmap->transferedLength;
                if (got > chunk) return Drive::Closed;
                if (p.received.empty() && (got < chunk || got == remaining)) {
                    return sendRetSubmit(p.seqnum, 0, static_cast<int32_t>(got), mmap->address)
                               ? Drive::Completed : Drive::Closed;
                }
                // A full mmap is only one part of a large storage read. Keep
                // previous chunks across time slices until a short packet or EOF.
                if (p.received.empty()) p.received.reserve(static_cast<size_t>(p.length));
                p.received.insert(p.received.end(), mmap->address, mmap->address + got);
                if (got == chunk && got < remaining) continue;
                return sendRetSubmit(p.seqnum, 0, static_cast<int32_t>(p.received.size()),
                                     p.received.data()) ? Drive::Completed : Drive::Closed;
            }
            if (rc == kDdkTimeout) {
                if (!audio.Pump() || !capture.Pump()) return Drive::Closed;
                // Slice expired: answer an UNLINK of this URB, otherwise
                // yield to whatever else the host queued.
                if (waitReadable(clientFd, 0)) {
                    uint8_t peek[kPduHeaderSize];
                    const ssize_t peeked = ::recv(clientFd, peek, sizeof(peek), MSG_PEEK);
                    if (peeked == 0) {
                        return Drive::Closed; // orderly EOF
                    }
                    if (peeked == static_cast<ssize_t>(sizeof(peek))) {
                        if (readU32(peek + kCmdOffset) == kCmdUnlink &&
                            readU32(peek + kFlagsOrUnlinkTargetOffset) == p.seqnum) {
                            uint8_t pdu[kPduHeaderSize];
                            if (!readAll(clientFd, pdu, sizeof(pdu))) return Drive::Closed;
                            // Head URB is still pending (no RET_SUBMIT yet):
                            // report it as canceled, like a real unlinked URB.
                            return sendRetUnlink(readU32(pdu + kSeqnumOffset),
                                                 kUsbErrConnreset)
                                       ? Drive::Completed
                                       : Drive::Closed;
                        }
                        return Drive::Suspended; // some other full PDU queued
                    }
                    if (peeked > 0) {
                        // TCP delivered only part of the header; a live peer
                        // is mid-PDU. Hand off to the main loop's blocking
                        // readAll, which completes it (and is unbounded only
                        // until Stop() shuts the socket down).
                        return Drive::Suspended;
                    }
                    if (errno == EAGAIN || errno == EWOULDBLOCK) {
                        continue; // spurious readability: keep waiting
                    }
                    return Drive::Closed; // hard socket error
                }
                continue; // no news from the host: keep waiting on the device
            }
            // Real device error (detached, babble...). A short burst is
            // tolerated; a sustained one ends the URB and the connection so
            // the tunnel surfaces the failure instead of black-holing URBs.
            if (++deviceErrors < 3) {
                usleep(20 * 1000);
                continue;
            }
            LOGE("[%{public}s] IN ep 0x%{public}02x failed rc=%{public}d, closing", LOG_TAG,
                 pipe.endpoint, rc);
            sendRetSubmit(p.seqnum, kUsbErrIo, 0);
            return Drive::Closed;
        }
        // Stop() while a URB is outstanding: complete it as unlinked.
        sendRetUnlink(p.seqnum, 0);
        return Drive::Closed;
    };

    bool loggedIso = false;
    bool loggedUnknownEndpoint = false;
    uint32_t lastSeq = 0;
    int32_t lastLength = 0;
    int32_t lastPackets = 0;
    // Handles one 48-byte PDU already read off the socket.
    // Returns false when the connection must close.
    const auto processPdu = [&](const uint8_t pdu[kPduHeaderSize]) -> bool {
        const uint32_t cmd = readU32(pdu + kCmdOffset);
        const uint32_t seqnum = readU32(pdu + kSeqnumOffset);
        const uint32_t direction = readU32(pdu + kDirectionOffset);
        const uint32_t endpoint = readU32(pdu + kEpOffset);

        if (cmd == kCmdSubmit) {
            const int32_t transferLength = readI32(pdu + kLenOrActualOffset);
            const int32_t packets = readI32(pdu + kNumPacketsOffset);
            lastSeq = seqnum;
            lastLength = transferLength;
            lastPackets = packets;
            // Non-ISO peers use either -1 or 0. Never guess the next header
            // boundary after an invalid count, direction or transfer size.
            if (direction > 1 || endpoint > 15 || transferLength < 0 ||
                packets < -1 || packets > kMaxIsoPackets) {
                LOGW("[%{public}s] malformed submit seq=%{public}u dir=%{public}u ep=%{public}u "
                     "len=%{public}d packets=%{public}d", LOG_TAG, seqnum, direction, endpoint,
                     transferLength, packets);
                return false;
            }
            const size_t outBytes = direction == 0 ? static_cast<size_t>(transferLength) : 0;
            if (packets > 0) {
                if (endpoint == 0 || transferLength > kMaxDiscardBytes) return false;
                auto &queue = direction ? capture : audio;
                const auto route = isoRoutes.find(static_cast<uint8_t>(endpoint | (direction ? 0x80 : 0)));
                const bool eligible = route != isoRoutes.end() && !queue.disabled &&
                                      queue.pending.size() < IsoQueue::kCapacity;
                IsoUrb urb;
                if (!urb.Read(clientFd, pdu, packets, outBytes, eligible ? route->second : 0)) return false;
                if (urb.request->data.empty()) {
                    if (!loggedIso) {
                        LOGW("[%{public}s] unsupported ISO seq=%{public}u dir=%{public}u ep=%{public}u "
                             "len=%{public}d packets=%{public}d", LOG_TAG, seqnum, direction, endpoint,
                             transferLength, packets);
                        loggedIso = true;
                    }
                    return urb.Reply(clientFd, kUsbErrIo);
                }
                if (device.vendorId == 0x054c && device.productId == 0x0ce6 &&
                    readU32(pdu + kSetupOffset) == 0x44533501 && readU32(pdu + kSetupOffset + 4) == 0)
                    queue.ClassifyHaptics(urb);
                queue.pending.push_back(std::move(urb));
                return queue.Pump();
            }

            if (endpoint == 0) {
                // Control transfer: setup[8] lives in the PDU itself.
                UsbControlRequestSetup setup{};
                setup.bmRequestType = pdu[kSetupOffset];
                setup.bRequest = pdu[kSetupOffset + 1];
                setup.wValue = readUsbU16(pdu + kSetupOffset + 2);
                setup.wIndex = readUsbU16(pdu + kSetupOffset + 4);
                setup.wLength = readUsbU16(pdu + kSetupOffset + 6);

                // SET_INTERFACE changes endpoint ownership only after the backend acknowledges it.
                if (setup.bmRequestType == 0x01 && setup.bRequest == 11) {
                    if (transferLength != 0 || setup.wLength != 0 || direction != 0) return false;
                    const auto alt = std::find_if(device.settings.begin(), device.settings.end(),
                        [&](const DeviceInterface &entry) {
                            return entry.number == setup.wIndex && entry.altSetting == setup.wValue;
                        });
                    const bool bridged = (iso && setup.wIndex == device.isoOutInterface) ||
                                         (mic && setup.wIndex == device.isoInInterface);
                    // Never acknowledge a setting for which we cannot rebuild the endpoint map.
                    if (alt == device.settings.end()) return sendRetSubmit(seqnum, kUsbErrIo, 0);
                    if (bridged) {
                        auto &queue = alt->number == device.isoOutInterface ? audio : capture;
                        if (!queue.Drain()) return false;
                        auto change = std::make_shared<IsoRequest>();
                        change->op = IsoRequest::Select;
                        change->seq = seqnum;
                        change->setting = alt->altSetting;
                        if (!queue.disabled && !waitForIso(queue.dispatch, change, running_)) queue.disabled = true;
                        if (queue.disabled || change->status != 0) return sendRetSubmit(seqnum, kUsbErrIo, 0);
                    } else {
                        const auto owner = handles.find(static_cast<uint8_t>(setup.wIndex));
                        if (owner == handles.end()) return sendRetSubmit(seqnum, kUsbErrIo, 0);
                        const bool selected = ddk_->SelectInterfaceSetting &&
                                              ddk_->SelectInterfaceSetting(owner->second, alt->altSetting) == 0;
                        // Ownership is per interface. An unrelated ISO binding must not
                        // suppress the legacy fallback for a DDK-owned interface.
                        uint8_t unused = 0;
                        if (!selected && ddk_->SendControlWriteRequest(owner->second, &setup,
                                kControlTimeoutMs, &unused, 0) != 0) return sendRetSubmit(seqnum, kUsbErrIo, 0);
                    }
                    active[alt->number] = &*alt;
                    rebuildRoutes();
                    return sendRetSubmit(seqnum, 0, 0);
                }
                // Windows sends CLEAR_FEATURE(ENDPOINT_HALT) during audio
                // recovery. Isochronous endpoints have no halt state. Do not
                // send this to a fallback DDK handle for a different interface.
                if (setup.bmRequestType == 0x02 && setup.bRequest == 1 && setup.wValue == 0 &&
                    setup.wLength == 0 && transferLength == 0 && direction == 0 && setup.wIndex <= 255 &&
                    isoRoutes.count(static_cast<uint8_t>(setup.wIndex))) {
                    return sendRetSubmit(seqnum, 0, 0);
                }
                // Class requests carry the target interface in wIndex.
                const uint64_t handle =
                    handleForIface(static_cast<uint8_t>(setup.wIndex & 0xFF));

                const bool isIn = (setup.bmRequestType & 0x80) != 0;
                if (transferLength > 0 && isIn != (direction == 1)) return false;
                uint8_t data[kMaxControlData] = {};
                int32_t rc = 0;
                int32_t actual = 0;
                if (isIn) {
                    if (setup.wLength > kMaxControlData) {
                        return sendRetSubmit(seqnum, kUsbErrOverflow, 0);
                    }
                    uint32_t got = setup.wLength;
                    rc = ddk_->SendControlReadRequest(handle, &setup, kControlTimeoutMs,
                                                      data, &got);
                    if (rc != 0) {
                        LOGW("[%{public}s] control IN request=0x%{public}02x value=0x%{public}04x "
                             "index=0x%{public}04x length=%{public}u DDK rc=%{public}d",
                             LOG_TAG, setup.bRequest, setup.wValue, setup.wIndex, setup.wLength, rc);
                    }
                    actual = (rc == 0) ? static_cast<int32_t>(got) : 0;
                    if (rc == kDdkTimeout) rc = kUsbErrTimedout;
                    else if (rc != 0) rc = kUsbErrIo;
                    return sendRetSubmit(seqnum, rc, actual, data);
                }
                const int32_t len = transferLength;
                if (static_cast<size_t>(len) > kMaxControlData) {
                    if (len > kMaxDiscardBytes || !discardBytes(clientFd, outBytes)) return false;
                    return sendRetSubmit(seqnum, kUsbErrOverflow, 0);
                }
                if (len > 0 && !readAll(clientFd, data, static_cast<size_t>(len))) {
                    return false;
                }
                rc = ddk_->SendControlWriteRequest(handle, &setup, kControlTimeoutMs,
                                                   data, static_cast<uint32_t>(len));
                if (rc != 0) {
                    LOGW("[%{public}s] control OUT type=0x%{public}02x request=0x%{public}02x value=0x%{public}04x "
                         "index=0x%{public}04x length=%{public}u DDK rc=%{public}d",
                         LOG_TAG, setup.bmRequestType, setup.bRequest, setup.wValue, setup.wIndex, setup.wLength, rc);
                }
                if (rc == kDdkTimeout) rc = kUsbErrTimedout;
                else if (rc != 0) rc = kUsbErrIo;
                return sendRetSubmit(seqnum, rc, rc == 0 ? len : 0);
            }

            // Bulk / interrupt transfer.
            const bool isIn = (direction == 1);
            // USB/IP ep is a number; DDK and descriptor lookup need a USB
            // endpoint address, including bit 7 for an IN transfer.
            const uint8_t epAddr = static_cast<uint8_t>((endpoint & 0x0F) | (isIn ? 0x80 : 0));
            const auto owner = epHandles.find(epAddr);
            if (owner == epHandles.end()) {
                if (!loggedUnknownEndpoint) {
                    LOGW("[%{public}s] unsupported endpoint seq=%{public}u addr=0x%{public}02x "
                         "len=%{public}d", LOG_TAG, seqnum, epAddr, transferLength);
                    loggedUnknownEndpoint = true;
                }
                if (outBytes > kMaxDiscardBytes || !discardBytes(clientFd, outBytes)) return false;
                return sendRetSubmit(seqnum, kUsbErrIo, 0);
            }
            const uint64_t handle = owner->second;
            if (transferLength == 0) return sendRetSubmit(seqnum, 0, 0);
            if (isIn) {
                if (transferLength > kMaxInTransfer) return sendRetSubmit(seqnum, kUsbErrOverflow, 0);
                if (pendingIn.size() >= kMaxPendingIn) {
                    return sendRetSubmit(seqnum, kUsbErrIo, 0);
                }
                size_t queuedBytes = static_cast<size_t>(transferLength);
                for (const auto &pending : pendingIn) queuedBytes += static_cast<size_t>(pending.length);
                if (queuedBytes > kMaxPendingInBytes) return sendRetSubmit(seqnum, kUsbErrOverflow, 0);
                PendingIn p;
                p.seqnum = seqnum;
                p.endpoint = epAddr;
                p.handle = handle;
                p.length = transferLength;
                pendingIn.push_back(std::move(p));
                return true;
            }

            // Read directly into the mapping. If the device stops early, drain
            // the rest of this OUT body before reading the next USB/IP header.
            size_t remaining = static_cast<size_t>(transferLength);
            int32_t status = 0;
            size_t sent = 0;
            while (remaining > 0) {
                const size_t chunk = std::min(remaining, kChunkSize);
                UsbDeviceMemMap *mmap = mapChunk(chunk, false);
                if (!mmap || !readAll(clientFd, mmap->address, chunk)) return false;
                remaining -= chunk;
                UsbRequestPipe pipe{};
                pipe.interfaceHandle = handle;
                pipe.timeout = kControlTimeoutMs;
                pipe.endpoint = epAddr;
                const int32_t rc = ddk_->SendPipeRequest(&pipe, mmap);
                if (rc != 0) {
                    status = (rc == kDdkTimeout) ? kUsbErrTimedout : kUsbErrIo;
                    break;
                }
                if (mmap->transferedLength > chunk) return false;
                sent += mmap->transferedLength;
                if (mmap->transferedLength < chunk) break;
            }
            while (remaining > 0) {
                const size_t discard = std::min(remaining, buffer->size);
                if (!readAll(clientFd, buffer->address, discard)) return false;
                remaining -= discard;
            }
            return sendRetSubmit(seqnum, status, static_cast<int32_t>(sent));
        }

        if (cmd == kCmdUnlink) {
            // Payload field at [20] names the URB to unlink.
            const uint32_t target = readU32(pdu + kFlagsOrUnlinkTargetOffset);
            for (IsoQueue *queue : {&audio, &capture}) {
                switch (queue->Unlink(target, seqnum)) {
                    case IsoQueue::UnlinkResult::Absent: break;
                    case IsoQueue::UnlinkResult::Cancelled: return sendRetUnlink(seqnum, kUsbErrConnreset);
                    case IsoQueue::UnlinkResult::Deferred: return true;
                    case IsoQueue::UnlinkResult::Overflow: return false;
                }
            }
            for (auto it = pendingIn.begin(); it != pendingIn.end(); ++it) {
                if (it->seqnum == target) {
                    // Still pending (no RET_SUBMIT sent): report it as
                    // canceled, mirroring a real unlinked URB's status.
                    pendingIn.erase(it);
                    return sendRetUnlink(seqnum, kUsbErrConnreset);
                }
            }
            // Already completed: ENOENT, mirroring the kernel stub.
            return sendRetUnlink(seqnum, kUsbErrNoent);
        }

        LOGW("[%{public}s] unknown PDU cmd %{public}u, closing seq=%{public}u dir=%{public}u "
             "ep=%{public}u last submit seq=%{public}u len=%{public}d packets=%{public}d",
             LOG_TAG, cmd, seqnum, direction, endpoint, lastSeq, lastLength, lastPackets);
        return false;
    };

    while (running_.load()) {
        if (!audio.Pump() || !capture.Pump()) return;
        // Interleave a queued socket command with the next HID completion.
        // Bound the work so a burst of OUT requests cannot monopolize the loop.
        if (device.vendorId == 0x054c && device.productId == 0x0ce6 && !pendingIn.empty() &&
            pendingIn.size() < 12 && waitReadable(clientFd, 0)) {
            uint8_t next[kPduHeaderSize];
            if (::recv(clientFd,next,sizeof(next),MSG_PEEK|MSG_DONTWAIT)==sizeof(next) &&
                readU32(next)==kCmdSubmit && readU32(next+kEpOffset)==1 &&
                readU32(next+kDirectionOffset)==0 && readU32(next+kNumPacketsOffset)==10) {
                if (!readAll(clientFd,next,sizeof(next)) || !processPdu(next)) return;
            }
        }
        // Drive queued IN URBs; Suspended means a PDU is waiting and takes
        // priority below before the head URB resumes.
        if (!pendingIn.empty()) {
            const Drive d = runHeadInUrb();
            if (d == Drive::Closed) return;
            if (d == Drive::Completed) {
                pendingIn.pop_front();
                continue;
            }
            // Suspended: the queued PDU is readable right now.
            uint8_t pdu[kPduHeaderSize];
            if (!readAll(clientFd, pdu, sizeof(pdu))) return;
            if (!processPdu(pdu)) return;
            continue;
        }

        if (!waitReadable(clientFd, isoIdle() ? kIdlePollMs : 1)) continue;
        uint8_t pdu[kPduHeaderSize];
        if (!readAll(clientFd, pdu, sizeof(pdu))) return;
        if (!processPdu(pdu)) return;
    }
}

} // namespace usbip
