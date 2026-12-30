/**
 * USB DAC 直通验证子链路（阶段 3 · 可行性验证，非主播放链路）。
 *
 * 目的：验证「按 DAC 能力精确配置 AudioRenderer → 写 PCM → 实际从该 DAC 出声」
 * 这条链路在本机是否真实可行，为是否值得重构播放内核提供实测依据。
 *
 * ⚠️ 定位（务必看清）：
 *  - 这是**验证工具**，用正弦波测试音，不接管 AVPlayer 主播放；
 *  - 它证明的是「AudioRenderer 链路 + 能力匹配 + 输出校验」可行，
 *    **不是** bit-perfect（系统仍可能混音/重采样，三方应用无法绕过）；
 *  - 主播放仍是 AVPlayer，本模块只在用户主动点「DAC 输出测试」时短暂运行。
 *
 * 关键能力（AVPlayer 做不到、AudioRenderer 才有的）：
 *  - 按采样率/位深/声道精确创建流（streamInfo.samplingRate/sampleFormat/channels）；
 *  - 按设备画像的**原生采样率与最高位深**配置（S16LE/S24LE/S32LE，SDK 真实支持），
 *    失败自动回退 S16LE/48kHz；
 *  - getCurrentOutputDevicesSync()：拿到这条流**实际**从哪个设备出 ——
 *    补上 AudioRoutingManager 只有「首选输出」、没有「当前活跃输出」的缺口。
 *
 * ⚠️ 关于「直通 / 独占」的准确边界（2026-12-01 复查官方 SDK 后修正）：
 *  - 官方**确实有**直通播放能力：ArkTS `AudioStreamManager.isDirectPlaybackSupported()`
 *    （API 26）、C API `OH_AudioStreamManager_GetDirectPlaybackSupport()`（API 19），
 *    模式含 PCM_SUPPORTED / BITSTREAM_SUPPORTED。这是「按规格直通」的官方对应物；
 *  - 但**没有**文本里写的 createAudioStream / AudioStreamFlag / STREAM_FLAG_ALWAYS_OPEN /
 *    USB_DEVICES_FLAG / setDevice / getDeviceCapability（音频域）这些 ArkTS 接口
 *    —— 那些是 Android/Java 的概念，照抄编译不过；
 *  - 直通与否由**系统**按「流规格 + 使用场景 + 当前设备」判定，应用只能「查询能力 +
 *    按原生规格配置流」，不能声明独占标志、也不能保证 bit-perfect。
 *  - 因此本模块：查询 isDirectPlaybackSupported → 按 DAC 原生规格建流 → 校验实际输出，
 *    把「系统是否允许直通」如实呈现给用户，不声称独占。
 *
 * key 设计：
 *  - 每次 test() 独立创建/释放 renderer，失败全程回滚，绝不留悬挂流；
 *  - 原生规格失败时自动回退 S16LE/48kHz 重试一次，保证测试链路可用；
 *  - 全程 try/catch + Promise.catch；测试音时长固定 2 秒，低音量（0.15 幅度）避免惊吓；
 *  - generateSinePcm 按位深生成 440Hz/16|24|32bit 小端正弦波。
 */

import { audio } from '@kit.AudioKit';
import { UsbDacInfo } from '../model/UsbDacModels';

/** 测试音时长（ms）：固定 2 秒，够听清又不打扰 */
const TEST_TONE_MS: number = 2000;
/** 测试音频率（Hz）：标准 A4 */
const TONE_FREQ_HZ: number = 440;
/** 振幅系数（0-1）：0.15 低音量，避免突然大声 */
const AMPLITUDE: number = 0.15;
/** 单块写入帧数（降低单次 write 的 buffer 大小） */
const FRAMES_PER_WRITE: number = 4096;
/** 采样率上限保护：异常能力字段不会让 createAudioRenderer 去开 768k 流 */
const MAX_SAFE_SAMPLE_RATE: number = 384000;

/** 直通验证结果 */
export interface UsbDacTestResult {
  ok: boolean;
  /** 实际使用的采样率 */
  samplingRate: number;
  /** 实际使用的采样格式（AudioSampleFormat 值） */
  sampleFormat: number;
  /** 实际使用的位深（16/24/32） */
  bitDepth: number;
  /** renderer 实际输出设备描述（getCurrentOutputDevicesSync） */
  outputDevices: string;
  /** 是否命中目标 DAC */
  hitTarget: boolean;
  /** 官方直通播放能力查询结果（isDirectPlaybackSupported，API 26；false=系统仍走混音） */
  directPlaybackSupported: boolean;
  /** 失败原因 / 说明 */
  message: string;
}

/**
 * 采样率：优先设备画像里的原生最高规格（受上限保护），无能力数据回落 48000。
 * 呼应「按 DAC 原生采样率输出」这一真实诉求（不是文本里的幻觉 API）。
 */
