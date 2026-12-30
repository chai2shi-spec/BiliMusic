/**
 * USB DAC 输出管理（USB 独占传输音频方案，阶段 1）。
 *
 * 职责（对应 design/USB独占传输音频-方案.md 的阶段 1）：
 *  ① 发现：getAvailableDevices(MEDIA_OUTPUT_DEVICES)，过滤 USB_HEADSET / USB_DEVICE；
 *  ② 画像：读 sampleRates / channelCounts / encodingTypes / capabilities，解析位深；
 *  ③ 选优：按 位深 > 采样率 > 声道 打分，选能力最强的 DAC；
 *  ④ 强制路由：getDeviceEnhanceManager().selectOutputDevice(descriptor)（API 26，应用级）；
 *  ⑤ 校验：getPreferredOutputDeviceForRendererInfoSync(MUSIC) 命中才置 routed=true；
 *  ⑥ 生命周期：App 退出 / DAC 下线后选择自动失效 → 冷启动 / 重上线 / 回前台必须重下发。
 *
 * ⚠️ 硬边界（华为官方明确）：三方应用**无法**绕过系统混音做 bit-perfect 物理独占。
 * 本模块只做「应用级强制路由 + 能力匹配 + 校验」。UI 文案禁用「独占/无损直通」。
 *
 * ⚠️ 实测（2026-12-01 Mate 80 Pro Max）：isEnhancedRoutingSupported() = false。
 * 这类机型上 selectOutputDevice 无效果、系统自选默认设备 —— 本模块安全降级：
 * supported=false 时只做能力展示，不声称已路由。
 *
 * key 设计：
 *  - 单例，整个 App 一份；不依赖 UIContext，可在 MusicPlayer.init() / EntryAbility 调。
 *  - 全程 try/catch：音频设备查询在部分机型/权限下会抛，绝不因此影响播放。
 *  - 偏好读写走 AppPreferences.setString/getString（PREF_USB_DAC_ENABLED，'1'/'0'）。
 *  - 状态发布走 AppStorage（STORE_USB_DAC_*），UI 订阅刷新。
 */

import { audio } from '@kit.AudioKit';
import { AppPreferences } from '../preferences/AppPreferences';
import { postAppToast } from '../common/ToastChannel';
import {
  STORE_USB_DAC_ENABLED,
  STORE_USB_DAC_SUPPORTED,
  STORE_USB_DAC_INFO,
  STORE_USB_DAC_ROUTED,
  STORE_USB_DAC_ACTIVE,
  STORE_USB_DAC_REV,
  PREF_USB_DAC_ENABLED,
  USB_DAC_VERBOSE_LOG
} from '../common/Constants';
import {
  UsbDacInfo,
  UsbDacCandidate,
  UsbDacRouteState,
  describeDac,
  sampleFormatToBitDepth
} from '../model/UsbDacModels';

/** 音乐流渲染器信息（与 AudioRouteWatcher 同口径，校验必须对准真正的播放流） */
const MEDIA_RENDERER_INFO: audio.AudioRendererInfo = {
  usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
  rendererFlags: 0
};

/**
 * 枚举滞后补救的重扫间隔（ms）。
 * ⚠️ 真机踩过：App 启动时 USB DAC 还没被音频服务枚举出来（或 DAC 是启动后才插的），
 * 那一次 `getAvailableDevices` 拿不到它，而 `availableDeviceChange` 也不保证会在
 * 枚举完成后补发 —— 结果就是「DAC 明明插着，设置页永远显示未检测到」。
 * 故单次扫描失败按 400/1200/2600ms 退避补扫三次，认到即停。
 */
const RESCAN_DELAYS: number[] = [400, 1200, 2600];

/** 判断是不是 USB 音频输出设备 */
function isUsbDevice(deviceType: audio.DeviceType): boolean {
  return deviceType === audio.DeviceType.USB_HEADSET || deviceType === audio.DeviceType.USB_DEVICE;
}

