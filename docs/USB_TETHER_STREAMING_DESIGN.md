# USB 共享网络（RNDIS 有线链路）串流支持 — 设计方案

对应 issue #175。目标：HarmonyOS 平板开启「USB 共享网络」后，客户端自动发现并优先经 USB 网段串流已配对主机；共享网络关闭后自动回退 Wi-Fi，无需重启应用；USB 地址全程不污染 Wi-Fi 地址字段。

## 1. 背景

- 平板侧 USB 共享网络建立 RNDIS 链路：平板持有网段内首个主机地址（实测 `192.168.11.1/24`），PC 经 DHCP 获得同网段地址。链路不走 Wi-Fi 空口，RTT 0–2 ms，适合作为串流传输通道。
- 系统约束（MatePad Pro 13.2 2025 / API 26 实测）：
  1. `@ohos.net.sharing` 为系统 API，第三方应用无法自动开关共享网络，只能引导用户操作。
  2. tether 网卡对 `getAllNets()` 不可见，无法按 `interfaceName` 枚举。
  3. 共享网络依赖上游网络才会启动 DHCP；上游断开时 PC 只能拿到 169.254 APIPA 地址，链路不可用。
- mDNS 在 tether 网段收不到响应，mDNS 不能作为该链路的发现手段。

### 现状缺陷（改动前的代码事实）

`ComputerManager.mergeServerInfo`（`entry/src/main/ets/service/ComputerManager.ets`）是唯一的服务器信息合并入口：

- `target.address = address` 无条件覆盖为本次成功连接的地址；
- `target.localAddress` 无条件覆盖为 Sunshine 自报的 `LocalIP`（即服务器侧本次连接端点地址）。

经 USB 串流一次后，`address` 与 `localAddress` 都变成 USB 网段地址，原 Wi-Fi 地址仅当恰好存在于 `manualAddress` 时才得以保留。回退 Wi-Fi 只能依赖后台 mDNS 重新发现（`PcListPageV2` 打开列表页时 `startBackgroundScan`）或用户手动重填；mDNS 被路由器多播过滤时无法自愈。

## 2. 与 issue #175 提案的关键差异

提案方向正确，本设计保留其「地址隔离」核心，但在三个点上按本仓库的网络模型调整：

| 议题 | #175 提案 | 本设计 | 理由 |
| --- | --- | --- | --- |
| `usbAddress` 的语义 | 持久化字段，`selectBestAddress` 在链路在线时**优先返回它** | 同样是持久化字段，但只是「已通过身份验证的 USB 地址缓存」：**仅链路在线时作为轮询候选参与竞速**，不进入 `selectBestAddress` 回退链 | 仓库地址选择契约（`docs/NETWORK_MODEL.md`）的核心不变量是「已验证可达 > 未验证」。仅凭"链路在线"就优先返回 `usbAddress`，会在 PC 睡眠、该主机 USB 口不通等场景返回陈旧地址。字段本身仍然需要：关 tether 后活动地址会被 Wi-Fi 胜者覆盖，USB 地址必须有处保存，下次开 tether 才能自动重新参与竞速 |
| 隔离对象 | `address` / `localAddress` / `manualAddress` 都不写 | **只隔离 `localAddress`**。`address` 允许承载 USB 地址（它就是"最近验证的胜者"），`manualAddress` 本就不被合并写入 | `address` 承载 USB 后，关 tether 的回退由下一轮 5s 轮询竞速自动完成（USB 地址不再作为候选，Wi-Fi 的 `localAddress` 胜出），不需要"链路断开立即清空"的显式状态清理 |
| 子网来源 | 硬编码 bind `192.168.11.1`（作者自认需可配置） | 内置默认网段 + 设置页自定义网段 | 硬编码子网只在一台机型上验证过 |

优先级语义：`preferredAddress`（用户锁定）仍为最高，其次经竞速验证的 USB 活动地址，再其次其他 LAN。与提案未明确的顺序互补。

## 3. 模块设计

### 3.1 UsbTetherMonitor（`service/network/UsbTetherMonitor.ets`）

职责：判定本机是否持有 USB tether 链路；管理候选网段；发出链路边沿事件。