function pickSamplingRate(info: UsbDacInfo): number {
  let best: number = 0;
  for (let i = 0; i < info.sampleRates.length; i++) {
    const rate: number = info.sampleRates[i];
    if (rate <= MAX_SAFE_SAMPLE_RATE && rate > best) {
      best = rate;
    }
  }
  return best > 0 ? best : 48000;
}

/** 位深：优先设备画像里的最高位深，无能力数据回落 16 */
function pickBitDepth(info: UsbDacInfo): number {
  let best: number = 0;
  for (let i = 0; i < info.bitDepths.length; i++) {
    const depth: number = info.bitDepths[i];
    if (depth > best) {
      best = depth;
    }
  }
  return best > 0 ? best : 16;
}

/** 位深 → AudioSampleFormat：32→S32LE, 24→S24LE, 其余→S16LE */
function bitDepthToFormat(bits: number): audio.AudioSampleFormat {
  if (bits >= 32) {
    return audio.AudioSampleFormat.SAMPLE_FORMAT_S32LE;
  }
  if (bits >= 24) {
    return audio.AudioSampleFormat.SAMPLE_FORMAT_S24LE;
  }
  return audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE;
}

/** 每种采样格式的字节数：S32LE=4, S24LE=3, 其余=2 */
function bytesPerSample(format: audio.AudioSampleFormat): number {
  if (format === audio.AudioSampleFormat.SAMPLE_FORMAT_S32LE) {
    return 4;
  }
  if (format === audio.AudioSampleFormat.SAMPLE_FORMAT_S24LE) {
    return 3;
  }
  return 2;
}

/** 声道：DAC 支持则 2，否则 1 */
function pickChannels(info: UsbDacInfo): audio.AudioChannel {
  if (info.maxChannels >= 2) {
    return audio.AudioChannel.CHANNEL_2;
  }
  return audio.AudioChannel.CHANNEL_1;
}

/**
 * 生成 440Hz 正弦波 PCM（小端，支持 16/24/32bit）。
 * @param sampleRate 采样率
 * @param channels 声道数（每声道写同样样本）
 * @param totalFrames 总帧数
 * @param format 采样格式（决定每样本字节数）
 */
function generateSinePcm(sampleRate: number, channels: number,
  totalFrames: number, format: audio.AudioSampleFormat): Int8Array {
  const bytes: number = bytesPerSample(format);
  const bits: number = bytes * 8;
  const maxAmp: number = AMPLITUDE * (Math.pow(2, bits - 1) - 1);
  const totalBytes: number = totalFrames * channels * bytes;
  const buf: ArrayBuffer = new ArrayBuffer(totalBytes);
  const view: DataView = new DataView(buf);
  let offset: number = 0;
  for (let i = 0; i < totalFrames; i++) {
    const raw: number = Math.round(maxAmp * Math.sin(2 * Math.PI * TONE_FREQ_HZ * i / sampleRate));
    for (let c = 0; c < channels; c++) {
      // 小端：低字节在前；JS 位运算为 32 位有符号，32bit 样本仍在范围内
      for (let b = 0; b < bytes; b++) {
        view.setUint8(offset + b, (raw >> (8 * b)) & 0xFF);
      }
      offset += bytes;
    }
  }
  return new Int8Array(buf);
}

export class UsbDacDirectRenderer {
  private static instance: UsbDacDirectRenderer | null = null;

  static getInstance(): UsbDacDirectRenderer {
    if (UsbDacDirectRenderer.instance === null) {
      UsbDacDirectRenderer.instance = new UsbDacDirectRenderer();
    }
    return UsbDacDirectRenderer.instance;
  }

  /**
   * 按 DAC 能力跑一次测试音，返回实际输出设备与命中结果。
   * 先用原生最高采样率/位深；失败则自动回退 S16LE/48kHz 重试一次。
   * @param info 目标 DAC 画像（来自 UsbDacManager）
   */
  async test(info: UsbDacInfo): Promise<UsbDacTestResult> {
    const nativeRate: number = pickSamplingRate(info);
    const nativeDepth: number = pickBitDepth(info);
    const nativeFormat: audio.AudioSampleFormat = bitDepthToFormat(nativeDepth);
    const channels: audio.AudioChannel = pickChannels(info);

    let result: UsbDacTestResult = await this.runOnce(info, nativeRate, nativeFormat, channels);
    const needFallback: boolean = !result.ok &&
      (nativeRate !== 48000 || nativeFormat !== audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE);
    if (needFallback) {
      console.warn(`usb dac direct: native spec (${nativeRate}Hz/bit=${nativeDepth}) failed, retry S16LE/48k`);
      const fallback: UsbDacTestResult = await this.runOnce(
        info, 48000, audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE, channels);
      if (fallback.ok) {
        fallback.message = `${fallback.message}（原生规格失败，已回退 S16LE/48kHz）`;
      }
      result = fallback;
    }
    return result;
  }

