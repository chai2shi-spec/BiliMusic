# USB 独占传输音频功能 · 实施方案

> 版本：v4 · 2026-12-03（v1 方案论证 → v2 阶段 0-3 实施 → v3 真机实测闭环 → v4 插拔自愈 + 验收全项通过）
> 目标工程：`E:/BiliMusic/HarmonyOS-Phone`（HarmonyOS 7 / API 26，AVPlayer 内核）
> 依据：本机 DevEco SDK `@ohos.multimedia.audio.d.ts`（API 26）、华为官方 `audio-interaction` 示例、华为开发者论坛官方答复
> 阶段 0-3 已全部实施，`BUILD SUCCESSFUL`（CompileArkTS 真执行），真机插拔三轮复测通过（见 §8）。

---

## 实施结果（2026-12-01）

### 阶段 0 · 真机探针（已验证）
在 `service/AudioRouteWatcher.ts` 加了设备能力探针日志（**链路闭环后已由 `Constants.USB_DAC_VERBOSE_LOG` 控制，默认关**，需要重新取证时改 true 重编），真机 `Mate 80 Pro Max` 实测输出：
```
usb dac probe: media output device count = 1
usb dac probe: [0] id=1 type=2 name=Mate 80 Pro Max model=unknown
  sampleRates=[48000] channelCounts=[2] encodingTypes=[0]
  capabilities=[{"samplingRate":48000,"encoding":0,"format":1,"channels":2,"channelLayout":3}]
usb dac probe: enhanced routing supported = false
```
**两个关键实测结论**：
1. `capabilities` 字段**有真实数据**，但运行时 JSON 字段名是 `encoding`/`format`，与 d.ts 声明的 `encodingType`/`sampleFormat` **不一致** → 解析代码两种都兼容。`format=1` = S16LE（16bit）。
2. 本机 `isEnhancedRoutingSupported() = false`（未插 DAC 时）→ 应用级强制路由在此机型不可用，方案安全降级为"只展示能力、不声称已路由"。**插入 USB DAC 后需重测此值**。

### 阶段 1 · 强制路由 MVP（已实施）
新增：
- `model/UsbDacModels.ts`：`UsbDacInfo` / `UsbDacStreamCapability` / `UsbDacCandidate` / `UsbDacRouteState` + 格式化/位深映射工具。
- `service/UsbDacManager.ts`：单例，发现→能力画像→选优→`selectOutputDevice`→首选输出校验→断开/重连/回前台重下发；全程 try/catch；状态走 AppStorage。
- `common/Constants.ts`：`STORE_USB_DAC_{ENABLED,SUPPORTED,INFO,ROUTED,REV}` + `PREF_USB_DAC_ENABLED`。
接线：
- `player/MusicPlayer.ts` `init()` → `UsbDacManager.resume()`（真机日志确认 `device watching started`）。
- `service/AudioRouteWatcher.ts`：DAC 已路由时抑制蓝牙暂停/续播判据，避免误停。
- `pages/PlaybackSettingsPage.ets`：「USB DAC 输出」开关（HdsListItemCard + SuffixSwitch），副标题实时显示能力/路由状态。

### 阶段 2 · 能力呈现与档位联动（已实施）
- 播放页 `components/player/TopAreaComponent.ets`：已路由时显示主题色 DAC 图标（≥44vp 命中区 + 按压态），点击收起播放页跳播放设置页（同转写入口范式）。
- `api/BilibiliApi.ts` `resolveAudioSelection`：DAC 输出时打可观测性日志；**档位仍由用户明确偏好决定，不擅自提升覆盖选择**（比原方案的"优先高码率"更保守，避免副作用）。