- **探测原理**：对每个候选网段 `G`，把 TCP socket `bind` 到 `G` 的首个主机地址（`192.168.11.0/24 → 192.168.11.1`）。bind 成功 ⇔ 该地址属于本机 ⇔ tether 网卡存在（Wi-Fi 场景下平板不是网关、不持有该地址，不会误报）。零网络副作用，失败立即返回。
- **候选网段**：内置默认 `192.168.11.0/24`（实测值）+ 设置页填写的自定义网段（Preferences 键 `settings_usb_tether_subnets`，JSON 字符串数组，上限 8 个，自定义的排在前面探测）。`normalizeUsbSubnet` 负责校验与规范化（IPv4 CIDR，前缀 8–30，主机位归零）。
- **触发时机**：`startPolling`；`netAvailable` / `netLost` 回调；用户手动刷新（同步等待）；手动添加 USB 网段地址之前（保证合并守卫能识别出 USB 传输）；设置页保存网段之后；低频复查（15 s，仅在「链路在线」或「有主机保存过 `usbAddress`」时启用，其余完全静默——tether 网卡变化不触发系统网络事件，开关共享网络只能靠轮询感知）。
- **并发**：探测进行中再次调用时排到其后执行，期间的多次调用合并为一次补测。`await probe()` 返回时一定已完成一轮开始于本次调用之后的探测——添加主机、手动刷新要在探测返回后立即按链路状态行事，不能拿到进行中那一轮的旧状态。
- **读取自定义网段**（`loadExtraSubnets`）：用 `PreferencesUtil.getStrict` 读取。`get` 会把读取失败吞成默认值，失败的那一次会被当成「没有自定义网段」缓存到重启；`getStrict` 读取失败时上抛，这一轮不标记为已加载，由下一次探测重试。等待期间设置页写入了新列表，或者备份恢复 / 还原默认设置重置了列表（代次递增），迟到的旧读取不覆盖。
- **候选没读全时不更新链路状态**：`loadExtraSubnets` 向 `probeOnce` 报告内存中的列表能否当作完整候选。读取失败，或读取被备份恢复作废、重置后的列表还没读回来时，内存里只剩内置网段，只凭它探测会把自定义网段上的链路误判成离线（并触发一次下线边沿、让主机回退 Wi-Fi）。这样的探测轮次直接跳过状态更新，沿用上一次的链路状态，下一次探测重试读取；链路在线或有主机保存过 `usbAddress` 时复查定时器会带来下一次探测，其余情况与链路探测本身的触发时机一致。
- **状态**：`{ online, subnet }`；首次探测无论结果都记一行日志（`USB 共享网络链路在线/离线`），之后只在变化时记录并回调一次，由 ComputerManager 触发主机发现与重新轮询。

### 3.2 UsbHostScanner（`service/network/UsbHostScanner.ets`）

链路网段内的主机发现。mDNS 在 tether 链路上不可用，改为 TCP 逐个连接 Sunshine 端口探测。

- **扫描范围**（`listUsbScanTargets`）：网段内 `.2` 到广播地址之前，跳过网络地址与网关（平板自身）。前缀短于 /24 的网段主机过多，只扫网关所在的 /24——tether 的 DHCP 地址与网关同段。/24 共 253 个目标。
- **调度**（`scanTargets`，探针可注入）：并发 32，单连接超时 400 ms，整轮总超时 4 s（兜住个别连接不遵守超时的情况；超时后不再发起新探测）。结果保持地址升序，与完成先后无关。最坏约 8 轮 × 400 ms ≈ 3.2 s。
- **探针端口**：Sunshine 默认 HTTPS 端口 47984。自定义了端口偏移的主机扫不到，需手动添加其 USB 地址（添加后同样自动切换）。
- **触发**：链路上线的边沿；进入轮询时链路已在线（没有状态变化边沿，补做一次；探测返回时已经离开列表页则不做）；用户手动刷新。不做后台周期扫描。没有任何已保存的主机时不扫描（发现只匹配已保存的主机，扫描无从匹配）。
- **并发合并**：进行中的发现共用同一个 Promise，多个触发点同时到来只扫描一次。
- **扫描期间链路换网段**：扫描（含识别）最长约 4 s，期间链路掉线后在另一个网段上线、或快速开关共享网络时，边沿触发的发现会并入进行中的这一次，而边沿不会再来。每次链路边沿让代次（`usbLinkEpoch`）递增；一轮扫描结束后若链路仍在线且代次变了，就按当前网段再扫一遍（`scanAcrossLinkChanges`），直到扫的是链路当前所在的网段。

### 3.3 ComputerManager / ComputerNetworkPolicy

**合并守卫**（正确性核心，`ComputerNetworkPolicy.mergeLocalAddress`）：

```ts
const usbTransport = this.isUsbTransportOf(target, address);
if (usbTransport) {
  target.usbAddress = parseAddressAndPort(address).host;   // 缓存，供下次链路在线时竞速
}
target.localAddress = mergeLocalAddress(target.localAddress, info.localAddress, address, usbTransport);
// USB 传输 → localAddress 保持原值；否则维持历史行为（服务器自报值覆盖 + 127.x 过滤/清理）
```

`isUsbTransportOf` = 在线 USB 链路上的地址（`isUsbTransport`：链路在线**且**地址落在在线网段内），**或**该主机缓存过的 `usbAddress`。后者覆盖链路状态还没感知到开关的情况：链路刚恢复而 15 s 复查尚未发现——同一个地址上的响应仍然来自 PC 的 USB 网卡，自报的 `LocalIP` 不是 Wi-Fi 地址。`mergeDiscoveredInfo` 写 `localAddress` 之前做同样的判断。手动添加走的是带重试的请求，是否经 USB 链路以**发请求时**为准（`usbTransportAtRequest`）：已保存主机的 USB 地址尚未缓存时，链路在等待期间下线会让合并时刻的判定失准。

