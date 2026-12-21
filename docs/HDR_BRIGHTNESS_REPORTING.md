# HDR 亮度上报契约(客户端 → Sunshine)

## 何时上报

设置在下次连接生效，启动（`/launch`）和恢复（`/resume`）使用相同规则。

| 会话 | 亮度参数 |
|---|---|
| SDR 或已降级为 SDR | 全部省略 |
| HDR 且启用「HDR 峰值亮度校准」 | 只发送手动校准的亮度范围，不发送实测 SDR 白点。手动校准独立于开发者模式，优先于自动上报 |
| HDR 且未手动校准，开发者模式和「自动上报 HDR 亮度」均开启 | 自动采样，使用下表的估算值和回退规则 |
| 其他 HDR 会话（默认） | 全部省略，交由主机使用其校准或默认配置 |

自动上报默认关闭。关闭开发者模式后，即使保存过开启偏好也不会自动上报。亮度诊断页和串流浮层独立采样，不改变请求参数。

## 参数

| 参数 | 类型 | 语义 | 客户端行为 |
|---|---|---|---|
| `minBrightness` | float | 黑位(nits) | 固定 0.001(保留黑位精度,不取整) |
| `maxBrightness` | int | 估算峰值亮度(nits),虚拟屏亮度依据 | 实测 `sdrNits × maxHeadroom` **吸附标准档 [400,600,800,1000,1200,1600,2000,2600,4000]**(±30% 内吸附,避免逐会话微变触发宿主重建 VDD);回退 1000;手动滑条覆盖时为用户值(300–4000) |
| `maxAverageBrightness` | int | 估算满帧亮度(nits),大面积亮场 tone-map 目标 | 实测 `sdrNits × p75(currentHeadroom)` 归整到 50 的倍数;自动采样失败回退 1000，手动模式取峰值的 20% 并限制到 100–1000 |
| `sdrBrightness` | int | **SDR 参考白 / paper white(nits)** | 仅自动模式实测有效时携带;测量不可靠或非 HDR 会话时**省略该参数** |

`sdrBrightness` 为本客户端扩展参数,旧宿主与 GFE 忽略未知 launch 参数,行为不变。

## 宿主侧要求

- **所有亮度参数都是 tone-map 目标,不是硬上限。**
- 虚拟屏按 `maxBrightness` 建峰亮;`maxAverageBrightness` 用于压缩大面积亮场(面板 ABL/可持续约束)。
- 新版 Foundation Sunshine 已忽略动态 SDR 白点更新。旧主机是否应用 SDR 白点取决于协议支持情况。
- VDD 能力比较带容差(每字段 ±max(25 nits, 5%)),配合客户端档位吸附,正常情况下同设备重复连接不触发 VDD 重建。

## 客户端测量逻辑(参考)

`entry/src/main/ets/service/streaming/BrightnessSampler.ets`:启动时对 `display.getBrightnessInfo()` 窗口采样(5 次 × 250ms),校验门:sdrNits ≥ 50、样本间波动比 ≤ 1.5、峰值 ≥ 100 且 ≥ sdrNits;`sdrNits` 取中位数,峰值取 `sdrNits × max(maxHeadroom)` 后吸附标准档,满帧取 `sdrNits × p75(currentHeadroom)` 后归整 50 倍数。

sdrNits 并非恒定面板参数,是系统状态快照(亮度滑条/显示模式可能改变它);客户端同时注册 `brightnessInfoChange` 探针打日志(`[BrightnessProbe]`),用于评估其动态性。

## 运行时更新协议

动态 SDR 白位更新仅用于开启自动上报、未手动覆盖的 Sunshine 加密 HLG 会话。宿主通过 `LI_FF_DYNAMIC_SDR_WHITE` (`0x100`) 声明支持后,客户端才发送可靠控制包 `0x5506`;不支持时继续使用 launch 阶段的 `sdrBrightness` 快照,旧客户端和旧宿主行为不变。

客户端对亮度变化做 500ms 防抖,并仅在变化达到 5% 或 10 nits 时发送。有效范围为 [50,1000] nits。控制包 payload 固定 8 字节:

| 偏移 | 编码 | 语义 |
|---|---|---|
| 0–3 | little-endian int32 | 参数类型 `9` (`CLIENT_SDR_WHITE_NITS`) |
| 4–7 | little-endian IEEE-754 float32 | 当前 SDR 参考白(nits) |

该可靠通道没有应用层 ACK;发送成功只表示控制包已进入可靠发送队列,不表示宿主已经应用。宿主必须校验参数类型、payload 长度和数值范围,未知参数保持向前兼容地忽略。

## 诊断

战报中「客户端未上报亮度」表示请求没有携带亮度参数。主机回传的峰值来自采集屏元数据，可以和客户端请求值不同。开发者模式中的「亮度诊断」按同一次采样计算乘积，不套用上报阈值和档位。该乘积是否反映固定面板能力仍需实测。