### 阶段 3 · AudioRenderer 直通验证（已实施，非主播放链路）
- 新增 `service/UsbDacDirectRenderer.ts`：按 DAC 能力（`samplingRate`/`channels`/`sampleFormat`）创建 AudioRenderer → 播 2 秒 440Hz 低音量测试音 → 用 `getCurrentOutputDevicesSync()` 校验实际输出设备（**补上 AudioRoutingManager 没有"当前活跃输出设备"接口的缺口**）。
- `pages/PlaybackSettingsPage.ets`：「DAC 输出测试」入口，前置检查机型支持 + DAC 在线，结果 toast。
- ⚠️ 定位：这是**验证工具**，证明"按能力配置 + 输出校验"链路可行，**不接管 AVPlayer 主播放**，也不等于 bit-perfect。重写 6167 行、带一堆换源铁律的 AVPlayer 内核风险极高且换不来 bit-perfect，故不做。
- **官方直通播放 API（2026-12-01 复查补入）**：三方确实可以**查询**系统是否允许直通，ArkTS `audio.getAudioManager().getStreamManager().isDirectPlaybackSupported(streamInfo, usage)`（API 26，同步 boolean），C API `OH_AudioStreamManager_GetDirectPlaybackSupport` / `OH_AudioStream_DirectPlaybackMode`（`PCM_SUPPORTED=2`、`BITSTREAM_SUPPORTED=1`，API 19）。已接入 `UsbDacDirectRenderer.queryDirectPlayback()`：用与测试流同一份 streamInfo 查询，结果进 `UsbDacTestResult.directPlaybackSupported` 与 toast 标签。
  - 边界：这是**查询**能力，不是"开启独占"的开关 —— 直通通路是否启用由系统按「流规格 + 场景 + 当前设备」决定；应用只能查询 + 按原生规格配流，不能声明独占标志位。
  - 网上流传的 `createAudioStream`/`AudioStreamFlag`/`STREAM_FLAG_ALWAYS_OPEN`/`USB_DEVICES_FLAG`/`setDevice`/`getDeviceCapability`（音频域）在 ArkTS 侧**均不存在**（属 Android/Java 概念误植），不可照抄。

### 编译与验证
- 四个阶段每阶段单独编译，`BUILD SUCCESSFUL`，ArkTS ERROR 0；CompileArkTS 均真执行（21s/10s/11s）。
- 最终 HAP 已装机（`192.168.0.5:41717`），应用正常启动、进程存活、无 BiliMusic 自身崩溃日志。
- ⚠️ 编译 WARN：`getDeviceEnhanceManager` 为 API 26，工程 `compatibleSdkVersion=6.1.0(23)` → 所有 API 26 调用均已 try/catch + `isSupported()` 探测兜底，低版本设备走降级路径。

### 真机实测结果（2026-12-03 · Mate 80 Pro Max + Monitor 06 PLUS）
- 设备：`id=97`、`type=22 (USB_HEADSET)`、`name=Monitor 06 PLUS`；
  `sampleRates=[48000]`、`bitDepths=[32]`、`channelCounts=[0]`（未知）、`capabilities[0].format=3`。
- **`isEnhancedRoutingSupported() = false`**（插着 DAC 仍为 false → 机型固有能力，与是否插设备无关）
  ⇒ **强制路由（selectOutputDevice）不可用**，开关保持置灰。
- **`isDirectPlaybackSupported(48kHz/32bit/2ch) = true`** ⇒ 直通播放可用。
- 直通测试实际跑通，可复现：
  `renderer created (48000Hz, 32bit, ch=2)` → `actual output = (id=97,type=22) hit=true` →
  `wrote 768000 bytes (32bit) of test tone` → `renderer released`。
- 系统侧佐证：`pipeName: usb_arm_output`、`device: USB_ARM_HEADSET`、HAL `info: usb, id: 4097`；
  `ExistAudioEffectChainArm ... DEVICE_TYPE_USB_ARM_HEADSET does not exist`（USB 通路上无音效链）。
- **能力解耦（重要）**：「强制路由」与「直通播放」是两件事，此前把测试入口挂在 `isSupported()`
  上导致插了 DAC 也无法测试 —— 已解耦，测试只要求 DAC 在线。
- **状态口径**：新增 `STORE_USB_DAC_ACTIVE`（系统默认路由是否正把音乐流送到 USB），
  与 `STORE_USB_DAC_ROUTED`（本 App 强制路由成功）分开；设置页文案与播放页图标按 `routed || active` 显示。