/**
 * 设备展示名。
 * ⚠️ 真机实测（Monitor 06 PLUS, id=97）：
 *  - `model` 返回字面量 'unknown'；
 *  - `displayName` 返回**手机名** "Mate 80 Pro Max"（不是 DAC 名）；
 *  - 真实型号在 `name` 里。
 * 故优先序必须为 model → name → displayName，并跳过空值与 'unknown' 占位。
 */
function labelOf(d: audio.AudioDeviceDescriptor): string {
  const isUsable = (v: string | undefined): boolean => {
    if (v === undefined) {
      return false;
    }
    const s: string = v.trim();
    return s.length > 0 && s.toLowerCase() !== 'unknown';
  };
  if (isUsable(d.model)) {
    return (d.model as string).trim();
  }
  if (isUsable(d.name)) {
    return (d.name as string).trim();
  }
  if (isUsable(d.displayName)) {
    return (d.displayName as string).trim();
  }
  return '';
}

/** 升序去重 */
function sortedUnique(values: number[]): number[] {
  const out: number[] = [];
  for (let i = 0; i < values.length; i++) {
    const v: number = values[i];
    if (v > 0 && out.indexOf(v) < 0) {
      out.push(v);
    }
  }
  out.sort((a: number, b: number): number => a - b);
  return out;
}

/**
 * 解析 capabilities[] 里的位深。
 * 实测运行时字段名是 encoding / format（API 22 AudioStreamInfo 声明却是 encodingType / sampleFormat），
 * 两种都兼容：优先 format，退 sampleFormat。
 */
function parseBitDepths(caps: audio.AudioStreamInfo[] | undefined): number[] {
  const depths: number[] = [];
  if (!caps) {
    return depths;
  }
  for (let i = 0; i < caps.length; i++) {
    const cap: audio.AudioStreamInfo = caps[i];
    // d.ts 声明字段
    let format: number = cap.sampleFormat as number;
    // 运行时 JSON 字段（探针实测 format=1 → S16LE）
    if (format === undefined || format === null) {
      const rt: Record<string, Object> = cap as unknown as Record<string, Object>;
      const rtFormat: Object | undefined = rt['format'];
      if (rtFormat !== undefined && typeof rtFormat === 'number') {
        format = rtFormat as number;
      }
    }
    if (format !== undefined && format !== null) {
      depths.push(sampleFormatToBitDepth(format));
    }
  }
  return sortedUnique(depths);
}

/** 位深 → AudioSampleFormat（32→S32LE, 24→S24LE, 其余→S16LE） */
function bitDepthToSampleFormat(bits: number): audio.AudioSampleFormat {
  if (bits >= 32) {
    return audio.AudioSampleFormat.SAMPLE_FORMAT_S32LE;
  }
  if (bits >= 24) {
    return audio.AudioSampleFormat.SAMPLE_FORMAT_S24LE;
  }
  return audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE;
}

/**
 * 官方直通播放能力查询（AudioStreamManager.isDirectPlaybackSupported，API 26）。
 * 与「增强路由（强制指定输出设备）」是两件事，真机实测可分离：
 * 本机 enhanced routing=false，但 48kHz/32bit/2ch 下 direct playback=true。
 * 工程 compatibleSdkVersion=23，故必须 try/catch 降级（失败记为 false）。
 */
function queryDirectPlayback(rate: number, bits: number, channels: number): boolean {
  try {
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: rate > 0 ? rate : 48000,
      channels: channels >= 2 ? audio.AudioChannel.CHANNEL_2 : audio.AudioChannel.CHANNEL_1,
      sampleFormat: bitDepthToSampleFormat(bits > 0 ? bits : 16),
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const mgr: audio.AudioStreamManager = audio.getAudioManager().getStreamManager();
    const supported: boolean =
      mgr.isDirectPlaybackSupported(streamInfo, audio.StreamUsage.STREAM_USAGE_MUSIC);
    console.info(`usb dac: direct playback(${streamInfo.samplingRate}Hz/${bits}bit/${channels}ch) = ${supported}`);
    return supported;
  } catch (e) {
    const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
    console.warn(`usb dac: isDirectPlaybackSupported unavailable (needs API 26): ${detail}`);
    return false;
  }
}