**链路下线后到达的旧轮询结果不写入**（`updateComputerFromPoll`）：竞速按开始时的链路快照分层。下线边沿之前发出的那一轮若在边沿之后才返回 USB 结果，写入会把活动地址改回已经不可达的 USB 地址，直到下一轮轮询才恢复。下线边沿本身已经触发了新一轮轮询，所以「竞速开始时在 USB 链路上、写入时链路已经不在」的结果直接丢弃；链路没有变化时，正常的 USB 胜出照常写入。

经 USB 地址手动添加一台已保存的主机时，合并守卫同样生效，`localAddress` 保持为原 Wi-Fi 地址。经 USB 地址添加一台全新的主机时没有 Wi-Fi 地址可保留：`usbAddress` 被缓存，`localAddress` 按惯例以该地址兜底（持久化加载对空的 `localAddress` 也是这样回填），之后 mDNS 发现到它的 Wi-Fi 地址才改写。

**mDNS 路径不产出 USB 地址，但不能让它改写 USB 活动地址**：tether 网段无 mDNS 响应（issue 实测），`verifyOrPollComputer` / `addComputerInternal` 收到的始终是 Wi-Fi 等局域网地址。这两条路径按「单地址成功」合并，会把 `address` 改写成该局域网地址；而后台 mDNS 扫描每次进入列表页都会重新启动并重新上报每台主机，USB 活动地址就会被挤回 Wi-Fi，直到下一轮轮询才切回（卡片标记随之闪一下）。因此 USB 链路在线且主机保存过 `usbAddress` 时（`isUsbRaceActive`）：

- mDNS 验证不再做单地址请求，直接走 `pollComputer` 全地址竞速（USB 与局域网地址谁胜出由竞速决定，与轮询一致）；
- mDNS 带回新地址、合并进已有条目之后，补一次竞速轮询。

链路离线或主机没有 USB 地址时，两条路径保持原行为（包括验证失败回退轮询）。

**主机发现**（`discoverUsbHosts`）：扫描命中的地址逐个走 HTTP `getServerInfo`（不带客户端证书，走默认 HTTP 端口 47989——已配对的 Sunshine 在该端口同样响应 `serverinfo`，应用解析 HTTPS 端口时也依赖这一点；发现只需要主机 UUID，不需要配对状态），按返回的 UUID 匹配**已保存**的主机，写入其 `usbAddress` 并持久化；未保存的主机只记日志、不自动添加。识别是逐个等待的，期间备份恢复可能整表替换主机列表：循环里只记下认出的主机（UUID 与地址），循环结束后再从当时的主机列表里按 UUID 取出对象、同步写入并保存——写进被换掉的旧对象的地址不会保存。恢复后的列表里已经没有的主机不计入 `matched`。发现结束时若链路仍在线且仍在列表页则立即轮询，让 USB 地址以层级 0 胜出；手动刷新接着等这次轮询返回，不再另起一轮（否则每个候选地址会被请求两次）。主机身份始终由 UUID 校验，网段内其他设备不会被误认。

**候选收集**（`collectKnownAddresses` 的 `includeUsb` 选项）：仅链路在线时把 `usbAddress` 加入轮询候选；离线时该地址必然不可达，不作为候选，避免每次轮询多等一个超时。

**竞速层级**（`raceForFirstSuccess`，`classifyPollAddressTier` / `isHigherPollTier`）：

| 层级 | 地址 | 行为 |
| --- | --- | --- |
| 0 | 在线 USB 链路上的地址 | 成功即立即胜出 |
| 1 | LAN 地址 | 无结果未出的 USB 候选时立即胜出；否则沿用 `LAN_WAIT_MS`（300 ms）等 USB；USB 候选一旦失败立即释放暂存的 LAN 结果 |
| 2 | 域名 / 公网 | 暂存，等待更高层级 |

暂存的始终是「已成功结果中层级最高的一个」。链路离线时没有层级 0，候选集合与竞速规则与改动前完全一致。

`usbAddress` 写入后链路离线时，它作为候选被移除；但上一次胜出的 USB 地址仍留在 `address` 中，会再被轮询一次（`address` 本来就是固定候选），失败后由局域网地址胜出并覆盖。

### 3.4 UI