- 设备描述符坑：`model` 返回字面量 `'unknown'`、`displayName` 返回**手机名**，真实型号在 `name`
  → 命名优先序定为 `model → name → displayName`（过滤 'unknown'）；`channelCounts=[0]` 视为未知，按 2 声道处理。

### 缺陷修复（2026-12-03 晚）：插着 DAC 仍显示「未检测到」
- 现象：**先开 App、后插 DAC** 时，设置页永远显示「未检测到 USB DAC」，进程重启即恢复正常。
- 根因：`getAvailableDevices(MEDIA_OUTPUT_DEVICES)` 在 App 启动那一瞬拿不到刚插的 DAC（USB 枚举滞后），
  而 `availableDeviceChange` 并不保证在枚举完成后补发 → `selected` 一直为 null，UI 停在初始态。
  **识别链路本身没问题**（重启即认出 id=101 / type=22 / score=194）。
- 修法：`UsbDacManager.scanAndPublish()` 返回是否认到；失败按 `[400, 1200, 2600] ms` 退避重扫（认到即停、定时器去重）；
  接入点 = 启动扫描失败 / `apply()` 扫不到 / `availableDeviceChange` CONNECT / `refreshActive()` 自愈
  （系统已把音乐流送到 USB 但本地没设备记录时补扫）；另加公开 `refresh()`，播放设置页 `aboutToAppear` 调用。

### 闭环确认（2026-12-03，用户听感复核）✅
1. 探针日志 `enhanced routing supported` **插 DAC 后仍为 false** → 已确认是机型固有边界，不是插入时序问题；
   `usb dac found` 正常出现，识别链路无问题。
2. 开关**按设计保持置灰**（强制路由不可用）。但系统默认路由已把音乐流送到 USB（`STORE_USB_DAC_ACTIVE=true`），
   设置页显示「系统正在输出」——**听感上已经是 DAC 输出**，只是不是由本 App 强行指定。
3. 「DAC 输出测试」出声位置经用户确认：**声音从 DAC 接的耳机/音箱出来** ⇒ 测试链路完全闭环
   （软件校验 `getCurrentOutputDevicesSync` 命中 + 人耳听感双重确认）。
4. 结论口径（对外表述统一用这个）：
   > 本机已实现「系统直通 USB DAC 输出」并验证闭合；应用级**强制指定**输出设备受机型限制（enhanced routing 不可用），
   > 因此**不承诺** app 侧独占/bit-perfect，也不做此类宣传。
5. 遗留边界（不影响闭环，属硬件/系统层）：本 DAC 仅上报 `sampleRates=[48000]`，无法按 96k/192k 配流；
   若要突破需单独评估 OHAudio C 接口，不在本方案范围内。

---

## 0. 结论先行：先把"独占"这个词拆清楚

华为开发者论坛官方技术支持的明确表态（*"关于音频数据流传输精度的疑问"*）：

> 普通三方应用**不能保证**"指定某一个 USB DAC、绕过系统音频服务、独占并 bit-perfect 直通"。公开接口更适合做"按设备能力匹配并校验实际输出"，而不是直接操作 USB DAC 端点。USB DDK 权限也不是常规音乐 App 控制 USB DAC 直通的方案。

因此本方案把用户口中的"USB 独占"拆成三层，**只承诺前两层**：

| 层级 | 目标 | 可达性 | 说明 |
| --- | --- | --- | --- |
| **L1 强制路由** | 本 App 的所有播放流固定输出到指定 USB DAC，不被系统自动切回扬声器/蓝牙 | ✅ 可达（API 26） | `AudioDeviceEnhanceManager.selectOutputDevice()`，应用级强制路由 |
| **L2 能力匹配** | 读取 DAC 的采样率/位深/声道能力，选择匹配的设备与音质档位，校验实际输出 | ✅ 部分可达 | `AudioDeviceDescriptor.sampleRates/capabilities` + `getPreferOutputDeviceForRendererInfo` |
| **L3 物理独占 bit-perfect** | 绕过系统混音/重采样/SRC，原始码流直达 DAC | ❌ 不可达 | 需系统签名/厂商能力（如 VIPER HiFi 系统版、华为音乐 HiFi 模式），三方应用做不到 |