/** 设备描述符 → 能力画像 */
function buildInfo(d: audio.AudioDeviceDescriptor): UsbDacInfo {
  const rates: number[] = sortedUnique(d.sampleRates ?? []);
  const counts: number[] = sortedUnique(d.channelCounts ?? []);
  const depths: number[] = parseBitDepths(d.capabilities);
  // 打分：位深(权重 3) > 采样率(权重 2) > 声道(权重 1)；无能力字段的设备得 0。
  const bestRate: number = rates.length > 0 ? rates[rates.length - 1] : 0;
  const bestDepth: number = depths.length > 0 ? depths[depths.length - 1] : 0;
  // ⚠️ 真机实测（Monitor 06 PLUS）：channelCounts=[0]、capabilities.channels=0，
  // 即「未知」而非「单声道」。未知时按立体声 2 处理，否则会给 DAC 建单声道流。
  const rawChannels: number = counts.length > 0 ? counts[counts.length - 1] : 0;
  const bestChannels: number = rawChannels > 0 ? rawChannels : 2;
  const score: number = bestDepth * 3 + (bestRate / 1000) * 2 + bestChannels;
  return {
    id: d.id,
    deviceType: d.deviceType,
    name: labelOf(d),
    sampleRates: rates,
    bitDepths: depths,
    maxChannels: bestChannels,
    directPlaybackSupported: queryDirectPlayback(bestRate, bestDepth, bestChannels),
    score: score
  };
}

export class UsbDacManager {
  private static instance: UsbDacManager | null = null;

  /** 当前选中的候选（含描述符，供 selectOutputDevice 用）；App 内常驻 */
  private selected: UsbDacCandidate | null = null;
  /** 是否已订阅设备变化 */
  private watching: boolean = false;
  /** availableDeviceChange 回调引用（off 要同一个） */
  private deviceChangeListener: ((action: audio.DeviceChangeAction) => void) | null = null;
  /** preferOutputDeviceChange 回调引用（off 要同一个） */
  private preferredChangeListener: ((devices: audio.AudioDeviceDescriptors) => void) | null = null;
  /** 最近一次是否支持增强路由（避免每次都 new manager） */
  private supportCached: boolean | null = null;
  /** 退避重扫定时器 id（-1 = 无待执行） */
  private rescanTimer: number = -1;

  static getInstance(): UsbDacManager {
    if (UsbDacManager.instance === null) {
      UsbDacManager.instance = new UsbDacManager();
    }
    return UsbDacManager.instance;
  }

  /** 当前是否已路由到 DAC（供 AudioRouteWatcher 抑制蓝牙误判） */
  isRouted(): boolean {
    return AppStorage.get<boolean>(STORE_USB_DAC_ROUTED) ?? false;
  }

  /** 当前是否开启了 USB DAC 输出开关 */
  isEnabled(): boolean {
    return AppStorage.get<boolean>(STORE_USB_DAC_ENABLED) ?? false;
  }

