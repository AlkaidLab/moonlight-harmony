# 异地直连（EasyTier 严格直连）

## 用户流程

### 在主机上准备远程连接

1. 在主机上打开 Foundation Sunshine 控制面板，设置 WebUI 用户名和密码。进入「远程连接」，也可以从「客户端配对」页选择「我要远程串流」。请在主机本地面板生成邀请和批准设备。
2. 点「添加节点」，填写支持 EasyTier 安全模式（`secure-mode`）的节点地址。面板中直接填写 `host:port` 使用 UDP，TCP 地址使用 `tcp://host:port`。
3. 点「加入列表」，在「绑定节点」中确认至少一个节点已绑定，再点「保存节点」。最多可保存 128 个地址，实际同时使用一个主节点和最多两个备用节点。
4. 打开「在此主机启用远程连接」，等待服务显示「已启动」。在「绑定节点」中检查节点是否已连接。若显示连接失败，先核对节点地址、端口和安全模式。

### 通过远程邀请配对

1. 在主机本地面板的「远程连接」或「客户端配对」页打开邀请窗口，选择「生成远程邀请二维码」或复制邀请链接。邀请有效期为 5 分钟。二维码和链接包含临时私钥，请仅通过可信渠道传递，不要贴到公开的截图、日志或问题报告中。
2. 在鸿蒙端主机列表扫码，或在「手动添加」中粘贴完整的 `moonlight://remote-connect#…` 链接。支持此协议的应用也可以通过系统打开链接。
3. 核对主机 UUID 和节点后点击「连接主机」。新设备需要在主机输入手机显示的 PIN。支持合并授权的本地面板可以选择「配对并允许远程连接」，客户端随后用同一邀请和已配对证书完成登记。已有配对使用保存的主机证书。
4. 如果显示核对码，在主机本地面板核对设备和短码并批准，随后点击「我已完成授权」。客户端停止临时隧道，使用正式凭据重连并打开应用列表。

临时隧道只转发 HTTP 和 HTTPS，不发布串流路由。邀请过期、取消或失败都会停止临时实例。已完成的 PIN 配对独立保留，未完成远程授权时可以重新生成邀请。仅通过邀请添加的主机不保存回环地址或虚拟地址。

### 遇到邀请或直连问题

| 客户端提示 | 下一步 |
|---|---|
| 远程邀请无效 | 重新扫码或复制整个链接，保留 `#` 以及后面的全部内容。 |
| 远程邀请已过期 | 在主机控制面板生成新邀请。如果刚生成就过期，检查两端系统时间。 |
| 直连超时，提示检查主机服务和绑定节点 | 确认主机在线、远程连接服务已启动、绑定节点已连接，检查两端网络。在「客户端配对」确认此设备未被暂停、远程授权未被移除。超时本身不会清除授权。变更绑定节点可能短暂中断连接，等待服务重启后再试。 |
| 直连超时，提示已发现主机 | 客户端看到了主机路由，但未建立点对点连接。检查两端防火墙、NAT 和网络策略，或切换网络重试。节点已连接不保证两台设备之间可以直连。 |

### 在同一局域网内开通

1. 手机与电脑处于同一局域网，先完成普通 GameStream 配对。
2. 配对成功后，客户端用**已配对的 TLS 身份**向 Sunshine 申请开通异地直连：
   - 首次授权时，在主机的 Foundation Sunshine 本地面板核对设备和短码并批准，然后在客户端点「我已完成授权」。
   - 已授权设备可重新获取正式凭据。更换节点或升级主机后，在同一局域网内打开在线主机菜单，选择「刷新异地直连授权」。普通刷新失败保留原有记录，主机明确撤销授权时停用该记录并断开对应直连。
   - 暂停时请先在主机「客户端配对」恢复设备。单独移除远程授权不影响局域网配对。客户端确认撤销后，在同一局域网长按在线主机，选择「重新申请异地直连授权」，或使用主机新生成的邀请。打开应用列表不会自动重新申请。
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