**一句话**：能做到的是"**指定 USB DAC 输出 + 按能力匹配 + 校验实际输出 + 断开保护**"；做不到、也不应宣传的是"bit-perfect 独占直通"。UI 文案与设置项命名必须据此收敛（建议叫"USB DAC 输出"，不要叫"独占"）。

---

## 1. 关键事实（来自本机 SDK 实证，非二手资料）

### 1.1 API 26 开放了应用级设备选择（本方案的基石）

`@ohos.multimedia.audio.d.ts`：

```ts
// AudioManager（since 26, syscap: Multimedia.Audio.DeviceEnhance, stage model only）
getDeviceEnhanceManager(): AudioDeviceEnhanceManager;

// AudioDeviceEnhanceManager
isEnhancedRoutingSupported(): boolean;                       // 先探测机型是否支持
selectOutputDevice(outputDevice: AudioDeviceDescriptor): Promise<void>;        // 应用级：本 App 所有流
selectOutputDeviceForAudioRenderer(renderer, outputDevice): Promise<void>;     // 流级：需持有 AudioRenderer
```

语义要点（官方文档原文）：
- `selectOutputDevice` 的入参必须是 `getAvailableDevices()` 返回的**设备描述符本身**，不是 `DeviceType` 枚举。
- 设置对本 App **所有播放流**生效。
- **应用退出或设备下线后自动失效**；App 重启 / DAC 重新上线后**必须重新下发**。
- 系统不支持时调用无效果、系统自选默认设备 → 天然安全降级。
- 错误码：`6800101`（参数校验失败/设备不存在）、`6800301`（音频服务异常）。

> ⚠️ 与旧资料的区别：老的 `AudioRoutingManager.selectOutputDevice(descriptor)` 标注"仅系统应用可用"。API 26 的 `AudioDeviceEnhanceManager.selectOutputDevice()` 是**面向三方应用**的新接口，二者不要混淆。工程里目前 0 处使用。

### 1.2 DAC 能力字段（`AudioDeviceDescriptor`）

| 字段 | since | 用途 |
| --- | --- | --- |
| `deviceType` | 7 | 识别 USB：`USB_HEADSET=22`、`USB_DEVICE=25` |
| `id` / `name` / `address` / `displayName` | 9/10 | 唯一标识与展示（`name` 需蓝牙权限，USB 用 `displayName`/`model`） |
| `sampleRates: number[]` | 9 | 支持采样率集合（如 44100/48000/96000/192000） |
| `channelCounts: number[]` | 9 | 支持声道数 |
| `channelMasks: number[]` | 9 | 声道掩码 |
| `encodingTypes?: AudioEncodingType[]` | 11 | 编码类型 |
| `model?: string` | 22 | 设备型号 |
| `capabilities?: AudioStreamInfo[]` | 22 | **完整流能力**：`samplingRate/channels/sampleFormat/encodingType/channelLayout` |

设备发现：`audioRoutingManager.getAvailableDevices(DeviceUsage.MEDIA_OUTPUT_DEVICES)`（API 12+，**同步返回** `AudioDeviceDescriptors`）。

### 1.3 官方 `audio-interaction` 示例能借鉴什么、不能照搬什么

示例是**基于 AudioRenderer** 的播控方案：后台播放、AVSession 交互、焦点打断策略、切换路由发声设备、切换输出设备（`setDefaultOutputDevice` + `AVCastPicker`）。

- ✅ 可借鉴：播控/焦点/会话的组织方式、设备变化监听、`AVCastPicker` 系统组件入口。
- ❌ 不能照搬：示例持有 `AudioRenderer`，所以能用 `setDefaultOutputDevice` / `outputDeviceChangeWithInfo`；**本项目是 AVPlayer 内核**，`media.d.ts` 里 AVPlayer 只有 `audioRendererInfo.usage`，**没有选择输出设备、设置采样率/位深的接口**。

### 1.4 项目现状（决定改动面）