  /** 机型是否支持增强路由（API 26） */
  isSupported(): boolean {
    if (this.supportCached !== null) {
      return this.supportCached;
    }
    try {
      const enhance: audio.AudioDeviceEnhanceManager = audio.getAudioManager().getDeviceEnhanceManager();
      this.supportCached = enhance.isEnhancedRoutingSupported();
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: isEnhancedRoutingSupported failed: ${detail}`);
      this.supportCached = false;
    }
    AppStorage.setOrCreate(STORE_USB_DAC_SUPPORTED, this.supportCached);
    return this.supportCached;
  }

  /** 只读读取偏好（不触发任何路由），供启动初始化 */
  loadEnabledPref(): boolean {
    const raw: string = AppPreferences.getString(PREF_USB_DAC_ENABLED, '0');
    const enabled: boolean = raw === '1';
    AppStorage.setOrCreate(STORE_USB_DAC_ENABLED, enabled);
    return enabled;
  }

  /**
   * 启动：读偏好 → 探测支持 → 开监听 → 若开关开则重下发。
   * 由 MusicPlayer.init() 调用（整个 App 一份，不随页面销毁）。
   */
  resume(): void {
    const enabled: boolean = this.loadEnabledPref();
    const supported: boolean = this.isSupported();
    this.startWatching();
    // 刷新一次设备列表并发布状态（即使开关关，也让设置页能看到当前 DAC）
    // 启动瞬间 USB 可能还没被枚举出来 → 没认到就进退避重扫，别让状态一直停在「未检测到」。
    if (!this.scanAndPublish()) {
      this.scheduleRescan();
    }
    if (enabled) {
      if (!supported) {
        console.info('usb dac: enabled but enhanced routing unsupported -> capability display only');
        this.publish(false, this.selected?.info ?? null);
        return;
      }
      void this.apply();
    }
  }

  /** 设置页开关切换入口 */
  async setEnabled(enabled: boolean): Promise<void> {
    AppStorage.setOrCreate(STORE_USB_DAC_ENABLED, enabled);
    try {
      await AppPreferences.setString(PREF_USB_DAC_ENABLED, enabled ? '1' : '0');
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`usb dac: persist pref failed: ${detail}`);
    }
    if (!enabled) {
      // 关闭：不主动抢回路由（系统会在下一次焦点/设备变化时自选）；
      // 清掉「已路由」标记，避免 UI 撒谎。
      this.selected = null;
      this.publish(false, null);
      showUsbDacToast('已关闭 USB DAC 输出');
      return;
    }
    if (!this.isSupported()) {
      this.publish(false, this.selected?.info ?? null);
      showUsbDacToast('当前机型不支持 USB DAC 输出增强路由');
      return;
    }
    await this.apply();
  }

  /** 扫描设备 + 选优 + 强制路由 + 校验 */
  async apply(): Promise<void> {
    const scan: UsbDacCandidate | null = this.scanBest();
    if (scan === null) {
      this.selected = null;
      this.publish(false, null);
      console.info('usb dac: apply skipped, no usb dac found');
      showUsbDacToast('未检测到 USB DAC 设备');
      // 可能是刚插入还在枚举，别急着定论
      this.scheduleRescan();
      return;
    }
    this.selected = scan;
    const routing: audio.AudioRoutingManager = audio.getAudioManager().getRoutingManager();
    const enhance: audio.AudioDeviceEnhanceManager = audio.getAudioManager().getDeviceEnhanceManager();
    let applied: boolean = false;
    try {
      await enhance.selectOutputDevice(scan.descriptor);
      applied = true;
      console.info(`usb dac: route applied to ${scan.info.name} (score ${scan.info.score})`);
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`usb dac: selectOutputDevice failed: ${detail}`);
      showUsbDacToast('USB DAC 路由失败，请重新插拔后重试');
    }
    // 校验：系统是否真的采纳（selectOutputDevice 成功 ≠ 系统采纳）
    const routed: boolean = applied && this.verifyRouted(routing, scan.info.id);
    this.publish(routed, scan.info);
    console.info(`usb dac: apply done, routed=${routed}`);
  }

  /** 校验音乐流首选输出是否命中指定 DAC id */
  private verifyRouted(routing: audio.AudioRoutingManager, dacId: number): boolean {
    try {
      const current: audio.AudioDeviceDescriptors =
        routing.getPreferredOutputDeviceForRendererInfoSync(MEDIA_RENDERER_INFO);
      if (current.length === 0) {
        return false;
      }
      const hit: boolean = current[0].id === dacId;
      console.info(`usb dac: verify -> preferred id=${current[0].id} type=${current[0].deviceType} ` +
        `expected=${dacId} hit=${hit}`);
      if (!hit) {
        showUsbDacToast('系统未采用 USB DAC，可能被其他音频流占用');
      }
      return hit;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: verify failed: ${detail}`);
      return false;
    }
  }

  /**
   * 收集 USB 音频输出设备（两条来源合并，按 id 去重，保留能力字段更全的那条）。
   *
   * ⚠️ 为什么不能只用 `getAvailableDevices(MEDIA_OUTPUT_DEVICES)`：
   * 真机踩过——DAC 已经插着（HAL 侧 `info: usb, id: 4097` 已注册），但
   * `getAvailableDevices(MEDIA_OUTPUT_DEVICES)` 返回空，「可用媒体输出」口径要等设备
   * 被分配媒体用途（比如真的在放歌）才收录。于是出现「插着却永远未检测到」。
   * 兜底用 `getDevicesSync(OUTPUT_DEVICES_FLAG)`：它列的是**全部已连接输出设备**，
   * 不看用途分配。两者的描述符能力字段可能不同（后者常缺 capabilities），
   * 故保留先到的那条（媒体口径更全），缺失时再用兜底那条。
   */
  private collectUsbDevices(): audio.AudioDeviceDescriptor[] {
    const routing: audio.AudioRoutingManager = audio.getAudioManager().getRoutingManager();
    const merged: audio.AudioDeviceDescriptor[] = [];
    let availCount: number = 0;
    let allCount: number = 0;
    try {
      const avail: audio.AudioDeviceDescriptors =
        routing.getAvailableDevices(audio.DeviceUsage.MEDIA_OUTPUT_DEVICES);
      for (let i = 0; i < avail.length; i++) {
        if (isUsbDevice(avail[i].deviceType)) {
          merged.push(avail[i]);
          availCount++;
        }
      }
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: getAvailableDevices failed: ${detail}`);
    }
    try {
      const all: audio.AudioDeviceDescriptors =
        routing.getDevicesSync(audio.DeviceFlag.OUTPUT_DEVICES_FLAG);
      for (let i = 0; i < all.length; i++) {
        const d: audio.AudioDeviceDescriptor = all[i];
        if (!isUsbDevice(d.deviceType)) {
          continue;
        }
        allCount++;
        let dup: boolean = false;
        for (let j = 0; j < merged.length; j++) {
          if (merged[j].id === d.id) {
            dup = true;
            break;
          }
        }
        if (!dup) {
          merged.push(d);
        }
      }
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: getDevicesSync failed: ${detail}`);
    }
    // 一行可诊断：两个口径各给出几个 USB 设备。avail=0/all=1 就是上面那个真机坑。
    console.info(`usb dac: scan usb devices: media=${availCount}, connected=${allCount}`);
    return merged;
  }

  /** 扫描 USB 输出设备，选能力最强的 DAC */
  private scanBest(): UsbDacCandidate | null {
    const devices: audio.AudioDeviceDescriptor[] = this.collectUsbDevices();
    let best: UsbDacCandidate | null = null;
    for (let i = 0; i < devices.length; i++) {
      const d: audio.AudioDeviceDescriptor = devices[i];
      const info: UsbDacInfo = buildInfo(d);
      // 轻量单行（始终打印）：插拔现场一眼能看出认到了哪台；全量画像 JSON 走调试开关，
      // 否则每次扫描都刷一大坨，把「路由命中/失败」这类有效日志挤掉。
      console.info(`usb dac found: ${info.name} (id ${info.id}, type ${info.deviceType}, score ${info.score})`);
      if (USB_DAC_VERBOSE_LOG) {
        console.info(`usb dac caps: ${JSON.stringify(info)}`);
      }
      if (best === null || info.score > best.info.score) {
        best = { descriptor: d, info: info };
      }
    }
    return best;
  }

  /** 扫描 + 只发布状态（不路由）：用于开关关闭时也能展示当前 DAC 能力。返回是否认到 DAC。 */
  private scanAndPublish(): boolean {
    try {
      const scan: UsbDacCandidate | null = this.scanBest();
      this.selected = scan;
      this.publish(this.isEnabled() && this.isRouted(), scan?.info ?? null);
      return scan !== null;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: scanAndPublish failed: ${detail}`);
      return false;
    }
  }

  /**
   * 主动重扫一次（进入播放设置页 / 播放开始时调用）。
   * 解决的问题：App 启动后才插 DAC，启动那次扫描没认到，之后没人再扫 ——
   * 设置页就会一直显示「未检测到 USB DAC」，哪怕系统已经在往 DAC 出声。
   * 一次没认到就进退避重扫（USB 枚举滞后于事件是常态）。
   */
  refresh(): void {
    if (this.scanAndPublish()) {
      return;
    }
    this.scheduleRescan();
  }

  /** 退避重扫入口（去重：已有待执行任务就不叠加） */
  private scheduleRescan(): void {
    if (this.rescanTimer !== -1) {
      return;
    }
    this.rescanStep(0);
  }

  /** 退避重扫实现：按 RESCAN_DELAYS 逐档延后，认到 DAC 或次数用完即停 */
  private rescanStep(step: number): void {
    if (step >= RESCAN_DELAYS.length) {
      this.rescanTimer = -1;
      return;
    }
    this.rescanTimer = setTimeout((): void => {
      if (this.selected !== null) {
        // 期间已被别的入口认到，收工
        this.rescanTimer = -1;
        return;
      }
      if (this.scanAndPublish()) {
        this.rescanTimer = -1;
        console.info(`usb dac: rescanned and found (step ${step + 1})`);
        return;
      }
      this.rescanStep(step + 1);
    }, RESCAN_DELAYS[step]);
  }

  /** 发布状态到 AppStorage（UI 订阅 STORE_USB_DAC_REV 刷新） */
  private publish(routed: boolean, info: UsbDacInfo | null): void {
    AppStorage.setOrCreate(STORE_USB_DAC_SUPPORTED, this.isSupported());
    AppStorage.setOrCreate(STORE_USB_DAC_ROUTED, routed);
    AppStorage.setOrCreate(STORE_USB_DAC_INFO, info === null ? '' : describeDac(info));
    AppStorage.setOrCreate(STORE_USB_DAC_ACTIVE, this.querySystemOutputUsb());
    const seq: number = AppStorage.get<number>(STORE_USB_DAC_REV) ?? 0;
    AppStorage.setOrCreate(STORE_USB_DAC_REV, seq + 1);
  }

  /**
   * 刷新「系统是否正把音乐流输出到 USB」。
   * 由 AudioRouteWatcher 在首选输出变化时调用：即使本 App 无法强制路由，
   * 系统默认路由也可能已切到 DAC，UI 需要如实反映（播放页图标 / 设置页状态）。
   */
  refreshActive(): void {
    const active: boolean = this.querySystemOutputUsb();
    // 自愈：系统说音乐流已经在 USB 上、我们却没有设备记录（枚举滞后于启动扫描）→ 补扫。
    // 这一步是「插了 DAC 却显示未检测到」最直接的修复点：优选输出变化本身会走到这里。
    if (active && this.selected === null) {
      this.scheduleRescan();
    }
    const prev: boolean = AppStorage.get<boolean>(STORE_USB_DAC_ACTIVE) ?? false;
    if (active !== prev) {
      AppStorage.setOrCreate(STORE_USB_DAC_ACTIVE, active);
      const seq: number = AppStorage.get<number>(STORE_USB_DAC_REV) ?? 0;
      AppStorage.setOrCreate(STORE_USB_DAC_REV, seq + 1);
    }
  }

  /** 音乐流首选输出里是否含 USB 设备（声卡/DAC）。查询异常按 false。 */
  private querySystemOutputUsb(): boolean {
    try {
      const routing: audio.AudioRoutingManager = audio.getAudioManager().getRoutingManager();
      const devices: audio.AudioDeviceDescriptors =
        routing.getPreferredOutputDeviceForRendererInfoSync(MEDIA_RENDERER_INFO);
      for (let i = 0; i < devices.length; i++) {
        if (isUsbDevice(devices[i].deviceType)) {
          return true;
        }
      }
      return false;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: query system output usb failed: ${detail}`);
      return false;
    }
  }

  /** 供设置页展示完整状态（含机型支持、当前画像） */
  getState(): UsbDacRouteState {
    const rawInfo: string = AppStorage.get<string>(STORE_USB_DAC_INFO) ?? '';
    const routed: boolean = AppStorage.get<boolean>(STORE_USB_DAC_ROUTED) ?? false;
    const supported: boolean = this.isSupported();
    let label: string = '';
    if (!supported) {
      label = '当前机型不支持';
    } else if (rawInfo.length === 0) {
      label = '未检测到 USB DAC';
    } else if (routed) {
      label = `正在输出 · ${rawInfo}`;
    } else {
      label = `已就绪 · ${rawInfo}`;
    }
    return {
      supported: supported,
      routed: routed,
      current: this.selected?.info ?? null,
      label: label
    };
  }

  /** 订阅设备变化：DAC 上线 → 重下发；DAC 下线 → 清状态 */
  private startWatching(): void {
    if (this.watching) {
      return;
    }
    try {
      const routing: audio.AudioRoutingManager = audio.getAudioManager().getRoutingManager();
      this.deviceChangeListener = (action: audio.DeviceChangeAction): void => {
        this.onDeviceChange(action);
      };
      routing.on('availableDeviceChange', audio.DeviceUsage.MEDIA_OUTPUT_DEVICES, this.deviceChangeListener);
      this.preferredChangeListener = (devices: audio.AudioDeviceDescriptors): void => {
        this.onPreferredChange(devices);
      };
      routing.on('preferOutputDeviceChangeForRendererInfo', MEDIA_RENDERER_INFO, this.preferredChangeListener);
      this.watching = true;
      console.info('usb dac: device watching started');
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: startWatching failed: ${detail}`);
      this.watching = false;
    }
  }

  /** 设备上线 / 下线 */
  private onDeviceChange(action: audio.DeviceChangeAction): void {
    const devices: audio.AudioDeviceDescriptors = action.deviceDescriptors ?? [];
    let usbTouched: boolean = false;
    for (let i = 0; i < devices.length; i++) {
      if (isUsbDevice(devices[i].deviceType)) {
        usbTouched = true;
        break;
      }
    }
    if (!usbTouched) {
      return;
    }
    console.info(`usb dac: device change type=${action.type} usbTouched=${usbTouched}`);
    if (action.type === audio.DeviceChangeType.DISCONNECT) {
      this.selected = null;
      this.publish(false, null);
      showUsbDacToast('USB DAC 已断开');
      return;
    }
    // CONNECT：官方明确「设备回来后需重新下发」→ 开关开且支持时自动重路由
    if (this.isEnabled() && this.isSupported()) {
      void this.apply();
    } else if (!this.scanAndPublish()) {
      // 事件到达早于枚举完成（真机常见）→ 退避补扫
      this.scheduleRescan();
    }
  }

  /** 首选输出变化：被系统强选切走 / DAC 丢失 → 状态回退（不自动抢回） */
  private onPreferredChange(devices: audio.AudioDeviceDescriptors): void {
    if (!this.isRouted()) {
      return;
    }
    const dacId: number = this.selected?.info.id ?? -1;
    let hit: boolean = false;
    for (let i = 0; i < devices.length; i++) {
      if (devices[i].id === dacId) {
        hit = true;
        break;
      }
    }
    if (!hit) {
      console.info('usb dac: preferred output left dac -> clear routed flag');
      this.publish(false, this.selected?.info ?? null);
      showUsbDacToast('输出设备已切换，USB DAC 输出已停止');
    }
  }

  /** 停止监听（一般不需要；App 销毁时调用） */
  stop(): void {
    if (this.rescanTimer !== -1) {
      clearTimeout(this.rescanTimer);
      this.rescanTimer = -1;
    }
    if (!this.watching) {
      return;
    }
    try {
      const routing: audio.AudioRoutingManager = audio.getAudioManager().getRoutingManager();
      if (this.deviceChangeListener !== null) {
        routing.off('availableDeviceChange', this.deviceChangeListener);
      }
      if (this.preferredChangeListener !== null) {
        routing.off('preferOutputDeviceChangeForRendererInfo', this.preferredChangeListener);
      }
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac: stop failed: ${detail}`);
    }
    this.watching = false;
    this.deviceChangeListener = null;
    this.preferredChangeListener = null;
  }
}

/** 轻提示（走工程唯一的 ToastChannel，避免手抄键名撞号丢提示） */
function showUsbDacToast(msg: string): void {
  postAppToast(msg, 1800);
}
