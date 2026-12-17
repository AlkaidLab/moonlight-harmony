# Moonlight Harmony 网络模型

本模型把“主机是否可达”和“用户实际选择哪条链路连接”拆成两个平面。电脑卡片状态表示任一已知地址能否通过主机身份验证；应用列表、配对和串流则始终遵循用户锁定地址或最近一次轮询胜出的活动地址。

```mermaid
flowchart TD
  subgraph Sources[地址来源]
    MDNS[mDNS 局域网地址]
    MANUAL[手动地址 / DDNS]
    REMOTE[远程 IPv4 / 隧道地址]
    IPV6[IPv6 地址]
    ACTIVE[最近轮询胜出的活动地址]
    PREFERRED[用户锁定地址]
    USB[USB 共享网络地址<br/>仅链路在线时参与轮询]
  end

  subgraph Availability[可用性平面：ComputerManager]
    COLLECT[收集并去重所有已知地址]
    POLL[并行 serverinfo 轮询<br/>USB 链路地址 &gt; LAN 优先]
    IDENTITY{返回 UUID 是否匹配}
    TEMP{是否 discovered-* 临时条目}
    RECONCILE[归一为真实 UUID]
    REJECT[拒绝错误主机候选]
    MERGE[合并 ServerInfo<br/>活动地址 / 端口 / 游戏状态<br/>USB 传输不改写局域网地址]
    ONLINE[任一地址成功 → ONLINE]
    OFFLINE[连续失败达到阈值 → OFFLINE]
  end

  subgraph Connection[连接平面：应用列表 / 配对 / 串流]
    SELECT{是否锁定地址}
    USE_PREFERRED[使用 preferredAddress]
    USE_ACTIVE[使用 address（activeAddress）<br/>否则按固定回退链选择]
    PORT{HTTP 端口是否与活动地址一致}
    REUSE[复用缓存 HTTPS 端口]
    DISCOVER_PORT[重新探测 / 推算 HTTPS 端口]
    AUTH[HTTPS + 客户端证书]
  end

  subgraph Diagnostic[网络诊断：只读]
    BASE[逐地址 HTTP serverinfo<br/>基础可达性与延迟]
    ACTUAL[仅对实际连接地址验证 applist]
    REPORT[分别报告<br/>基础网络 / 锁定地址 / 认证链路]
    PIN[用户可明确锁定或解除地址]
  end

  MDNS --> COLLECT
  MANUAL --> COLLECT
  REMOTE --> COLLECT
  IPV6 --> COLLECT
  ACTIVE --> COLLECT
  USB --> COLLECT
  COLLECT --> POLL --> IDENTITY
  IDENTITY -->|匹配| MERGE
  IDENTITY -->|不匹配| TEMP
  TEMP -->|是| RECONCILE --> MERGE
  TEMP -->|否| REJECT
  MERGE --> ONLINE
  POLL -->|全部失败| OFFLINE

  PREFERRED --> SELECT
  ACTIVE --> SELECT
  SELECT -->|是| USE_PREFERRED
  SELECT -->|否| USE_ACTIVE
  USE_PREFERRED --> PORT
  USE_ACTIVE --> PORT
  PORT -->|一致| REUSE --> AUTH
  PORT -->|不同| DISCOVER_PORT --> AUTH

  MDNS --> BASE
  MANUAL --> BASE
  REMOTE --> BASE
  IPV6 --> BASE
  BASE --> ACTUAL --> REPORT --> PIN
  PIN --> PREFERRED
```

## 连接地址选择契约

`selectBestAddress` 是应用列表、配对和串流的连接目标选择入口，顺序固定为：

0. `directAddress`：异地直连激活时的回环端点（如 `127.0.0.3:47989`）。
   只存在于进程内，由 `EasyTierDirectService` 在 EasyTier 实例运行且主机证书验证
   通过后写入；不参与轮询，也不写入持久化。
1. `preferredAddress`：用户锁定地址。
2. `address`：最近一次状态轮询胜出的活动地址。
3. `manualAddress`：用户手动输入的地址或域名。
4. LAN IPv4：`localAddress` 中的局域网 IPv4。
5. LAN IPv6：`ipv6Address` 中的局域网 IPv6。
6. 非 LAN `localAddress`。
7. 全局 `ipv6Address`。
8. `remoteAddress`。

只要 `directAddress` 存在，应用列表、配对和串流就始终走这条已验证的 P2P 路径；直连释放后恢复上述回退链。只要 `preferredAddress` 存在（且没有直连），它就始终是实际认证和串流目标。锁定地址不可达时不会改用备用地址完成 `applist` 或串流认证；备用地址仍可参与状态轮询和只读网络诊断，以便分别报告“主机可达”和“锁定链路不可用”。

直连激活期间，局域网轮询失败不会把条目标记为 OFFLINE；实际可达性由 EasyTier 路由与回环 HTTPS 证书探测维护。

`NvHttp.fromAddress` 只负责为已经选定的目标构造客户端，并根据目标与活动地址的 HTTP 端口是否一致决定能否复用缓存 HTTPS 端口；它不执行地址回退。`ConnectionPathService.pickTargetAddress` 只在目标主机完成 DNS 解析后选择与 LAN/WAN 路径分类匹配的解析结果，也不属于上述主机地址回退链。