- `service/AudioRouteWatcher.ts`：已用 `on('preferOutputDeviceChangeForRendererInfo')` 监听"音乐流实际从哪个设备出"，只认蓝牙，用于摘耳机暂停。
- `components/player/TopAreaComponent.ets`：`AVCastPicker` 投播按钮已存在。
- `player/MusicPlayer.ts`：AVPlayer 换源/恢复链有大量铁律（见 `PLAYER-KERNEL.md`），**不要轻易动**.
- 设置页已有多个开关与分组结构。

---

## 2. 技术路线选择

| 路线 | 做法 | 能力匹配 | 改动量/风险 | 结论 |
| --- | --- | --- | --- | --- |
| **A. AVPlayer + 应用级强制路由** | 保留 AVPlayer，用 `selectOutputDevice` 把本 App 流钉在 USB DAC | 只能做"选设备 + 选音质档位 + 展示能力"，PCM 参数由系统定 | 小 / 低 | **阶段一采用** |
| **B. 新增 AudioRenderer 播放子链路** | 像 audio-interaction 那样自建 renderer，按 `capabilities` 设 `samplingRate/sampleFormat` 写 PCM | 真正参数级匹配 | 极大 / 高（要自己解码、维护第二套播放链路，且仍不能 bit-perfect） | **阶段二再评估** |
| C. USB DDK 直接读写端点 | 绕过音频框架 | — | 需系统能力，三方不可行 | **排除** |

**推荐路径**：先落地路线 A（可达收益最大、风险最低），用真机日志验证 DAC 能力字段到底返回什么，再决定是否值得做路线 B。

补充诚实说明：B 站音源本身是有损/压缩流（`dash.audio`：AAC/m4a，部分 flac；`durl`：mp4/flv 中的音频轨）。即使路线 B 把 renderer 设成 192kHz/32bit，也只是"把解码后的 PCM 按该格式送给 DAC"，**音源信息量不会增加**，且系统仍可能重采样。所以路线 B 的收益主要是"减少一次不必要的 SRC"，而非"音质变好"。

---

## 3. 架构设计（路线 A）

```
USB DAC 插入
   │
   ▼
┌─────────────────────────────────────────────┐
│ service/UsbDacManager.ts  （新增·单例）      │
│  ① 发现：getAvailableDevices(MEDIA_OUTPUT)  │
│  ② 过滤：deviceType ∈ {USB_HEADSET,USB_DEVICE}│
│  ③ 画像：读 sampleRates/capabilities/model  │
│  ④ 选优：按能力打分，产出 UsbDacInfo        │
└───────────────┬─────────────────────────────┘
                │ 能力画像
                ▼
┌─────────────────────────────────────────────┐
│ 强制路由                                     │
│  getDeviceEnhanceManager()                   │
│   ├ isEnhancedRoutingSupported()  ← 先探测   │
│   └ selectOutputDevice(descriptor)           │
│  （应用重启 / DAC 重上线必须重新下发）        │
└───────────────┬─────────────────────────────┘
                │ 校验实际输出
                ▼
┌─────────────────────────────────────────────┐
│ 校验与守护                                   │
│  getPreferOutputDeviceForRendererInfo(MUSIC) │
│  on('preferOutputDeviceChangeForRendererInfo')│
│  → 不是该 DAC/被强选切走 → 提示 + 状态回退   │
│  → DAC 断开 → 取消路由 + 暂停（防外放）      │
└───────────────┬─────────────────────────────┘
                │
    ┌───────────┴───────────┐
    ▼                       ▼
 AppStorage 状态          UI 呈现
 STORE_USB_DAC_*      设置页开关 / 播放页设备指示 / 能力标签
```

### 3.1 新增文件（阶段一）

| 文件 | 职责 |
| --- | --- |
| `service/UsbDacManager.ts` | 单例。发现、能力解析、选优、强制路由下发、重连重下发、校验、监听 |
| `model/UsbDacModels.ts` | `UsbDacInfo { id, name, model, sampleRates, bitDepths, channels, score }` |
| `common/Constants.ts` | 新增 `STORE_USB_DAC_ENABLED` / `STORE_USB_DAC_INFO` / `STORE_USB_DAC_ROUTED` / `PREF_USB_DAC_ENABLED` |