- **主机卡片**（`ComputerCard`）：主机在线、活动地址等于其 `usbAddress`，且用户没有把连接锁定到其他地址时（`isUsbActiveConnection`），显示 USB 活动地址并带 `USB` 边框标记；否则保持原规则（优先手动地址，其次轮询活跃地址）。手动地址可能是 Wi-Fi 地址，与实际链路不符，所以 USB 时不沿用它。锁定地址会跳过竞速直接作为串流目标，锁定 Wi-Fi 地址时即使轮询由 USB 胜出，实际串流也不走 USB，此时不显示标记。判定只读取视图模型字段（`isOnline` / `usbAddress` / `address` / `preferredAddress`）且先读完再比较：ArkUI 按渲染时实际读取的属性建立依赖，若在判定里按某一条件提前短路，链路上线前渲染的卡片在活动地址切到 USB 后不会刷新（模拟器上复现并修正）。
- **网络测试**（`PcListActions.testNetwork`）：链路在线时一并测试主机的 USB 地址；主机的 USB 地址以及链路在线时网段内的地址标注 `USB (x.x.x.x)`（链路离线时网段内的地址只是普通局域网地址——家用 Wi-Fi 可能与默认网段相同——不标注）；报告末尾显示「USB 共享网络: 在线 (网段)」。主机详情增加「USB 地址」一行。
- **手动刷新**（`PcListPageV2`）：链路在线时先扫描再轮询；提示语区分三种情况——链路离线（「刷新完成」）、在网段内认出已添加主机（「刷新完成，USB 链路上发现 N 台已添加的主机」。N 是认出的主机数：主机锁定了别的地址时实际连接并不走 USB，所以不说「已连接」）、链路在线但未发现主机（提示确认电脑已连接并运行 Sunshine，覆盖 APIPA、防火墙、端口偏移等场景；一台主机都没添加时不存在这种情况，只提示「刷新完成」）。
- **设置页**（「主机」分组 →「USB 共享网络网段」）：文本输入，多个网段用逗号分隔，留空恢复内置默认；无法识别的片段以 Toast 回显。备份与恢复沿用 Preferences 全量备份，无需额外处理；导入备份与还原默认设置之后都会让 `UsbTetherMonitor` 重读内存中的列表。这一项用 `getStrict` 读取并单独处理失败，其余设置项照常加载：读取失败时输入框里的值不可信（一保存就会覆盖已存的网段），所以副标题改为「读取失败，点按重试」，点按先重读，读不到就不打开输入框；输入框打开之后如果设置被重新加载且读取失败，保存也会被拒绝。

### 3.5 持久化

- `ComputerInfo.usbAddress?: string`（可选）：`ComputerPersistence.SavedComputerData`、`cloneComputer`、`ComputerInfoBuilder`、`ObservableComputer` 同步透传，旧数据无该字段时按空处理。
- `SettingsKeys.USB_TETHER_SUBNETS`（`settings_usb_tether_subnets`）：自定义候选网段列表。随 Preferences 全量备份；导入备份后、还原默认设置后 `UsbTetherMonitor.reloadExtraSubnets` 都会重读内存中的列表并重新探测（否则缓存的旧列表会沿用到重启）。

## 4. 数据流示例

```
开 tether（主机此前已通过 Wi-Fi 添加，无需任何手动操作）
  → 复查/刷新探测到 Online → 扫描网段 → 命中 192.168.11.3
  → getServerInfo 的 UUID 匹配已保存主机 → usbAddress = 192.168.11.3
  → 立即轮询：USB 以层级 0 胜出 → address = 192.168.11.3（localAddress 仍是 Wi-Fi IP）
  → 卡片显示「USB 192.168.11.3」，串流走 USB

关 tether
  → 复查探测到 Offline → 立即重新轮询
  → usbAddress 不再作为候选 → Wi-Fi localAddress 胜出 → address 回 Wi-Fi（≤ 一个 5s 轮询周期）
  → usbAddress 保留在持久化数据中

再次开 tether
  → 探测到 Online → 扫描（顺带校正 DHCP 变化）→ USB 胜出，无需任何手动操作

PC 睡眠 + tether 开
  → USB 候选失败 → 立即回落 LAN；两条路都不通则 OFFLINE（正常），无地址污染

USB 在线时再次进入列表页（后台 mDNS 扫描重启并重新上报主机）
  → mDNS 验证改走全地址竞速 → USB 仍以层级 0 胜出 → 活动地址保持 USB，不闪回 Wi-Fi
```

## 5. 不变量（已写入 docs/NETWORK_MODEL.md）

- 经主机 USB 地址得到的 serverinfo（在线链路上的地址，或该主机缓存的 `usbAddress`）不得改写 `localAddress`，不论响应到达时链路是否仍然在线；Wi-Fi LAN 地址必须始终保留为回退依据。
- `usbAddress` 只有在链路在线时才是轮询候选；「链路在线」本身不构成连接目标的选择依据，连接目标始终是竞速验证过的 `address`。
- `preferredAddress`（用户锁定）优先级不变；串流不走 USB 时（锁定了其他地址）卡片不显示 USB 标记。
- mDNS 只负责带回局域网地址，不决定 USB 与局域网地址谁是活动地址：USB 链路在线且主机保存过 `usbAddress` 时，mDNS 验证与 mDNS 地址合并都改由全地址竞速确定活动地址。
- 链路离线时轮询行为与改动前完全一致（候选集合、竞速规则均不变）。
- 只有 UUID 与已保存主机匹配的扫描结果才会写入 `usbAddress`；陌生主机不会被自动添加。
- 链路发生边沿之后才返回、写入时已经不在链路上的 USB 轮询结果不得改写活动地址（边沿本身已经触发了新一轮轮询）；链路没有变化时，正常的 USB 胜出照常写入。
- 链路稳定在某个网段上时，这个网段一定会被扫描一次——边沿落在扫描窗口内也不漏。
- 自定义网段没有读取成功时（读取失败，或读取被备份恢复作废且尚未重读），不用只剩内置网段的候选列表更新链路状态。
- USB 网段扫描认出的地址写入发现结束时的主机列表；被备份恢复移除的主机不算「已添加的主机」。

## 6. 测试