  /**
   * 查询官方直通播放能力：AudioStreamManager.isDirectPlaybackSupported（API 26）。
   * true = 当前设备/场景下系统允许该规格走直通通路；false = 走系统混音。
   * API 26 才引入，工程 compatibleSdkVersion=23，故必须 try/catch 降级；
   * 查询失败不影响主测试链路，仅如实记为 false。
   */
  private queryDirectPlayback(streamInfo: audio.AudioStreamInfo): boolean {
    try {
      const mgr: audio.AudioManager = audio.getAudioManager();
      const streamManager: audio.AudioStreamManager = mgr.getStreamManager();
      const supported: boolean = streamManager.isDirectPlaybackSupported(
        streamInfo, audio.StreamUsage.STREAM_USAGE_MUSIC);
      console.info(`usb dac direct: isDirectPlaybackSupported = ${supported}`);
      return supported;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac direct: isDirectPlaybackSupported unavailable (needs API 26): ${detail}`);
      return false;
    }
  }

  /** 用指定规格跑一次完整测试（创建→校验→写音→释放） */
  private async runOnce(info: UsbDacInfo, sampleRate: number,
    sampleFormat: audio.AudioSampleFormat, channels: audio.AudioChannel): Promise<UsbDacTestResult> {
    const bitDepth: number = bytesPerSample(sampleFormat) * 8;
    const result: UsbDacTestResult = {
      ok: false,
      samplingRate: sampleRate,
      sampleFormat: sampleFormat as number,
      bitDepth: bitDepth,
      outputDevices: '',
      hitTarget: false,
      directPlaybackSupported: false,
      message: ''
    };

    let renderer: audio.AudioRenderer | null = null;
    try {
      // 与测试流完全一致的规格：官方直通能力查询须用同一个 AudioStreamInfo。
      // 这是文本里「独占」诉求在 ArkTS 侧唯一真实对应的官方接口（API 26）。
      const streamInfo: audio.AudioStreamInfo = {
        samplingRate: sampleRate,
        channels: channels,
        sampleFormat: sampleFormat,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
      };
      result.directPlaybackSupported = this.queryDirectPlayback(streamInfo);

      const options: audio.AudioRendererOptions = {
        streamInfo: streamInfo,
        rendererInfo: {
          usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
          rendererFlags: 0
        }
      };
      renderer = await audio.createAudioRenderer(options);
      console.info(`usb dac direct: renderer created (${sampleRate}Hz, ${bitDepth}bit, ch=${channels})`);
      await renderer.start();

      // 校验实际输出设备（AudioRenderer 独有能力）
      const devices: audio.AudioDeviceDescriptors = renderer.getCurrentOutputDevicesSync();
      const labels: string[] = [];
      for (let i = 0; i < devices.length; i++) {
        labels.push(`${devices[i].name ?? devices[i].displayName ?? ''}(id=${devices[i].id},type=${devices[i].deviceType})`);
        if (devices[i].id === info.id) {
          result.hitTarget = true;
        }
      }
      result.outputDevices = labels.join(', ');
      console.info(`usb dac direct: actual output = ${result.outputDevices} hit=${result.hitTarget}`);

      // 写测试音（分片写入，2 秒）
      const channelsNum: number = channels === audio.AudioChannel.CHANNEL_2 ? 2 : 1;
      const totalFrames: number = Math.floor(sampleRate * TEST_TONE_MS / 1000);
      const pcm: Int8Array = generateSinePcm(sampleRate, channelsNum, totalFrames, sampleFormat);
      const bytesPerFrame: number = channelsNum * bytesPerSample(sampleFormat);
      let offset: number = 0;
      while (offset < pcm.length) {
        const frames: number = Math.min(FRAMES_PER_WRITE, (pcm.length - offset) / bytesPerFrame);
        const bytes: number = Math.floor(frames) * bytesPerFrame;
        const chunk: ArrayBuffer = new ArrayBuffer(bytes);
        const dst: Int8Array = new Int8Array(chunk);
        dst.set(pcm.subarray(offset, offset + bytes));
        await renderer.write(chunk);
        offset += bytes;
      }
      console.info(`usb dac direct: wrote ${pcm.length} bytes (${bitDepth}bit) of test tone`);
      result.ok = true;
      const directTag: string = result.directPlaybackSupported ? '系统直通可用' : '系统混音（直通不可用）';
      result.message = result.hitTarget
        ? `测试音已从目标 DAC 输出（${sampleRate / 1000}kHz/${bitDepth}bit，${directTag}）`
        : `测试音已输出，但系统路由到了其他设备（${sampleRate / 1000}kHz/${bitDepth}bit，${directTag}）`;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`usb dac direct: test failed (${sampleRate}Hz/${bitDepth}bit): ${detail}`);
      result.ok = false;
      result.message = `测试失败：${detail}`;
    } finally {
      if (renderer !== null) {
        try {
          await renderer.stop();
          await renderer.release();
          console.info('usb dac direct: renderer released');
        } catch (e) {
          const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
          console.warn(`usb dac direct: release failed: ${detail}`);
        }
      }
    }
    return result;
  }
}