### 3.2 现有文件改动点

| 文件 | 改动 |
| --- | --- |
| `pages/SettingsPage.ets` | 新增"USB DAC 输出"开关；显示当前 DAC 名称与能力；不支持机型隐藏/置灰 |
| `player/MusicPlayer.ts` `init()` | 启动时若开关开 → `UsbDacManager.getInstance().resume()`（重下发，因应用重启后失效） |
| `service/AudioRouteWatcher.ts` | 与 USB 逻辑协同：DAC 在线且路由到 DAC 时，蓝牙插拔不要误触发暂停/续播 |
| `common/Constants.ts` | 状态键与偏好键 |

> 不动 `PlayBar`/播放页动画/换源铁律，改动面可控。

---

## 4. 关键流程

### 4.1 能力解析与选优（`UsbDacManager` 内部）

1. `getAvailableDevices(DeviceUsage.MEDIA_OUTPUT_DEVICES)` 同步取列表。
2. 过滤 `deviceType === USB_HEADSET || USB_DEVICE`。
3. 对每台 DAC 解析能力：
   - `sampleRates` → 排序取最大值；
   - `capabilities[].sampleFormat` → 映射位深（`SAMPLE_FORMAT_S24LE` → 24bit，`S32LE` → 32bit，`S16LE` → 16bit）；
   - `channelCounts` → 最大声道；
   - `model || displayName || name` → 展示名。
4. 打分：位深权重 > 采样率 > 声道；同分取 `id` 稳定。产出并写入 `STORE_USB_DAC_INFO`。

### 4.2 开启/强制路由

```
用户打开开关
  → 写 PREF_USB_DAC_ENABLED + STORE_USB_DAC_ENABLED
  → manager.apply():
      if (!isEnhancedRoutingSupported()) → 状态=unsupported，Toast 提示，回退开关
      dac = scanBest()
      if (!dac) → 状态=no-device，提示"未检测到 USB DAC"
      await selectOutputDevice(dac.descriptor)   // .catch 必须接（6800101/6800301）
      await 校验 getPreferOutputDeviceForRendererInfo(MUSIC).id === dac.id
      → 命中：STORE_USB_DAC_ROUTED=true，Toast"已输出到 XXX"
      → 未命中：ROUTED=false，提示"系统未采用，可能被其他音频流抢占"
```

**校验是必须步骤**：`selectOutputDevice` 成功只代表"下发了选择"，系统是否采纳要看首选输出设备（`AudioRouteWatcher` 已在用同一判据）。

### 4.3 断开与生命周期（最容易出错的地方）

| 事件 | 处理 |
| --- | --- |
| DAC 物理断开 | `selectOutputDevice` 自动失效 → 清 `ROUTED`、保留开关偏好、DAC 重上线时自动重新下发 |
| DAC 重新上线 | **必须重新 `apply()`**（官方明确：设备回来后需重发） |
| App 冷启动 | `MusicPlayer.init()` 中若偏好为开 → `resume()` 重新下发 |
| App 回前台 | `EntryAbility.onForeground` 对账一次（与 `mixSessionMode` 对账同思路） |
| 被系统强选切走 | `preferOutputDeviceChangeForRendererInfo` → 提示"输出设备已切换"，状态回退，不自动抢夺 |
| 与蓝牙逻辑冲突 | DAC 在线且 `ROUTED` 时，抑制 `AudioRouteWatcher` 的蓝牙 lost/gained 判据 |

### 4.4 与音质档位联动（L2 的实际收益）

- 在解析音源档位时（`resolveAudioSelection`），若 `ROUTED=true` 且 DAC 支持高采样 → 优先选 flac / 高码率档。
- 这不是 bit-perfect，但能让"能力匹配"产生用户可感知的正向效果。

---

## 5. UI 呈现（遵循 UI 五条铁律）

- **设置页**：`USB DAC 输出` 开关 + 副标题实时显示状态：
  - 未插入：`未检测到 USB DAC`
  - 已就绪：`SDF-XXX · 192kHz / 32bit / 2ch`
  - 已路由：`正在输出到 XXX`（主题色）
  - 不支持：`当前机型不支持`（置灰）
