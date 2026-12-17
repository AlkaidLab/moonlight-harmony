# EasyTier strict direct runtime (arm64-v8a)

- Library: `libeasytier_ffi.so`
- SHA-256: `2aea5d6d573dfb7fc93ad143ea2860c94c44c437c6727f4dd74573ac81ffcac4`
- Source: https://github.com/AlkaidLab/EasyTier/tree/easytier-strict-v1-r8
- License: LGPL-3.0-only (see `OPEN_SOURCE_LICENSES.md`)

## Build

The library is built from the `easytier-strict-v1-r8` tag with Rust 1.95 and
the OpenHarmony SDK (API 26) `aarch64-unknown-linux-ohos` target:

```sh
export OHOS_SDK=/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER=$OHOS_SDK/native/llvm/bin/aarch64-unknown-linux-ohos-clang
export CC_aarch64_unknown_linux_ohos=$OHOS_SDK/native/llvm/bin/aarch64-unknown-linux-ohos-clang
export AR_aarch64_unknown_linux_ohos=$OHOS_SDK/native/llvm/bin/llvm-ar
export CFLAGS_aarch64_unknown_linux_ohos="--target=aarch64-unknown-linux-ohos --sysroot=$OHOS_SDK/native/sysroot -D__MUSL__=1 -fPIC"
export LIBCLANG_PATH=$OHOS_SDK/native/llvm/lib
cargo +1.95.0 build -p easytier-ffi --release \
  --target aarch64-unknown-linux-ohos --locked
```

The resulting `target/aarch64-unknown-linux-ohos/release/libeasytier_ffi.so`
is copied here unchanged. It links only against `libc.so` and exports the C ABI
consumed by `nativelib/src/main/cpp/easytier_napi.cpp`.
