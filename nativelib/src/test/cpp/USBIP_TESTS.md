# USB/IP server protocol regression test

Run on Linux or WSL from the repository root:

```sh
g++ -std=c++17 -pthread \
  -Inativelib/src/test/cpp/usbip_stubs -Inativelib/src/main/cpp \
  nativelib/src/test/cpp/usbip_server_test.cpp \
  nativelib/src/main/cpp/usbip_server.cpp -ldl \
  -o /tmp/moonlight-usbip-server-test
/tmp/moonlight-usbip-server-test
node --test scripts/test-usb-forwarding.cjs
```

The test connects to the real server through an authorized loopback socket,
imports a mock USB device, sends USB/IP URBs, and verifies replies. The native
suite substitutes DDK, logging and the ISO dispatcher. The Node suite loads
the ArkTS services with mock usbManager and native bindings. Neither exercises
the actual NAPI boundary or measures USB scheduling latency.

Coverage:

- DualSense live input, button changes, stopping after idle and resuming
  without replaying an expired report. Mix 64/128 byte requests across 600
  reports with delayed one-report presses and sensor/sequence wraparound.
- DualSense-style audio streaming on alternate setting 1, 64 pipelined OUT
  transfers interleaved with HID, CLEAR_FEATURE(ENDPOINT_HALT), partial completions and per-packet errors.
- Four in-flight transfers, FIFO replies after out-of-order completions,
  queue saturation, UNLINK of queued and active requests,
  alternate reset, timeout, late callbacks, mixed claim rollback and teardown.
- ISO OUT with 1, 3, 8 and 1024 packets, ISO IN and zero-length ISO OUT.
  Each rejection preserves packet offsets and lengths, reports zero actual
  bytes and per-packet errors, and leaves the next pipelined HID read intact.
- Invalid packet counts and truncated descriptor arrays close the connection.
- Unknown IN and OUT endpoints bypass DDK. Rejected OUT bodies, including
  oversized control requests, are consumed before the next HID request.
- GET_DESCRIPTOR with the original little-endian USB setup packet, returning
  an 18-byte device descriptor.
- HID SET_REPORT with nonzero wValue and wIndex, checking interface routing
  and the OUT payload.
- Interrupt IN endpoint number 4 converted to address 0x84 and routed to its
  owning interface (which differs from the first interface).
- Interrupt OUT endpoint 3 retained as address 0x03.
- The import listener reports ST_OK with the session that authorized the
  connection, and reports a refusal with the failing interface and DDK code
  (the reason the client shows instead of a silent fallback).

## Controlled cancellation (mock dispatcher only)

Run the native test above and check for PASS on
`tagged haptics retain exact batch positions across UNLINK` and
`tagged bursts preserve speakers and every non-silent haptic batch`.
The fixture holds the first three transfers, cancels a queued silent fourth
or vibrating fifth transfer, and checks the next dispatched payload. The
burst test verifies channel contents without advancing vibration into silence.
Cancellation removes a batch without inserting a replacement gap. Once a
transfer has been submitted, UNLINK cannot guarantee physical cancellation.
Device logs alone cannot establish sample content or selective cancellation.

## Issue #214 device checks

1. Use API 18 or later, wireless HDC and a wired DualSense (054c:0ce6).
   Start USB/IP forwarding with local USB takeover disabled. Capture
   `hdc shell hilog -x` with the UsbIpServer and UsbIso tags and the host
   attach/detach timestamps. Verify a single audio streaming interface was
   claimed by usbManager and the other interfaces were imported by DDK.
2. Trigger native DualSense haptics in a supported game. Look for
   `SET_INTERFACE` with the expected nonzero alternate and `ok=true`, then
   `ISO OUT` with nonzero actual bytes. Check physical feedback and button
   input together for at least one minute. An import alone proves neither.
3. Stop and restart haptics, then end forwarding during playback. Verify the
   host detaches only on teardown, local input returns and reimport works.
4. With DualSense microphone forwarding off, verify the host receives no
   microphone data. Opt in on a trusted host, grant microphone permission,
   reconnect and check for `ISO IN` and audible input while haptics are active.
   Revoke permission and verify capture stops. Disable the setting afterward.
5. On fallback (`unsupported ISO`, `ISO disabled` or a DDK-only retry),
   verify buttons and sticks still work and no `unknown PDU cmd 0` follows.

The bridge accepts contiguous equal-size packets on active audio alternates.
IN requires a separate recording interface, opt-in and microphone permission.
IN completions omit slot padding and failed packets. Incomplete capture buffers,
unequal or padded requests and excess requests receive per-packet errors.
The native queue accepts 16 URBs per direction. The device bridge also
limits active plus retired transfers to 16. Up to four transfers may run
concurrently, or two to three on the negotiated DualSense playback path.
The device timeout is 250 ms and the native callback deadline is 500 ms.
UNLINK retires an active transfer without cancelling the whole endpoint.
New submissions can continue while a retired callback is pending. A later
alternate selection waits for outstanding callbacks and disables that
direction after 320 ms without draining. Only teardown cancels by endpoint.
A still-busy interface is left for pipe closure. Host start
frames are echoed without frame scheduling. Measure gaps and underruns on
hardware before considering audio timing verified.

Protocol references:

- https://github.com/torvalds/linux/blob/master/drivers/usb/usbip/usbip_common.h
  (ISO descriptor layout and maximum packet count).
- https://docs.kernel.org/usb/usbip_protocol.html (setup is raw USB data;
  endpoint number and direction are separate fields).
- https://github.com/torvalds/linux/blob/master/include/uapi/linux/usb/ch9.h
  (`usb_ctrlrequest` uses little-endian wValue, wIndex and wLength).

## DualSense tunnel compatibility

Only a bound playback interface on 054c:0ce6 advertises dualsense_v1 in
the forward request. Legacy clients omit it. Legacy servers ignore it.
The client always reports actual USB completion to the tunnel.

A supporting host prefetches real 64-byte reports and tags only endpoint 1
OUT transfers with ten contiguous 384-byte packets. The host may acknowledge
eight queued batches early with at most ten outstanding. A disconnect can
lose previously acknowledged output. The client schedules up to three
transfers and keeps all four channels in their original batches. Capture uses normal confirmation.

Check old client/new host, new client/old host and new client/new host.
Compare full hardware callbacks and short packets against HID report counts.
Use controller acceleration for latency checks. Host writes alone do not
establish successful delivery.