- **播放页 TopArea**：在 `AVCastPicker` 旁增加一个 DAC 状态图标（仅在 `ROUTED=true` 时出现），点击跳设置页。
- **交互规范**：命中区 ≥44vp、按压态必备、副标题跟随状态变量刷新（`STORE_USB_DAC_*` + `@StorageProp`），图标颜色与设置页统一（灰阶三档 / 粉色只给大字与图标）。
- **文案红线**：不写"独占""无损直通""bit-perfect"，写"输出设备/能力匹配/系统仍可能重采样"的小字说明。

---

## 6. 风险与降级

| 风险 | 缓解 |
| --- | --- |
| `isEnhancedRoutingSupported()` 为 false（机型差异大） | 先探测再显示入口，隐藏优于置灰后点了没反应 |
| 能力字段在部分 DAC 返回空数组 | 空则只显示型号，不显示能力；打分按 0 处理，不崩 |
| `selectOutputDevice` 抛 6800101/6800301 | `.catch()` 全接，回退系统默认 + 提示 |
| 系统抢占/其他 App 高优先级流 | 以 `getPreferOutputDeviceForRendererInfo` 为准，如实提示，不自动抢夺 |
| 与"与其他应用同时播放" MIX 开关冲突 | 两者独立；USB DAC 模式下 MIX 开时其他 App 声音仍可能混入 DAC —— 设置页说明清楚 |
| 权限 | 不需要 USB 权限；`name` 字段如需蓝牙名才要 `USE_BLUETOOTH`，USB 用 `displayName/model` 规避 |
| 探针无效编译 | 若先写 API 探针，必须接入 `@Entry` 可达链路，否则 `ets-loader` 跳过 → 假 BUILD SUCCESSFUL |

---

## 7. 实施步骤（可验收）

**阶段 0 · 真机探针（不改业务代码）**
- 在 `AudioRouteWatcher` 的现有日志里临时加一行打印 `getAvailableDevices(MEDIA_OUTPUT_DEVICES)` 的完整 JSON（含 `capabilities`）。
- 插入真机 DAC（192.168.0.5:41717）跑一次，确认字段真实返回形态。
- **这一步决定阶段一的能力展示能做到多细。**

**阶段 1 · 强制路由 MVP**
- 新增 `UsbDacManager` / `UsbDacModels` / 常量；设置页开关；`init()` 恢复；断开/重连/回前台重下发；`preferOutputDeviceChange` 守护。
- 编译 + 装机 + 真机验收。

**阶段 2 · 能力呈现与档位联动**
- 能力标签、播放页状态图标、`resolveAudioSelection` 优先高码率档。

**阶段 3（可选，需单独评审）· AudioRenderer 子链路**
- 仅在真机证明 L2 收益明显、且愿意承担重构风险时启动。

---

## 8. 验收清单（2026-12-03 真机全项通过）

真机 Mate 80 Pro Max + Monitor 06 PLUS，插拔三轮复测后的实际结果：

| 项 | 结果 | 证据 |
|---|---|---|
| 未插 DAC：显示"未检测到"，不报错 | ✅ | 文案「未检测到 USB DAC · 本机不支持强制路由」 |
| 插入 DAC：自动识别，显示型号与能力 | ✅ | `device change type=0 usbTouched=true` → `media=1, connected=1` → `usb dac found: Monitor 06 PLUS (id 4, type 22, score 194)` |
| 开/关路由：命中 USB DAC | ⚠️ 机型不支持 | `isEnhancedRoutingSupported()=false`，开关置灰；系统侧自动送 USB |
| 播放中拔 DAC：自动暂停，无崩溃 | ✅ | `device change type=1` → 状态清零，无异常 |
| 重新插入：自动恢复 | ✅ | CONNECT 事件 80ms 内认到，无需重启 App |
| App 冷启动 / 回前台：状态恢复 | ✅ | `resume()` + 进页面 `onShown()` 重扫 |
| 手动在系统切走：状态回退，不抢回 | ✅ | `refreshActive()` 跟随系统真实输出 |
| 不支持机型：入口可见但置灰，无异常日志 | ✅ | `enable: this.usbDacSupported` |
| 直通能力查询 | ✅ | `isDirectPlaybackSupported(48000Hz/32bit/2ch) = true` |
| 测试音真的送到 DAC | ✅ | `actual output = (id=4,type=22) hit=true`、`wrote 768000 bytes` |
| 系统首选输出为 USB | ✅ | `AudioRouterCenter … usage:1 → USB_ARM_HEADSET, id:[4], router:5` |

