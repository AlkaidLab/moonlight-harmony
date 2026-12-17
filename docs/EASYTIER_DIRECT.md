# 异地直连（EasyTier 严格直连）

## 用户流程

1. 手机与电脑处于同一局域网，先完成普通 GameStream 配对。
2. 配对成功后，客户端用**已配对的 TLS 身份**向 Sunshine 申请开通异地直连：
   - 主机支持时直接开通；
   - 需要确认时弹出核对码，用户在 Sunshine 上确认一次即可。
3. 以后在外网直接点击主机卡片，客户端自动建立 EasyTier P2P 隧道并进入应用列表；
   无需手动组网、无需系统 VPN 权限。

与 Android V+ 的区别：本实现只做「异地直连」（strict direct），不包含 Android 的
「手动组网」EasyTier VPN 面板。严格直连不创建 TUN，也不需要 VPN 权限。

## 架构

```
┌──────────────────────────────┐
│ ArkTS                        │
│  PcListPage / AppListPage    │
│        │ tap                 │
│        ▼                     │
│  EasyTierDirectService       │  引用计数 lease（应用列表 + 串流页）
│        │ dlopen              │
│        ▼                     │
│  libmoonlight_nativelib.so   │  easytier_napi.cpp
│        │ dlopen              │
│        ▼                     │
│  libeasytier_ffi.so (Rust)   │  no_tun + p2p_only + 端口转发
│        │ 127.0.0.3:47989 等  │
│        ▼                     │
│  Sunshine (主机虚拟 IPv4)     │
└──────────────────────────────┘
```

- **`libeasytier_ffi.so`**：从 [AlkaidLab/EasyTier 严格分支](https://github.com/AlkaidLab/EasyTier/tree/easytier-strict-v1-r8)
  以 `aarch64-unknown-linux-ohos` 目标构建，只依赖 `libc.so`，以动态库形式打包在
  `nativelib/libs/arm64-v8a/`。构建参数与 SHA-256 见该目录下的 `EASYTIER_NOTICE.md`。
- **`easytier_napi.cpp`**：延迟 `dlopen` 该库并导出少量 NAPI 函数；同时用 OpenSSL
  实现 X25519 开通证明，避免私钥经过 JS 加密库。
- **`EasyTierConfig.ets`**：把 Sunshine 下发的配置渲染成严格直连 TOML。关键参数与
  Android `LanDirectConfig` 完全一致：
  - `no_tun = true`、`p2p_only = true`、`enable_encryption = true`、
    `disable_relay_data = true`、`disable_upnp = true`；
  - TCP 转发 `httpPort + {-5, 0, 21}`（HTTPS/HTTP/RTSP），UDP 转发
    `httpPort + {9, 10, 11, 12}`（视频/控制/音频/麦克风）；
  - 绑定 `127.0.0.3:<port>`，目标是主机的 EasyTier 虚拟 IPv4；
  - `[experimental_strict_data] require_v1 = true`，并用 `expected_peer_keys`
    绑定主机公钥，确保加密数据只发给已开通的那台主机。
- **回环地址回退**：Android 约定使用 `127.0.0.3`；如果系统不允许绑定该地址
  （部分内核只配置了 `127.0.0.1`），客户端会停止实例并改用 `127.0.0.1` 重试一次。
- **不创建 TUN**：所有 Sunshine 流量都通过 EasyTier 的用户态端口转发，经回环地址
  进入加密 P2P 隧道，因此不需要 `VpnExtensionAbility`，也不需要 VPN 权限。

## 开通协议

两个 POST 都走已配对的 HTTPS，并用本地保存的 `serverCert` 做证书固定：

```
POST /api/v1/easytier-enrollment/challenge  "{}"
  -> {version:1, challenge:<64hex>, host_ephemeral_public_key:<64hex>}

proof = HMAC-SHA256(
  X25519(设备私钥, host_ephemeral_public_key),
  "SUNSHINE-VPLUS-LAN-ENROLL-V1\0" || challenge || hostPub || clientPub
)

POST /api/v1/easytier-enrollment/complete
  {version:1, challenge, client_public_key, proof}
  -> {version:1, network_name, host_public_key, host_virtual_ipv4,
      client_virtual_ipv4, discovery_peer, http_port}
```

- 409 + `X-EasyTier-Approval-Code: <8hex>` 表示需要用户在 Sunshine 上确认。
- 403/404/503 视为主机不支持或拒绝开通；老版本 Sunshine 不会阻止普通同网串流。
- 备用 discovery peer 通过 `X-EasyTier-Discovery-Peer` 响应头下发，最多保留 2 个。

## 凭据存储

- 开通记录按「主机 UUID + 主机证书 SHA-256 + 客户端证书 SHA-256」绑定。
  重新配对或主机换证书后旧记录自动失效，必须重新开通。
- 设备 X25519 私钥用 HUKS AES-256-GCM 包装后存入 Preferences；HUKS 密钥与设备绑定，
  卸载重装后旧记录无法解密，按未开通处理。
- 记录不参与设置备份（`SettingsBackupService.INTERNAL_KEYS`），避免把设备绑定密文
  带到别的设备上。

## 地址选择与页面生命周期

- 直连验证通过后，`EasyTierDirectService` 调用
  `ComputerManager.setDirectRoute(uuid, "127.0.0.3:<httpPort>", httpPort - 5)`，
  把 `directAddress` 写入内存态 `ComputerInfo`。
- `selectBestAddress` 优先返回 `directAddress`，因此 `NvHttp`、`StreamingSession`
  和原生 `LiStartConnection` 都自动走同一条已验证路径；`directAddress` 不写入持久化。
- 直连激活期间，局域网轮询失败不会把主机标记为 OFFLINE（`handlePollFailure` 直接跳过）。
- 应用列表页与串流会话各持有一个 `DirectLease`；全部释放后延迟 30 秒停止实例，
  避免页面跳转的空档把隧道拆掉。
- 串流时 `ConnectionPathService` 会把 `127.0.0.3` 分类为 VPN 路径，从而应用
  「远程串流设置」的分辨率/帧率/码率。

## 限制与排错

- 主机必须运行支持 `api/v1/easytier-enrollment` 的 Sunshine（AlkaidLab 版本）；
  否则客户端只提示「暂不支持」，不影响普通局域网串流。
- 同一时间只保留一条直连实例，切换主机会停止旧实例（回环端口独占）。
- 如果主机与客户端的 NAT 都无法打洞，EasyTier 可能只能建立中继路由；严格直连
  设置了 `p2p_only = true`，这种情况下会超时失败，而不会悄悄退回中继。
- 排错顺序：
  1. 同一局域网内普通串流是否正常；
  2. 配对后是否出现「异地直连已开通」提示；
  3. 外网点主机时是否能看到「正在建立 P2P 直连」；
  4. 日志中 `EasyTierDirectService` / `EasyTierNapi` 的错误文本。

## 测试

- `node --test scripts/test-easytier-config.cjs`：配置校验、信任主机文件、
  端口转发 TOML 与实例名。
- `assembleApp`：验证 `libeasytier_ffi.so` 被打包进 HAP 的 `libs/arm64-v8a/`。
- 真机：同网配对 → 开通 → 切换到蜂窝网络 → 点主机卡片 → 应用列表 → 串流。
