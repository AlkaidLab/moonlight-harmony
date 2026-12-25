/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2025 Moonlight/AlkaidLab
 *
 * usbip_server - In-app USB/IP server backed by the HarmonyOS USB DDK.
 *
 * Speaks the standard USB/IP 1.1.1 server protocol on a loopback TCP port,
 * exactly as the reverse tunnel expects: Moonlight's tunnel client connects
 * to 127.0.0.1:<port>, Sunshine's usbip-win2 attaches through it.
 *
 * Device model: OH_Usb_GetDevices() returns an empty list for normal apps,
 * so devices are registered from the ArkTS usbManager layer as
 * (busNum, devAddress) pairs. The DDK deviceId is derived with the official
 * encoding (busNum << 32 | devAddress, see Usb_NonRootHubArray in
 * usb_ddk_types.h) and validated via OH_Usb_GetDeviceDescriptor.
 *
 * Only the tunnel's own loopback source port may talk to the server
 * (mirrors Android's NativeUsbIp.authorizeLocalConnection): other processes
 * on the device must not be able to drive the exported USB device.
 *
 * Supported (v1 boundary, consistent with usbipd-win/usbip-win2):
 *   - OP_REQ_DEVLIST / OP_REQ_IMPORT handshake
 *   - Control transfers (via OH_Usb_SendControlRead/WriteRequest)
 *   - Bulk and interrupt transfers (via OH_Usb_SendPipeRequest)
 *   - URB submit / unlink with RET_SUBMIT / RET_UNLINK
 *   - One device per connection (USB/IP model)
 *
 * Optional usbManager bridges own the playback and capture interfaces.
 * Unsupported ISO requests receive per-packet errors without losing HID.
 */

#ifndef USBIP_SERVER_H
#define USBIP_SERVER_H

#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>
#include <thread>

#include <napi/native_api.h>
#include <usb/usb_ddk_api.h>
#include <usb/usb_ddk_types.h>

namespace usbip {

// ============================================================
// USB DDK function pointers (dlopen'd, same pattern as usb_ddk_poller)
// ============================================================

struct DdkApi {
    int32_t (*Init)(void) = nullptr;
    void (*Release)(void) = nullptr;
    int32_t (*GetDeviceDescriptor)(uint64_t, struct UsbDeviceDescriptor *) = nullptr;
    int32_t (*GetConfigDescriptor)(uint64_t, uint8_t, struct UsbDdkConfigDescriptor **) = nullptr;
    void (*FreeConfigDescriptor)(struct UsbDdkConfigDescriptor *) = nullptr;
    int32_t (*ClaimInterface)(uint64_t, uint8_t, uint64_t *) = nullptr;
    int32_t (*ReleaseInterface)(uint64_t) = nullptr;
    int32_t (*SelectInterfaceSetting)(uint64_t, uint8_t) = nullptr;
    int32_t (*SendControlReadRequest)(uint64_t, const struct UsbControlRequestSetup *,
                                      uint32_t, uint8_t *, uint32_t *) = nullptr;
    int32_t (*SendControlWriteRequest)(uint64_t, const struct UsbControlRequestSetup *,
                                       uint32_t, const uint8_t *, uint32_t) = nullptr;
    int32_t (*SendPipeRequest)(const struct UsbRequestPipe *, struct UsbDeviceMemMap *) = nullptr;
    int32_t (*CreateDeviceMemMap)(uint64_t, size_t, struct UsbDeviceMemMap **) = nullptr;
    void (*DestroyDeviceMemMap)(struct UsbDeviceMemMap *) = nullptr;
    void *handle = nullptr;
};

// dlopen("libusb_ndk.z.so") + dlsym. Returns nullptr on failure.
std::shared_ptr<DdkApi> LoadDdk();

// ============================================================
// Device model (what DEVLIST reports)
// ============================================================

struct DeviceEndpoint {
    uint8_t address = 0;    // includes direction bit
    uint8_t attributes = 0; // transfer type bits 0..2
    uint16_t maxPacketSize = 0;
    uint8_t interval = 0;
};

struct DeviceInterface {
    uint8_t number = 0;
    uint8_t altSetting = 0;
    uint8_t klass = 0;
    uint8_t subclass = 0;
    uint8_t protocol = 0;
    std::vector<DeviceEndpoint> endpoints;
};

struct DeviceInfo {
    uint64_t deviceId = 0;    // DDK device id: busNum << 32 | devAddress
    uint32_t busNum = 0;
    uint32_t devAddress = 0;
    std::string busId;        // synthetic "1-<devAddress>" for the wire protocol
    std::string name;         // display name from usbManager (logging only)
    uint16_t vendorId = 0;
    uint16_t productId = 0;
    uint16_t bcdDevice = 0;
    uint8_t klass = 0;
    uint8_t subclass = 0;
    uint8_t protocol = 0;
    uint8_t numConfigurations = 1;
    uint8_t speed = 3;        // USB_SPEED_HIGH
    std::vector<DeviceInterface> interfaces;
    std::vector<DeviceInterface> settings; // all alternates, including zero
    int isoOutInterface = -1;
    int isoInInterface = -1;
    bool hasIsochronous = false;
};

// Posted without blocking the socket thread. Only the socket thread writes
// replies. A late JS callback may complete its own request, never a new URB.
struct IsoRequest {
    enum Op { Select, Submit, Cancel, Release };
    Op op = Submit;
    std::chrono::steady_clock::time_point deadline;
    bool CanSelect() const {
        return op == Select && !done.load() && std::chrono::steady_clock::now() < deadline;
    }
    uint32_t seq = 0;
    uint8_t endpoint = 0;
    uint8_t setting = 0;
    uint32_t packets = 0;
    std::vector<uint8_t> data;
    // One signed value per packet: actual byte count or negative USB errno.
    std::vector<int32_t> results;
    std::vector<uint8_t> captured;
    int32_t status = -5;
    std::atomic<bool> done{false};
    void Complete(int32_t code, std::vector<int32_t> values = {}, std::vector<uint8_t> input = {}) {
        std::lock_guard<std::mutex> lock(completionMutex);
        if (done.load()) return;
        results = std::move(values);
        captured = std::move(input);
        status = code;
        done.store(true);
    }
private:
    std::mutex completionMutex;
};
using IsoDispatch = std::function<bool(const std::shared_ptr<IsoRequest> &)>;

// ============================================================
// Server — one thread, one listening socket, one device per connection
// ============================================================

class Server {
public:
    explicit Server(std::shared_ptr<DdkApi> ddk);
    ~Server();

    // Bind + listen on loopback (port 0 = ephemeral). Returns the bound port,
    // or -1 with *error set.
    int Start(std::string *error);
    void Stop() noexcept;
    bool IsRunning() const noexcept { return running_.load(); }
    int BoundPort() const noexcept { return boundPort_; }

    // Register a usbManager device. Validates the derived DDK deviceId and
    // reads its descriptors. Returns false with *error set when the device
    // cannot be accessed through the DDK.
    bool AddDevice(uint32_t busNum, uint32_t devAddress, const std::string &name,
                   std::string *error);
    void RemoveDevice(const std::string &busId);
    std::vector<DeviceInfo> devices() const;
    bool BindIso(const std::string &busId, int iface, IsoDispatch dispatch);

    // Restricts the next accepted connection to this loopback source port and
    // stamps it with `session`, which the import listener reports back with
    // every import outcome of that connection. The tunnel binds its local
    // socket first and authorizes itself here.
    void AuthorizePort(uint16_t port, uint64_t session = 0) noexcept;

    // Observer for OP_REQ_IMPORT outcomes, invoked on the accept thread once
    // the reply is queued on the connection:
    //   ok=true   every interface was claimed and ST_OK is on the wire
    //   ok=false  the import was refused (ST_NA); detail carries the reason
    // `session` is the value passed to AuthorizePort for that connection, so
    // the caller can drop outcomes of a tunnel that has already been replaced.
    using ImportListener =
        std::function<void(uint64_t session, bool ok, const std::string &detail)>;
    void SetImportListener(ImportListener listener);

private:
    void NotifyImport(uint64_t session, bool ok, const std::string &detail);
    void AcceptLoop();
    void HandleConnection(int clientFd, uint64_t session);
    bool ReadDescriptors(DeviceInfo *info, std::string *error);
    bool ServeImport(int clientFd, const DeviceInfo &device, uint64_t session);
    void PumpUrbLoop(int clientFd, const DeviceInfo &device,
                     const std::map<uint8_t, uint64_t> &handles, const IsoDispatch &iso, const IsoDispatch &mic);

    std::shared_ptr<DdkApi> ddk_;
    int listenFd_ = -1;
    int boundPort_ = 0;
    std::atomic<bool> running_{false};
    std::atomic<int> authorizedPort_{-1};
    // Session stamped on the connection authorized by AuthorizePort(); read
    // under lifecycleMutex_ at the accept gate.
    uint64_t authorizedSession_ = 0;
    // Accepted connection owned by the accept thread; published so Stop()
    // can shutdown() it and unblock any read the handler is stuck in.
    std::atomic<int> clientFd_{-1};
    // Serializes Stop()'s teardown against the accept thread's gate/publish
    // of a new client, so Stop never joins a connection it failed to wake.
    std::mutex lifecycleMutex_;
    std::thread acceptThread_;
    // Held across a notification so SetImportListener(nullptr) cannot return
    // while a callback is still running on the accept thread.
    std::mutex listenerMutex_;
    ImportListener listener_;
    mutable std::mutex devicesMutex_;
    std::vector<DeviceInfo> devices_;
    std::string isoBusId_;
    IsoDispatch isoDispatch_;
    IsoDispatch micDispatch_;
};

} // namespace usbip

#endif // USBIP_SERVER_H