- **`libeasytier_ffi.so`**：从 [AlkaidLab/EasyTier 严格分支](https://github.com/AlkaidLab/EasyTier/tree/easytier-strict-v1-r13)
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
  -> {version:1, peer_list_version:1, challenge:<64hex>, host_ephemeral_public_key:<64hex>}

proof = HMAC-SHA256(
  X25519(设备私钥, host_ephemeral_public_key),
  "SUNSHINE-VPLUS-LAN-ENROLL-V1\0" || challenge || hostPub || clientPub
)

POST /api/v1/easytier-enrollment/complete
  {version:1, challenge, client_public_key, proof}
  -> {version:1, network_name, host_public_key, host_virtual_ipv4,
      client_virtual_ipv4, client_public_key, client_private_key, discovery_peers, http_port}
```

- 409 + `X-EasyTier-Approval-Code: <8hex>` 表示需要用户在 Sunshine 上确认。
- 手动刷新只读取已激活的身份，仅在 `/complete` 请求中发送 `X-EasyTier-Refresh-Only: 1`。收到 410 和 `enrollment_revoked` 后停用对应授权，保留局域网配对、设备身份和主机公钥。打开应用列表不会自动重新申请，用户可点「重新申请」或接受新邀请。授权记录的修订号防止延迟响应覆盖后续授权。
- 旧主机返回 403 和 `enrollment_rejected` 时仍可手动重新申请，但不会停用现有记录。旧主机也可能忽略刷新头并返回 409，此时可核对短码后继续。
- 403/404/503 视为主机不支持或拒绝开通；老版本 Sunshine 不会阻止普通同网串流。
- 新主机下发 1 至 3 个有序的 `discovery_peers`，每个节点均可使用 TCP 或 UDP。
- 主机声明 `peer_list_version: 1` 后，客户端要求完整的节点列表和正式密钥对。客户端在本地验证密钥对匹配，再以原证明公钥检查开通记录是否仍有效，最后将正式密钥和节点一起写入。
- 旧版响应沿用本地证明密钥，读取 `discovery_peer` 和最多两个 `X-EasyTier-Discovery-Peer` 备用节点。旧版响应可解析，但 r8 与 r13 的严格握手字段不同，主机也需要升级至兼容的严格核心。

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

- `node --test scripts/test-easytier-config.cjs` 覆盖新旧开通响应、凭据替换、授权撤销与重新申请、审批重试、节点验证、信任主机文件、端口转发 TOML 和实例生命周期。
- 手动刷新回归可依次模拟 403 拒绝、409 待审批和 410 撤销。前两次应保持授权可用，第三次应停用授权。取消后重新打开应用列表，确认未发出登记请求。点「重新申请」后，确认 `/complete` 不带仅刷新请求头，成功后恢复直连资格。
- `assembleApp`：验证 `libeasytier_ffi.so` 被打包进 HAP 的 `libs/arm64-v8a/`。
- 真机：同网配对 → 开通 → 切换到蜂窝网络 → 点主机卡片 → 应用列表 → 串流。

### 邀请流程的模拟器回归

HarmonyOS 6.1.1（API 24）平板模拟器使用 x86_64。常规 HAP 只为 ARM64 提供 EasyTier，测试时需要将同一 r13 源码编译为 `x86_64-unknown-linux-ohos`，临时放入 `nativelib/libs/x86_64/` 后重新打包。测试结束后移除临时库并重新构建常规 HAP。

1. 使用有效的临时密钥对和仅指向回环地址的测试节点，分别通过冷启动、热启动、手动添加和系统扫码图库传入邀请。确认框应显示主机 UUID 和节点，点取消后不应新增主机。
2. 确认连接，通过 `hdc shell netstat -an` 检查默认端口。临时实例只应转发回环 TCP 47984、47989，不应开放 RTSP 或串流 UDP 端口。
3. 分别测试点取消、按系统返回键、等待邀请过期和等待 65 秒路由超时。每次都应释放两个监听端口，下一次邀请可以正常启动。过期链接应提示重新生成，损坏的链接应提示重新扫码或复制，两者均不应启动临时隧道。
4. 本地测试节点无法完成主机配对。实际 PIN、主机审批、正式凭据重连和串流需要配合支持邀请的 Foundation Sunshine 验证。