**应用内自测**（`NetworkErrorClassifierSelfCheck.runUsbTetherCases`，启动期自检，纯函数）

- `isAddressInSubnet`：/24、/30、非 8 位对齐的 /26、缺前缀、前缀越界、IPv6、非法八位组、主机名。
- `normalizeUsbSubnet`：规范化、主机位归零、/8 下界、/32 与 /4 拒绝、格式非法。
- `getUsbSubnetGateway`、`isUsbLinkAddress`（含内嵌端口、链路离线）。
- `mergeLocalAddress`：USB 传输保持原值（含空值）；非 USB 传输三种历史行为逐例不变。
- `classifyPollAddressTier`、`isHigherPollTier`。
- `collectKnownAddresses`：默认不含 `usbAddress`，`includeUsb` 时包含。
- `listUsbScanTargets`：/24 范围与数量、/25 不越界、/22 与 /16 限定网关 /24、/30 单目标、主机位规范化、非法子网。
- `parseUsbSubnetList` / `parseStoredUsbSubnets`：中英文分隔符、重复合并、非法片段回显、损坏数据兜底。
- `isUsbActiveConnection`：USB 活动、主机离线、局域网胜出、没有 USB 地址、锁定 USB 地址（带端口）、锁定其他地址。

**Node 测试**（`scripts/test-usb-tether.cjs`，随 `npm run check` 运行）

用仓库的 `loadArkTsModule` 加载真实的 `ComputerManager`、`UsbTetherMonitor`、`UsbHostScanner`、`PreferencesUtil`、策略与模型模块，socket、HTTP 与底层 preferences 存储换成可控的桩，定时器由测试显式触发（竞速里的 300 ms 等待与扫描总超时不依赖真实时间）。共 34 个用例：

- 链路探测：只有本机持有网关地址时才在线、只在状态变化时回调；自定义网段的校验、持久化、保存后立即探测、备份恢复后重读；探测进行中的调用排到其后、`await` 到的是自己那一轮的结果；底层读取连续失败两轮、第三轮成功时每轮探测都重试，不缓存空列表；保存与首次读取交错时迟到的旧读取不覆盖新列表；恢复前发起的读取不覆盖恢复后的列表；恢复后重读失败、或读取被另一次恢复作废时，不用不完整的候选更新链路状态；`PreferencesUtil.get` 与 `getStrict` 读取结果一致，只在读取失败时不同。
- 扫描调度：并发上限 32、结果保持地址顺序、总超时后带着已有命中返回且不再发起新探测、探针抛异常按未命中、空目标、`scan(subnet)` 覆盖 /24 且跳过网络地址与网关。
- 发现 → 竞速 → 合并守卫（完整走 `ComputerManager`）：按 UUID 匹配已保存主机并只识别 TCP 命中、陌生主机不添加；LAN 先应答时 USB 仍胜出且立即释放暂存结果；USB 拒绝时同一轮内回到 LAN；USB 不应答时等满等待时间后 LAN 胜出；链路离线时候选与未用过 USB 的主机完全一致；链路边沿立即切换活动地址。
- mDNS 路径：USB 在线时重新发现不改写活动地址，新地址合并进已有条目后补竞速；链路离线时单地址验证与失败回退轮询不变。
- 无 USB 时的历史行为：域名先应答时等待 LAN，LAN 不应答时到期使用域名结果。
- 合并守卫的边界与旧轮询结果：手动添加 USB 地址时链路在响应之前下线、链路状态滞后时经缓存的 USB 地址得到响应、mDNS 带回主机的 USB 地址，都不写 `localAddress`；只经 USB 地址添加的主机由后续 mDNS 补上 Wi-Fi 地址，关闭共享网络后回退到它；下线之前发出、下线之后才返回的 USB 轮询结果被丢弃，不挤掉局域网胜者。
- 发现与备份恢复并发：识别期间备份恢复整表替换主机列表时，恢复之前认出的地址不丢，恢复之后已不存在的主机不计入发现数。
- 复查定时器只在 USB 相关时运行；锁定其他地址时不算 USB 连接；没有已保存主机时不扫描、扫描失败不阻塞后续发现；离开列表页后才返回的入口探测不触发扫描；手动刷新只轮询一次；扫描期间链路换网段时新网段也会被扫描。

开发过程中另有一个把源码转成可跑脚本的临时测试台，抓到过两个真 bug（`normalizeUsbSubnet` 未清 8 位对齐前缀的主机位；LAN 先成功后 USB 候选失败时 LAN 被扣到 300 ms 定时器），均已修复并由上面的用例覆盖。

实现完成后做了一轮独立评审，按评审意见修正了五处，每处都有用例把守（撤掉修正对应用例即失败）：