`usbAddress`（主机在 USB 共享网络网段上的地址）不在上述选择链中。它由手动添加或 USB 网段扫描（`UsbHostScanner`，仅接受 UUID 与已保存主机匹配的结果）写入，只在 USB 链路在线时作为轮询候选参与竞速，并以最高层级胜出成为 `address`；链路离线后下一轮轮询由局域网地址重新胜出。详见 `USB_TETHER_STREAMING_DESIGN.md`。

## 不变量

- 网络诊断不修改电脑的在线状态、活动地址、游戏状态或缓存端口。
- 锁定地址只决定实际控制连接，不缩小电脑状态轮询的地址集合。
- 已有真实 UUID 的电脑不会因为某个地址返回其他 UUID 而被重命名或合并。
- 缺少 UUID 的响应和已删除条目返回的陈旧轮询结果不会进入合并路径。
- 只有 `discovered-*` 临时条目可以在首次验证后归一为服务器返回的真实 UUID。
- 缓存 HTTPS 端口仅在目标 HTTP 端口与活动地址端口一致时复用，保持与 Sunshine 端口偏移及 Android Moonlight 一致。
- 经电脑 USB 地址（在线 USB 链路上的地址，或该电脑已缓存的 `usbAddress`）取得的 serverinfo 不改写 `localAddress`，不论响应到达时链路是否仍在线；服务器自报的 USB 网卡地址只缓存到 `usbAddress`。手动添加 IPv4 地址前必须读全自定义网段，读取失败时提示重试，不更新主机。
- `usbAddress` 只在 USB 链路在线时进入轮询候选；链路离线时候选集合与竞速规则与不含 USB 地址时完全一致。
- 竞速开始之后链路发生过边沿（上线、下线或换网段）的轮询结果不写入（成功的应答和失败的计数都算），不论是 USB 地址还是局域网地址的结果，也不论写入时链路是离线，还是已在同一网段重新上线：边沿本身已经触发了新一轮轮询。这条只在列表页轮询进行中成立：不在列表页时边沿不算新一轮，离开页面前发出的结果照常写入；重新进入列表页时，上一轮还没返回的结果作废。列表页轮询进行中的边沿同时清空失败计数：离线只由同一条链路状态下的连续失败累计出来。
- 一轮 USB 主机发现，从开始到提交之间链路发生过边沿（上线、下线或换网段）的，不写入任何结果，不论边沿发生在列表页轮询期间还是离开列表页之后，也不论链路最后是否回到了开始时的网段：发现轮记下开始时 `ComputerManager` 的代次和链路的边沿计数，提交前两者都没变才写入。提交之后等保存落盘的那段时间同理：保存返回时两者变过的，返回值不报这一轮的命中数（已写入的地址保留）。列表页轮询进行中且链路仍在线时按当前网段重扫；不在列表页时等下次进入列表页重扫。
- 导入备份替换主机表期间不保存主机表，换表开始前先等已经在写入的保存落盘；替换失败后照常保存。重叠的导入按开始先后依次换表；不保存从导入一调用起算，到排队的换表全部结束才恢复。
- 自定义网段的新列表写入存储成功才被采用；探测开始之后配置变过（设置页保存、导入备份、还原默认设置）的那一轮不发布链路结果。设置页保存与导入备份、还原默认设置对网段的写入共用同一条串行队列：恢复值排在已在写入的保存之后落盘，延迟的旧保存盖不掉它；恢复一开始就换配置代次，在途的保存不采用自己写的列表，等接管的写入落盘后重读，返回实际生效的列表。清空或整份替换偏好与恢复网段共用一个队列步骤：之前的保存先落盘，之后提交的保存等替换结束再写。设置页保存一调用就排进队列，「等首次读取」也在队列里：先调用的保存先落盘，其后到来的恢复排在它后面。导入备份、还原默认设置的恢复值为空时不写入（偏好已清空，键不在就是默认网段），只作废内存里的列表；恢复流程等到没有在途写入之后再作废一次并重新探测，等待期间开始的读取不写回。
- 自定义网段没有读取成功时（读取失败，或读取被备份恢复作废且尚未重读），不用只剩内置网段的候选列表更新 USB 链路状态。
- USB 链路在线本身不构成连接目标的选择依据：连接目标始终是用户锁定地址或竞速验证过的活动地址。
- mDNS 只带回局域网地址，不决定 USB 与局域网地址谁是活动地址：USB 链路在线且电脑保存过 `usbAddress` 时，mDNS 验证与 mDNS 地址合并都改由全地址竞速确定活动地址，单地址合并不得把 USB 活动地址挤回局域网地址。从尚未记录的局域网地址重新认出电脑（mDNS 或手动添加）、或手动添加它的域名、公网地址时同理：合并不改活动地址，刚应答的局域网 IPv4 地址记为回退地址——只限局域网 IPv4，域名、公网地址、回环地址不写进 `localAddress`（它们在 `manualAddress` 里参加竞速），否则 Wi-Fi 回退地址被盖掉，关闭共享网络后回不去。活动地址等竞速选出胜者再改。以 mDNS 验证的应答返回时为准：验证在途时 USB 上线的，迟到的单地址应答同样不直接合并。
