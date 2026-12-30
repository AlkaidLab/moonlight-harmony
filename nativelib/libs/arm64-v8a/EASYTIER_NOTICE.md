# EasyTier strict direct runtime (arm64-v8a)

- Library: `libeasytier_ffi.so`
- SHA-256: `10a1de3f5319a2528c049f069eaf85e8f6dd18f5d806e180ba297d2cc9559914`
- Source: https://github.com/AlkaidLab/EasyTier/tree/easytier-strict-v1-r12
- License: LGPL-3.0-only (see `OPEN_SOURCE_LICENSES.md`)

## Build

The library is built from the `easytier-strict-v1-r12` tag with Rust 1.95 and
the OpenHarmony native SDK 26.0.0.105 (API 26) `aarch64-unknown-linux-ohos` target:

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

On Windows, use Rust 1.95.0 (MSVC), the OHOS Rust target, and protoc 29.3
on PATH. Run the following in the checked-out source tree. Set `$native` to
the SDK native directory using a path without spaces (a directory junction
works). Windows uses clang.exe directly because the SDK target wrapper is
a shell script. Bindgen requires forward slashes in its argument string.

```powershell
$native = "$PWD\native"
$env:LIBCLANG_PATH = "$native\llvm\bin"
$env:CC_aarch64_unknown_linux_ohos = "$native\llvm\bin\clang.exe"
$env:AR_aarch64_unknown_linux_ohos = "$native\llvm\bin\llvm-ar.exe"
$env:CFLAGS_aarch64_unknown_linux_ohos = "--target=aarch64-linux-ohos --sysroot=$native\sysroot -D__MUSL__=1 -fPIC"
$env:CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_LINKER = $env:CC_aarch64_unknown_linux_ohos
$env:CARGO_TARGET_AARCH64_UNKNOWN_LINUX_OHOS_RUSTFLAGS = "-C link-arg=--target=aarch64-linux-ohos -C link-arg=--sysroot=$native\sysroot"
$n = $native.Replace('\', '/')
$env:BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos = "--target=aarch64-linux-ohos --sysroot=$n/sysroot -I$n/llvm/lib/clang/15.0.4/include -I$n/sysroot/usr/include/aarch64-linux-ohos"
cargo +1.95.0 build -p easytier-ffi --release --target aarch64-unknown-linux-ohos --locked
```

The resulting `target/aarch64-unknown-linux-ohos/release/libeasytier_ffi.so`
is copied here unchanged. It links only against `libc.so` and exports the C ABI
consumed by `nativelib/src/main/cpp/easytier_napi.cpp`.