- 探测进行中时 `await probe()` 立即返回，调用方拿到的是进行中那一轮之前的旧状态（添加 USB 网段地址时合并守卫可能误判、手动刷新可能跳过扫描）→ 改为排到其后。
- 进入列表页发起的探测在离开页面后才返回时仍会触发一次网段扫描 → 以仍在轮询为前提。
- 合并守卫按合并时刻的链路状态判定，USB 响应晚于链路下线到达时会把 PC 的 USB 地址写进 `localAddress`，而此时 Wi-Fi 地址已不在任何字段里，只能等 mDNS 重新发现才恢复 → 改为同时认该主机缓存的 `usbAddress`；`mergeDiscoveredInfo` 补上同样的判断。
- 只经 USB 地址添加的新主机 `localAddress` 留空，但持久化加载时会用 `address` 回填，重启前后不一致 → 统一为按惯例兜底。
- 读取自定义网段失败后不再重试（缺失到重启），且保存网段与首次读取交错时迟到的旧读取会覆盖新列表 → 失败由下一次探测重试，迟到读取不覆盖。

评审指出但未改的两点：轮询结果之间极窄的交错（没有 USB 候选的旧一轮晚于 USB 胜者返回时，活动地址会被写回 Wi-Fi 至多一个轮询周期，下一轮自愈；反方向——下线之后才返回的 USB 结果——在 PR 提交后已修正，见下方自动评审修正清单的第 4 条）；平板自己开热点且网段恰为候选网段时会误判链路在线（见 §8，需真机确认）。

PR 提交后 CodeRabbit 的自动评审又指出 8 处，均已修正；除页面代码那一处外都有用例把守：

- 手动添加 USB 地址时链路在响应之前下线，合并守卫按合并时刻判定会把 PC 的 USB 地址写进 `localAddress` → 手动添加以发请求时的判定为准（`usbTransportAtRequest`）。
- 手动刷新在链路在线时把全部主机轮询了两遍（发现结束后一次、刷新自身一次）→ 刷新等发现结束时发起的那次轮询返回。
- 扫描期间链路换了网段，新网段不会被扫描，直到下一次边沿、手动刷新或重新进入页面 → 按链路代次补扫。
- 链路下线后到达的旧 USB 轮询结果会把活动地址改回不可达的 USB 地址，直到下一轮轮询 → 丢弃。
- `PreferencesUtil.get` 把读取失败吞成默认值，「失败后重试」实际上不会发生 → 改用 `getStrict`。
- 备份恢复前发起的读取在恢复后才返回，会把旧列表写回 → 读取结果按代次写回。
- 还原默认设置只清空了存储，探测器内存里的自定义网段沿用到重启 → 还原后同样重读（页面代码，靠构建与模拟器确认）。
- 刷新提示「USB 链路已连接 N 台主机」把锁定了 Wi-Fi 的主机也算了进去 → 改为「USB 链路上发现 N 台已添加的主机」。

CodeRabbit 对上述修正的复审又指出 3 处（均为 Minor），已修正，都有用例把守：

- 读取自定义网段失败、或读取被备份恢复作废的那一轮探测，仍会用只剩内置网段的候选更新链路状态，把自定义网段上的链路误判为离线 → `loadExtraSubnets` 报告候选是否可用，不可用时这一轮不更新链路状态。
- USB 发现与备份恢复并发时，写进被替换的旧主机对象的地址会丢失，但仍计入 `matched`，刷新提示可能多报 → 识别循环只收集结果，结束后写入当时的主机列表。
- 设置页读取 USB 网段失败时吞掉错误，输入框显示为空，一保存就覆盖已存的网段 → 改用 `getStrict`，失败时该项改为点按重试（页面代码，没有 Node 用例；用临时注入读取失败的构建在模拟器上确认）。

同一轮的 3 条 Nitpick 也已处理：`get` 与 `getStrict` 共用一份读取实现（`get` 的行为不变）；读取失败的用例改为连续失败两轮、第三轮成功；本文一处「见下」改为指向具体条目。另外补上了上一轮漏掉的一条 ArkTS 警告（`getStrict` 里 `prefs.get` 没有被 try-catch 包住）。

**模拟器验证**（HarmonyOS 6.1.1(24) x86_64 模拟器，最终构建）

模拟器没有 tether 网卡，按链路的判定原理模拟：把自定义网段设为回环网段 `127.0.0.0/30`（其网关 `127.0.0.1` 由 `lo` 持有，bind 探测因此报告在线）；「电脑 USB 侧」用 `hdc rport` 把客体的 47999 端口转回开发机上一个静态的假 Sunshine（按请求的 Host 头返回不同主机的 serverinfo，USB 侧自报的 LocalIP 是 `192.168.11.3`），Wi-Fi 侧是模拟器的宿主地址 `10.0.2.2:47999`。已确认：

