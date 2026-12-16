# USB/IP server protocol regression test

Run on Linux or WSL from the repository root:

```sh
g++ -std=c++17 -pthread \
  -Inativelib/src/test/cpp/usbip_stubs -Inativelib/src/main/cpp \
  nativelib/src/test/cpp/usbip_server_test.cpp \
  nativelib/src/main/cpp/usbip_server.cpp -ldl \
  -o /tmp/moonlight-usbip-server-test
/tmp/moonlight-usbip-server-test
```

The test connects to the real server through an authorized loopback socket,
imports a mock USB device, sends USB/IP URBs, and verifies replies. Only the
HarmonyOS DDK and logging dependencies are replaced; production transport and
request handling run unchanged. The test-only headers are not an SDK ABI check.

Coverage:

- GET_DESCRIPTOR with the original little-endian USB setup packet, returning
  an 18-byte device descriptor.
- HID SET_REPORT with nonzero wValue and wIndex, checking interface routing
  and the OUT payload.
- Interrupt IN endpoint number 4 converted to address 0x84 and routed to its
  owning interface (which differs from the first interface).
- Interrupt OUT endpoint 3 retained as address 0x03.
- Import outcomes reach the attach listener stamped with the session given to
  `AuthorizePort()`:
  - ok=true once the host sends its first request after ST_OK, or after one
    idle slice (500 ms) when the host stays silent; never when the connection
    ends before that. ST_OK alone only proves this side claimed the interfaces.
  - ok=false only after the ST_NA reply is queued (the listener checks with a
    blocking `MSG_PEEK`), both for a failing ClaimInterface and for a busid
    that was never registered. A failing ClaimInterface stops after 1 try + 3
    retries (100 ms apart) for the failing interface and releases the handles
    of interfaces claimed before the failure.

The suite also passes under ThreadSanitizer without reports; build it with
`clang++ -fsanitize=thread -g -O1` instead of `g++`.

Before the fix, the first three cases fail with USB/IP statuses -75, -5, -5.
After the fix all four pass. This validates protocol handling, not real DDK
access, Windows enumeration, or controller haptics; those require device tests.

## N-API glue

`usbip_napi_test.cpp` covers what JS is told between the server, the tunnel
and the UI. The production `usbip_napi.cpp` and `usbip_server.cpp` run
unchanged against a fake N-API runtime (one JS thread draining the state
callback), a tunnel double whose TLS connection is a socketpair the test
drives as the host, and an injected DDK (`usbip::g_ddkLoader`).

```sh
g++ -std=c++17 -pthread \
  -Inativelib/src/test/cpp/usbip_stubs -Inativelib/src/main/cpp \
  nativelib/src/test/cpp/usbip_napi_test.cpp \
  nativelib/src/main/cpp/usbip_napi.cpp \
  nativelib/src/main/cpp/usbip_server.cpp -ldl \
  -o /tmp/moonlight-usbip-napi-test
/tmp/moonlight-usbip-napi-test
```

Coverage:

- `attached` reaches JS only once the host sends its first request; ST_OK on
  its own is not reported as an attach, and the pollable state reads `ready`
  after the attach.
- A refused import is reported as `error` only after the ST_NA reply is on
  the host's side of the wire (checked from inside the JS callback with a
  non-blocking `MSG_PEEK`), and no `closed` follows it.
- An import that outlives its tunnel (`stopTunnel` followed by `startTunnel`
  on the still-running server) is not reported to the next tunnel's callback.
- A host that leaves before its first request yields `connecting`, `ready`,
  `closed` and nothing else.

Protocol references:

- https://docs.kernel.org/usb/usbip_protocol.html (setup is raw USB data;
  endpoint number and direction are separate fields).
- https://github.com/torvalds/linux/blob/master/include/uapi/linux/usb/ch9.h
  (`usb_ctrlrequest` uses little-endian wValue, wIndex and wLength).