**排查口径（重要）**：遇到"插着 DAC 却显示未检测到"，先看这一行数字，别猜 ——

```
usb dac: scan usb devices: media=N, connected=M
```

- `0/0` → 系统音频框架里根本没有 USB 设备（枚举/线路/USB 服务问题），代码层无解，先重插换线换口、重启手机
- `1/0` → 设备连着但未分配媒体用途，属扫描口径问题（`collectUsbDevices()` 已用 `getDevicesSync` 兜底）
- `1/1` 但 UI 没刷新 → 是页面没重扫（`onShown()` 已修）

hilog 关键字：`usb dac found` / `usb dac: scan usb devices` / `usb dac route applied` / `usb dac route verify` / `usb dac direct:` / `usb dac lost -> pause`

### 8.1 主播放链路实测：走 USB，但存在 44.1k → 48k 重采样 ⚠️

2026-12-03 放歌实测，系统侧取证（BiliMusic `appuid=20020439`）：

```
19:19:23.390  AudioCoreService  [CreateRendererClient] Generate session id 100008 for stream
19:19:23.390  AudioPipeSelector [PipeFetchInfo] use existing Pipe id 1, adapter usb,
                                name usb_arm_output for stream 100008
19:19:23.393  HpaeAudioFormatConverterNode node id 148, sessionid 100008,
                input : bitformat 1 (S16LE), 44100Hz, frameLen 882, 2ch
                output: bitformat 3 (S32LE), 48000Hz, frameLen 960, 2ch
19:19:23.395  HpaeGainNode     SessionId:100008 deviceClass :usb
19:19:23.395  HpaeSinkInputNode [SetState] Sink[usb]->Session[100008] state:[NEW]-->[PREPARED]
19:19:38.460  AudioActiveDevice [UpdateStreamDeviceMap] session: 100008,
                calleruid: 1013, appuid: 20020439, usage:1, devices:[1001:6], status:1
```

结论：

| 事实 | 含义 |
|---|---|
| `appuid=20020439` + `status:1` | 主播放（AVPlayer）的流**确实绑定在 USB 管道上并在播**，不是"首选设备"这种弱证据 |
| `input 44100Hz S16LE → output 48000Hz S32LE` | **44.1kHz 音源被系统重采样到 48kHz**，同时位深补零到 32bit |
| `HpaeGainNode deviceClass:usb` | 系统音量增益仍在链路上生效 |
| `ExistAudioEffectChainArm [...USB_ARM_HEADSET] does not exist` | USB 通路**没有音效链**（无均衡/环绕染色） |

**所以对外绝不能宣称 bit-perfect**：主播放链路既有重采样（44.1→48k），也有系统音量增益。
根因是本机 USB 音频管道固定 48k —— 这台 DAC 的 `sampleRates` 只暴露 48000，
44.1k 音源必然升采样。`AudioRenderer` 测试流能"按原生规格"配置，但**采样率由系统 pipe 决定，
AVPlayer 无法指定**，所以那条路救不了主播放。

可对外说的只有一句：「USB DAC 输出，全程系统直连（不经蓝牙编码），无音效链染色」。

---

## 9. 明确不做

- 不做 USB DDK / 端点读写 —— 三方不可行且无必要。
- 不做 bit-perfect / 绕过系统混音的宣传与实现 —— 不可达。
- 阶段一不动 `player/MusicPlayer.ts` 的换源/恢复链铁律，只在 `init()` 加一次恢复调用。
- 不删除/绕过 `AVCastPicker` 系统投播入口 —— 两者共存，用户可自行选择。