- 启动自检 `usbTether self-check passed`；全程日志无 USB 相关告警或错误，构建无新增编译告警。
- 设置项「USB 共享网络网段」：默认副标题、输入对话框、无法识别的片段以 Toast 回显、保存值回显、清除后恢复默认。
- 链路探测：填入回环网段 → 日志 `USB 共享网络链路在线 (127.0.0.0/30)`；清除 → 离线。默认网段下冷启动只记一行离线日志，之后的 15 s 复查不再刷日志。
- 扫描：/30 网段 1 个目标；/24 网段 253 个地址、耗时 264–348 ms（回环地址立即拒绝，不代表真实链路上的连接超时）。
- 候选与竞速：链路在线时轮询候选为 `10.0.2.2, 127.0.0.1`，USB 胜出，卡片显示 `USB 127.0.0.1:47999`；USB 侧拒绝连接时同一轮内局域网立即胜出；USB 侧不应答时约 300 ms 后局域网胜出；USB 恢复后再次胜出。
- 回退：链路离线后 `usbAddress` 不再作为候选，局域网地址胜出，标记消失；重启应用后缓存的 `usbAddress` 自动重新参与竞速。
- 合并守卫：USB 胜出后 `localAddress` 仍是 Wi-Fi 地址（USB 侧自报的 `192.168.11.3` 没有被写入）；链路在线时手动添加已保存主机的 USB 地址，同样只合并进 `address` 与 `usbAddress`，详情里的「本地地址」仍是 Wi-Fi 地址。
- 锁定：在网络测试里锁定 Wi-Fi 地址后，轮询仍由 USB 胜出但卡片不再显示 USB 标记；解除锁定后标记恢复。
- 手动刷新与网络测试的提示文案：链路在线但未发现已添加的主机时给出检查 PC 侧的提示，没有任何已添加的主机时只提示「刷新完成」；网络测试末尾显示 `USB 共享网络: 在线 (网段)`。

以上各项在评审修正后的最终构建上重新确认了一遍。PR 自动评审修正后的构建上又确认了：自定义网段的严格读取在运行日志里不产生告警；链路在线时手动添加已保存主机的 USB 地址立即以 USB 胜出；手动刷新后只跟随一次轮询；还原默认设置后探测器立即按默认网段重新探测（日志 `USB 共享网络链路离线`），设置项副标题回到默认。

自动复审修正后的构建上，正常路径再次确认了一遍（设置项的读取与保存、手动添加 USB 地址后以 USB 胜出、手动刷新后只跟随一次轮询、还原默认设置后链路离线）。读取失败这条路径用一份**不提交的临时构建**确认（让前两次读取失败）：设置项副标题显示「读取失败，点按重试」，其余设置照常加载；点按只弹出「读取 USB 共享网络网段失败，请稍后重试」，不打开输入框；再点按一次、读取成功后输入框正常打开，副标题恢复。输入框打开之后设置被重新加载且读取失败时拒绝保存的那一处是防御性分支，模拟器上构造不出来，只做了代码审查。

关于上一段的告警：第二轮自动评审的修正（提交 7d9fec2）其实新带入了一条 ArkTS 警告——`getStrict` 里的 `prefs.get` 没有被 try-catch 包住（「Function may throw exceptions」），当时检查时漏掉了；这一轮已消除，本 PR 改动涉及的文件现在没有任何 ArkTS 警告。

模拟器验证发现并修正了一个问题：卡片原先通过 `ComputerManager` 读取链路状态并在判定里提前短路，链路离线时渲染的卡片在活动地址切到 USB 后不刷新；改为只读视图模型字段并先读完再比较（见 §3.4）。

模拟器上无法覆盖、需要真机确认：

- 扫描命中 → `getServerInfo` 识别 → 写入 `usbAddress` 的真实链路（客体无法在非网关的回环地址上监听，只有 Node 测试覆盖）。
- mDNS 重新发现路径（模拟器内收不到任何 mDNS 服务，只有 Node 测试覆盖）。
- 真实 tether 网卡上的 bind、连接超时耗时、`netLost` / `netAvailable` 是否触发、15 s 复查感知链路变化。
- 网络测试里 USB 地址的延迟行与 `USB (x.x.x.x)` 标签（模拟环境的 USB 地址是回环地址，被诊断原有的回环过滤排除）。
- 备份恢复与 USB 发现并发、读取自定义网段失败时探测器不更新链路状态（偏好读取失败在设备上构造不出来，只有 Node 测试覆盖）。

**真机清单（MatePad Pro 13.2 / API 26，待验证）**

1. 开 tether → 不做任何手动操作 → 刷新或等待一个复查周期 → 主机自动切到 USB 地址，卡片出现 USB 标记；Sunshine 会话来源 `::ffff:192.168.11.1`。
2. 关 tether → 回到 Wi-Fi 地址并保持在线。
3. 再次开 tether → 自动切回 USB 地址。
4. USB 在线时离开再回到列表页（例如进设置后返回）：卡片保持 USB 标记，不闪回 Wi-Fi 地址。
5. 网络测试中 Wi-Fi（局域网）地址字段全程未被 USB 地址覆盖，USB 地址带 `USB (...)` 标签与延迟。
6. 锁定 Wi-Fi 地址后开 tether → USB 不抢占实际串流链路，卡片不显示 USB 标记；解除锁定后恢复。
7. 从未使用过 USB 的设备：日志中无 USB 探测开销，原有发现/回退行为无变化。
8. 首次使用（没有任何主机保存过 USB 地址）：开启共享网络后回到列表页或点刷新，主机被自动识别；顺带确认系统里开关共享网络是否需要离开应用。
9. 设置页填入自定义网段、留空恢复默认的生效情况；导入备份后自定义网段是否立即生效。
10. 日志中「扫描 … 完成」行的耗时，以及 PC 侧安全软件是否对单端口扫描告警。
11. 待确认的系统行为：TCP bind 到 tether 网关地址（端口 0）在其他机型上的表现；`TCPConnectOptions.timeout` 是否被严格遵守；开关 tether 是否触发 `netLost` / `netAvailable`；链路在线但主机 USB 侧不应答时 USB 候选失败的耗时；已配对主机经 USB 侧的 HTTP `serverinfo` 能否返回 UUID（发现依赖它）。

## 7. 实施状态

两步均已实现：应用内自测、Node 测试（`npm run check`，34 个用例）、独立评审、两轮 PR 自动评审与模拟器验证通过，**待真机验证**（清单见 §6）。全部在 ArkTS entry 层，无 native 改动，与 USB 设备直通（#194，host 模式）代码路径不重叠。

| 文件 | 改动 |
| --- | --- |
| `service/network/ComputerNetworkPolicy.ets` | 子网匹配/规范化/网关推导、`isUsbLinkAddress`、`mergeLocalAddress`、轮询层级、`listUsbScanTargets`、`parseUsbSubnetList`、`parseStoredUsbSubnets`；`collectKnownAddresses` 增加 `includeUsb` |
| `service/network/UsbTetherMonitor.ets`（新） | 链路探测、候选网段与自定义网段持久化、低频复查、备份恢复 / 还原默认设置后重读网段、候选没读全时不更新链路状态 |
| `service/network/UsbHostScanner.ets`（新） | 网段扫描调度与 TCP 探针 |
| `service/ComputerManager.ets` | 合并守卫与 `usbAddress` 缓存、候选收集、竞速层级、主机发现与触发点（识别结果在循环结束后写入当时的主机列表）、丢弃链路下线后的旧轮询结果、mDNS 路径在 USB 在线时改走竞速、对外暴露链路状态 |
| `model/ComputerInfo.ets`、`service/ComputerPersistence.ets`、`viewmodel/ComputerViewModel.ets` | `usbAddress` 字段透传与持久化；`isUsbActiveConnection` |
| `service/SettingsService.ets`、`service/SettingsBackupService.ets` | `SettingsKeys.USB_TETHER_SUBNETS`；导入备份后重读 USB 网段 |
| `components/ComputerCard.ets` | USB 标记与 USB 活动地址显示 |
| `viewmodel/PcListActions.ets` | 诊断中的 USB 地址、标签与链路状态 |
| `pages/PcListPageV2.ets` | 手动刷新接入 USB 发现与提示 |
| `pages/SettingsPageV2.ets` | 「USB 共享网络网段」设置项（读取失败时点按重试）；还原默认设置后重读 USB 网段 |
| `utils/PreferencesUtil.ets` | `getStrict`：读取失败时上抛而不是返回默认值；与 `get` 共用读取实现 |
| `utils/NetworkErrorClassifierSelfCheck.ets` | `usbTether` 自测组 |
| `scripts/test-usb-tether.cjs`（新）、`package.json` | Node 测试，接入 `npm run check` |

## 8. 风险与开放问题

- **网段撞车**：仅当 tether 与 Wi-Fi 同时处于同一网段时才可能混淆（平板在 Wi-Fi 上不会持有网段首个主机地址，bind 不会因 Wi-Fi 误报 Online）。Online 门控 + UUID 校验已缓解，残余风险接受并记录。例外是平板自己开热点：平板是热点网段的网关，若热点网段恰为候选网段（默认 `192.168.11.0/24` 或用户填写的自定义网段），会被判为链路在线。此时缓存的「USB 地址」其实是 PC 在热点上的 Wi-Fi 地址，连接照常可用，只是卡片与网络测试会多出 USB 标注；热点网段的默认取值待真机确认。
- **bind 与连接超时的机型差异**：候选网段可配置兜底；其他机型需真机验证。
- **`netLost` 立即全 OFFLINE 的现有行为**在 tether 切换时是否触发需真机确认；如触发，依赖既有 `netAvailable` 恢复路径。
- **手动添加会覆盖 `manualAddress`**：对已有主机手动添加 USB 地址时，既有逻辑会把 `manualAddress` 改成 USB 地址（与添加任何其他地址的行为一致）。Wi-Fi 地址仍在 `localAddress` 中，回退不受影响。
- **端口偏移的主机扫不到**：只探测默认端口。手动添加一次 USB 地址后同样自动切换。
- **首次开启共享网络的发现时机**：没有任何主机保存过 USB 地址时低频复查不运行（不为用不到该功能的用户常驻探测）。首次开启共享网络后，要等回到列表页（重新进入时会探测并扫描）或点刷新才会发现主机；之后由 15 s 复查自动感知开关。若开关操作不必离开应用，且系统也不发网络事件，这一台主机就需要手动刷新一次。
- **扫描噪音**：/24 扫描在链路边沿、链路在线时进入列表页、手动刷新时触发。单端口、单轮，一般不会触发 PC 侧安全软件；如有告警，属预期行为。
- **串流中关 tether**：流会中断，走既有错误恢复；链路内切换（USB↔Wi-Fi 无缝漫游）不在本设计范围。
