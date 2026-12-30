/**
 * 播放核心（原生 ArkTS 版）。
 * 使用 @ohos.multimedia.media (AVPlayer) + @ohos.multimedia.avsession (AVSession)。
 * - 通过 setMediaSource 在请求头注入 Referer（B 站音频流必需）
 * - AVSession 负责锁屏 / 通知栏 / 媒体中心（控制中心卡片，HiCar 车机卡片同源）的显示与遥控；
 *   定时停止跨进程落盘（AppSettings.sleepTimerEnd），锁屏卡片 / 播放页 chip 共用
 * - 状态写入 AppStorage，UI 用 @StorageLink 订阅
 */

import { media } from '@kit.MediaKit';
import { avSession } from '@kit.AVSessionKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { audio } from '@kit.AudioKit';
import { image } from '@kit.ImageKit';
import http from '@ohos.net.http';
import fs from '@ohos.file.fs';
import hilog from '@ohos.hilog';
import common from '@ohos.app.ability.common';
import { AudioAreaPlayUrls, BiliApiError, extractAudioFromVideo, expandVideoParts, fetchAudioAreaPlayUrls, fetchLiveStreamUrls, LiveStreamUrls, qualityDowngradePlan } from '../api/BilibiliApi';
import { util } from '@kit.ArkTS';
import { call, observer } from '@kit.TelephonyKit';
import { buildChapterTrack, chapterTrackId, getLyricForChapter, getLyricForTrack, getLyricOffset } from '../api/LyricsApi';
import { LibraryStore } from '../service/LibraryStore';
import {
  PersistedPlayerQueue,
  PersistedPlayerState,
  readPlayerQueueFile,
  readPlayerStateFile,
  writePlayerQueueFile,
  writePlayerStateFile
} from '../service/PlayerStateStore';
import { DownloadManager } from '../service/DownloadManager';
import { cachedListenPath, hasListenCache, enqueueListenCache, touchListenCache, removeListenCacheFile } from '../service/ListenCacheStore';
import { skipIntroSecOf, skipOutroSecOf } from '../service/IntroSkipStore';
import { trackVolumeGainOf, setTrackVolumeRecord } from '../service/TrackVolumeStore';
import { BackgroundPlayback } from '../service/BackgroundPlayback';
import { AudioRouteWatcher } from '../service/AudioRouteWatcher';
import { UsbDacManager } from '../service/UsbDacManager';
import { upgradeBuvidCookie } from '../service/BiliDevice';
import {
  PLAYBACK_LOG_INFO,
  PLAYBACK_LOG_WARN,
  PLAYBACK_LOG_ERROR,
  recordPlaybackLog
} from '../service/PlaybackLogStore';
import { appendSession } from '../service/PlaySessionStore';
import { loadChaptersForTrack, setChapterPublishListener } from '../service/ChapterStore';
import { notifyPlaybackHint } from '../common/ToastChannel';
import { AppPreferences } from '../preferences/AppPreferences';
import { hasNetwork, isUnmeteredNetwork } from '../utils/NetworkUtil';
import { sleep } from '../utils/AsyncUtil';
import { toThumbUrl } from '../utils/TextUtil';
import { CdnLineOption, CDN_LINE_AUTO, probeCdnLinesInOrder, setAutoPickedCdnLine } from '../utils/CdnLine';
import { BILI_REFERER, LOCK_CARD_SLEEP_MINUTES } from '../common/Constants';
import {
  AppSettings,
  buildTrack,
  downloadQualityId,
  LyricLine,
  LyricResult,
  PLAYBACK_SPEED_OPTIONS,
  RepeatMode,
  sanitizePersistedTrack,
  slimTrack,
  Track,
  TrackSource,
  VideoChapter
} from '../model/MusicModels';
import {
  STORE_CURRENT_TRACK,
  STORE_IS_PLAYING,
  STORE_PROGRESS,
  STORE_DURATION,
  STORE_QUEUE,
  STORE_REPEAT_MODE,
  STORE_SHUFFLE,
  STORE_LOADING_AUDIO,
  STORE_APP_FOREGROUND,
  STORE_PLAYBACK_SPEED,
  STORE_PLAYBACK_SPEED_ENABLED,
  STORE_AUDIO_MIX_ENABLED,
  STORE_BT_PERM_REQ_SEQ,
  STORE_SLEEP_TIMER_END,
  STORE_FLOAT_LYRIC_ENABLED,
  STORE_FLOAT_LYRIC_LOCKED,
  STORE_CURRENT_CHAPTER_INDEX,
  STORE_CHAPTERS_TRACK_ID,
  RESUME_MIN_SEC,
  RESUME_TAIL_SEC,
  PREF_PLAYER_STATE,
  UpStartRule,
  UP_DEFAULT_START_RULES
} from '../common/Constants';

/**
 * 进度向 UI 推送的最小间隔。
 * AVPlayer 的 timeUpdate 每 100ms 回调一次，直接透传会让播放页 10 次/秒重渲染，
 * 拖动手势被拖帧；按此间隔分桶后降到 2 次/秒，视觉上进度条依旧连续。
 */
const PROGRESS_PUSH_INTERVAL_MS: number = 500;

/**
 * 切章歌词重发防抖（ms）：拖动进度条连续跨段时只按最终落点发一次歌词请求，
 * 避免跨段瞬间对五个歌词源放大搜索。
 */
const CHAPTER_LYRIC_DEBOUNCE_MS: number = 600;

/**
 * 启动后首次出声的淡入总时长（ms）：音量从 0 线性爬到满音量。
 * 只淡一次（会话级一次性），之后暂停恢复 / 切歌均满音量即时出声。
 */
const FIRST_PLAY_FADE_MS: number = 800;

/** 淡入斜坡的定时器步进（ms）：40ms ≈ 20 级，听感平滑 */
const FIRST_PLAY_FADE_STEP_MS: number = 40;

/**
 * 「合集展开」延后执行的毫秒数。
 *
 * 点歌瞬间会并发发出三个请求：音源解析的 view + playurl，以及合集展开自己的**又一次 view**。
 * 三者撞在一起容易把 HTTP 连接池挤满，首包被拒就表现成「点了歌却提示无法播放」。
 * 展开只是「顺手把多分 P 铺进队列」的附带功能，晚 1.2s 完全无感，
 * 但换来了音源解析独占连接的窗口 —— 点歌成功率优先。
 */
const EXPAND_PARTS_DELAY_MS: number = 1200;

/**
 * 风控自愈（升级 buvid + 自动重试一轮）的冷却间隔（ms）。
 * 冷却闸门有两个作用：恢复链连发风控时不反复打 spi 升级接口；
 * 拦住「重试 → 又撞风控 → 再重试」的递归（重试失败回来的那次 catch
 * 落在冷却期内，自动转为常规失败收口）。
 */
const RISK_SELF_HEAL_COOLDOWN_MS: number = 30000;

/**
 * B 站风控 / 限流业务码（与 BilibiliApi 的 RETRYABLE_BIZ_CODES 同族）。
 * extractAudioFromVideo 内部已做过 ~2.45s 退避重试，还能冒到播放层的是
 * **持续性**风控拒绝 —— 最典型根因是本地兜底假 buvid 被服务端盯死
 * （见 BiliDevice.initBuvidCookie 的兜底说明）。备用直链 / 降档重试
 * 对它都无解，唯一对症的自愈路径是升级成官方 buvid 后重试。
 */
const RISK_CONTROL_CODES: number[] = [-352, -412, -509, -799];

/**
 * 「预取下一首音源」的延迟毫秒数。
 * 当前曲目刚起播时播放器正在缓冲首包，此刻预取会与音频流抢带宽；
 * 等 2 秒让声音先稳定，再悄悄解析下一首的直链（只拉两个小 JSON），
 * 切歌 / 自动续播时缓存命中，跳过 view + playurl 两次串行请求，近乎秒开。
 */
const PREFETCH_DELAY_MS: number = 2000;

/**
 * 累计听歌时长的落盘阈值（秒）。
 * timeUpdate 每 100ms 累计一次实时增量，攒满这个量才写一次 Preferences；
 * 暂停 / 播完 / 切歌 / 出错 / 退出等节点会经 finalizeListenSegment 立即补写，
 * 把「进程被杀」这类非正常退出的丢失窗口压到该阈值以内。
 */
const LISTEN_FLUSH_SECONDS: number = 30;

/**
 * 两次 timeUpdate 之间单次增量的可信上限（毫秒）。
 * 正常播放时约 100ms；锁屏 / 后台下 JS 回调可能被拉稀到几秒一次，
 * 若整段丢弃，「一直在后台听」的时长会被清零 —— 这里**截断到上限**：
 * 进程挂起恢复后的第一拍最多多计 2s（误差有界），后台播放的真实时长不再丢。
 */
const LISTEN_TICK_MAX_GAP_MS: number = 2000;

/**
 * 「上次听到」位置写入最近播放条目的节流间隔（毫秒）。
 * savePlayerStateNow 的既有挂点（5s timeUpdate / 播放 / 暂停 / seek）会高频
 * 触发记录，按此间隔节流后整份最近列表（约 6KB）落盘降到约 10s 一次；
 * 暂停 / completed / release 等关键事件走 force 立写，不受节流限制。
 */
const RECENT_PROGRESS_THROTTLE_MS: number = 10000;

/**
 * prepare 看门狗超时（毫秒）。
 *
 * setMediaSource 的 rejection 在部分系统版本上被静默吞掉（返回 undefined），
 * 状态机停在 initialized 后**没有任何事件**再上来 —— 既没有 error 也没有
 * stateChange，表现是「点了歌、封面歌名都切了、一直没声也不报错」。
 * 正常曲目的 prepare（含首包缓冲）远低于 20s；超时仍停在 initialized
 * 就认定卡死，由 recoverFromStall 主动换备用直链 / 重解析。
 */
const PREPARE_TIMEOUT_MS: number = 20000;

/**
 * 恢复链里「重解析」的最大次数。
 *
 * 3 次对应 qualityDowngradePlan 的前 3 档：第 1 次原档（直链过期最常见）、
 * 第 2/3 次逐级降档。次数再多收益极低 —— 都到第 3 次了，问题基本不在「重试」上。
 */
const RECOVER_RELOAD_MAX: number = 3;

/** 播放内核日志的统一 hilog domain / tag：`hdc shell hilog -x | grep BiliMusic` 即可过滤 */
const LOG_DOMAIN: number = 0x065B;
const LOG_TAG: string = 'BiliMusic';

function plogInfo(message: string): void {
  hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', message);
}

function plogWarn(message: string): void {
  hilog.warn(LOG_DOMAIN, LOG_TAG, '%{public}s', message);
  // warn 级汇聚埋点，app 内自留一份（三方读不到 hilog）
  recordPlaybackLog(PLAYBACK_LOG_WARN, message);
}

function plogError(message: string): void {
  hilog.error(LOG_DOMAIN, LOG_TAG, '%{public}s', message);
  // error 级汇聚埋点（一处覆盖全部播放内核错误路径）
  recordPlaybackLog(PLAYBACK_LOG_ERROR, message);
}

/**
 * 本地音源挂载结果（switchSourceLocal）：
 *   ok         —— 挂载成功，音源已交给播放器；
 *   superseded —— 被更新的点歌取代（token / 播放器实例变更），静默作废，调用方不得再做任何收尾；
 *   failed     —— 播放器层失败（播放器建不出，与文件无关），已 toast；
 *   badFile    —— 文件级失败（空文件 / 打不开 / MediaSource 建/挂失败），可回退在线，
 *                 由 loadAndPlay 决定回退或按硬失败收口（wifi-only 闸门内）。
 */
type LocalAttachOutcome = 'ok' | 'superseded' | 'failed' | 'badFile';

/** loadLocalFile 整体结果：played = 已本地播出；其余同 LocalAttachOutcome 语义（failed 已含 recoverAfterLoadFailure 收尾） */
type LocalPlayOutcome = 'played' | 'superseded' | 'failed' | 'badFile';

/**
 * 从直链里只取 host，用于日志。
 * 直链带着 CDN 签名参数（整条可长达 1KB），原样打进日志既刷屏又泄露签名，
 * host 足以判断「主链 / 备用链 / 哪家 CDN」，也是「假播放中」类问题定位的关键一行。
 */
function urlHostOf(url: string): string {
  const schemeEnd: number = url.indexOf('://');
  if (schemeEnd < 0) {
    return 'invalid';
  }
  const rest: string = url.substring(schemeEnd + 3);
  const pathStart: number = rest.indexOf('/');
  const host: string = pathStart < 0 ? rest : rest.substring(0, pathStart);
  return host.length > 0 ? host : 'invalid';
}

/**
 * 数值倍速 → AVPlayer 的 PlaybackSpeed 枚举。setSpeed 只收枚举成员，
 * 档位表见 MusicModels.PLAYBACK_SPEED_OPTIONS；1.0 与非法值一律落默认（正常速）。
 */
function speedToPlaybackSpeed(v: number): media.PlaybackSpeed {
  switch (v) {
    case 0.25:
      return media.PlaybackSpeed.SPEED_FORWARD_0_25_X;
    case 0.5:
      return media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
    case 0.75:
      return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    case 1.25:
      return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    case 1.5:
      return media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
    case 1.75:
      return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    case 2.0:
      return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
    case 3.0:
      return media.PlaybackSpeed.SPEED_FORWARD_3_00_X;
    default:
      return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
  }
}

/**
 * AVPlayer.setLoudnessGain 的 API 正增益硬上限（合法域 [-90, +24]dB）。
 * UI 滑条允许 ±30dB：+24dB 以上 API 会拒绝（并可能触发 on('error') 误归因），
 * 派发前统一钳到 +24dB 生效；记账与落盘仍保留用户原始值（±30dB）。
 */
const LOUDNESS_GAIN_API_MAX_DB: number = 24;

/**
 * 「音量均衡」目标响度（LUFS）：归一增益 = 目标 − 该曲 loudness（playurl
 * 下发的音轨综合响度）。-16 为业界移动端常见值（B 站内部目标未公开），
 * 感知整体偏轻 / 偏响时调此常量。
 */
const LOUDNESS_TARGET_LUFS: number = -16;
/** 「音量均衡」单曲归一增益钳制下限（dB）：极响音源最多压 30dB */
const LOUDNESS_NORM_MIN_DB: number = -30;

/**
 * 旧版播放快照（Preferences 单键 PREF_PLAYER_STATE 的 JSON 结构）。
 * 仅用于覆盖安装后的一次性迁移：读到就转存进 PlayerStateStore 双文件，
 * 再删掉旧键。旧数据受 8192 字节单值上限约束，队列已被截断（~10 首），
 * 这是不可恢复的一次性代价。
 */
interface LegacyPlayerStateSnapshot {
  currentTrack: Track | null;
  queue: Track[];
  currentIndex: number;
  progress: number;
  duration: number;
  repeatMode: RepeatMode;
  isShuffled: boolean;
  isPlaying: boolean;
  savedAt: number;
}

/**
 * 队列落盘的防抖间隔。
 * addToQueue / removeFromQueue 等 mutator 自身不触发 save（DownloadsPage
 * 批量组入队时逐条调用，逐条全量落盘是写放大），统一由脏标 + 本防抖收口：
 * 连续变更只在最后一条之后隔这么久落一次。
 */
const QUEUE_PERSIST_DEBOUNCE_MS: number = 500;

/**
 * 队列落盘的条数上限。
 * 每首 slimTrack 后 ~519 字节，1000 首 ≈ 520KB；「整播万首歌单」超出部分
 * 从尾部丢弃（保留正在播的前段），属已知取舍。
 */
const MAX_PERSISTED_QUEUE_TRACKS: number = 1000;

/**
 * 安全地把 MediaSource 挂到 AVPlayer 上，**等待真正的挂载结果**。
 *
 * ⚠️ 不能直接 `player.setMediaSource(src).catch(...)`：SDK 类型虽声明返回 Promise<void>，
 * 但部分系统版本运行时返回 undefined，直接 .catch 会抛
 * 「TypeError: Cannot read property catch of undefined」。
 * 这个异常会顺着 switchSource → loadAndPlay 的 catch 一路冒上去，
 * 把「音源其实已经挂上、歌在正常播」误判成加载失败 —— 副作用之一就是
 * recordRecent 被整段跳过，表现为「歌照常播放，最近播放里永远一条记录都没有」。
 * 用 Promise.resolve 归一化：真 Promise 原样透传（rejection 变成 false），
 * undefined 则得到一个已 resolved 的 Promise（视为挂载成功，返回 true）。
 *
 * 返回 true = 挂载请求已被系统接受；false = setMediaSource 明确拒绝。
 * ⚠️ 调用方必须据此区分「挂上了」与「被拒了」：rejection 被静默吞掉后
 * 状态机会停在 idle/initialized，界面却停在假「播放中」。
 */
async function attachMediaSourceSafely(
  player: media.AVPlayer,
  source: media.MediaSource
): Promise<boolean> {
  try {
    const task: Promise<void> = Promise.resolve(player.setMediaSource(source));
    await task;
    return true;
  } catch (e) {
    const err: BusinessError = e as BusinessError;
  plogError(`setMediaSource rejected: ${err.code} ${err.message}`);
  return false;
}
}

/**
 * avSession.LoopMode → 应用内 RepeatMode（媒体中心/车机 setLoopMode 命令的映射）。
 * LOOP_MODE_CUSTOM 不在本应用的档位里，返回 null 表示忽略该命令。
 */
function loopModeToRepeatMode(mode: avSession.LoopMode): RepeatMode | null {
  switch (mode) {
    case avSession.LoopMode.LOOP_MODE_SEQUENCE:
      return RepeatMode.NONE;
    case avSession.LoopMode.LOOP_MODE_SINGLE:
      return RepeatMode.ONE;
    case avSession.LoopMode.LOOP_MODE_LIST:
      return RepeatMode.ALL;
    case avSession.LoopMode.LOOP_MODE_SHUFFLE:
      return RepeatMode.SHUFFLE;
    default:
      return null;
  }
}

/** 应用内 RepeatMode → avSession.LoopMode（播放状态上报用，与 loopModeToRepeatMode 互逆）。 */
function repeatModeToLoopMode(mode: RepeatMode): avSession.LoopMode {
  switch (mode) {
    case RepeatMode.ALL:
      return avSession.LoopMode.LOOP_MODE_LIST;
    case RepeatMode.ONE:
      return avSession.LoopMode.LOOP_MODE_SINGLE;
    case RepeatMode.SHUFFLE:
      return avSession.LoopMode.LOOP_MODE_SHUFFLE;
    default:
      return avSession.LoopMode.LOOP_MODE_SEQUENCE;
  }
}

/** 秒 → LRC 时间标签的分秒部分（`mm:ss.cc`，百分秒）。 */
function formatLrcTime(seconds: number): string {
  const total: number = Math.max(0, seconds);
  const mm: number = Math.floor(total / 60);
  const ss: number = Math.floor(total % 60);
  const cs: number = Math.floor((total - Math.floor(total)) * 100);
  return `${mm < 10 ? '0' : ''}${mm}:${ss < 10 ? '0' : ''}${ss}.${cs < 10 ? '0' : ''}${cs}`;
}

/** AVMetadata.lyric 官方要求总长「小于 40960 字节」，截断阈值留 1 字节余量 */
const SESSION_LYRIC_MAX_BYTES: number = 40959;

/** 模块级复用的 UTF-8 编码器（字节计数用） */
const lyricUtf8Encoder: util.TextEncoder = new util.TextEncoder();

/**
 * LyricLine[]（行级时间轴，秒）→ 标准歌词格式（LRC）文本，供 AVMetadata.lyric
 * 上报给媒体中心 / 车机。空行丢弃；空串 = 没有可报歌词。
 *
 * 系统解析器按 Simple LRC 严格要求（AVMetadata.lyric 文档）：
 * - 时间戳必须唯一递增——中文歌词头部 [00:00.00]作词/作曲/编曲 多行同戳会
 *   「导致解析失败，并在系统中显示异常」（车机不显示歌词的根因）。此处把撞戳
 *   的行依次上推 0.01s；文本与上一输出行相同视为真重复直接丢弃。
 * - 总长需小于 40960 字节：超限按行截断（保留时间轴开头的行）。
 * - offsetMs（用户每曲歌词偏移，正数 = 歌词延后）：与 app 内 LrcView 同口径，
 *   行时刻 = line.time + offsetMs / 1000，负值钳到 0。
 */
function buildLrcText(lines: LyricLine[], offsetMs: number): string {
  const offsetSec: number = Number.isFinite(offsetMs) ? offsetMs / 1000 : 0;
  const parts: string[] = [];
  let totalBytes: number = 0;
  let lastTimeSec: number = -1;
  let lastText: string = '';
  let truncated: boolean = false;
  lines.forEach((line: LyricLine): void => {
    const text: string = line.text;
    if (text.length === 0) {
      return;
    }
    if (truncated) {
      return;
    }
    let timeSec: number = Math.max(0, (Number.isFinite(line.time) ? line.time : 0) + offsetSec);
    if (timeSec <= lastTimeSec) {
      if (text === lastText) {
        return;
      }
      // 撞戳：上推一个百分秒，保证全曲时间戳严格递增唯一
      timeSec = lastTimeSec + 0.01;
    }
    const part: string = `[${formatLrcTime(timeSec)}]${text}`;
    // +1 = 换行符字节；超限即停止收录后续行（保留时间轴开头）
    const partBytes: number = lyricUtf8Encoder.encodeInto(part).byteLength + 1;
    if (totalBytes + partBytes > SESSION_LYRIC_MAX_BYTES) {
      truncated = true;
      console.warn(`[SessionLyric] lrc exceeds ${SESSION_LYRIC_MAX_BYTES} bytes, truncated at line ${parts.length}`);
      return;
    }
    totalBytes += partBytes;
    lastTimeSec = timeSec;
    lastText = text;
    parts.push(part);
  });
  return parts.join('\n');
}

export class MusicPlayer {
  private static instance: MusicPlayer | null = null;

  private context: common.Context | null = null;
  /**
   * 蓝牙权限是否已申请过（进程内一次）：审核要求「使用权限对应的产品或
   * 服务时才申请」，故不在启动链弹窗，挪到首次开始播放（真实使用场景）。
   */
  private bluetoothPermissionAsked: boolean = false;
  private avPlayer: media.AVPlayer | null = null;
  /**
   * 会话级一次性标记：app 启动后首次出声的淡入是否待执行。
   * prepared 出声前归零音量、playing 真正出声时启动斜坡爬坡，
   * 斜坡启动即消费（本会话只淡一次，无论斜坡是否顺利走完）。
   */
  private firstPlayFadePending: boolean = true;
  /** 淡入斜坡定时器（-1 = 无）；随实例摘除一并清理（见 detachAndClearPlayer） */
  private firstPlayFadeTimer: number = -1;
  /** 淡入已武装（音量已归零、等 'playing' 状态事件起斜坡）：首播 / 切歌新曲 / 恢复淡入共用 */
  private fadeInArmed: boolean = false;
  /** 本次淡入时长（ms）：武装时确定（档位值；档位关闭时为首播一次性 800ms） */
  private fadeInDurationMs: number = FIRST_PLAY_FADE_MS;
  /** 淡出斜坡定时器（-1 = 无）：切歌淡出 / 暂停淡出共用 */
  private fadeOutTimer: number = -1;
  /** 正在淡出的实例：切歌重建押后 release 时它已不是 this.avPlayer，斜坡靠它找到目标 */
  private fadeOutPlayer: media.AVPlayer | null = null;
  /** 淡出完成后需 release 实例（切歌重建把 release 押给了淡出收尾，见 rebuildPlayerLocked） */
  private fadeOutReleaseOnDone: boolean = false;
  /** 押后 release 实例的本地文件句柄（rebuildPlayerLocked 移交；淡出收尾时关闭） */
  private fadeOutDeferredFd: fs.File | null = null;
  /** 音量引擎最近一次写入 AVPlayer 的音量：淡入/淡出斜坡交接时从它起坡，避免跳变 */
  private lastEngineVolume: number = 1;
  private session: avSession.AVSession | null = null;
  /**
   * 系统桌面歌词组件能力探测结果缓存（null = 未探测）：
   * avSession.isDesktopLyricSupported 结果进程内不变，探测一次即可。
   */
  private desktopLyricSupported: boolean | null = null;
  /** 系统桌面歌词组件当前是否可见（与 AppSettings.floatLyricEnabled 对账） */
  private desktopLyricVisibleNow: boolean = false;
  /** 已 enableDesktopLyric(true)（重复 enable 无副作用，仅减少 IPC） */
  private desktopLyricEnabledOnce: boolean = false;
  /**
   * 播放本地下载文件时打开的文件句柄（非本地播放时为 null）。
   *
   * 文档明确要求「fd 由调用方负责关闭」，所以换源 / 回收播放器时必须一起关掉，
   * 否则每播一首下载歌曲就漏一个 fd。关闭时机很讲究：**必须在旧播放器 release 之后**
   * （见 ensurePlayer），提前关会让仍在解码的实例读到无效 fd。
   */
  private localFile: fs.File | null = null;
  /**
   * 当前挂载的本地文件字节数（switchSourceLocal 成功挂载时记录，0 = 非本地音源）。
   * 用途：durationUpdate 拿到真实时长后按「大小 × 8 ÷ 秒数」反算实测码率，
   * 回写 STORE_CURRENT_TRACK.audioBandwidth —— 本地文件没经过 playurl 解析，
   * 不反算播放页就只能显示「本地文件」而没有码率（与项目「回显实测码率」的
   * 既有原则不符）。生命周期与 localSourceLocal 同步：在线换源 / 关句柄时归零。
   */
  private localSourceSize: number = 0;

  private queue: Track[] = [];
  private currentIndex: number = -1;
  private shuffledQueue: Track[] = [];
  private repeatMode: RepeatMode = RepeatMode.NONE;
  private isShuffled: boolean = false;
  /**
   * 音量策略：单曲音量增益走 AVPlayer.setLoudnessGain（dB 域，±30dB，
   * 放大与衰减统一走增益维度；API 正增益硬上限 +24dB，+25dB 及以上
   * 钳到 +24dB 生效）；setVolume（[0,1]，上限 1.00 = 原始音量）只服务
   * 首播淡入斜坡，以及在通路会话级降级时兜底衰减（gainUnsupported 且
   * 增益为负）。换源每次重建 AVPlayer（增益归 0dB），prepared 挂点按
   * 当前曲记录重补。
   */
  /** 会话级降级标记：setLoudnessGain 通路报错过（如高清通路不支持），本会话退回 setVolume 仅衰减（放大不可用） */
  private gainUnsupported: boolean = false;
  /** 最近一次 setLoudnessGain 派发时间戳（on('error') 归因窗口：3s 内且状态机仍健康 → 属性级失败而非音源故障） */
  private gainCallAt: number = 0;
  /** 「error 回调刚吞过一次增益归因错误」一次性标志：stateChange('error') 背保补触发恢复用 */
  private gainErrorSwallowed: boolean = false;
  /** 当前播放倍速（档位见 PLAYBACK_SPEED_OPTIONS；换源重建 AVPlayer 后由 applySpeedOnPrepared 重补） */
  private playbackSpeed: number = 1.0;
  /** 当前曲「单曲音量」增益（dB，0 = 不调整）：换源 prepared 时从 TrackVolumeStore 重查（loadTrackVolume） */
  private trackVolumeGainDb: number = 0;
  /**
   * 当前曲「音量均衡」归一增益（dB，0 = 不归一）：目标响度 − playurl 下发的
   * 音轨响度（LUFS），开关关 / 元数据缺失时为 0（静默跳过）。与单曲音量增益
   * 代数叠加后经 setLoudnessGain 统一生效（totalGainDb 收口）。换源 prepared
   * 时重查（loadTrackVolume），设置页切换时 applyVolumeNormalizeNow 重算。
   */
  private normalizeGainDb: number = 0;
  /** 同一 AVPlayer 实例最近已应用的增益（dB）：差量应用，避免重复派发 setLoudnessGain 制造归因窗口噪音 */
  private appliedGainDb: number = 0;
  /**
   * 最后一次成功激活 AudioSession 时的并发模式记账（true = MIX_WITH_OTHERS，
   * null = 未激活 / 已被系统停用 / 激活失败）。isAudioSessionActivated() 只能查
   * 「有没有激活」、查不到「策略是不是 MIX」，靠这笔本地账区分两种「已激活」，
   * 也是 play() 前置对账（对账点 A）的快判依据：会话被系统停用后必须先补回
   * MIX 策略再让流出声，否则「继续播放」这条最高频路径一直裸奔在默认焦点下。
   */
  private mixSessionMode: boolean | null = null;
  /** audioSessionDeactivated 监听只挂一次的哨兵（监听挂 sessionManager，与播放器实例无关） */
  private audioSessionListenerAttached: boolean = false;
  private shouldAutoplay: boolean = false;
  private retryCount: number = 0;
  /** prepare 看门狗定时器 id（-1 = 未开启）。见 startPrepareWatchdog / recoverFromStall。 */
  private prepareWatchdogTimer: number = -1;
  /** 本轮加载已尝试过的备用直链条数（loadAndPlay 每轮归零）。见 recoverFromStall。 */
  private triedBackupCount: number = 0;
  /**
   * 恢复链的**降档**游标（loadAndPlay 每轮归零）。
   *
   * 每次 reloadCurrentSource 失败后 +1，实际解析用它去 qualityDowngradePlan 里取档位：
   * 第 1 次重试仍用原档（最常见原因是直链过期，换档等于白白降音质），
   * 第 2 次起逐级降档 —— 专治「某一档音轨本身播不了」（flac 解码失败 /
   * 该档全部 CDN 拒绝 / 该档被风控）。
   */
  private qualityStep: number = 0;
  /** 恢复链是否正在推进（防 reload 失败回调与 error 回调同时触发导致叠加执行） */
  private recovering: boolean = false;
  /**
   * 本轮加载的恢复链是否已走到「重试耗尽」并提示过用户。
   * 防止 ③ 之后的残余 error 反复弹同一条提示（真机上 error 可能连发多次）。
   * loadAndPlay 每轮归零。
   */
  private recoverExhausted: boolean = false;
  /**
   * 本轮加载是否已做过一次「CDN 线路探测」（recoverFromStall 的 ①½ 级）。
   * 「自动」线路下备用直链全挂时，按序探测镜像 host，命中即持久化并重解析
   * 续播；一轮加载最多探一次（探测串行 4 条线路、每条 5s 超时，反复探测
   * 会把恢复链拖死）。loadAndPlay 每轮归零；手动线路不走这一级。
   */
  private cdnProbeTried: boolean = false;
  /**
   * 恢复链最近一次解析失败的错误详情（'' = 本轮还没失败过）。
   * 用途：③ 耗尽提示分化 —— 错误文本里带风控特征（-352/-412/-509/-799 /
   * HTTP 412/403）时改提示「切换播放线路」，其余维持「检查网络」口径。
   * loadAndPlay 每轮归零。
   */
  private lastRecoverError: string = '';
  /**
   * 上次风控自愈（升级 buvid + 自动重试）的时间戳，0 = 本会话还没触发过。
   * 冷却语义见 RISK_SELF_HEAL_COOLDOWN_MS / healBuvidForRiskControl。
   */
  private lastRiskControlSelfHealAt: number = 0;
  private playerState: string = 'idle';
  private loadToken: number = 0;
  /**
   * 播放器实例摘除计数：detachAndClearPlayer 每摘掉一个旧实例就 +1。
   * 用途见 recoverAfterLoadFailure —— 区分「播放器握着的是旧歌的音源」与
   * 「本次加载已经重建过播放器」（只有后者握着的音源才可能属于本次点歌）。
   */
  private playerRebuildSeq: number = 0;
  /** 本次 loadAndPlay 开始前的旧歌进度：切歌瞬间会被清零，加载失败回滚时用来还原显示 */
  private preLoadProgress: number = 0;
  /** 本次 loadAndPlay 开始前的旧歌时长：同上 */
  private preLoadDuration: number = 0;
  /** 上一次向 AVSession 上报播放状态的时间戳，用于 timeUpdate 节流 */
  private lastSessionSyncAt: number = 0;
  /** timeUpdate 的 500ms 分桶游标，同桶内不重复推送 STORE_PROGRESS */
  private lastProgressBucket: number = -1;
  /** 记录已播放时长（秒），单曲循环 / 顺序播放结束时用来判断是否需要复位 */
  private lastDuration: number = 0;
  /** 已上报到 AVSession 的曲目时长（ms）：durationUpdate 到来时据此去重，避免重复补报 */
  private lastPublishedDurationMs: number = 0;
  /** 上一次上报元数据的曲目 id：换歌时复位 lastPublishedDurationMs（不同曲目时长相同也必须重报） */
  private lastMetadataAssetId: string = '';
  /** 封面 PixelMap 缓存：补报时长 / 信息合并重报时复用，不重复下载封面 */
  private coverCache: image.PixelMap | undefined;
  /** 封面缓存对应的曲目 id（缓存失效判定） */
  private coverCacheAssetId: string = '';

  // ===== 章节（分段）态：切章检测 + 按章取词（见「章节（分段）」小节） =====
  /** 章态归属曲目 id（换歌判定，与 updateSessionMetadata 的曲目变化同步） */
  private chaptersTrackId: string = '';
  /** 当前曲章节表（ChapterStore 发布回调写入，只读使用） */
  private trackChapters: VideoChapter[] = [];
  /** 当前章节下标（-1 = 无章节 / 不在任何章内 → 歌词回落整曲） */
  private currentChapterIndex: number = -1;
  /** 当前章节（currentChapterIndex 的派生缓存，-1 时 null） */
  private currentChapter: VideoChapter | null = null;
  /** 合成章级伪曲目（标题 / 歌手 / 缓存键），随章节切换重建 */
  private chapterTrack: Track | null = null;
  /** 切章歌词重发防抖定时器（-1 = 无待执行） */
  private chapterLyricTimer: number = -1;
  /** timeUpdate 维护的最近有效播放位置（秒）：章节表晚到时用它补判当前章 */
  private lastPositionSec: number = 0;
  /**
   * 桌面卡片同步监听器（CardPublisher 注册）：setStore 对
   * CURRENT_TRACK / IS_PLAYING / PROGRESS 三键变更时回调 key。
   * UIAbility 进程内直连（AppStorage 事件跨不了进程），卡片 Form
   * 扩展进程不经这里 —— 它自行读播放快照（双进程自给）。
   */
  private cardSyncListeners: ((key: string) => void)[] = [];

  /** 注册卡片同步监听器（CardPublisher.attach） */
  addCardSyncListener(listener: (key: string) => void): void {
    if (this.cardSyncListeners.indexOf(listener) < 0) {
      this.cardSyncListeners.push(listener);
    }
  }

  /** 通知卡片同步监听器（setStore 三键挂钩点） */
  private notifyCardSync(key: string): void {
    for (let i = 0; i < this.cardSyncListeners.length; i++) {
      try {
        this.cardSyncListeners[i](key);
      } catch (e) {
        console.error(`[MusicPlayer] card sync listener failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
      }
    }
  }

  /** 安全释放封面 PixelMap：重复释放 / 释放失败只留日志 */
  private releaseCoverPixelMapSafe(p: image.PixelMap): void {
    p.release().catch((e: BusinessError): void => {
      console.error(`release cover pixelMap failed: ${e.code} ${e.message}`);
    });
  }
  /** 已上报到 AVSession 的歌词 LRC 文本：时长补报等元数据重报时带上，不重复拼装 */
  private lastLyricText: string = '';
  /** 歌词已尝试（或已上报）对应的曲目 id：同曲重报不重复拉取歌词 */
  private lastLyricAssetId: string = '';
  /** 歌词请求令牌：切歌后在途旧结果必须丢弃，防止车机显示上一首的词 */
  private lyricFetchToken: number = 0;
  /** 已展开过的多 P 合集 bvid。避免切歌 / 重播同一合集时反复请求 view 接口。 */
  private expandedBvids: Set<string> = new Set<string>();
  /** 续播定位：loadAndPlay 在 avPlayer 进入 prepared 后跳转到该秒数（>0 表示需要续播） */
  private pendingSeekTo: number = -1;
  /** 续播后是否自动开始播放（配合 pendingSeekTo 使用，避免 prepared 阶段 seek 被丢弃） */
  private pendingAutoPlayAfterSeek: boolean = false;
  /** 冷启动从快照恢复后，用户首次点击播放时定位到的秒数（-1 表示无需定位） */
  private pendingResumePosition: number = -1;
  /** 进度落盘粗节流游标：timeUpdate 每 5s 才持久化一次进度，避免高频写 Preferences */
  private lastStatePersistAt: number = 0;
  /** 「上次听到」位置写入最近播放条目的节流游标（10s 一次；关键事件 force 立写不受限） */
  private lastRecentProgressAt: number = 0;
  /** 累计听歌时长的会话内增量（秒），攒满 LISTEN_FLUSH_SECONDS 落盘一次 */
  private listenAccumSeconds: number = 0;
  /** 上一次 timeUpdate 的时间戳；-1 表示尚未开始计时（暂停/切歌后复位） */
  private lastListenTickAt: number = -1;
  /** 听歌日记：当前播放会话开始 ms 时间戳；-1 = 无进行中的会话（结算后复位） */
  private diarySessionStartAt: number = -1;
  /** 听歌日记：当前会话累计有效收听 ms（与 listenAccumSeconds 同源同收口） */
  private diarySessionMs: number = 0;
  /** 听歌日记：会话开始时的曲目快照（切歌准备期旧音源仍在出声，结算归属用它防错位） */
  private diarySessionTrack: Track | null = null;
  /** 听歌日记：自然播完标记（completed / 片尾限定触发在结算前置位，close 时取走复位） */
  private diarySessionCompleted: boolean = false;
  /** seek 进行中标志：seek 真正生效（seekDone）前，抑制 timeUpdate 把滑块拽回旧位置 */
  private seeking: boolean = false;
  /** seek 开始时间戳，用于「长时间收不到 seekDone」的兜底解除抑制 */
  private seekStartedAt: number = 0;
  /**
   * prepared 态续播 seek 完成后再补 play 的挂起标志。
   * 部分系统版本 seek 未完成就 play 会把 seek 丢弃（表现为「续播却从 0:00 开始放」），
   * 故等 seekDone 再 play。
   */
  private playAfterSeekPending: boolean = false;
  /** playAfterSeekPending 的兜底定时器 id（seekDone 迟迟不来也要出声；-1 = 无定时器） */
  private playAfterSeekTimer: number = -1;
  /**
   * 按曲「限定播放进度」片尾限定点已触发标志（loadAndPlay 每轮起播复位）：
   * 防同一曲内重复触发 —— 触发一次切歌后，用户 seek 回区间内再听不二次切歌。
   */
  private outroSkipFired: boolean = false;
  /**
   * stopAtCurrent 主动停声标志：紧随的 stateChange('paused') 据此跳过
   * 「上次听到」覆写 —— 片尾限定/自然播完分支的 reset-to-0 不能被
   * 限定点位置回滚（否则最近播放点这首歌会从限定点续播、起播即跳下一首）。
   */
  private stoppingAtCurrent: boolean = false;
  /**
   * 本次 loadAndPlay 的起始定位秒数。
   * 准备期间 STORE_PROGRESS 已被清零、真实定位要等 prepared 后 seek 才生效——
   * 这段时间内任何落盘都必须用这个「意图位置」，见 savePlayerStateNow 注释。
   */
  private loadStartAt: number = 0;
  /** 音频被系统强制打断前是否正在播放，供打断结束（RESUME）时决定自动续播 */
  private wasPlayingBeforeInterrupt: boolean = false;
  /**
   * 「因通话而暂停」标志：挂断后据此自动恢复。
   * 不能复用 wasPlayingBeforeInterrupt —— pause()/play() 开头都会把它清掉
   * （防止上一打断周期残留意图错误拉起），通话暂停的恢复意图只能独立记。
   * 用户通话中手动暂停/播放会经 pause()/play() 开头作废本标志，挂断后不再自动恢复。
   */
  private pausedForCall: boolean = false;
  /** 电话状态订阅只挂一次（init 可能被多次调用） */
  private callWatchStarted: boolean = false;
  /**
   * 最近一次**成功加载出音源**的曲目，用于音源解析失败时把界面回滚回来。
   *
    * 背景：`playTrack` 是乐观更新——先把 STORE_CURRENT_TRACK 写成目标曲目再解析音源。
    * 一旦解析失败（视频已删、cid 错配、区域限制……），界面就停在「这首播不出来的歌」上，
    * 而音频其实还是上一首（压声后是被暂停的上一首，恢复播放仍是它），
    * 用户看到的就是「点了没换歌，除了音乐其他信息都加载了」。
    * 有这份快照才能在失败时把界面拉回真实正在播的那首。
    */
  private lastPlayableTrack: Track | null = null;
  /**
   * 「正在准备新音源」标志：从开始解析音源（view + playurl）、重建播放器，
   * 到新音源挂载完成为止。
   *
   * 为什么必须抑制这期间的进度回传：解析要发两次串行网络请求（数百 ms 到数秒）。
   * 点歌瞬间旧播放器已被 pauseOldSourceOnSwitch 压静音，但它的 timeUpdate
   * 停止前来得及按**上一首**的位置回调一拍；且加载失败 / 被连点作废时
   * 旧播放器可能恢复出声，位置仍是上一首的。
   * 若照常写入 STORE_PROGRESS，刚点的新歌进度条就会乱跳，而 5s 一次的落盘
   * 还会把上一首的位置存成新歌的续播点。
   * 参考实现（BiliMusic-main/service/PlayerController.ets）同样在 isPreparing 时直接 return。
   *
   * 同时 play() / pause() 在此期间只登记播放意图，不直接操作播放器
   * ——此刻 AVPlayer 正在被释放 / 重建，指针可能是空的。
   */
  private isPreparing: boolean = false;

  /**
   * 待补封面的曲目：轻元数据（标题/歌手/时长）已在加载链经 updateSessionMetadata
   * 即时上报，此处仅记录「封面 PixelMap 尚未确认补报」的曲目。
   *
   * 封面下载 + 解码要与 AVPlayer 的音频首包缓冲抢带宽，挂到 'playing' 状态
   * （或投播 pushCastItem 成功）再由 publishPendingCover 补报：声音先起、
   * 封面随后，锁屏封面晚一两秒无感。失败保持非空，暂停→恢复可重试；换歌时
   * 由加载链覆盖，销毁时统一清理。
   */
  private pendingMetadataTrack: Track | null = null;
  /** 预取下一首音源的定时器句柄（-1 = 无待执行的预取） */
  private prefetchTimer: number = -1;
  /** 本会话已预取过音源的曲目 id，防止对同一首反复解析 */
  private prefetchedIds: Set<string> = new Set<string>();
  /** 投播控制器（AVCastPicker 建立投播后由 setupCast 经 getAVCastController 获取；null = 未投播） */
  private castController: avSession.AVCastController | null = null;
  /** 投播进行中：远端为播放引擎（prepare+start 推 AVQueueItem），本机只解析直链不出声 */
  private casting: boolean = false;
  /** 最近一次 switchSource 成功挂载的在线直链：投播 mediaUri 的数据源 */
  private lastResolvedPlayUrl: string = '';
  /** 最近一次音源是否为本地文件（switchSourceLocal 成功置位）：本地文件跨设备不可访问，不投播 */
  private lastSourceLocal: boolean = false;
  /**
   * 远端支持的播控命令集合（getValidCommands / validCommandChange 维护）。
   * 空 = 尚未查询到，发送时不做白名单校验（best-effort 直发）。
   */
  private castValidCommands: Set<string> = new Set<string>();
  /**
   * 播放器重建互斥锁（promise 链）。
   *
   * 为什么必须有：ensurePlayer 内部有多个 await
   * （release 旧实例 → createAVPlayer），两次并发切歌交错执行时，**较早**那次
   * 调用的 createAVPlayer 可能**更晚** resolve，随后无条件执行
   * `this.avPlayer = player` 会把较新调用刚建好、已挂上音源的实例从指针上挤掉：
   * 被挤掉的实例失去唯一引用、监听也已摘除，永远不会被 release，
   * 旧歌就此在后台一直放、与新歌叠在一起。
   * 串行化后重建严格按发起顺序完成，最新一次加载必然最后重建、最终持有指针；
   * 中途产生的实例都会被下一次重建摘监听并 release，不再产生孤儿播放器。
   */
  private playerRebuildChain: Promise<void> = Promise.resolve();

  /**
   * init() 是否已完成。
   * initRest 与 loadContent 并行后，恢复链完成前用户可能已退后台 ——
   * 此时 savePlayerStateNow 必须静默跳过，否则会把空队列快照覆盖磁盘续播记录。
   */
  private initCompleted: boolean = false;

  /**
   * 队列已有变更、等待落盘。
   * 队列本体与标量状态分文件存（见 PlayerStateStore 头注释）：标量每次
   * save 都写（体量小），队列只在脏标置位时写（全量序列化，万首可达
   * 数 MB），避免 5s 进度节流把它拖成持续的主线程压力。
   */
  private queuePersistDirty: boolean = false;
  /** 队列落盘防抖定时器 id（-1 = 无待执行的落盘） */
  private queuePersistTimer: number = -1;

  static getInstance(): MusicPlayer {
    if (!MusicPlayer.instance) {
      MusicPlayer.instance = new MusicPlayer();
    }
    return MusicPlayer.instance;
  }

  async init(context: common.Context): Promise<void> {
    this.context = context;

    // 章节（分段）：ChapterStore 发布整表时回调本播放内核（切章检测 / 按章取词）。
    // 用回调注册而非互相 import，避免 ChapterStore ⇄ MusicPlayer 循环依赖。
    setChapterPublishListener((trackId: string, chapters: VideoChapter[]): void => {
      this.onChaptersPublished(trackId, chapters);
    });

    // AVPlayer 采用**每次换源时「摘监听 → release 旧的 → createAVPlayer 新的」**
    // （见 ensurePlayer / switchSource）。
    // 复用同一个实例做 reset() 的问题是：reset 会让旧音源上报一次 error，而 error 回调
    // 又去重试换源，于是 `reset → error → reload → reset` 正反馈，重试次数瞬间耗尽、
    // 播放器卡在 error/idle —— 表现就是「切哪首歌都没声音」。
    // 参考工程（BiliMusic-main/service/AudioPlayer.ets）正是每次 setSource 都换新实例。

    if (!this.session && context) {
      try {
        this.session = await avSession.createAVSession(context, 'BiliMusic', 'audio');
      } catch (e) {
        console.error(`create AVSession failed: ${JSON.stringify(e)}`);
      }
      if (this.session) {
        this.registerSessionEvents(this.session);
        // 后台长时任务的前置条件：AVSession 必须处于激活态。
        // 未激活时系统会以 SYSTEM_SUSPEND_AUDIO_PLAYBACK_NOT_USE_AVSESSION 挂起应用，
        // 表现就是「退到后台音乐就停、应用被回收」。
        try {
          await this.session.activate();
          const agent: object | null = await BackgroundPlayback.getInstance().getLaunchAgent(context);
          if (agent) {
            await this.session.setLaunchAbility(agent);
          }
        } catch (e) {
          console.error(`activate AVSession failed: ${JSON.stringify(e)}`);
        }
        // 媒体中心/车机（HiCar）能力声明（since 26）：真机 API 26 生效，
        // 低版本设备失败仅日志降级，不影响核心播控。
        this.declareSessionCapabilities(this.session);
        // 投播设备监听：AVCastPicker 选定设备后系统回调 outputDeviceChange，
        // 由此建立/拆除 AVCastController（见「投播」小节）
        this.registerCastDeviceListener(this.session);
        // 桌面歌词组件：系统侧可见性/锁定变化回写应用开关（见「桌面歌词」小节）
        this.registerDesktopLyricListeners(this.session);
      }
    }

    // 倍速值恢复：镜像由 EntryAbility 在 loadContent 前首发，这里读到的一定是真值
    this.playbackSpeed = (AppStorage.get(STORE_PLAYBACK_SPEED) as number) ?? 1.0;

    this.startAudioRouteWatch();
    // USB DAC 输出（阶段 1）：读偏好 + 探测支持 + 开监听 + 若开则重下发路由。
    // 放 init 早期、restoreState 之前；全程 try/catch，失败不影响播放。
    try {
      UsbDacManager.getInstance().resume();
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.warn(`usb dac resume failed: ${detail}`);
    }
    // 通话状态订阅：来电/通话中自动暂停，挂断自动恢复（见 startCallStateWatch）
    this.startCallStateWatch();
    // 音频会话停用监听（对账点 C）：系统停用（超时 / 被抢）即刻作废混音记账，
    // 让下一次「要出声」（play / loadAndPlay 的对账点）必然重开会话。
    this.attachAudioSessionDeactivatedListener();

    await this.restoreState();
    // 桌面歌词组件随会话销毁而消失：落盘 enabled=true 时冷启动按锁定态重新开启
    this.restoreDesktopLyric();
    // 定时停止跨进程重启恢复：AppSettings.sleepTimerEnd 在未来 → 按剩余时长
    // 重新武装 setTimeout（静默，不弹「已设置」toast）；已过期 → 清理落盘残留
    this.restoreSleepTimer();
    this.initCompleted = true;
  }

  /**
   * 订阅音频路由变化：**音乐流输出从蓝牙切走、且蓝牙设备确实断开时暂停**；
   * 反向迁移（**蓝牙耳机/音箱接入成为首选输出**）走「连接蓝牙自动播放」
   * （播放设置开关，默认关）；**输出从 USB（DAC）切走、且 USB 音频设备确实
   * 全部移除（拔出）时同样暂停**。
   *
   * 判据在 AudioRouteWatcher：监听**音乐流首选输出设备**（preferOutputDeviceChange
   * ForRendererInfo）而不是全局 deviceChange —— 后者不与音频流绑定（FAQ
   * faqs-audio-17），「蓝牙连着但用扬声器外放、锁屏时系统回收闲置蓝牙通路」会被
   * 误判成「蓝牙断开」而错误暂停。
   *
   * 为什么不能靠系统自动处理：耳机一断 / DAC 一拔，系统会把声音切到扬声器继续播，
   * 「耳边突然外放」比停下来更糟（用户会以为 App 出 bug）。
   *
   * 断开侧两条前置判断，避免无谓地打断用户：
   *   · 当前没有在播放 → 什么都不做（本来就没有声音要停）；
   *   · 正处在换源准备中（`isPreparing`）→ 交给 `pause()` 自己处理（它会把播放意图置 false，
   *     等音源就绪后不会自动出声，避免「暂停了却又接着播」）。
   *
   * 接入侧守卫链（任一不满足直接放弃，见 onBluetoothGained）：
   * 开关未开 / 已在播放 / 投播中 → 不动作；通过后延时 1.5s 复核（防 SCO 重协商等
   * 瞬态路由翻转）再 play() —— 无播放快照时 play() 静默 no-op（与「启动时自动
   * 播放」同一路径），与「蓝牙断开自动暂停」对称：断开即停、重连即续。
   * 进程被杀后无监听，属平台限制（开关副文案已注明「应用需在运行中」）。
   *
   * USB 侧（见 onUsbDacLost）：只认「USB → 非 USB」迁移 + USB 设备确实全部移除，
   * 用户把输出强选到扬声器（DAC 还插着）不打断；应用级强制路由不可用的机型上
   * 系统默认路由指向 DAC 的场景同样覆盖（判据对准音乐流实际输出，不依赖
   * UsbDacManager 的路由状态）。
   */
  private startAudioRouteWatch(): void {
    AudioRouteWatcher.getInstance().start((): void => {
      const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
      if (!playing) {
        return;
      }
      console.info('bluetooth lost while playing -> pause');
      this.pause();
      this.notifyHint('蓝牙已断开，已暂停播放');
    }, (): void => {
      this.onBluetoothGained();
    }, (): void => {
      this.onUsbDacLost();
    });
  }

  /**
   * USB DAC 输出丢失（音乐流首选输出「USB → 非 USB」迁移，且 USB 音频设备确实
   * 全部移除，即 DAC 拔出）→ 暂停播放。
   *
   * 与「蓝牙断开自动暂停」同源：DAC 拔出后系统会把声音切到手机扬声器继续播，
   * 「突然外放」比停下来更糟。用户在播控中心把输出强选到扬声器（DAC 还插着）
   * 不触发（AudioRouteWatcher 的迁移后核查已排除）。
   */
  private onUsbDacLost(): void {
    const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
    if (!playing) {
      return;
    }
    console.info('usb dac lost while playing -> pause');
    this.pause();
    this.notifyHint('USB DAC 已断开，已暂停播放');
  }

  /**
   * 蓝牙音频接入（首选输出「非蓝牙 → 蓝牙」迁移）→「连接蓝牙自动播放」：
   * 开关开、未在播放、非投播时，延时复核后从上次位置自动续播。
   * 手表手环不触发（AudioRouteWatcher 设备名过滤）；蓝牙之间切换不触发
   * （迁移口径只认「非蓝牙 → 蓝牙」）；应用未运行时无监听（平台限制）。
   */
  private onBluetoothGained(): void {
    // 开关就近读偏好（内存缓存）：低频事件不值得常驻 AppStorage 镜像
    if (!AppPreferences.getSettings().autoPlayOnBluetooth) {
      return;
    }
    // 已在播放：只是出声设备切换，不重复拉起
    const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
    if (playing) {
      return;
    }
    // 投播中：远端是播放引擎，本机蓝牙接入不该把声音抢回本机
    if (this.casting) {
      return;
    }
    // 延时 1.5s 复核：SCO/A2DP 重协商可能造成首选输出瞬态翻转，立刻续播会
    // 「连了一瞬又切走却开始放歌」；复核窗口内用户手动开播（已播放）或路由
    // 已离开蓝牙（isPreferredBluetooth=false）都放弃。
    setTimeout((): void => {
      const stillPlaying: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
      if (stillPlaying || this.casting) {
        return;
      }
      if (!AudioRouteWatcher.getInstance().isPreferredBluetooth()) {
        return;
      }
      console.info('bluetooth audio connected while idle -> auto resume (autoPlayOnBluetooth)');
      this.play();
      this.notifyHint('已连接蓝牙，自动继续播放');
    }, 1500);
  }

  /**
   * 订阅系统电话状态：**来电/通话中自动暂停音乐，挂断后自动恢复**。
   *
   * 为什么不能只靠音频焦点（onAudioInterrupt）：
   *   · 「与其他应用同时播放」开启时激活 CONCURRENCY_MIX_WITH_OTHERS，
   *     电话不抢焦点、不触发 interrupt —— 音乐与通话并存；
   *   · 通话结束后系统也未必派发 RESUME 事件。
   * 电话状态（observer.on('callStateChange')，API 6+，无需权限）是确定性信号。
   *
   * 与 onAudioInterrupt 的双路径互斥（非混音模式下来电两者都触发，顺序不定）：
   *   · observer 先到 → 本方法真 pause()（wasPlayingBeforeInterrupt 被 pause 清掉）→
   *     焦点 RESUME 到达时 onAudioInterrupt 无续播意图，由本方法 IDLE 分支恢复；
   *   · 焦点 FORCE+PAUSE 先到 → 状态已同步为未播放 → 本方法不动作不置标志 →
   *     由 onAudioInterrupt 的 RESUME 恢复，IDLE 分支因无标志不动作。
   * 两条恢复路径天然只有一条生效，不会双重恢复。
   */
  private startCallStateWatch(): void {
    if (this.callWatchStarted) {
      return;
    }
    this.callWatchStarted = true;
    try {
      // 不带 options 的重载监听所有卡槽（双卡全覆盖）；仅 state 对三方应用可读。
      observer.on('callStateChange', (data: observer.CallStateInfo): void => {
        const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
        plogInfo(`[CallState] state=${data.state} isPlaying=${playing} pausedForCall=${this.pausedForCall}`);
        if (data.state === call.CallState.CALL_STATE_IDLE) {
          // 挂断：只有「因通话暂停且用户没动过」才自动恢复
          if (!this.pausedForCall) {
            return;
          }
          this.pausedForCall = false;
          if (!playing) {
            this.play();
          }
          return;
        }
        // 响铃 / 拨出 / 通话中（RINGING/OFFHOOK/ANSWERED）。
        // 先 pause() 再置标志 —— pause() 开头会作废 pausedForCall，顺序反了标志就被自己清掉。
        if (playing) {
          this.pause();
          this.pausedForCall = true;
        }
      });
    } catch (e) {
      // 无蜂窝能力设备（模拟器 / 部分 WiFi-only 平板）：降级为不订阅，不影响其余功能
      console.warn(`callStateChange watch unavailable: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 按需申请蓝牙权限（user_grant，进程内一次）。
   *
   * 合规（应用市场审核）：
   *   · 「未见使用权限对应的产品或服务时，不得提前向用户申请权限」——
   *     不在启动链弹窗，只在真实使用场景（用户首次开始播放）触发；
   *   · 「申请权限须告知使用目的，禁止诱导欺骗授权」—— 播放内核拿不到
   *     UIContext，不能直接弹系统授权框，改为递增 STORE_BT_PERM_REQ_SEQ
   *     通知 Index 根页：先弹应用内弹窗说明用途，用户点「去授权」后
   *     才由 UI 侧调 requestPermissionsFromUser。
   *
   * 用途仅一个：读 `AudioDeviceDescriptor.name`，让 AudioRouteWatcher 能按
   * 设备名排除手表/手环，避免连接手表时误报「蓝牙已断开」。
   * 用户拒绝 → 名称为空 → 名称过滤失效，只剩「断开后剩余蓝牙设备核查」兜底，
   * 不影响正常播放。fire-and-forget，不阻塞播放链。
   */
  private requestBluetoothPermissionOnce(): void {
    if (this.bluetoothPermissionAsked) {
      return;
    }
    this.bluetoothPermissionAsked = true;
    const seq: number = AppStorage.get<number>(STORE_BT_PERM_REQ_SEQ) ?? -1;
    AppStorage.setOrCreate(STORE_BT_PERM_REQ_SEQ, seq + 1);
  }

  /**
   * 把当前播放会话落盘（PlayerStateStore 双文件，见其头注释）。
   * 调用点：切歌 / 播放 / 暂停 / 跳转 / 队列或模式变化（见各对外方法），
   * 以及 timeUpdate 的 5s 粗节流。写入是 fire-and-forget，失败仅记日志
   * （队列写失败会置回脏标，等下次 save 重写）。
   *
   * 标量状态每次都写；队列仅在脏标置位（markQueueDirty）时全量重写。
   *
   * progressOverride：加载音源期间 STORE_PROGRESS 已被清零、
   * 真实定位要等 prepared 后 seek 才生效——此时落盘必须显式传「意图位置」，
   * 否则快照会被写成 progress:0（用户点「继续播放」的瞬间就把磁盘上的续播点清零，
   * 缓冲中退出 / 解析失败即永久从头播）。undefined / 负数 = 按 STORE_PROGRESS 现值。
   *
   * EntryAbility.onBackground 的退出兜底也会调用本方法。
   */
  savePlayerStateNow(progressOverride?: number): void {
    if (!this.initCompleted) {
      // 播放器尚未恢复完成：禁止用空状态覆盖磁盘上的续播快照
      return;
    }
    const cur: Track | null = (AppStorage.get(STORE_CURRENT_TRACK) as Track) ?? null;
    const liveProgress: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
    const state: PersistedPlayerState = {
      currentTrack: cur ? slimTrack(cur) : null,
      currentIndex: this.currentIndex,
      progress: progressOverride !== undefined && progressOverride >= 0 ? progressOverride : liveProgress,
      duration: (AppStorage.get(STORE_DURATION) as number) ?? 0,
      repeatMode: this.repeatMode,
      isShuffled: this.isShuffled,
      isPlaying: (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false,
      savedAt: Date.now()
    };
    writePlayerStateFile(state).catch((e: Error): void => {
      console.error(`savePlayerState failed: ${e.message}`);
    });
    if (this.queuePersistDirty) {
      this.queuePersistDirty = false;
      const slim: Track[] = this.queue
        .slice(0, MAX_PERSISTED_QUEUE_TRACKS)
        .map((t: Track): Track => slimTrack(t));
      writePlayerQueueFile(slim).catch((e: Error): void => {
        // 写失败置回脏标：下次 save（最快 5s 节流 / 任意播放事件）重写，
        // 不能让「这次没写成」静默演化成「重启后队列回退」。
        this.queuePersistDirty = true;
        console.error(`savePlayerQueue failed: ${e.message}`);
      });
    }
    // 顺带节流记录当前曲目到「最近播放」条目的上次听到位置（失败不影响播放）：
    // 本方法的既有挂点（5s timeUpdate / 播放 / 暂停 / seek / 后台 / release）免费复用，
    // 无需为位置记忆另设一套触发链。
    this.recordRecentProgress(progressOverride);
  }

  /**
   * 退后台时的强制落盘钩子（EntryAbility.onBackground 调用）。
   *
   * 划卡杀进程时 onDestroy 不保证被调，onBackground 是最后一个可靠时机；
   * savePlayerStateNow 内的最近播放进度走 10s 节流，这里必须 force 立写，
   * 否则「播放中直接划走」且距上次节流写不足 10s，最后一拍位置照样丢。
   * （isPreparing 守卫仍生效：缓冲中 STORE_PROGRESS 是旧曲陈旧值，跳过不写。）
   */
  persistPlaybackSnapshotNow(): void {
    this.savePlayerStateNow();
    this.recordRecentProgress(undefined, true);
  }

  /**
   * 标记队列已变更、待落盘。
   * 供两类调用方：自身不触发 save 的 mutator（addToQueue / playNext /
   * removeFromQueue 等——统一经 500ms 防抖收口，批量加歌只落一次盘），
   * 以及 setQueue / playNow / clearQueue 这类紧接着 savePlayerStateNow 的
   * 路径（先置脏，随后的 save 把队列一并写出，防抖定时器空转一次）。
   */
  private markQueueDirty(): void {
    if (!this.initCompleted) {
      return;
    }
    this.queuePersistDirty = true;
    if (this.queuePersistTimer !== -1) {
      return;
    }
    this.queuePersistTimer = setTimeout((): void => {
      this.queuePersistTimer = -1;
      if (this.queuePersistDirty) {
        this.savePlayerStateNow();
      }
    }, QUEUE_PERSIST_DEBOUNCE_MS);
  }

  /**
   * 冷启动恢复上次播放记录。
   * 仅恢复「记录」（曲目 / 队列 / 进度 / 模式），并挂起为暂停态 + 记一个续播定位，
   * 等用户点播放再真正加载音源并 seek 到原位置——避免无交互冷启动就自动出声。
   * 双文件只认「同时有效」：标量在、队列缺失/损坏按无快照处理（半份快照
   * 恢复出来的 currentIndex 会指错歌）。读不到新文件时尝试旧 Preferences
   * 快照的一次性迁移。没有快照或快照无曲目时直接返回，不污染首启体验。
   */
  private async restoreState(): Promise<void> {
    const state: PersistedPlayerState | null = await readPlayerStateFile();
    if (!state || !state.currentTrack) {
      await this.restoreLegacyState();
      // 队列降级恢复：标量快照损坏/丢失（历史版本划卡杀进程把
      // player_state.json 截成 0 字节——onBackground 强制落盘的
      // open(TRUNC)→write 被 SIGKILL 掐在中间）而队列文件完好
      //（队列仅在变更时写，案发时无在途写）时，不能整体放弃：
      // 恢复队列本体、游标回队头、进度归零，损失仅「续播点」。
      // 不做这层的话卡片冷启动点播放会因无 currentTrack 静默 no-op
      //（表现「点了没反应」且零报错）。
      if (this.queue.length === 0) {
        const degradedQueue: PersistedPlayerQueue | null = await readPlayerQueueFile();
        if (degradedQueue !== null && Array.isArray(degradedQueue.queue)
          && degradedQueue.queue.length > 0) {
          const degradedTrack: Track = degradedQueue.queue[0];
          const degraded: PersistedPlayerState = {
            currentTrack: degradedTrack,
            currentIndex: 0,
            progress: 0,
            duration: 0,
            repeatMode: RepeatMode.NONE,
            isShuffled: false,
            isPlaying: false,
            savedAt: Date.now()
          };
          console.info('restoreState: scalar snapshot lost, degraded restore from queue');
          this.applyRestoredState(degraded, degradedTrack, degradedQueue.queue);
        }
      }
      return;
    }
    const queueSnap: PersistedPlayerQueue | null = await readPlayerQueueFile();
    if (!queueSnap || !Array.isArray(queueSnap.queue)) {
      return;
    }
    this.applyRestoredState(state, state.currentTrack, queueSnap.queue);
  }

  /**
   * 旧版快照迁移（覆盖安装后首次启动走一次）。
   * 旧快照受 Preferences 单值上限约束，队列已被截到 ~10 首——迁多少算多少；
   * 转存进双文件后删除旧键，之后不再走这条路径。
   */
  private async restoreLegacyState(): Promise<void> {
    const snapshot: LegacyPlayerStateSnapshot | null =
      AppPreferences.getPlayerState<LegacyPlayerStateSnapshot>();
    if (!snapshot || !snapshot.currentTrack) {
      return;
    }
    const track: Track = snapshot.currentTrack;
    const legacyQueue: Track[] = Array.isArray(snapshot.queue) ? snapshot.queue : [];
    const state: PersistedPlayerState = {
      currentTrack: track,
      currentIndex: typeof snapshot.currentIndex === 'number' ? snapshot.currentIndex : -1,
      progress: snapshot.progress ?? 0,
      duration: snapshot.duration ?? 0,
      repeatMode: snapshot.repeatMode ?? RepeatMode.NONE,
      isShuffled: snapshot.isShuffled ?? false,
      // 迁移只恢复「记录」，与正常恢复一致：挂起为暂停态等用户点播放
      isPlaying: false,
      savedAt: Date.now()
    };
    this.applyRestoredState(state, track, legacyQueue);
    const slim: Track[] = legacyQueue
      .slice(0, MAX_PERSISTED_QUEUE_TRACKS)
      .map((t: Track): Track => slimTrack(t));
    writePlayerStateFile(state).catch((e: Error): void => {
      console.error(`migrate playerState failed: ${e.message}`);
    });
    writePlayerQueueFile(slim).catch((e: Error): void => {
      console.error(`migrate playerQueue failed: ${e.message}`);
    });
    AppPreferences.remove(PREF_PLAYER_STATE).catch((e: Error): void => {
      console.error(`remove legacy playerState failed: ${e.message}`);
    });
  }

  /** 把恢复出的快照套进运行时状态（正常恢复与旧版迁移共用）。 */
  private applyRestoredState(state: PersistedPlayerState, track: Track, restoredQueue: Track[]): void {
    // 持久化边界消毒：JSON.parse 无类型校验，旧版本/损坏快照可能缺必填字段
    //（coverUrl: undefined 之类）—— 坏数据进 STORE_CURRENT_TRACK 会让播放页
    // onTrackChanged 抛未捕获 TypeError（点迷你条进播放页瞬间闪退的根因之一）。
    // 快路径（字段完好）原对象返回，万首队列近零开销；顺带滤掉损坏快照里的
    // null / 非对象条目（同 LibraryStore 对 slimTrack 输入的防御口径）。
    const safeTrack: Track = sanitizePersistedTrack(track);
    const safeQueue: Track[] = [];
    for (let i = 0; i < restoredQueue.length; i++) {
      const t: Track = restoredQueue[i];
      if (t !== null && typeof t === 'object') {
        safeQueue.push(sanitizePersistedTrack(t));
      }
    }
    this.queue = safeQueue;
    this.shuffledQueue = this.shuffle(this.queue);
    this.currentIndex = typeof state.currentIndex === 'number' ? state.currentIndex : -1;
    // 越界夹取：队列被条数上限截尾 / 旧迁移数据异常时，把游标拉回有效区间
    if (this.queue.length === 0) {
      this.currentIndex = -1;
    } else if (this.currentIndex < 0) {
      this.currentIndex = 0;
    } else if (this.currentIndex >= this.queue.length) {
      this.currentIndex = this.queue.length - 1;
    }
    this.repeatMode = state.repeatMode ?? RepeatMode.NONE;
    this.isShuffled = state.isShuffled ?? false;

    this.setStore(STORE_CURRENT_TRACK, safeTrack);
    this.syncQueue();
    this.setStore(STORE_REPEAT_MODE, this.repeatMode);
    this.setStore(STORE_SHUFFLE, this.isShuffled);

    const pos: number = state.progress ?? 0;
    this.setStore(STORE_PROGRESS, pos);
    this.setStore(STORE_DURATION, state.duration ?? 0);
    // 暂停态恢复：不自动出声，等待用户点击继续
    this.setStore(STORE_IS_PLAYING, false);
    this.pendingResumePosition = pos > 0 ? pos : -1;
  }

  private setStore(key: string, value: Object | null): void {
    if (value === null) {
      AppStorage.delete(key);
    } else {
      AppStorage.setOrCreate(key, value);
    }
    // 桌面卡片实时推送挂钩：只对卡片关心的四键通知，其余键（队列 / 模式 /
    // loading 等）高频且卡片不消费，不进通知以免 CardPublisher 无谓醒来。
    // SLEEP_TIMER_END 低频（仅定时开关触发），LockScreenCard 的 chip 依赖它刷新。
    if (key === STORE_CURRENT_TRACK || key === STORE_IS_PLAYING || key === STORE_PROGRESS
      || key === STORE_SLEEP_TIMER_END) {
      this.notifyCardSync(key);
    }
  }

  private syncQueue(): void {
    this.setStore(STORE_QUEUE, this.queue);
  }

  private displayQueue(): Track[] {
    return this.isShuffled ? this.shuffledQueue : this.queue;
  }

  /**
   * 播放状态与后台长时任务保持同步：播放中申请 AUDIO_PLAYBACK，暂停/结束时释放。
   * 不做这步，退到后台后进程会被系统挂起，音乐停止、应用被回收。
   */
  private syncBackgroundTask(playing: boolean): void {
    if (!this.context) {
      return;
    }
    const bg: BackgroundPlayback = BackgroundPlayback.getInstance();
    if (playing) {
      bg.start(this.context).catch((e: Error): void => {
        console.error(`start continuousTask failed: ${JSON.stringify(e)}`);
      });
    } else {
      bg.stop(this.context).catch((e: Error): void => {
        console.error(`stop continuousTask failed: ${JSON.stringify(e)}`);
      });
    }
  }

  private registerAvPlayerEvents(player: media.AVPlayer): void {
    player.on('stateChange', (state: string): void => {
      this.playerState = state;
      plogInfo(`avplayer state -> ${state}`);
      if (state === 'initialized') {
        // audioRendererInfo 的合法设置窗口是 idle/initialized；实测部分系统版本在
        // idle 态（createAVPlayer 刚返回）直接报 5400102「unsupport to set audio
        // renderer info」，挪到这里（setMediaSource 已被接受之后）最稳。
        this.applyRendererInfoInInitialized(player);
        // prepare 看门狗：setMediaSource 的 rejection 被吞（部分系统版本返回
        // undefined）后，状态机会永远停在 initialized，**没有任何事件**再上来。
        // 20s 无进展就主动走 recoverFromStall（换备用直链 / 重解析）。
        this.startPrepareWatchdog();
        // prepare() 返回 Promise，必须接住：拒绝时若不处理，未处理的 rejection
        // 会让状态机静默停在 initialized，表现为「点了歌一直转圈、永远不出声」。
        player.prepare().catch((e: BusinessError): void => {
          plogError(`prepare failed: ${e.code} ${e.message}`);
          this.isPreparing = false;
          this.setStore(STORE_LOADING_AUDIO, false);
          // 看门狗刻意**不**取消：prepare 拒绝后状态机仍停在 initialized，
          // 看门狗是这一僵局的唯一自愈出口（超时后走 recoverFromStall）。
        });
      } else if (state === 'prepared') {
        this.cancelPrepareWatchdog();
        // 倍速补应用：换源每次重建 AVPlayer，不补的话切歌后倍速悄悄变回 1.0
        this.applySpeedOnPrepared(player);
        // 单曲音量增益重查：当前曲在 TrackVolumeStore 的记录（无记录 = 0dB 默认）
        this.loadTrackVolume();
        // 单曲音量增益补应用：与倍速同一套「换源重建、prepared 重补」机制
        this.applyTrackVolumeOnPrepared(player);
        // 首次出声淡入（会话级一次性）：出声前归零音量，playing 时启动斜坡爬坡
        this.zeroVolumeForFirstFade(player);
        if (this.pendingSeekTo >= 0) {
          // 续播 / 切歌后定位：必须在 prepared 之后再 seek，否则 seek 会被丢弃
          const target: number = this.pendingSeekTo;
          this.pendingSeekTo = -1;
          const doPlay: boolean = this.pendingAutoPlayAfterSeek;
          this.pendingAutoPlayAfterSeek = false;
          // 曲末兜底：源条目 duration 未知（=0，如循环榜聚合行）时，
          // rememberedStartSec 的「距结尾不足 RESUME_TAIL_SEC 不续播」保护
          // 因 dur<=0 被跳过，lastPosSec ≈ 曲末的续播请求一路放行到这里。
          // prepared 才拿得到真实时长：定位点已进片尾（或超出时长，数据异常）
          // 就改为从头播 —— 否则起播即 completed 自动切歌，用户感知
          // 「点的是 A，播出来的是队列里的 B」（循环榜点分 P 播成第一首的根因）。
          let seekTarget: number = target;
          const realDurSec: number = player.duration > 0 ? player.duration / 1000 : 0;
          // 片尾限定感知：限定点（时长 − 片尾秒数）即该曲「有效结尾」，
          // 快照恢复 / 续播定位落进限定区一律从头播 —— 否则起播即触发
          // 片尾跳过自动切歌（与 rememberedStartSec 读侧兜底同口径；
          // outroSec = 0 时退化为既有 RESUME_TAIL_SEC 曲末兜底）
          const guardTrack: Track | null = this.currentTrackSnapshot();
          const tailGuardSec: number = Math.max(RESUME_TAIL_SEC,
            guardTrack !== null ? skipOutroSecOf(guardTrack.id) : 0);
          if (realDurSec > 0 && seekTarget >= realDurSec - tailGuardSec) {
            plogWarn(`resume position ${seekTarget}s at/after effective tail of ${realDurSec}s, restart from 0`);
            seekTarget = 0;
          }
          // 与公开 seek() 同款抑制——seekDone 前旧位置的
          // timeUpdate 不能把 STORE_PROGRESS 写回去，否则续播进度显示会被拽回 0
          this.seeking = true;
          this.seekStartedAt = Date.now();
          try {
            player.seek(seekTarget * 1000);
          } catch (e) {
            console.error(`seek on prepared failed: ${JSON.stringify(e)}`);
            this.seeking = false;
            this.lastProgressBucket = -1;
          }
          if (doPlay && !this.casting) {
            // 不背靠背 play——部分系统版本 prepared 态 seek 未完成
            // 就 play 会丢弃 seek（表现为「续播却从头播」）。挂起等 seekDone 再播；
            // seekDone 2.5s 不来则兜底播放（对齐 timeUpdate 里的抑制兜底时长）
            // ⚠️ 投播中（casting）例外：本机只解析直链不出声，
            // 远端定位由 pushCastItem(startAt) 的 startPosition 承担
            this.playAfterSeekPending = true;
            if (this.playAfterSeekTimer !== -1) {
              clearTimeout(this.playAfterSeekTimer);
            }
            this.playAfterSeekTimer = setTimeout((): void => {
              this.playAfterSeekTimer = -1;
              // 双保险——万一定时器漏清（理论上已被
              // detachAndClearPlayer 收掉），实例已被换掉也绝不补播
              if (this.playAfterSeekPending && player === this.avPlayer) {
                this.playAfterSeekPending = false;
                this.seeking = false;
                this.lastProgressBucket = -1;
                player.play().catch((e: BusinessError): void => {
                  console.error(`play after seek (fallback timer) failed: ${e.code} ${e.message}`);
                });
              }
            }, 2500);
          }
        } else if (this.shouldAutoplay) {
          if (this.casting) {
            // 投播中：本机换源只为解析直链 + 更新元数据/队列，绝不出声；
            // 远端起播由换源成功点的 pushCastItem 驱动
            console.info('[Cast] suppress local autoplay on prepared');
          } else {
            player.play().catch((e: BusinessError): void => {
              console.error(`autoplay failed: ${e.code} ${e.message}`);
            });
          }
        }
      } else if (state === 'playing') {
        // 首次出声：音量已在 prepared 时归零，现在开始线性爬到满音量
        this.startFirstFadeRamp(player);
        this.setStore(STORE_IS_PLAYING, true);
        // 真正出声了：把延迟的会话元数据（含封面）现在才发，不再与首包缓冲抢带宽
        this.flushPendingMetadata();
        this.updateSessionState();
        this.syncBackgroundTask(true);
      } else if (state === 'paused') {
        // stopAtCurrent 主动停声：位置已由片尾限定/自然播完分支 reset 为 0，
        // 这里不能用限定点位置覆写「上次听到」。一次性消费。
        const stoppingNow: boolean = this.stoppingAtCurrent;
        this.stoppingAtCurrent = false;
        this.setStore(STORE_IS_PLAYING, false);
        this.updateSessionState();
        // 准备新音源期间不停后台长任务：上面的 pauseOldSourceOnSwitch 刚把
        // 旧播放器压静音，新音源的解析 / 挂载还在途。此刻停任务，用户恰好
        // 切后台就会进程挂起、加载链中断（旧逻辑靠旧歌持续出声维持任务，
        // 压声后必须显式保留）。新音源真正出声时 'playing' 分支会重新同步。
        if (!this.isPreparing) {
          this.syncBackgroundTask(false);
        }
        // 停止听歌计时并立即落盘已累计的整数部分：
        // 暂停后到下次恢复之间的空白不计入（由游标复位实现）
        this.finalizeListenSegment();
        // 用户暂停 / 音频打断即写「上次听到」位置，不等 10s 节流：
        // 暂停后随时可能杀进程，此刻的位置必须已经在盘上
        // （stopAtCurrent 主动停声除外 —— 位置已由触发分支 reset 为 0）
        if (!stoppingNow) {
          this.recordRecentProgress(undefined, true);
        }
      } else if (state === 'completed') {
        // 听歌日记：自然播完，结算的会话带 completed 标记
        this.diarySessionCompleted = true;
        // 听完一首歌是高频的「停止点」，攒在内存里的余量马上落盘，
        // 用户听完就杀 App 也不丢
        this.finalizeListenSegment();
        // 听完重置位置为 0：条目不再显示「上次听到」、下次点击从头播
        this.recordRecentProgress(0, true);
        // 听后缓存触发：自然听完才缓存整首。
        // 必须赶在 handleEnded 之前取快照 —— 自动切歌会立刻覆盖当前曲目。
        // fire-and-forget：缓存链路自身吞掉全部异常，不影响播完收尾。
        this.tryCacheListenedTrack();
        this.handleEnded();
      } else if (state === 'error') {
        // 背保：error 回调吞掉过增益归因错误后，若实为音源真错误，
        // 状态机转入 error 态时补触发恢复（一次性标志防重复触发；
        // 正常路径的恢复仍由 on('error') 驱动，本分支只兜误吞场景）。
        if (this.gainErrorSwallowed) {
          this.gainErrorSwallowed = false;
          this.recoverFromStall();
        }
      }
    });

    player.on('timeUpdate', (time: number): void => {
      // ⚠️ 累计听歌时长必须放在「准备中」判断**之前**：
      // 正常换源空窗已被 pauseOldSourceOnSwitch 压静音（无 tick、不计听时），
      // 但压声是异步 Promise、暂停落地前的最后一拍仍是真实听掉的时间，
      // 不能丢。无声的换源空窗由 detachAndClearPlayer 复位游标兜住。
      this.accumulateListenTime();
      // ⚠️ 正在准备新音源（解析 + 重建播放器）期间，出声的仍是**上一首**，
      // 它的 timeUpdate 会按旧位置回调。此时若写进度，新歌的进度条会乱跳，
      // 5s 一次的落盘还会把上一首的位置存成新歌的续播点。直接 return 最干净。
      if (this.isPreparing) {
        return;
      }
      // 暂停淡出在途（淡入淡出档位开启时按了暂停，停声尚未落定）：进度停在
      // 按下瞬间即可（恢复首帧对齐，≤ 档位时长偏差）；继续推送会把暂停点写歪。
      if (this.fadeOutTimer !== -1) {
        return;
      }
      // 按曲「限定播放进度」片尾限定点：到达 时长-片尾秒数 即视为自然播完，
      // 与 AVPlayer 'completed' 完全同口径收尾（听歌时长落盘 / 最近播放清零 /
      // 听后缓存）后按播放模式自动切歌。实时查表（Map.get 每 100ms 一次成本
      // 可忽略）—— 用户对当前曲保存片尾限定后立即生效，无需重播。
      const rangeTrack: Track | null = this.currentTrackSnapshot();
      if (rangeTrack !== null) {
        const outroSec: number = skipOutroSecOf(rangeTrack.id);
        if (!this.casting && !this.outroSkipFired && outroSec > 0
          && this.lastDuration > 0 && time / 1000 >= this.lastDuration - outroSec) {
          // 终点必须晚于限定起点：起播点已越过终点时不触发，
          // 否则会「起播即切歌 → 下一首」形成无听觉意义的连环切歌
          const headSec: number = skipIntroSecOf(rangeTrack.id);
          if (this.lastDuration - outroSec > headSec) {
            this.outroSkipFired = true;
            // 听歌日记：片尾限定触发视同自然播完，结算的会话带 completed 标记
            this.diarySessionCompleted = true;
            this.finalizeListenSegment();
            this.recordRecentProgress(0, true);
            this.tryCacheListenedTrack();
            this.handleEnded();
            return;
          }
        }
      }
      // ⚠️ 官方文档：timeUpdate **默认每 100ms 上报一次**（不是 1s）。
      // 若每次原样写进 AppStorage，播放页每秒会重渲染 10 次
      // （旋转唱片动画 + Swiper + 歌词 List 全在被重建），
      // 拖进度条这种跟手手势会被拖帧，表现为「拖不动 / 拖了又跳回去」。
      // 因此按 500ms 分桶，同一桶内不推送（进度文字按秒显示，视觉无损）。
      // 另：seek 是异步的，seek 真正生效（seekDone）前，timeUpdate 仍会按旧位置回调，
      // 若此时把 STORE_PROGRESS 写回去，滑块就会被拽回旧位置——这就是「拖了又跳回去」。
      // 故 seeking 期间抑制进度推送，仅保留会话/落盘同步。
      if (this.seeking) {
        // 兜底：seek 超过 2.5s 仍未收到 seekDone，强制解除抑制，避免进度条卡死
        if (Date.now() - this.seekStartedAt > 2500) {
          this.seeking = false;
          this.lastProgressBucket = -1;
        }
      }
      const bucket: number = Math.floor(time / PROGRESS_PUSH_INTERVAL_MS);
      if (!this.seeking && bucket !== this.lastProgressBucket) {
        this.lastProgressBucket = bucket;
        this.setStore(STORE_PROGRESS, time / 1000);
      }
      // 章节（分段）：跨越章边界即切段（未换章时空转，代价只是一次数组比较）
      if (!this.seeking) {
        this.lastPositionSec = time / 1000;
        this.recomputeChapterIndex(this.lastPositionSec);
      }
      // 会话位置按 1s 节流上报：既让播控中心进度准确，也避免系统因
      // 「AVSession 长期不更新」判定播放未运行而挂起长时任务。
      const now: number = Date.now();
      if (now - this.lastSessionSyncAt >= 1000) {
        this.lastSessionSyncAt = now;
        this.updateSessionState();
      }
      // 进度落盘粗节流：前台每 5s 保证重启后能恢复到大致位置；后台播放拉长到
      // 30s 降低写盘频率 —— EntryAbility.onBackground 已有兜底落盘，回前台后
      // 此处自动切回 5s 档，无数据丢失窗口。
      // 标志缺失（启动早期）=== false 不成立，按前台 5s 处理。
      const persistGapMs: number =
        AppStorage.get<boolean>(STORE_APP_FOREGROUND) === false ? 30000 : 5000;
      if (now - this.lastStatePersistAt >= persistGapMs) {
        this.lastStatePersistAt = now;
        this.savePlayerStateNow();
      }
    });

    player.on('durationUpdate', (duration: number): void => {
      this.lastDuration = duration / 1000;
      this.setStore(STORE_DURATION, this.lastDuration);
      // 列表侧没有时长的曲目，首次 setAVMetadata 不带 duration（横幅画不出进度条 / 时间）。
      // 真实时长解析出来后整体补报一次元数据；已报过相同时长则跳过。
      this.republishSessionDuration();
      // 本地文件：真实时长就位后反算实测码率回显
      // （在线音源的 bandwidth 来自 playurl 解析，不走这里）
      this.backfillLocalBitrate(duration);
    });

    player.on('error', (err: object): void => {
      plogError(`AVPlayer error: ${JSON.stringify(err)}`);
      // 换源时旧实例已 detach + release，它的 error 不会走到这里，
      // 所以这里收到的必定是**当前音源**的真实错误。
      // 单曲音量增益归因护栏（须在恢复动作之前）：setLoudnessGain 的错误也走本
      // 回调（文档口径）。若 3s 窗口内派发过 setLoudnessGain 且状态机仍健康
      // （未转入 error 态），判定为属性级失败（如高清通路不支持增益设置）而
      // 非音源故障 —— 标记会话级降级并直接返回，绝不触发换链重试。
      // 若实为音源真错误，状态机随后转入 error 态，stateChange('error')
      // 背保会补触发 recoverFromStall。
      if (Date.now() - this.gainCallAt < 3000
        && (this.playerState === 'prepared' || this.playerState === 'playing'
          || this.playerState === 'paused' || this.playerState === 'completed')) {
        this.gainUnsupported = true;
        this.gainErrorSwallowed = true;
        plogWarn('setLoudnessGain rejected on healthy pipeline, degrade to attenuation-only for this session');
        return;
      }
      this.cancelPrepareWatchdog();
      this.isPreparing = false;
      // 续播 seek→play 挂起中出错：取消挂起的 play 与兜底定时器，
      // 否则定时器会对已进入 error 态的实例调 play，错误路径再多绕一圈
      this.playAfterSeekPending = false;
      if (this.playAfterSeekTimer !== -1) {
        clearTimeout(this.playAfterSeekTimer);
        this.playAfterSeekTimer = -1;
      }
      this.setStore(STORE_LOADING_AUDIO, false);
      this.setStore(STORE_IS_PLAYING, false);
      // 播放已中断，及时释放长时任务，避免通知栏残留一条无声音的任务
      this.syncBackgroundTask(false);
      // 出错属于「不是正常停止」：把已听时长立刻收尾落盘，别等攒满阈值
      this.finalizeListenSegment();
      // 统一恢复入口：备用直链 → 重解析 → 重试耗尽才提示失败
      this.recoverFromStall();
    });

    // seek 真正生效后，解除进度抑制，让 timeUpdate 重新驱动滑块到目标位置
    player.on('seekDone', (seekDoneTime: number): void => {
      this.seeking = false;
      this.lastProgressBucket = -1;
      // 片尾限定触发资格重置：成功定位到限定点之前 === 新一轮播放，
      // 重新拥有「到达限定点即视为播完」。统一覆盖三条路径 ——
      // 单曲循环重播 / completed 态播放键重播 / 用户拖回限定点之前；
      // 定位到限定点之后不重置（维持已触发语义）。不能提前到 seek 派发时：
      // seekDone 前 timeUpdate 仍按旧位置（限定点）回调，提前复位会在
      // 限定点反复触发形成切歌风暴。实例守卫：旧实例迟到的 seekDone
      // 不碰新曲状态（loadAndPlay 已复位，此处纯双保险）。
      if (player === this.avPlayer && this.outroSkipFired) {
        const rearmTrack: Track | null = this.currentTrackSnapshot();
        if (rearmTrack !== null) {
          const rearmOutro: number = skipOutroSecOf(rearmTrack.id);
          if (rearmOutro > 0 && this.lastDuration > 0
            && seekDoneTime / 1000 < this.lastDuration - rearmOutro) {
            this.outroSkipFired = false;
          }
        }
      }
      // prepared 态续播 seek 完成，补上被挂起的 play
      if (this.playAfterSeekPending) {
        this.playAfterSeekPending = false;
        if (this.playAfterSeekTimer !== -1) {
          clearTimeout(this.playAfterSeekTimer);
          this.playAfterSeekTimer = -1;
        }
        player.play().catch((e: BusinessError): void => {
          console.error(`play after seekDone failed: ${e.code} ${e.message}`);
        });
      }
    });

    player.on('audioInterrupt', (event: audio.InterruptEvent): void => {
      this.onAudioInterrupt(event);
    });
  }

  private currentTrackSnapshot(): Track | null {
    return (AppStorage.get(STORE_CURRENT_TRACK) as Track) ?? null;
  }

  private registerSessionEvents(session: avSession.AVSession): void {
    try {
      session.on('play', (): void => {
        this.play();
      });
      session.on('pause', (): void => {
        this.pause(true);
      });
      session.on('seek', (time: number): void => {
        this.seek(time / 1000);
      });
      session.on('playNext', (): void => {
        this.next();
      });
      session.on('playPrevious', (): void => {
        this.prev();
      });
      // 媒体中心 / HiCar 车机卡片扩展命令：快进快退 / 收藏 / 倍速 / 播放模式。
      // fastForward/rewind 的 time 单位毫秒，缺省 15s（与 AVMetadata.skipIntervals 一致）。
      session.on('fastForward', (time?: number): void => {
        this.seekBy((time ?? 15000) / 1000);
      });
      session.on('rewind', (time?: number): void => {
        this.seekBy(-(time ?? 15000) / 1000);
      });
      // 车机收藏键：assetId 校验为当前曲才执行，防止误翻其他曲目
      session.on('toggleFavorite', (assetId: string): void => {
        const current: Track | null = this.currentTrackSnapshot();
        if (current !== null && current.id === assetId) {
          this.toggleLike(current);
        }
      });
      session.on('setSpeed', (speed: number): void => {
        this.setPlaybackSpeed(speed);
      });
      session.on('setLoopMode', (mode: avSession.LoopMode): void => {
        const mapped: RepeatMode | null = loopModeToRepeatMode(mode);
        if (mapped !== null) {
          this.setRepeatMode(mapped);
        }
      });
    } catch (e) {
      console.error(`register session events failed: ${JSON.stringify(e)}`);
    }
  }

  // ───────────────────────── 投播（AVCastController） ─────────────────────────
  //
  // 架构：AVCastPicker 选设备 → outputDeviceChange(STATE_CONNECTED) → setupCast
  // 拿控制器。远端为播放引擎：prepare + start 推 AVQueueItem（mediaUri 用
  // switchSource 记录的解析直链），本机换源链照常走但 casting 中抑制出声；
  // 播控双向：远端事件（playNext / endOfStream / playbackStateChange…）驱动
  // 本机队列与状态，App 侧 play / pause / seek 经 sendControlCommand 转发。
  // 收口三条路（远端 error / 断开 / 进程销毁）统一走 teardownCast。
  // 日志统一 [Cast] 前缀，hilog JSAPP tag 可过滤。
  //
  // 已知取舍：B 站 CDN 直链带鉴权参数，远端设备拉流可能被拒（UA / 防盗链），
  // error 事件兜底「切回本机播放」；真机实测为准。

  /** 订阅投播设备变化（init 内挂载，随 session 生命周期存续） */
  private registerCastDeviceListener(session: avSession.AVSession): void {
    session.on('outputDeviceChange', (state: avSession.ConnectionState, device: avSession.OutputDeviceInfo): void => {
      const names: string[] = [];
      for (let i = 0; i < device.devices.length; i++) {
        names.push(device.devices[i].deviceName);
      }
      console.info(`[Cast] outputDeviceChange state=${state} devices=[${names.join(',')}]`);
      if (state === avSession.ConnectionState.STATE_CONNECTED) {
        this.setupCast();
      } else if (state === avSession.ConnectionState.STATE_DISCONNECTED) {
        this.notifyHint('投播已断开，已切回本机播放');
        this.teardownCast(true);
      }
    });
  }

  /** 投播建立：取控制器、注册远端事件、停本机声、推当前曲 */
  private setupCast(): void {
    if (this.casting) {
      console.info('[Cast] setupCast ignored: already casting');
      return;
    }
    if (this.lastSourceLocal) {
      // 本地文件跨设备不可访问：不建控制器，本机播放不中断
      console.info('[Cast] setupCast skipped: local source in use');
      this.notifyHint('本地下载曲目暂不支持投播，将在本机播放');
      return;
    }
    const session: avSession.AVSession | null = this.session;
    if (!session) {
      console.error('[Cast] setupCast skipped: no session');
      return;
    }
    session.getAVCastController().then((controller: avSession.AVCastController): void => {
      if (this.casting) {
        // 等待控制器期间投播已由并发流程建立：丢弃重复实例
        console.info('[Cast] setupCast ignored: casting established while waiting');
        return;
      }
      console.info('[Cast] got avCastController, casting start');
      this.castController = controller;
      this.casting = true;
      this.registerCastControllerEvents(controller);
      controller.getValidCommands().then((commands: avSession.AVCastControlCommandType[]): void => {
        const next: Set<string> = new Set<string>();
        for (let i = 0; i < commands.length; i++) {
          next.add(commands[i]);
        }
        this.castValidCommands = next;
        console.info(`[Cast] valid commands: ${commands.join(',')}`);
      }).catch((e: BusinessError): void => {
        console.error(`[Cast] getValidCommands failed: ${e.code} ${e.message}`);
      });
      // 本机先停声（此刻 casting 已置位，不能走 this.pause() 的远端转发分支）
      this.pauseLocalForCast();
      // 推当前曲：远端为播放引擎，从当前进度续播
      this.pushCastItem(this.currentCastPositionMs()).catch((): void => {
      });
    }).catch((e: BusinessError): void => {
      console.error(`[Cast] getAVCastController failed: ${e.code} ${e.message}`);
      this.notifyHint('投播建立失败，请重试');
    });
  }

  /**
   * 点新歌瞬间压掉仍在出声的旧播放器。
   *
   * 背景：playTrack 是乐观更新（STORE_CURRENT_TRACK 先行），而新音源解析 +
   * 挂载要数百 ms 到数秒。若不干预，这段空窗里**旧歌继续出声**，用户看到的
   * 是新歌信息、听到的是上一首 —— 表现为「点了 A 还在播 B」；快速连点时
   * 后一个点歌还会作废前一个在途解析（loadToken），旧歌就一直响下去。
   * 这里在进入解析前立刻暂停旧播放器：空窗静音（UI 已有 LOADING 态），
   * 新音源起播即接管。失败回滚（recoverAfterLoadFailure）后旧歌停在原位，
   * 按播放可续听。
   *
   * 只在 playing 态出手（唯一真正出声的形态）；指针为空 / 未出声时纯 no-op，
   * 风控自动重试、死键复活等「播放器本就无声」的加载路径不受影响。
   */
  private pauseOldSourceOnSwitch(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (!player || this.playerState !== 'playing') {
      return;
    }
    // 淡入淡出档位开启：旧曲斜坡淡到 0 再 pause（新源解析并行推进，不等淡出；
    // 解析完成重建时若淡出未走完，rebuildPlayerLocked 会把 release 押给淡出收尾，
    // 旧曲得以完整淡完、不被重建拦腰斩断）。投播本地不出声，走原即时压声。
    const fadeMs: number = this.crossFadeMs();
    if (fadeMs > 0 && !this.casting) {
      // 同实例淡出已在途（切歌连点）：目标一致（淡到 0 静音），不重启斜坡
      if (!(this.fadeOutTimer !== -1 && this.fadeOutPlayer === player)) {
        this.startFadeOutRamp(player, fadeMs);
      }
      return;
    }
    try {
      player.pause().catch((e: BusinessError): void => {
        console.error(`pause old source on switch failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`pause old source on switch threw: ${JSON.stringify(e)}`);
    }
  }

  /** 投播中直接暂停本机 AVPlayer 实例（不经 this.pause()，避免远端转发） */
  private pauseLocalForCast(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (!player) {
      return;
    }
    const s: string = this.playerState;
    if (s === 'prepared' || s === 'playing' || s === 'paused' || s === 'completed') {
      try {
        player.pause().catch((e: BusinessError): void => {
          console.error(`[Cast] pause local player failed: ${e.code} ${e.message}`);
        });
      } catch (e) {
        console.error(`[Cast] pause local player threw: ${JSON.stringify(e)}`);
      }
    }
  }

  /** 远端 → App：注册投播控制器事件（playNext / endOfStream / 状态镜像 / 错误兜底） */
  private registerCastControllerEvents(controller: avSession.AVCastController): void {
    controller.on('playNext', (): void => {
      console.info('[Cast] remote playNext');
      this.next();
    });
    controller.on('playPrevious', (): void => {
      console.info('[Cast] remote playPrevious');
      this.prev();
    });
    controller.on('endOfStream', (): void => {
      console.info('[Cast] remote endOfStream');
      // 与本机 AVPlayer 'completed' 同口径推进；
      // 单曲循环例外：本机 handleEnded 的 seek(0)+play 链操作的是本机实例，
      // 投播中不适用，改为重推当前曲（从 0 起播）
      if (this.repeatMode === RepeatMode.ONE) {
        this.pushCastItem(0).catch((): void => {
        });
        return;
      }
      this.handleEnded();
    });
    controller.on('seekDone', (pos: number): void => {
      console.info(`[Cast] remote seekDone: ${pos}`);
      this.setStore(STORE_PROGRESS, pos / 1000);
      this.lastProgressBucket = Math.floor(pos / PROGRESS_PUSH_INTERVAL_MS);
      // 投播中本机没有 timeUpdate：按远端位置补判章（歌词 UI 跟随，会话元数据不重发）
      this.lastPositionSec = pos / 1000;
      this.recomputeChapterIndex(this.lastPositionSec);
      this.updateSessionState();
    });
    controller.on('playbackStateChange', 'all', (state: avSession.AVPlaybackState): void => {
      // 只镜像、不回发：远端状态同步到 AppStorage / 会话，回发会造成指令回环
      const remoteState: avSession.PlaybackState | undefined = state.state;
      const pos: avSession.PlaybackPosition | undefined = state.position;
      console.info(`[Cast] playbackStateChange state=${remoteState} pos=${pos ? pos.elapsedTime : 'none'}`);
      if (remoteState === avSession.PlaybackState.PLAYBACK_STATE_PLAY
        || remoteState === avSession.PlaybackState.PLAYBACK_STATE_PAUSE
        || remoteState === avSession.PlaybackState.PLAYBACK_STATE_STOP) {
        const playing: boolean = remoteState === avSession.PlaybackState.PLAYBACK_STATE_PLAY;
        this.shouldAutoplay = playing;
        this.setStore(STORE_IS_PLAYING, playing);
        this.updateSessionState();
        this.syncBackgroundTask(playing);
      }
      if (pos !== undefined && pos.elapsedTime >= 0) {
        this.setStore(STORE_PROGRESS, pos.elapsedTime / 1000);
        this.lastProgressBucket = Math.floor(pos.elapsedTime / PROGRESS_PUSH_INTERVAL_MS);
        // 投播中按远端位置补判章（同 seekDone 口径）
        this.lastPositionSec = pos.elapsedTime / 1000;
        this.recomputeChapterIndex(this.lastPositionSec);
      }
    });
    controller.on('validCommandChange', (commands: avSession.AVCastControlCommandType[]): void => {
      const next: Set<string> = new Set<string>();
      for (let i = 0; i < commands.length; i++) {
        next.add(commands[i]);
      }
      this.castValidCommands = next;
      console.info(`[Cast] validCommandChange: ${commands.join(',')}`);
    });
    controller.on('error', (err: BusinessError): void => {
      console.error(`[Cast] remote error: ${err.code} ${err.message}`);
      this.notifyHint('投播出错，已切回本机播放');
      this.teardownCast(true);
    });
    controller.on('castControlGenericError', (err: BusinessError): void => {
      console.error(`[Cast] castControlGenericError: ${err.code} ${err.message}`);
      this.notifyHint('投播出错，已切回本机播放');
      this.teardownCast(true);
    });
  }

  /** 当前播放进度的毫秒表示（投播 startPosition 数据源） */
  private currentCastPositionMs(): number {
    return Math.round(((AppStorage.get(STORE_PROGRESS) as number) ?? 0) * 1000);
  }

  /**
   * 组装 AVQueueItem 并推送远端（prepare → start）。
   * 失败（远端拒链 / 直链不可达）统一收口：toast + 切回本机播放。
   */
  private async pushCastItem(startPosMs: number): Promise<void> {
    const controller: avSession.AVCastController | null = this.castController;
    if (!controller || !this.casting) {
      return;
    }
    const track: Track | null = this.currentTrackSnapshot();
    if (!track) {
      console.warn('[Cast] pushCastItem skipped: no current track');
      return;
    }
    if (this.lastSourceLocal || this.lastResolvedPlayUrl.length === 0) {
      // 本地文件跨设备不可访问 / 直链尚未解析出来：无从推起，回退本机
      console.warn(`[Cast] pushCastItem failed: source not castable (local=${this.lastSourceLocal})`);
      this.notifyHint('当前曲目暂不支持投播，已切回本机播放');
      this.teardownCast(true);
      return;
    }
    const durationSec: number = track.duration > 0 ? track.duration : this.lastDuration;
    const description: avSession.AVMediaDescription = {
      assetId: track.id,
      // 远端/车机用 title 渲染歌名（兜底口径与 buildAVMetadata 一致）
      title: track.title || '未命名歌曲',
      mediaType: 'AUDIO',
      mediaUri: this.lastResolvedPlayUrl,
      startPosition: startPosMs > 0 ? startPosMs : 0,
      duration: Math.round(durationSec * 1000),
      artist: track.artist,
      // B 站音源无专辑概念：专辑栏放歌名，兼顾只读 albumTitle 的 DLNA 渲染器
      albumTitle: track.title,
      albumCoverUri: track.coverUrl ?? '',
      appName: 'BiliMusic'
    };
    const item: avSession.AVQueueItem = {
      itemId: this.currentIndex >= 0 ? this.currentIndex : 0,
      description: description
    };
    console.info(`[Cast] push item: ${track.id} start=${startPosMs}ms url=${urlHostOf(this.lastResolvedPlayUrl)}`);
    try {
      // prepare 只做远端加载缓冲，start 才真正起播；
      // 顺序调用且 assetId 不变时 start 会复用 prepare 的完整描述
      await controller.prepare(item);
      await controller.start(item);
      console.info('[Cast] remote started');
      this.shouldAutoplay = true;
      this.setStore(STORE_IS_PLAYING, true);
      this.updateSessionState();
      this.syncBackgroundTask(true);
      // 投播中本地播放器被抑制出声、永远到不了 'playing'，手机侧实况窗的封面
      // 只能在此补报（轻元数据已由加载链即时上报）
      this.flushPendingMetadata();
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      console.error(`[Cast] push failed: ${err.code} ${err.message}`);
      this.notifyHint('投播失败，已切回本机播放');
      this.teardownCast(true);
    }
  }

  /**
   * App → 远端：转发播控命令（play / pause / seek / setSpeed / setLoopMode…）。
   * castValidCommands 为空（尚未查询到）时 best-effort 直发；
   * 白名单不含目标命令时仅记日志跳过 —— 唯 play 例外：降级重推当前曲兜底起播。
   */
  private sendCastCommand(command: avSession.AVCastControlCommandType, parameter?: number | string): void {
    const controller: avSession.AVCastController | null = this.castController;
    if (!controller) {
      return;
    }
    if (this.castValidCommands.size > 0 && !this.castValidCommands.has(command)) {
      if (command === 'play') {
        console.warn('[Cast] play not supported by remote, fallback to push');
        this.pushCastItem(this.currentCastPositionMs()).catch((): void => {
        });
        return;
      }
      console.warn(`[Cast] command ${command} not supported by remote, skipped`);
      return;
    }
    const request: avSession.AVCastControlCommand = parameter !== undefined
      ? { command: command, parameter: parameter }
      : { command: command };
    controller.sendControlCommand(request).catch((e: BusinessError): void => {
      console.error(`[Cast] sendControlCommand ${command} failed: ${e.code} ${e.message}`);
    });
  }

  /**
   * 投播统一收口：摘事件 → 释放控制器 → 清状态。
   * 幂等（未投播时静默）；resumeLocal 且播放意图为播放时恢复本机出声。
   */
  private teardownCast(resumeLocal: boolean): void {
    const controller: avSession.AVCastController | null = this.castController;
    const wasCasting: boolean = this.casting;
    // 先清标志再操作实例：事件回调若在 off 前闯入，看到 casting=false 自然静默
    this.casting = false;
    this.castController = null;
    this.castValidCommands.clear();
    if (!wasCasting) {
      return;
    }
    console.info(`[Cast] teardown (resumeLocal=${resumeLocal})`);
    if (controller) {
      try {
        controller.off('playNext');
        controller.off('playPrevious');
        controller.off('endOfStream');
        controller.off('seekDone');
        controller.off('playbackStateChange');
        controller.off('validCommandChange');
        controller.off('error');
        controller.off('castControlGenericError');
      } catch (e) {
        console.error(`[Cast] off controller events failed: ${JSON.stringify(e)}`);
      }
      try {
        controller.release().catch((e: BusinessError): void => {
          console.error(`[Cast] release controller failed: ${e.code} ${e.message}`);
        });
      } catch (e) {
        console.error(`[Cast] release controller threw: ${JSON.stringify(e)}`);
      }
    }
    if (resumeLocal && this.shouldAutoplay) {
      // 本机实例仍握着当前音源（投播中只是被暂停），直接续播
      this.play();
    }
  }

  /**
   * AVSession 元数据的唯一上报出口：同步组装 + setAVMetadata（fire-and-forget），
   * 全程无 await、无竞态窗口。记账（lastMetadataAssetId / lastPublishedDurationMs）
   * 集中于此，所有上报路径（轻报 / 封面补报 / 时长补报 / 回滚补报）必须经本方法，
   * 绕开它单独拼对象既会绕过去重记账，也会破坏 setAVMetadata 的整体替换语义。
   */
  private publishMetadataNow(track: Track): void {
    if (!this.session) {
      return;
    }
    // 换歌时复位「已报时长」：两首歌时长恰好相同时，去重逻辑不能把新歌的补报吞掉
    if (track.id !== this.lastMetadataAssetId) {
      this.lastMetadataAssetId = track.id;
      this.lastPublishedDurationMs = 0;
    }
    // 播控横幅的进度条与时间 = position / duration，缺 duration 就两个都不渲染。
    // duration 单位毫秒；列表侧拿不到时长（duration=0）时回退到播放器已解析出的真实时长。
    const durationSec: number = track.duration > 0 ? track.duration : this.lastDuration;
    const durationMs: number = Math.round(durationSec * 1000);
    if (durationMs > 0) {
      this.lastPublishedDurationMs = durationMs;
    }
    try {
      this.session.setAVMetadata(this.buildAVMetadata(track)).catch((e: BusinessError): void => {
        console.error(`setAVMetadata failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`setAVMetadata failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 换歌确认后立即上报轻元数据（标题/歌手/时长/上下曲）：纯 IPC、无网络请求，
   * 不与音频首包缓冲抢带宽，实况窗（媒体胶囊/播控横幅/锁屏）随 UI 即时换信息。
   * 封面仅在缓存命中时随 buildAVMetadata 带上（mediaImage），未命中留待
   * publishPendingCover 补报；歌词链（五源搜索重网络）同样延后到出声
   * （见 flushPendingMetadata）——提前到加载链会与音频首包抢带宽，
   * 是切歌变慢回归的根因。
   */
  private updateSessionMetadata(track: Track): void {
    // 章态随曲目切换：清空旧章 + 自触发章节加载（播放页未打开也能拿到章节）
    this.ensureTrackChapters(track);
    if (!this.session) {
      return;
    }
    this.publishMetadataNow(track);
  }

  /**
   * 封面补报：系统媒体胶囊（灵动胶囊）需要 PixelMap 形式的封面，网络 URL 无法
   * 直接识别。下载 + 解码是长网络操作，延迟到真正出声（'playing'）或投播 push
   * 成功后进行，避免与音频首包缓冲抢带宽。
   *
   * ⚠️ 竞态防护：await 下载返回后必须校验「当前在播曲目仍是本曲、缓存未被并发
   * 补上」，过期结果直接 release 丢弃 —— 绝不允许过期元数据再进 setAVMetadata。
   * 否则慢网下旧曲的封面下载完成后会把过期信息整体覆盖到实况窗（用户反馈
   * 「播放信息与实况窗不一致」的根因）。封面 PixelMap 是 Native 内存、不归 GC
   * 管，丢弃路径同样必须 release，否则泄到进程退出。
   */
  private async publishPendingCover(): Promise<void> {
    const track: Track | null = this.pendingMetadataTrack;
    if (track === null || !this.session) {
      return;
    }
    if (track.coverUrl.length === 0) {
      return;
    }
    // 同一曲目的重复补报（时长补报后的重报等）直接复用缓存的 PixelMap
    if (this.coverCacheAssetId === track.id && this.coverCache !== undefined) {
      return;
    }
    const loaded: image.PixelMap | null = await this.loadCoverPixelMap(track.coverUrl);
    if (loaded === null) {
      return;
    }
    // 竞态校验：下载期间已切歌 / 同曲封面已被并发补上 → 丢弃结果（release 防 Native 泄漏）
    const current: Track | null = this.currentTrackSnapshot();
    if (current === null || current.id !== track.id || this.coverCacheAssetId === track.id) {
      this.releaseCoverPixelMapSafe(loaded);
      return;
    }
    // 换曲覆盖缓存前先释放旧 PixelMap——
    // Native 内存不归 GC 管，覆盖引用不 release 就泄到进程退出
    if (this.coverCache !== undefined) {
      this.releaseCoverPixelMapSafe(this.coverCache);
    }
    this.coverCache = loaded;
    this.coverCacheAssetId = track.id;
    this.publishMetadataNow(track);
  }

  /**
   * 统一组装 AVMetadata：首报 / 时长补报（republishSessionDuration）/ 歌词补报
   * 三处上报共用。setAVMetadata 是**整体替换**语义，任何一处绕开本函数直接拼对象，
   * 都会把其他处已报的字段覆盖丢失。
   */
  private buildAVMetadata(track: Track): avSession.AVMetadata {
    const durationSec: number = track.duration > 0 ? track.duration : this.lastDuration;
    // 标题 / 歌手随章：章节在播时显示章节标题（用户选择的「跟随分段更新」口径）。
    // ⚠️ assetId / duration / 封面 / 上下曲仍用整曲 —— assetId 变化会被系统当作换条，
    // duration 必须整曲，否则播控进度条会按段长错位。
    const chapterTitle: string = this.chapterTrack !== null && this.currentChapter !== null
      ? this.chapterTrack.title
      : '';
    const chapterArtist: string = this.chapterTrack !== null && this.currentChapter !== null
      ? this.chapterTrack.artist
      : '';
    const meta: avSession.AVMetadata = {
      assetId: track.id,
      title: chapterTitle.length > 0 ? chapterTitle : (track.title || '未命名歌曲'),
      artist: chapterArtist.length > 0 ? chapterArtist : (track.artist || 'BiliMusic'),
      album: 'BiliMusic',
      duration: Math.round(durationSec * 1000),
      // 快进/快退步长：媒体中心与车机按此渲染 ±15s（与 seekBy 缺省一致）
      skipIntervals: avSession.SkipIntervals.SECONDS_15
    };
    // 封面：仅缓存命中时设置。绝不能写成「mediaImage: 命中 ? 缓存 : undefined」——
    // 显式 undefined 仍是对象自有属性，AVSession 的 napi 解析器会对它走 GetMediaImage，
    // napi_typeof 既非 string（URL）也非 object（PixelMap）直接判非法，整个
    // setAVMetadata 被拒（401 "get metaData failed"，真机 app_error_log 全是这个），
    // 未命中封面时横幅/锁屏元数据全链路断更。未设置才是「无封面」的合法表达。
    if (this.coverCacheAssetId === track.id && this.coverCache !== undefined) {
      meta.mediaImage = this.coverCache;
    }
    // 上一曲/下一曲：按队列索引上报，越界不设字段——媒体中心/车机据此把按钮点亮/置灰
    const prev: Track | undefined = this.queue[this.currentIndex - 1];
    const next: Track | undefined = this.queue[this.currentIndex + 1];
    if (prev !== undefined) {
      meta.previousAssetId = prev.id;
    }
    if (next !== undefined) {
      meta.nextAssetId = next.id;
    }
    // 歌词：仅当当前生效的歌词键（章级伪曲目 id / 整曲 id）已拼好 LRC 才带上
    if (this.lastLyricAssetId.length > 0 && this.lastLyricAssetId === this.lyricKeyOf(track)
      && this.lastLyricText.length > 0) {
      meta.lyric = this.lastLyricText;
    }
    return meta;
  }

  /**
   * 异步补报歌词：AVMetadata.lyric 要求标准歌词格式（LRC），复用 LyricsApi 缓存
   * （与播放页歌词共享，不重复请求）。令牌防切歌竞态；synced=false（纯文本歌词）
   * 不上报，避免被 LRC 解析器乱显。
   *
   * 瞬时失败可重试：取词返回 null（字幕 10 分钟节流窗等）、非 synced 或异常时
   * 复位 lastLyricAssetId，暂停→恢复的 'playing' 会再试一次。网络成本有既有
   * 闸门兜底——definitive miss 已写 24h miss 缓存（重试时缓存直返，零网络），
   * 字幕瞬时节流 10 分钟，不会造成请求风暴。
   */
  private publishSessionLyric(track: Track): void {
    if (!this.session) {
      return;
    }
    // 去重键：章节在播时用章级伪曲目 id（每段独立），否则整曲 id
    const chapter: VideoChapter | null = this.currentChapter;
    const key: string = chapter !== null ? chapterTrackId(track, chapter) : track.id;
    if (this.lastLyricAssetId === key) {
      return;
    }
    const token: number = ++this.lyricFetchToken;
    // 立即标记「本次已尝试」：时长补报等重报路径不再重复发起歌词请求
    this.lastLyricAssetId = key;
    this.lastLyricText = '';
    if (chapter === null) {
      this.fetchAndApplySessionLyric(track, key, token, getLyricForTrack(track));
      return;
    }
    // 章级优先；取不到回落整曲（时间轴同为整曲绝对时间，口径一致）
    getLyricForChapter(track, chapter).then((chapterResult: LyricResult | null): void => {
      if (token !== this.lyricFetchToken) {
        return;
      }
      if (chapterResult !== null) {
        this.applySessionLyric(track, key, token, chapterResult);
        return;
      }
      console.info(`[SessionLyric] chapter lyric miss, fallback video-level track=${track.title}`);
      this.fetchAndApplySessionLyric(track, key, token, getLyricForTrack(track));
    }).catch((e: Error): void => {
      if (token === this.lyricFetchToken) {
        this.lastLyricAssetId = '';
      }
      console.error(`publish session chapter lyric failed: ${e.message}`);
    });
  }

  /** 取词 Promise → 会话歌词落地（空结果 / 异常复位去重标记，等下次 playing 重试） */
  private fetchAndApplySessionLyric(track: Track, key: string, token: number,
    task: Promise<LyricResult | null>): void {
    task.then((result: LyricResult | null): void => {
      if (token !== this.lyricFetchToken) {
        return;
      }
      if (result === null) {
        this.lastLyricAssetId = '';
        console.info(`[SessionLyric] no synced lyric yet, retry on next play, track=${track.title}`);
        return;
      }
      this.applySessionLyric(track, key, token, result);
    }).catch((e: Error): void => {
      // 异常同样复位标记：网络错误等瞬时故障不该让本曲整个会话都拿不到歌词
      if (token === this.lyricFetchToken) {
        this.lastLyricAssetId = '';
      }
      console.error(`publish session lyric failed: ${e.message}`);
    });
  }

  /** 拼 LRC（按生效歌词键取偏移）并整体重报元数据 */
  private applySessionLyric(track: Track, key: string, token: number, result: LyricResult): void {
    if (token !== this.lyricFetchToken) {
      return;
    }
    if (!result.synced) {
      this.lastLyricAssetId = '';
      console.info(`[SessionLyric] no synced lyric yet, retry on next play, track=${track.title}`);
      return;
    }
    const lrc: string = buildLrcText(result.lines, getLyricOffset(key));
    if (lrc.length === 0) {
      return;
    }
    this.lastLyricText = lrc;
    console.info(`[SessionLyric] published track=${track.title}`
      + ` lines=${result.lines.length} bytes=${lyricUtf8Encoder.encodeInto(lrc).byteLength}`);
    if (!this.session) {
      return;
    }
    try {
      this.session.setAVMetadata(this.buildAVMetadata(track)).catch((e: BusinessError): void => {
        console.error(`setAVMetadata with lyric failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`setAVMetadata with lyric failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 强制重发当前曲歌词给 AVSession（桌面歌词 / 车机即时同步入口）。
   *
   * 使用场景：用户在播放页歌词面板里调整了歌词（换候选 / 换 B 站字幕 / 重新获取 /
   * 调整偏移 / 跳过本曲），app 内歌词已即时更新，但 publishSessionLyric 的同曲去重
   * （lastLyricAssetId === track.id）会把重发拦掉 —— 桌面歌词会一直停留在旧词直到
   * 切歌。本方法解除去重后复用既有上报链，取词走 LyricsApi 缓存（manual 缓存 =
   * 用户手选，miss 缓存 = 已跳过），零额外网络：
   *   · 换词 → 缓存命中新词，重拼 LRC 重发；
   *   · 偏移 → buildLrcText 按新 getLyricOffset 值重算时间戳；
   *   · 跳过 → miss 缓存命中返回 null，lastLyricText 置空，buildAVMetadata 不带
   *     lyric 字段，setAVMetadata 整体替换把桌面歌词清空。
   * 切歌竞态由既有 lyricFetchToken 令牌守卫；session 未就绪时 publishSessionLyric
   * 开头静默返回，安全。
   */
  republishSessionLyric(track: Track): void {
    this.lastLyricAssetId = '';
    this.publishSessionLyric(track);
  }

  // ===== 章节（分段）：切章检测 + 按章取词 =====

  /**
   * 换歌章态初始化：曲目变化时清空旧章、发布「无章节」镜像，
   * 并自触发章节加载 —— 播放页未打开 / 分段列表入口关闭时，
   * 锁屏与桌面歌词同样需要章节数据。
   */
  private ensureTrackChapters(track: Track): void {
    if (this.chaptersTrackId === track.id) {
      return;
    }
    this.chaptersTrackId = track.id;
    // 先标归属再清下标：消费端以「归属 id === 当前曲 id」判定章节可信
    this.setStore(STORE_CHAPTERS_TRACK_ID, this.chaptersTrackId);
    this.clearChapterState();
    loadChaptersForTrack(track);
  }

  /** 清空章态并发布「无章节」（-1）镜像 */
  private clearChapterState(): void {
    this.trackChapters = [];
    this.currentChapterIndex = -1;
    this.currentChapter = null;
    this.chapterTrack = null;
    this.lastPositionSec = 0;
    this.cancelChapterLyricResend();
    this.setStore(STORE_CURRENT_CHAPTER_INDEX, -1);
  }

  /**
   * 章表到达（ChapterStore 发布回调）：只采纳当前曲；章节可能晚于出声才到，
   * 必须立即按最近有效位置补判当前章。
   */
  private onChaptersPublished(trackId: string, chapters: VideoChapter[]): void {
    const track: Track | null = this.chapterBaseTrack();
    if (track === null || track.id !== trackId) {
      return;
    }
    this.trackChapters = chapters;
    this.recomputeChapterIndex(this.lastPositionSec);
  }

  /** 章态归属曲目：优先本次加载曲目（出声前它才是真在播的那首） */
  private chapterBaseTrack(): Track | null {
    if (this.pendingMetadataTrack !== null) {
      return this.pendingMetadataTrack;
    }
    return this.currentTrackSnapshot();
  }

  /** 章节区间判定：首个满足 [from, to) 的章；不在任何章 → -1（回落整曲） */
  private chapterIndexAt(posSec: number): number {
    for (let i = 0; i < this.trackChapters.length; i++) {
      const ch: VideoChapter = this.trackChapters[i];
      if (posSec >= ch.from && posSec < ch.to) {
        return i;
      }
    }
    return -1;
  }

  /** 按位置重算当前章（timeUpdate / seek / 章表到达三处入口，未换章直接返回） */
  private recomputeChapterIndex(posSec: number): void {
    const idx: number = this.chapterIndexAt(posSec);
    if (idx === this.currentChapterIndex) {
      return;
    }
    this.currentChapterIndex = idx;
    this.currentChapter = idx >= 0 ? this.trackChapters[idx] : null;
    const base: Track | null = this.chapterBaseTrack();
    this.chapterTrack = this.currentChapter !== null && base !== null
      ? buildChapterTrack(base, this.currentChapter)
      : null;
    this.setStore(STORE_CURRENT_CHAPTER_INDEX, idx);
    this.onChapterChanged(base);
  }

  /**
   * 切章：元数据（标题 / 歌手）即时重发（纯 IPC），歌词重发防抖
   * CHAPTER_LYRIC_DEBOUNCE_MS —— 拖动进度条连续跨段时只按最终落点取词。
   * 先把上一段的 LRC 作废：即时重报不带旧段歌词，避免桌面歌词闪错词。
   */
  private onChapterChanged(base: Track | null): void {
    // 作废在途歌词请求：旧段的取词结果绝不能落到新段标题下
    this.lyricFetchToken++;
    this.lastLyricAssetId = '';
    this.lastLyricText = '';
    if (base === null) {
      return;
    }
    // 投播中：本地会话不发声，远端播控信息由投播链维护 —— 这里只保留应用内章态
    if (this.casting && this.castController !== null) {
      return;
    }
    this.publishMetadataNow(base);
    this.cancelChapterLyricResend();
    this.chapterLyricTimer = setTimeout((): void => {
      this.chapterLyricTimer = -1;
      const now: Track | null = this.chapterBaseTrack();
      if (now === null) {
        return;
      }
      this.republishSessionLyric(now);
    }, CHAPTER_LYRIC_DEBOUNCE_MS);
  }

  private cancelChapterLyricResend(): void {
    if (this.chapterLyricTimer !== -1) {
      clearTimeout(this.chapterLyricTimer);
      this.chapterLyricTimer = -1;
    }
  }

  /** 当前生效的歌词去重键：章节在播 = 章级伪曲目 id，否则整曲 id */
  private lyricKeyOf(track: Track): string {
    if (this.currentChapter !== null) {
      return chapterTrackId(track, this.currentChapter);
    }
    return track.id;
  }

  // ===== 桌面歌词（AVSession 系统歌词组件） =====

  /**
   * 系统是否支持桌面歌词组件（API 23+，avSession.isDesktopLyricSupported）。
   * 结果进程内缓存：能力与设备绑定，不会变化；IPC 失败按不支持降级。
   */
  public async isDesktopLyricSupported(): Promise<boolean> {
    if (this.desktopLyricSupported !== null) {
      return this.desktopLyricSupported;
    }
    let supported: boolean = false;
    try {
      supported = await avSession.isDesktopLyricSupported();
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      console.error(`[DesktopLyric] isDesktopLyricSupported failed: ${err.code} ${err.message}`);
    }
    this.desktopLyricSupported = supported;
    return supported;
  }

  /**
   * 开启/关闭系统桌面歌词组件。开启 = enableDesktopLyric(true)（首次）
   * + setDesktopLyricState(锁定态) + setDesktopLyricVisible(true)；
   * 关闭 = setDesktopLyricVisible(false)（保留 enable，再次开启免重复 enable）。
   * 歌词内容来自已上报的 AVMetadata.lyric（标准 LRC，见 publishSessionLyric）。
   * 会话未就绪 / 设备不支持 / 系统异常一律返回 false，由调用方提示并回弹开关。
   */
  public async setDesktopLyricEnabled(enabled: boolean, locked: boolean): Promise<boolean> {
    const session: avSession.AVSession | null = this.session;
    if (session === null) {
      console.warn('[DesktopLyric] session not ready');
      return false;
    }
    if (enabled && !(await this.isDesktopLyricSupported())) {
      console.warn('[DesktopLyric] device does not support desktop lyric');
      return false;
    }
    try {
      if (enabled) {
        if (!this.desktopLyricEnabledOnce) {
          await session.enableDesktopLyric(true);
          this.desktopLyricEnabledOnce = true;
        }
        await session.setDesktopLyricState({ isLocked: locked });
        await session.setDesktopLyricVisible(true);
      } else {
        await session.setDesktopLyricVisible(false);
      }
      this.desktopLyricVisibleNow = enabled;
      return true;
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      console.error(`[DesktopLyric] set enabled=${enabled} failed: ${err.code} ${err.message}`);
      return false;
    }
  }

  /**
   * 锁定/解锁系统桌面歌词组件（锁定 = 固定位置、禁止拖拽与设置面板）。
   * 组件未开启时静默成功（设置先行，下次开启按落盘值生效）。
   */
  public async setDesktopLyricLocked(locked: boolean): Promise<void> {
    const session: avSession.AVSession | null = this.session;
    if (session === null || !this.desktopLyricVisibleNow) {
      return;
    }
    try {
      await session.setDesktopLyricState({ isLocked: locked });
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      console.error(`[DesktopLyric] set locked=${locked} failed: ${err.code} ${err.message}`);
    }
  }

  /**
   * 系统侧桌面歌词状态回调：用户在系统组件上关闭/锁定（或系统回收隐藏）时
   * 回写应用开关（镜像 + 落盘），避免设置页开关与系统真实状态不一致。
   * 应用主动 setDesktopLyricVisible 也会触发可见性回调 —— 幂等重写无害。
   */
  private registerDesktopLyricListeners(session: avSession.AVSession): void {
    try {
      session.onDesktopLyricVisibilityChanged((visible: boolean): void => {
        this.desktopLyricVisibleNow = visible;
        AppStorage.setOrCreate(STORE_FLOAT_LYRIC_ENABLED, visible);
        AppPreferences.updateSettings((s: AppSettings): void => {
          s.floatLyricEnabled = visible;
        });
        console.info(`[DesktopLyric] visibility changed: ${visible}`);
      });
      session.onDesktopLyricStateChanged((state: avSession.DesktopLyricState): void => {
        AppStorage.setOrCreate(STORE_FLOAT_LYRIC_LOCKED, state.isLocked);
        AppPreferences.updateSettings((s: AppSettings): void => {
          s.floatLyricLocked = state.isLocked;
        });
        console.info(`[DesktopLyric] lock changed: ${state.isLocked}`);
      });
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      console.error(`[DesktopLyric] register listeners failed: ${err.code} ${err.message}`);
    }
  }

  /**
   * 冷启动恢复桌面歌词：歌词组件随会话/进程销毁，落盘 enabled=true 时
   * 按锁定态重新 enable + visible（会话未就绪/不支持时静默跳过）。
   */
  private restoreDesktopLyric(): void {
    let settings: AppSettings;
    try {
      settings = AppPreferences.getSettings();
    } catch (e) {
      return;
    }
    if (!settings.floatLyricEnabled) {
      return;
    }
    this.setDesktopLyricEnabled(true, settings.floatLyricLocked).then((ok: boolean): void => {
      if (!ok) {
        console.info('[DesktopLyric] restore skipped (unsupported or session error)');
      }
    }).catch((): void => {});
  }

  /**
   * 能力声明（since 26，媒体中心 = 控制中心/锁屏/HiCar 车机卡片同源）：
   * setMediaCenterControlType 让媒体中心优先显示这排控制，要求所设命令必须已 on() 注册
   * （registerSessionEvents 先于本方法执行，顺序天然满足）；低版本设备失败仅日志降级。
   */
  private declareSessionCapabilities(session: avSession.AVSession): void {
    try {
      session.setMediaCenterControlType([
        'playNext', 'playPrevious', 'fastForward', 'rewind', 'setSpeed', 'setLoopMode', 'toggleFavorite'
      ]).catch((e: BusinessError): void => {
        console.error(`setMediaCenterControlType failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`setMediaCenterControlType failed: ${JSON.stringify(e)}`);
    }
    try {
      session.setSupportedLoopModes([
        avSession.LoopMode.LOOP_MODE_SEQUENCE,
        avSession.LoopMode.LOOP_MODE_SINGLE,
        avSession.LoopMode.LOOP_MODE_LIST,
        avSession.LoopMode.LOOP_MODE_SHUFFLE
      ]).catch((e: BusinessError): void => {
        console.error(`setSupportedLoopModes failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`setSupportedLoopModes failed: ${JSON.stringify(e)}`);
    }
    try {
      session.setSupportedPlaySpeeds(PLAYBACK_SPEED_OPTIONS).catch((e: BusinessError): void => {
        console.error(`setSupportedPlaySpeeds failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`setSupportedPlaySpeeds failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 快进 / 快退（媒体中心/车机 fastForward/rewind 命令）：当前进度偏移 deltaSec，
   * 钳到 [0, 时长]；时长未知（尚未 prepared）不动作。
   */
  private seekBy(deltaSec: number): void {
    const progress: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
    const duration: number = this.lastDuration > 0
      ? this.lastDuration
      : ((AppStorage.get(STORE_DURATION) as number) ?? 0);
    if (duration <= 0) {
      return;
    }
    this.seek(Math.max(0, Math.min(duration, progress + deltaSec)));
  }

  /**
   * 把封面网络地址解码成 PixelMap，供系统媒体胶囊（AVSession mediaImage）显示专辑封面。
   * 网络 URL 不能直接当 ImageSource 的 URI，故走 http 取到字节再 createImageSource。
   *
   * 解码口径：先向 CDN 请求方形裁切缩略图（toThumbUrl(url, 512)，服务端把 16:9
   * 原图居中方裁到 512×512），解码目标同为 512 方形 —— 源与目标同比例，
   * desiredSize 不保宽高比的行为无从触发；512 档对齐媒体胶囊/锁屏卡片 3x 屏
   * 显示位（≤ ~500px），较旧 256 档像素量 ×4（旧实现 16:9 原图直解 256×256，
   * 锁屏/实况窗封面被压扁且模糊）。
   * 失败返回 null（封面非必需，绝不能让元数据上报中断）。
   *
   * 瞬时网络错误（2300006 DNS 解析失败 / 连接超时等）带退避重试：单次请求
   * 偶发 DNS 抖动失败后，若不重试，封面要等下一次 'playing'（暂停→恢复 /
   * 切歌）才有机会补报，期间实况窗封面整曲不更新（用户反馈「偶发实况窗
   * 封面不更新」的根因）。最多 3 次（2s / 5s 退避），全部失败仍返回 null，
   * 由 pendingMetadataTrack 保留的暂停→恢复路径兜底重试。重试期间切歌的
   * 过期结果由 publishPendingCover 的竞态校验丢弃（release 防 Native 泄漏）。
   */
  private async loadCoverPixelMap(url: string): Promise<image.PixelMap | null> {
    const retryDelaysMs: number[] = [2000, 5000];
    let lastError: string = '';
    for (let attempt: number = 0; attempt <= retryDelaysMs.length; attempt++) {
      if (attempt > 0) {
        await sleep(retryDelaysMs[attempt - 1]);
      }
      const httpReq = http.createHttp();
      try {
        // 方形 CDN 裁切：16:9 原图先由服务端居中方裁到 512×512 再下载，
        // 与下方 512×512 解码目标同比例，锁屏/实况窗封面零变形。
        const resp: http.HttpResponse = await httpReq.request(toThumbUrl(url, 512), {
          method: http.RequestMethod.GET,
          header: { Referer: BILI_REFERER },
          connectTimeout: 10000,
          readTimeout: 10000,
          expectDataType: http.HttpDataType.ARRAY_BUFFER
        });
        if (resp.responseCode !== 200 || !resp.result) {
          lastError = `HTTP ${resp.responseCode}`;
          continue;
        }
        const data: ArrayBuffer = resp.result as ArrayBuffer;
        const src: image.ImageSource = image.createImageSource(data);
        // 降采样解码：512×512 对齐 CDN 方形裁切源（媒体胶囊/锁屏卡片 3x 屏
        // 显示位 ≤ ~500px），方形源 + 方形目标，零变形。
        const opts: image.DecodingOptions = { desiredSize: { width: 512, height: 512 } };
        return await src.createPixelMap(opts);
      } catch (e) {
        const err: BusinessError = e as BusinessError;
        lastError = `${err.code} ${err.message}`;
        console.error(`loadCoverPixelMap attempt ${attempt + 1} failed: ${lastError}`);
      } finally {
        httpReq.destroy();
      }
    }
    console.error(`loadCoverPixelMap failed after retries: ${lastError}`);
    return null;
  }

  /**
   * 真实时长到位后补报一次元数据。
   *
   * 播控横幅要拿 AVMetadata.duration（毫秒）才肯画进度条 / 显示总时间；
   * 「音乐中心」这类列表数据没有时长，首报时只能缺省，等 durationUpdate
   * 事件把真实时长送来后再整体重报一次（封面走缓存，不重复下载）。
   */
  private republishSessionDuration(): void {
    if (!this.session) {
      return;
    }
    const durationMs: number = Math.round(this.lastDuration * 1000);
    // 时长无效或已上报过相同值：跳过（durationUpdate 对同一音源可能触发多次）
    if (durationMs <= 0 || durationMs === this.lastPublishedDurationMs) {
      return;
    }
    const track: Track | null = this.currentTrackSnapshot();
    if (track === null) {
      return;
    }
    // 轻元数据已在加载链即时上报（无封面下载、不抢带宽），此处直接补报时长即可
    this.publishMetadataNow(track);
  }

  /**
   * 「真正出声」（'playing'）或投播 push 成功后的封面/歌词补报触发点。
   * 轻元数据已由加载链的 updateSessionMetadata 即时上报，这里只做两件
   * 重网络操作：歌词链（五源搜索，每曲去重）与封面 PixelMap 下载解码
   * （见 pendingMetadataTrack 字段注释：都让路音频首包，出声后才发起——
   * 提前到加载链会与音频首包抢带宽，是切歌变慢回归的根因）。
   * pendingMetadataTrack 不清空：封面失败时暂停→恢复可重试，换歌由加载链覆盖。
   */
  private flushPendingMetadata(): void {
    const track: Track | null = this.pendingMetadataTrack;
    if (track === null) {
      return;
    }
    // 歌词补报（fire-and-forget，每曲去重）：命中 LyricsApi 缓存则几乎零开销，
    // 未命中才发请求；失败静默（歌词非必需，绝不阻断上报链路）。
    this.publishSessionLyric(track);
    this.publishPendingCover().catch((e: Error): void => {
      console.error(`publishPendingCover failed: ${e.message}`);
    });
  }

  /**
   * 当前用户「播放音质」偏好对应的档位 id。
   *
   * loadAndPlay / reloadCurrentSource / prefetchNextSource 三个音源解析调用点
   * **必须统一从这取**：sourceCache 的缓存键含档位段（`bvid|cid|quality`），
   * 任何一处不一致就会分裂缓存 —— 预取永远不命中、恢复重载拿到另一档。
   *
   * ⚠️ 偏好档必须贯穿全部三处：恢复链若按带宽最大取，大会员账号会在恢复梯度里
   * 拿到 flac/杜比音轨 —— 既违背用户音质偏好，又让「备用直链 → 重解析」整条
   * 梯度困在同一坏档位里无法降级到可播档；预取档位与 loadAndPlay 错位则缓存键
   * 分裂、永不命中，且预取的高档 URL 白耗流量。
   */
  private currentPlayQualityId(): number {
    return downloadQualityId(AppPreferences.getSettings().playQuality);
  }

  /**
   * 恢复链里这一次重解析该用哪个档位。
   *
   * 语义：`qualityStep` 从 0 开始，每次重解析失败后 +1 —— 第 1 次仍用用户偏好档
   * （直链过期是最常见原因，换档等于白降音质），第 2 次起沿 qualityDowngradePlan
   * 逐级下降，直到 64K。降档后 sourceCache 的键（含档位段）自然分裂，
   * 不会拿到上一档的旧结果。
   *
   * ⚠️ 与 currentPlayQualityId 的分工：**首播必须用偏好档**（否则用户设了无损却
   * 听到 64K），只有「已经失败过」的路径才允许降档。
   */
  private recoveryQualityId(): number {
    const plan: number[] = qualityDowngradePlan(this.currentPlayQualityId());
    const idx: number = Math.min(this.qualityStep, plan.length - 1);
    if (idx > 0) {
      plogWarn(`recovery quality downgraded: ${plan[0]} -> ${plan[idx]} (step ${this.qualityStep})`);
    }
    return plan[idx];
  }

  /**
   * 音源已挂上后，安排一次「下一首直链」的预取。
   * 每次成功加载都会重新调度（旧的定时器被清掉），预取的永远是**当前曲目的下一首**。
   */
  private scheduleNextSourcePrefetch(): void {
    if (this.prefetchTimer !== -1) {
      clearTimeout(this.prefetchTimer);
    }
    this.prefetchTimer = setTimeout((): void => {
      this.prefetchTimer = -1;
      this.prefetchNextSource();
    }, PREFETCH_DELAY_MS);
  }

  /**
   * 预取下一首的音源解析结果（view + playurl 两个小 JSON，不拉音频流）。
   * 解析结果落在 BilibiliApi 的缓存里；真正切到这首时 extractAudioFromVideo
   * 直接命中缓存，省掉两次串行请求 —— 「播放全部」自动续播从此近乎秒开。
   * 失败只留日志：预取是锦上添花，绝不能影响正在进行的播放。
   */
  private prefetchNextSource(): void {
    try {
      // 「仅 WiFi 播放」开着且当前是蜂窝：下一首根本不会被允许播，预取没有意义
      if (AppPreferences.getSettings().wifiOnlyPlay && !isUnmeteredNetwork()) {
        return;
      }
      const dq: Track[] = this.displayQueue();
      if (dq.length === 0 || this.currentIndex < 0) {
        return;
      }
      if (this.repeatMode === RepeatMode.ONE) {
        // 单曲循环没有「下一首」，当前音源早已解析过
        return;
      }
      if (this.repeatMode === RepeatMode.ONE_STOP) {
        // 单曲停止播完即停，没有「下一首」可预取
        return;
      }
      let idx: number = this.currentIndex + 1;
      if (idx >= dq.length) {
        if (this.repeatMode === RepeatMode.NONE) {
          // 顺序播放到末尾自然停止，没有下一首
          return;
        }
        // 列表循环 / 随机：回到开头
        idx = 0;
      }
      const track: Track = dq[idx];
      // 类型保护：反序列化恢复的队列可能混入 null/undefined 坏元素，
      // 索引钳制只保证不越界、不保证元素有效
      if (track === null || track === undefined) {
        return;
      }
      const localPath: string = track.localFilePath ?? '';
      if (localPath.length > 0) {
        // 本地文件不需要解析音源
        return;
      }
      // 音频区条目：音源走 music-service-c 直链（不进 sourceCache，直链短时效），
      // extractAudioFromVideo 对它（bvid 恒空）必然失败，跳过预取
      if (track.isAudioArea === true) {
        return;
      }
      // 听后缓存命中：切过去走 loadAndPlay 的本地链路，无需预解析音源
      if (hasListenCache(track.id)) {
        return;
      }
      if (this.prefetchedIds.has(track.id)) {
        return;
      }
      this.prefetchedIds.add(track.id);
      // 档位必须与 loadAndPlay 一致（currentPlayQualityId）：缓存键含档位段，
      // 错位 = 预取结果永远不被命中，白白发两次请求。
      extractAudioFromVideo(track.bvid || track.id, {
        aid: track.aid,
        cid: track.cid
      }, this.currentPlayQualityId()).catch((e: Error): void => {
        console.error(`prefetch next source failed: ${e.message}`);
      });
    } catch (e) {
      console.error(`prefetch next source threw: ${JSON.stringify(e)}`);
    }
  }

  private updateSessionState(): void {
    if (!this.session) {
      return;
    }
    const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
    const state: avSession.PlaybackState =
      playing ? avSession.PlaybackState.PLAYBACK_STATE_PLAY : avSession.PlaybackState.PLAYBACK_STATE_PAUSE;
    const position: avSession.PlaybackPosition = {
      // elapsedTime 的单位是毫秒，而 STORE_PROGRESS 存的是秒，必须 ×1000，
      // 否则横幅上的已播时间几乎不动、进度条不走。
      elapsedTime: Math.round(((AppStorage.get(STORE_PROGRESS) as number) ?? 0) * 1000),
      updateTime: Date.now()
    };
    // HiCar 车机卡片扩展状态：收藏态 / 播放模式 / 倍速随既有节流一并上报
    const track: Track | null = this.currentTrackSnapshot();
    try {
      this.session.setAVPlaybackState({
        state: state,
        position: position,
        isFavorite: track !== null && track.isLiked,
        loopMode: repeatModeToLoopMode(this.repeatMode),
        speed: this.playbackSpeed
      }).catch((e: BusinessError): void => {
        console.error(`setAVPlaybackState failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`setAVPlaybackState failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 音频焦点中断处理（被来电 / 闹钟 / 其他应用抢占焦点）。
   * - INTERRUPT_FORCE + PAUSE：系统已把音频暂停，必须同步自身状态到「已暂停」，
   *   并记录「打断前在播放」，待 RESUME 时自动续播；
   * - INTERRUPT_FORCE + STOP：永久失去焦点，同步暂停但不自动恢复（需用户手动触发）；
   * - INTERRUPT_FORCE + DUCK：临时压低音量，无需暂停；
   * - INTERRUPT_SHARE + RESUME：其他应用释放焦点，若打断前在播放则自动 play() 续播。
   * 不自动恢复的情形：打断前本就处于暂停（用户主动暂停），或 STOP（永久失去焦点）。
   */
  private onAudioInterrupt(event: audio.InterruptEvent): void {
    const wasPlaying: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
    // 焦点事件全程留痕：锁屏 / 后台的自动续播问题（如「暂停时收到微信消息
    // 自己唱起来」）只能靠这行在 hilog 里还原事件序列。forceType:
    // 0=SHARE 1=FORCE；hintType: 0=NONE 1=RESUME 2=PAUSE 3=STOP 4=DUCK 5=UNDUCK。
    plogInfo(`[AudioInterrupt] force=${event.forceType} hint=${event.hintType} `
      + `isPlaying=${wasPlaying} resumeIntent=${this.wasPlayingBeforeInterrupt}`);
    if (event.forceType === audio.InterruptForceType.INTERRUPT_FORCE) {
      switch (event.hintType) {
        case audio.InterruptHint.INTERRUPT_HINT_PAUSE:
          // 系统已暂停音频：同步状态，记住「被打断前在播放」以便恢复
          this.wasPlayingBeforeInterrupt = wasPlaying;
          this.setStore(STORE_IS_PLAYING, false);
          this.updateSessionState();
          this.syncBackgroundTask(false);
          break;
        case audio.InterruptHint.INTERRUPT_HINT_STOP:
          // 永久失去焦点：同步暂停，但不自动恢复
          this.wasPlayingBeforeInterrupt = false;
          this.setStore(STORE_IS_PLAYING, false);
          this.updateSessionState();
          this.syncBackgroundTask(false);
          break;
        case audio.InterruptHint.INTERRUPT_HINT_DUCK:
        default:
          // 临时压低音量即可，自身状态不变
          break;
      }
    } else if (event.forceType === audio.InterruptForceType.INTERRUPT_SHARE) {
      switch (event.hintType) {
        case audio.InterruptHint.INTERRUPT_HINT_RESUME:
          // 只在「系统打断时正在播、且用户此后没主动暂停/播放过」才自动续播。
          // resumeIntent 由 pause()/play() 主动作废：上一打断周期残留的意图
          // （RESUME 事件在换源 / 提示音过短时可能丢失，残留到下一个焦点
          // 归还周期）会把用户已暂停的音乐错误地拉起来。
          if (this.wasPlayingBeforeInterrupt) {
            this.wasPlayingBeforeInterrupt = false;
            plogInfo('[AudioInterrupt] focus regained, auto resume (was playing before interrupt)');
            this.play();
          } else {
            plogInfo('[AudioInterrupt] focus regained, keep paused (no resume intent)');
          }
          break;
        case audio.InterruptHint.INTERRUPT_HINT_UNDUCK:
        default:
          break;
      }
    }
  }

  /**
   * 把「音源解析结果」合并回曲目对象。播放页显示的就是这个合并结果。
   *
   * 合并方向是这里最容易写反、且写反了最难查的一点（症状是「播放页的信息跟
   * 正在放的这首歌对不上 / 干脆是空的」）：
   *
   * - **标题 / 歌手 / 封面：列表侧优先，音源侧兜底。**
   *   列表里的元数据才是「这条目自己的信息」——音乐中心的封面是专辑图、标题是曲名；
   *   而音源侧的 title / pic 来自**承载这段音频的那个视频**。对音乐中心这类
   *   「音频元数据 + 视频承载」的条目，两者根本不是一回事（实测：曲名
   *   《Chopin: Études Op.10 No.12》、歌手「赵成珍」，承载视频却是个
   *   「高一放学回家外录钢琴」的投稿）。无条件采用音源侧，播放页就会变成
   *   另一个视频的封面与标题 —— 列表里看到的和播放页里看到的对不上。
   *   只有列表侧为空串时才拿音源侧补全（例如某些源缺标题）。
   * - **时长：音源侧优先。** `view` 给的是该视频（分 P）的真实时长，seek 依赖它；
   *   列表侧不少源（音乐中心）压根没有时长字段。
   * - **aid / cid：音源侧优先。** 这一对正是本次取流用的编号，天然自洽；
   *   音乐中心的 aid/cid 属于音频体系，与视频分 P 不是同一套（拿它取流会 -404），
   *   写成取流那一对，下次解析失败走 avid+cid 兜底时也不会二次踩坑。
   */
  private mergeTrack(track: Track, source: TrackSource): Track {
    const cover: string = track.coverUrl.length > 0 ? track.coverUrl : source.coverUrl;
    if (track.coverUrl.length > 0 && source.coverUrl.length > 0 && track.coverUrl !== source.coverUrl) {
      // 两侧封面不同是常态（专辑图 vs 视频截图），这里留一行证据：
      // 线上再出现「播放页的图与列表不一致」时，看这行即可确认最终采用了哪一张。
      console.info(`cover=list ${track.coverUrl.slice(0, 80)} | source=${source.coverUrl.slice(0, 80)}`);
    }
    return {
      id: track.id,
      title: track.title.length > 0 ? track.title : source.title,
      artist: track.artist.length > 0 ? track.artist : source.artist,
      coverUrl: cover,
      duration: source.duration > 0 ? source.duration : track.duration,
      videoUrl: track.videoUrl,
      bvid: track.bvid.length > 0 ? track.bvid : source.bvid,
      aid: source.aid > 0 ? String(source.aid) : track.aid,
      cid: source.cid > 0 ? String(source.cid) : track.cid,
      // `?? ''`：旧版本落盘的曲目没有 upMid，不兜住会把 undefined 一路传到界面上
      upMid: track.upMid ?? '',
      playCount: track.playCount,
      // 发布时间属列表侧元数据，音源侧（TrackSource）没有 —— 原样保留
      pubdate: track.pubdate,
      // 最近播放时间同样属列表侧元数据，原样保留（?? 0 兜旧数据）
      playedAt: track.playedAt ?? 0,
      // 上次听到的位置同属列表侧元数据，原样保留（?? 0 兜旧数据）
      lastPosSec: track.lastPosSec ?? 0,
      isLiked: track.isLiked,
      likedAt: track.likedAt,
      audioUrl: source.audioUrl,
      audioQuality: source.audioQuality,
      // 实测带宽同样「音源侧优先」，但要兜 0：音源侧的 bandwidth 来自 playurl 的
      // dash.audio[].bandwidth，若某条链路（缓存命中 / 本地文件切换）给的是 0，
      // 直接搬会把列表侧已解析出的码率抹成 0，播放页就显示不出码率了。
      audioBandwidth: source.audioBandwidth > 0 ? source.audioBandwidth : track.audioBandwidth,
      audioMimeType: source.audioMimeType,
      // 备用直链跟着解析结果走（列表侧落盘的曲目不带，取 ?? 兜旧数据）
      audioBackupUrls: source.audioBackupUrls
    };
  }

  /**
   * 构造直播条目的「已解析」形态：把重新取到的直播流地址填进 audioUrl。
   * 不走 mergeTrack —— 它的点播语义（bvid/aid/cid 音源侧优先、
   * 备用直链）对直播全部无意义，且其返回的字面量会丢 isLive/roomId 标记，
   * 直播条目一旦经过它就再也走不回直播链路。
   * HLS 优先（AVPlayer 对 m3u8 的解复用支持最稳），FLV 仅兜底。
   */
  private buildLiveTrack(track: Track, urls: LiveStreamUrls): Track {
    const isHls: boolean = urls.hlsUrl.length > 0;
    return {
      id: track.id,
      title: track.title,
      artist: track.artist,
      coverUrl: track.coverUrl,
      duration: 0,
      videoUrl: '',
      bvid: '',
      aid: '',
      cid: '',
      upMid: track.upMid,
      playCount: track.playCount,
      pubdate: track.pubdate,
      playedAt: track.playedAt,
      lastPosSec: 0,
      isLiked: track.isLiked,
      likedAt: track.likedAt,
      addedAt: track.addedAt,
      audioUrl: isHls ? urls.hlsUrl : urls.flvUrl,
      audioQuality: 0,
      audioBandwidth: 0,
      audioMimeType: isHls ? 'application/vnd.apple.mpegurl' : 'video/x-flv',
      audioBackupUrls: [],
      isLive: true,
      roomId: track.roomId
    };
  }

  /**
   * 构造音频区条目的「已解析」形态：把重新取到的 m4a/flac 直链填进 audioUrl。
   * 不走 mergeTrack —— 它的点播语义（bvid/aid/cid 音源侧优先）对音频区全部
   * 无意义，且其返回的字面量会丢 isAudioArea/auId 标记，音频区条目一旦
   * 经过它就再也走不回音频区链路。
   * 首条直链为主链，其余进 audioBackupUrls（恢复链的备用直链梯级照常生效）。
   * duration 属点播语义（音频区作品时长固定），保留列表侧值。
   */
  private buildAudioAreaTrack(track: Track, urls: AudioAreaPlayUrls): Track {
    return {
      id: track.id,
      title: track.title,
      artist: track.artist,
      coverUrl: track.coverUrl,
      duration: track.duration,
      videoUrl: '',
      bvid: '',
      aid: '',
      cid: '',
      upMid: track.upMid,
      playCount: track.playCount,
      pubdate: track.pubdate,
      playedAt: track.playedAt,
      lastPosSec: track.lastPosSec ?? 0,
      isLiked: track.isLiked,
      likedAt: track.likedAt,
      addedAt: track.addedAt,
      audioUrl: urls.urls.length > 0 ? urls.urls[0] : '',
      audioQuality: 0,
      audioBandwidth: 0,
      audioMimeType: urls.mimeType,
      audioBackupUrls: urls.urls.slice(1),
      isAudioArea: true,
      auId: track.auId
    };
  }

  /**
   * 重新解析当前曲目的音源并换源。
   *
   * @returns true = 新音源已交给播放器；false = 解析或挂载失败
   *          （**调用方必须据此继续降级**，见 recoverFromStall）
   */
  private async reloadCurrentSource(): Promise<boolean> {
    const track: Track | null = this.currentTrackSnapshot();
    if (!track) {
      return false;
    }
    // ⚠️ 这里**绝不能**写成 `++this.loadToken` 去抢占 token。
    // 抢占会把正在进行的 `loadAndPlay`（用户刚点的那首歌）直接作废：
    // 它 await 回来时 `token !== this.loadToken`，会静默 return，连音源都不切
    // —— 表现就是「点了新歌，信息都换了，但没声音 / 还是上一首」。
    // reload 的职责只是给**当前曲目**重试一次音源，跟随当前 token 即可。
    const token: number = this.loadToken;
    this.isPreparing = true;
    // ── 音频区分支：音频区直链约 3 小时时效，过期后点播的 bvid 重解析对它
    // 无意义（bvid 恒空），唯一正确的恢复是按 auId 重新取流。──
    if (track.isAudioArea === true) {
      return this.reloadAudioAreaSource(track, token);
    }
    try {
      // refresh=true：走到重试说明播放器报了 error，最常见的原因就是缓存里的
      // 直链已过期（CDN 签名失效）。必须绕过缓存重新解析，否则会拿同一条过期
      // 链接重试三次、次次失败。新结果会回写缓存。
      //
      // 档位走降档阶梯：第 1 次仍用用户偏好档，第 2 次起逐级降低，
      // 避免「这一档音轨本身播不了」（flac 解码失败 / 该档 CDN 全拒）时
      // 三次重试全打在同一档上、永远出不了声。
      const qualityId: number = this.recoveryQualityId();
      const source = await extractAudioFromVideo(track.bvid || track.id, {
        aid: track.aid,
        cid: track.cid
      }, qualityId, true);
      if (token !== this.loadToken) {
        // 已被更新的点歌取代：不是失败，由获胜方负责收尾
        return false;
      }
      const updated: Track = this.mergeTrack(track, source);
      this.setStore(STORE_CURRENT_TRACK, updated);
      this.lastPlayableTrack = updated;
      // 换源统一走「重建播放器」：见 switchSource 注释。
      // quiet=true：这是恢复链内部的一次尝试，失败由 recoverFromStall 继续降级，
      // 不能在这里就弹「加载失败」（链走完还没成，③ 会给用户明确交代）
      const attached: boolean = await this.switchSource(updated.audioUrl, token, true);
      this.isPreparing = false;
      if (attached) {
        plogInfo(`reload source ok (quality=${source.audioQuality}, step=${this.qualityStep})`);
      }
      return attached;
    } catch (e) {
      // 失败必须解除准备态，否则 timeUpdate 会被永久抑制、进度条卡死
      this.isPreparing = false;
      this.setStore(STORE_LOADING_AUDIO, false);
      // 不要 JSON.stringify(e)：Error 的 message/stack 不可枚举，序列化只有 {}
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      // ③ 提示分化依据：记录最近一次恢复解析失败的错误详情
      this.lastRecoverError = detail;
      plogWarn(`reload audio failed (step=${this.qualityStep}): ${detail}`);
      if (this.isRiskControlError(e)) {
        // 重解析撞上风控：升级 buvid（自带冷却闸门）。恢复链若还有重试额度，
        // 下一次 reload 会落在（可能已升级的）新指纹上
        this.healBuvidForRiskControl();
      }
      return false;
    }
  }

  /**
   * 音频区音源重解析：按 auId 重新取 m4a/flac 直链并换源（恢复链的②级，
   * ①备用直链 / ①½ CDN 线路探测两级对音频区照常生效，走完才到这里）。
   * 直链属点播语义（可 seek），换源前把出错位置登记进 pendingSeekTo，
   * 新实例 prepared 后定位回出错位置续播（与备用直链分支同款机制）。
   * 失败返回 false 交由 recoverFromStall 收口，不在这里弹提示。
   */
  private async reloadAudioAreaSource(track: Track, token: number): Promise<boolean> {
    const auid: string = track.auId ?? '';
    if (auid.length === 0) {
      // 快照恢复的旧条目丢了作品 id：无法重取流，直接交还恢复链收口
      this.isPreparing = false;
      this.lastRecoverError = 'audio area track missing auId';
      return false;
    }
    try {
      const auUrls: AudioAreaPlayUrls = await fetchAudioAreaPlayUrls(auid);
      if (token !== this.loadToken) {
        return false;
      }
      const updated: Track = this.buildAudioAreaTrack(track, auUrls);
      this.setStore(STORE_CURRENT_TRACK, updated);
      this.lastPlayableTrack = updated;
      const resumeAt: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
      if (resumeAt > 0) {
        this.pendingSeekTo = resumeAt;
        this.pendingAutoPlayAfterSeek = true;
      }
      // quiet=true：恢复链内部尝试，失败由 recoverFromStall 继续收口
      const attached: boolean = await this.switchSource(updated.audioUrl, token, true);
      this.isPreparing = false;
      return attached;
    } catch (e) {
      this.isPreparing = false;
      this.setStore(STORE_LOADING_AUDIO, false);
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      this.lastRecoverError = detail;
      plogWarn(`reload audio area source failed: ${detail}`);
      return false;
    }
  }

  /**
   * 启动 prepare 看门狗：进入 initialized 后 PREPARE_TIMEOUT_MS 内没走到
   * prepared / error 就认定「状态机卡死」（setMediaSource rejection 被吞的典型
   * 后果），主动走 recoverFromStall 自愈。带 loadToken 快照：超时瞬间若已被
   * 新一次点歌取代则静默作废，绝不误伤新加载。
   */
  private startPrepareWatchdog(): void {
    this.cancelPrepareWatchdog();
    const token: number = this.loadToken;
    this.prepareWatchdogTimer = setTimeout((): void => {
      this.prepareWatchdogTimer = -1;
      if (token !== this.loadToken) {
        // 看门狗存续期间已被更新的点歌取代：新加载有自己的看门狗，这里作废
        return;
      }
      if (this.playerState !== 'initialized') {
        // 状态已推进（prepared / error / 已重建）：正常路径收过场，无需自愈
        return;
      }
      plogWarn(`prepare watchdog fired, stuck at initialized for ${PREPARE_TIMEOUT_MS}ms`);
      this.recoverFromStall();
    }, PREPARE_TIMEOUT_MS);
  }

  private cancelPrepareWatchdog(): void {
    if (this.prepareWatchdogTimer !== -1) {
      clearTimeout(this.prepareWatchdogTimer);
      this.prepareWatchdogTimer = -1;
    }
  }

  /**
   * 统一的「播放卡死 / 出错」恢复入口（error 处理器与 prepare 看门狗共用）。
   * 恢复梯度由轻到重，**每一级失败都会自动落到下一级**：
   * ⓪ 断网短路：网络都没了就直说，别再跑 20 秒的三级重试；
   * ① 备用直链：playurl 每条音轨都带 backupUrl（最多用 3 条）。主直链被 CDN
   *    拒绝 / 挂死时直接换链重挂，**不发任何网络请求**，秒级恢复；
   * ② 重解析：refresh 直链重走 view + playurl（最常见原因是直链签名过期），
   *    第 2 次起**逐级降档**（治「这一档音轨本身播不了」）；
   * ③ 重试耗尽：明确提示用户，不再让界面停在假「播放中」。
   *
   * reload 返回 boolean，失败即继续走本函数（retryCount 已 +1，必然收敛到 ③），
   * 备用直链用完 + 重解析失败（断网 / -404 / 该档全挂）时不会静默停在
   * 「加载圈停了、没声音、没提示」。
   */
  private recoverFromStall(): void {
    const track: Track | null = this.currentTrackSnapshot();
    if (!track) {
      // 界面上已没有曲目（清空队列等场景）：没有可恢复的对象
      plogWarn('recoverFromStall skipped: no current track');
      return;
    }
    // ⓪ 断网短路：三级梯度每级都要等超时，断网时纯属干等。
    // 不清 retryCount / triedBackupCount —— 网络恢复后用户点播放走的是完整的新一轮
    // loadAndPlay（两个游标都在那里归零）。
    if (!hasNetwork()) {
      plogWarn('recover skipped: no network');
      this.isPreparing = false;
      this.setStore(STORE_LOADING_AUDIO, false);
      this.setStore(STORE_IS_PLAYING, false);
      // 本入口不止 error 处理器一条来路（prepare 看门狗也直达这里），那条路径
      // 没有先停长时任务——不补收尾的话通知栏会残留一条无声音的「正在播放」。
      this.updateSessionState();
      this.syncBackgroundTask(false);
      this.notifyHint('网络未连接，请检查网络后重试');
      return;
    }
    const token: number = this.loadToken;
    // ── 直播分支：直播地址几分钟就过期，点播恢复链的每一级（备用直链 /
    // CDN 线路探测 / 降档重解析）对直播都无意义 —— 唯一正确的恢复是按
    // 房间号重新取流。──
    if (track.isLive === true) {
      this.recoverLiveStream(track, token);
      return;
    }
    const backups: string[] = track.audioBackupUrls ?? [];
    // ① 备用直链：本轮加载还没把 3 条用完，就先试下一条
    if (this.triedBackupCount < 3 && this.triedBackupCount < backups.length) {
      const backupUrl: string = backups[this.triedBackupCount];
      this.triedBackupCount++;
      plogWarn(`recover via backup url #${this.triedBackupCount}: ${urlHostOf(backupUrl)}`);
      this.isPreparing = true;
      this.setStore(STORE_LOADING_AUDIO, true);
       // 换备用直链会整建播放器，出错瞬间的播放
       // 位置随旧实例一起丢失（新实例 prepared 从头开始）。先把进度登记进
      // pendingSeekTo，新实例 prepared 后定位回出错位置续播（与续播同一机制）。
      const resumeAt: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
      if (resumeAt > 0) {
        this.pendingSeekTo = resumeAt;
        this.pendingAutoPlayAfterSeek = true;
      }
      // quiet=true：备用链失败要继续降级，不在中途弹提示（理由同 reloadCurrentSource）
      this.switchSource(backupUrl, token, true)
        .then((attached: boolean): void => {
          if (token !== this.loadToken) {
            return;
          }
          if (attached) {
            this.isPreparing = false;
            return;
          }
          // 备用链也挂不上：继续下一级
          this.recoverFromStall();
        })
        .catch((e: Error): void => {
          plogWarn(`switch to backup url failed: ${e.message}`);
          this.recoverFromStall();
        });
       return;
     }
    // ①½ CDN 线路探测（「自动」线路专属，见 utils/CdnLine.ts）：
    // 主直链与备用直链同属一个 upos host 家族，海外网络整族不可达时 ① 必然全灭
    // —— 这正是「能搜索、不能播放」的主因（playurl 接口正常，CDN 直连被拒）。
    // 对当前失败的主直链按序探测镜像 host（Range GET，签名与 host 无关），
    // 命中即持久化线路并 refresh 重解析续播；全不通才继续 ②。
    // 手动线路不走这一级（用户已明确指定）；一轮加载只探一次
    // （cdnProbeTried 同步置位，error 连发也不会叠加探测）。
    if (AppPreferences.getSettings().playCdnLine === CDN_LINE_AUTO
      && !this.cdnProbeTried && track.audioUrl.length > 0) {
      this.cdnProbeTried = true;
      // recovering 复用为「本级推进中」标志：探测期间 error 再发也不会落进 ②
      //（探测与 reload 互斥，避免同时两路重解析互相作废）。
      this.recovering = true;
      this.isPreparing = true;
      this.setStore(STORE_LOADING_AUDIO, true);
      plogWarn('recover via CDN line probe');
      const resumeAtProbe: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
      probeCdnLinesInOrder(track.audioUrl)
        .then((line: CdnLineOption | null): void => {
          this.recovering = false;
          if (token !== this.loadToken) {
            // 本轮已被更新的点歌取代：收尾由获胜方负责
            return;
          }
          if (line === null) {
            // 全不通（或样例不是 upos 直链）：继续下一级
            this.recoverFromStall();
            return;
          }
          // 命中：持久化线路（effectiveCdnLine 即刻切换，组装收口自动换 host），
          // refresh 重解析续播。失败继续降级（重解析 / 耗尽提示）。
          setAutoPickedCdnLine(line.id);
          if (resumeAtProbe > 0) {
            this.pendingSeekTo = resumeAtProbe;
            this.pendingAutoPlayAfterSeek = true;
          }
          this.reloadCurrentSource()
            .then((ok: boolean): void => {
              if (ok || token !== this.loadToken) {
                return;
              }
              this.recoverFromStall();
            })
            .catch((reloadErr: Error): void => {
              plogWarn(`reload after CDN line probe failed: ${reloadErr.message}`);
              this.recoverFromStall();
            });
        })
        .catch((probeErr: Error): void => {
          this.recovering = false;
          plogWarn(`CDN line probe threw: ${probeErr.message}`);
          if (token === this.loadToken) {
            this.recoverFromStall();
          }
        });
      return;
    }
    // ② 重新解析直链（refresh=true，绕过缓存；第 2 次起降档）
    if (this.retryCount < RECOVER_RELOAD_MAX) {
      if (this.recovering) {
        // 上一轮 reload 还没落地（error 回调与 prepare 看门狗可能在同一瞬间各来一次）：
        // 不叠加发起、也不预支重试额度 —— 等它走完，失败时自己会回来继续降级
        plogWarn('recover reload already in flight, skip duplicate');
        return;
      }
      this.retryCount++;
      // 第 1 次仍用偏好档（直链过期最常见，换档等于白降音质），第 2/3 次逐级降档
      this.qualityStep = this.retryCount - 1;
      plogWarn(`recover via reload, attempt ${this.retryCount}/${RECOVER_RELOAD_MAX}, ` +
        `quality step ${this.qualityStep}`);
      this.recovering = true;
      // 重解析同样走「重建播放器」，续播位置同样会丢——与 ① 同款登记，
      // prepared 后定位回出错位置续播。
      const resumeAt: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
      if (resumeAt > 0) {
        this.pendingSeekTo = resumeAt;
        this.pendingAutoPlayAfterSeek = true;
      }
      this.reloadCurrentSource()
        .then((ok: boolean): void => {
          this.recovering = false;
          if (ok) {
            return;
          }
          if (token !== this.loadToken) {
            // 本轮已被更新的点歌取代：不做任何收尾，新加载有自己的梯度
            return;
          }
          // ⚠️ 这一句就是「恢复链不中断」的关键：重解析失败也继续降级
          this.recoverFromStall();
        })
        .catch((e: Error): void => {
          this.recovering = false;
          plogWarn(`reloadCurrentSource threw: ${e.message}`);
          this.recoverFromStall();
        });
      return;
    }
    // ③ 重试耗尽：必须给用户一个明确交代。否则界面只是悄悄停在暂停态，
    // 用户完全不知道发生了什么（表现为「点了没反应」）。
    this.recovering = false;
    this.isPreparing = false;
    this.setStore(STORE_LOADING_AUDIO, false);
    this.setStore(STORE_IS_PLAYING, false);
    // 同 ⓪——看门狗直达这条路径时没有别处收尾长时任务与会话状态，
    // 必须在这里补上，否则通知栏残留假「正在播放」
    this.updateSessionState();
    this.syncBackgroundTask(false);
    if (this.recoverExhausted) {
      // 本轮已经交代过了：残余 error 只留日志，不再重复弹提示
      plogWarn('recover exhausted again (already notified), stay silent');
      return;
    }
    this.recoverExhausted = true;
    plogWarn('recover exhausted: all backups and reloads failed');
    // 提示分化：恢复链记录的最后错误带风控特征（-352/-412/-509/-799 / HTTP 412/403）
    // 时，说明 B 站在接口侧拦截取流 ——「检查网络」会误导，引导切换播放线路才有用
    if (this.lastRecoverErrorIsRiskControl()) {
      this.notifyHint('音频加载失败：B 站取流被限制，可在「设置 → 播放 → 播放线路」切换线路后重试');
    } else {
      this.notifyHint('音频加载失败，请检查网络或稍后重试');
    }
  }

  /** ③ 提示分化判定：lastRecoverError 是否带 B 站风控 / 限流特征码 */
  private lastRecoverErrorIsRiskControl(): boolean {
    const msg: string = this.lastRecoverError;
    return msg.indexOf('[-352]') >= 0 || msg.indexOf('[-412]') >= 0
      || msg.indexOf('[-509]') >= 0 || msg.indexOf('[-799]') >= 0
      || msg.indexOf('HTTP 412') >= 0 || msg.indexOf('HTTP 403') >= 0;
  }

  /**
   * 直播流恢复：直播地址几分钟就过期，点播恢复链的每一级（备用直链 /
   * CDN 线路探测 / 降档重解析）对直播都无意义 —— 唯一正确的恢复是按房间号
   * 重新取流并整建播放器。recovering 防重入与点播链同款（error 连发 /
   * 看门狗直达只允许第一个触发点发起，后续重复触发全部吞掉）。
   * 直播重取不恢复旧位置：从最新直播点继续听（seek 对实时流无意义）。
   */
  private recoverLiveStream(track: Track, token: number): void {
    if (this.recovering) {
      plogWarn('recover live stream already in flight, skip duplicate');
      return;
    }
    const roomId: number = track.roomId ?? 0;
    if (roomId <= 0) {
      // 快照恢复的旧直播条目丢了房间号：无法重取流，直接收口提示
      this.finishLiveRecover('直播流中断，无法恢复（缺少房间号），请重新进入直播间');
      return;
    }
    this.recovering = true;
    this.isPreparing = true;
    this.setStore(STORE_LOADING_AUDIO, true);
    plogWarn(`recover live stream: re-fetch room ${roomId}`);
    fetchLiveStreamUrls(roomId)
      .then((urls: LiveStreamUrls): Promise<boolean> => {
        if (token !== this.loadToken) {
          // 已被更新的点歌取代：重取结果作废，收尾由获胜方负责
          return Promise.resolve<boolean>(false);
        }
        const url: string = urls.hlsUrl.length > 0 ? urls.hlsUrl : urls.flvUrl;
        if (url.length === 0) {
          return Promise.resolve<boolean>(false);
        }
        // quiet=true：失败统一由 finishLiveRecover 收口，不在中途弹提示
        return this.switchSource(url, token, true);
      })
      .then((attached: boolean): void => {
        this.recovering = false;
        if (token !== this.loadToken) {
          return;
        }
        if (attached) {
          this.isPreparing = false;
          return;
        }
        this.finishLiveRecover('直播流已中断，房间可能已下播');
      })
      .catch((e: Error): void => {
        this.recovering = false;
        const detail: string = e instanceof Error ? e.message : JSON.stringify(e);
        plogWarn(`recover live stream failed: ${detail}`);
        if (token !== this.loadToken) {
          return;
        }
        this.finishLiveRecover('直播流已中断，房间可能已下播');
      });
  }

  /** 直播恢复失败的统一收口：清状态、停长时任务、明确提示（仅提示一次） */
  private finishLiveRecover(message: string): void {
    this.isPreparing = false;
    this.setStore(STORE_LOADING_AUDIO, false);
    this.setStore(STORE_IS_PLAYING, false);
    this.updateSessionState();
    this.syncBackgroundTask(false);
    this.notifyHint(message);
  }

  /**
   * 换源：**摘掉旧播放器的监听 → release 掉 → 新建一个干净的 AVPlayer**，再挂载新音源。
   *
   * 为什么不用「复用同一个实例 + reset()」：
   * reset() 会让**旧音源**上未完成的请求报一次 error，而 error 回调又会去重试换源，
   * 于是形成 `reset → error → reload → reset` 的正反馈 —— 重试次数瞬间耗尽、
   * 播放器卡在 error/idle，表现就是「切哪首歌都没声音」。
   *
   * 参考工程（BiliMusic-main/service/AudioPlayer.ets）的做法更彻底：每次 setSource
   * 前把旧实例的监听 off 掉并 release()，再 createAVPlayer()。这样
   * ①旧实例的错误根本传不出来，②新实例天然处于 idle（setMediaSource 永远合法），
   * 整个「哪条错误属于谁」的歧义就不存在了。这里照做。
   *
   * @param quiet true = 失败时**不弹提示**（恢复链内部用）。
   *        恢复链会连续试「备用直链 → 重解析 ×3」，每一步都弹一次
   *        「音频加载失败」就是在撒谎 —— 最后往往还播上了。只在整条链走完（③）弹一次。
   */
  private async switchSource(url: string, token: number, quiet: boolean = false): Promise<boolean> {
    if (token !== this.loadToken) {
      // 加载已被更新的点歌取代：不再重建播放器、不碰任何状态，收尾由获胜方负责
      return false;
    }
    if (url.length === 0) {
      // 直链为空时 setMediaSource 不会报错但也不会有任何声音，
      // 用户只看到「点了歌、封面歌名都换了，就是没声」。这里明确失败并留日志。
      plogWarn('switchSource with empty url');
      this.isPreparing = false;
      this.setStore(STORE_LOADING_AUDIO, false);
      this.setStore(STORE_IS_PLAYING, false);
      if (!quiet) {
        this.notifyHint('音频地址为空，请稍后重试');
      }
      return false;
    }
    const player: media.AVPlayer | null = await this.ensurePlayer();
    if (!player) {
      // 播放器都建不出来：必须解除准备态，否则 play() 会因 isPreparing 永真而
      // 变成死键（点一下毫无反应），timeUpdate 也会被永久抑制、进度条卡死。
      this.isPreparing = false;
      this.setStore(STORE_LOADING_AUDIO, false);
      this.setStore(STORE_IS_PLAYING, false);
      // 播放器建不出来是「设备侧」问题，恢复链再试也无解 → 这条不静默
      this.notifyHint('播放器初始化失败，请重开应用后再试');
      return false;
    }
    if (player !== this.avPlayer) {
      // 已被并发的新一次换源取代（它已把这个实例 release 掉），本次结果作废
      return false;
    }
    if (token !== this.loadToken) {
      // 等待播放器重建期间又被更新的点歌抢了先：静默作废，不回滚界面、不弹提示
      // （此时新一次加载已经接管了 isPreparing / STORE_* 状态，动一下就是串台）
      return false;
    }
    let mediaSource: media.MediaSource;
    try {
      // @SuppressWarnings syscap
      mediaSource = media.createMediaSourceWithUrl(url, {
        Referer: BILI_REFERER,
        'User-Agent':
          'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Mobile'
      });
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      plogWarn(`createMediaSourceWithUrl failed: ${detail}`);
      this.failLoad('音频加载失败，请稍后重试', quiet);
      return false;
    }
    plogInfo(`attach main url: ${urlHostOf(url)}`);
    // 挂载结果必须**真正等到手**：rejection 被吞后状态机停在 idle/initialized，
    // 调用方若当「挂上了」继续走「播放中」的收尾，表现正是
    // 「点了歌、封面歌名都换了、一直没声、也不报错」。
    const attached: boolean = await attachMediaSourceSafely(player, mediaSource);
    if (token !== this.loadToken) {
      // 挂载等待期间被更新的点歌取代：结果作废，一切收尾由获胜方负责
      return attached;
    }
    if (!attached) {
      // setMediaSource 明确拒绝（url 非法 / 头部被拒 / 状态不对）：
      // failLoad 统一收口（解除准备态、清 loading、停播放态、提示用户）
      this.failLoad('音频加载失败，请稍后重试', quiet);
      return false;
    }
    // 投播数据源：记录最近一次成功挂载的在线直链（mediaUri 用）；
    // 本地/在线互斥，此处清本地标记（switchSourceLocal 成功时会置位）
    this.lastResolvedPlayUrl = url;
    this.lastSourceLocal = false;
    this.localSourceSize = 0;
    // true = 音源已经交给播放器（音频这一侧已经有着落），
    // 调用方据此区分「真的没挂上音源」与「挂上之后收尾环节才出的岔子」。
    return true;
  }

  /**
   * 换源（本地文件版）：把沙箱里下载好的 .m4a 挂到播放器上。
   *
   * 用 `media.createMediaSourceWithFd` 而不是拼一个 `file://` URL：
   * 本地文件没有「可解析的 URL」这个语义，fd 才是官方入口。文档要求 fd 由调用方关闭，
   * 所以句柄存进 `localFile`，由下一次换源（ensurePlayer 开头）统一关掉。
   *
   * 返回 LocalAttachOutcome：
   *   · 文件级失败（badFile：空文件 / 打不开 / MediaSource 建/挂失败）**不 toast**
   *     —— 是否弹提示由 loadAndPlay 的回退决策定（回退在线 = 提示「已切换在线播放」，
   *     wifi-only 拦下 = 提示「请重新下载」），这里只 quiet 清状态 + 留 plog 日志；
   *   · 真因日志（空文件 / open / createMediaSourceWithFd 失败）全部走 plog 级，
   *     app 内日志页可见。
   */
  private async switchSourceLocal(path: string, token: number): Promise<LocalAttachOutcome> {
    if (token !== this.loadToken) {
      // 加载已被更新的点歌取代：不再重建播放器、不碰任何状态（同 switchSource）
      return 'superseded';
    }
    const player: media.AVPlayer | null = await this.ensurePlayer();
    if (!player) {
      this.failLoad('播放器初始化失败，请重开应用后再试');
      return 'failed';
    }
    if (player !== this.avPlayer) {
      // 已被并发的新一次换源取代（它已把这个实例 release 掉），本次结果作废
      return 'superseded';
    }
    if (token !== this.loadToken) {
      // 等待播放器重建期间又被更新的点歌抢了先：静默作废（同 switchSource）
      return 'superseded';
    }
    let size: number = 0;
    try {
      // 用异步 stat，不阻塞主线程
      size = (await fs.stat(path)).size;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      plogError(`stat local audio failed: ${path}: ${detail}`);
    }
    if (token !== this.loadToken) {
      // 异步 stat 期间被更新的点歌取代：静默作废
      return 'superseded';
    }
    if (!(size > 0)) {
      // 空文件（下载中断残骸）也按 badFile 走回退在线
      plogWarn(`local audio empty file: ${path}`);
      this.failLoad('', true);
      return 'badFile';
    }
    let file: fs.File | null = null;
    try {
      // 用异步 open，避免阻塞主线程
      file = await fs.open(path, fs.OpenMode.READ_ONLY);
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      plogError(`open local audio failed: ${path}: ${detail}`);
    }
    if (!file) {
      this.failLoad('', true);
      return 'badFile';
    }
    if (token !== this.loadToken) {
      // 异步 open 期间被取代：句柄没交出去，自己关掉别漏 fd，再静默作废
      try {
        await fs.close(file.fd);
      } catch (e) {
        const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
        plogError(`close stale local fd failed: ${detail}`);
      }
      return 'superseded';
    }
    let source: media.MediaSource | undefined = undefined;
    try {
      source = media.createMediaSourceWithFd({ fd: file.fd, offset: 0, length: size });
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      plogError(`createMediaSourceWithFd failed: ${path} size=${size}: ${detail}`);
    }
    if (!source) {
      // 建 MediaSource 失败：句柄没交出去，自己关掉，别漏 fd
      try {
        await fs.close(file.fd);
      } catch (e) {
        const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
        plogError(`close unused local fd failed: ${detail}`);
      }
      this.failLoad('', true);
      return 'badFile';
    }
    // ensurePlayer 已经关掉了上一个本地句柄，这里接手新句柄
    this.localFile = file;
    plogInfo(`attach local file: ${path}`);
    // 与在线链路同理（见 switchSource）：挂载结果必须等到手，拒绝时明确失败
    const attached: boolean = await attachMediaSourceSafely(player, source);
    if (token !== this.loadToken) {
      // 挂载等待期间被更新的点歌取代：结果作废（句柄已交由 this.localFile 管理）
      return attached ? 'ok' : 'superseded';
    }
    if (!attached) {
      // setMediaSource 明确拒绝（拒绝详情 attachMediaSourceSafely 内已 plogError）
      this.failLoad('', true);
      return 'badFile';
    }
    // 本地文件跨设备不可访问：置位本地标记，setupCast / pushCastItem 据此拒投
    this.lastSourceLocal = true;
    // 记录文件字节数：durationUpdate 回调据此反算实测码率（见字段注释）
    this.localSourceSize = size;
    this.lastResolvedPlayUrl = '';
    return 'ok';
  }

  /**
   * 播放本地（已下载）文件。
   *
   * 结构与在线链路刻意保持一致 —— 同样的 token 校验、同样的 `pendingSeekTo` 续播机制、
   * 同样的 `recordRecent` 时点，唯一区别是「不发任何网络请求」。
   * 这样 play / pause / seek / 自动下一首这些既有逻辑一行都不用动。
   *
   * 返回 LocalPlayOutcome：
   *   played=已本地播出；superseded=被更新点歌取代（调用方不得再收尾）；
   *   failed=播放器层失败或意外异常（toast + 回滚收尾已在这里做完）；
   *   **badFile=文件级失败** —— 这里不做任何 toast / 回滚，决策上移 loadAndPlay
   *   （回退在线播放，还是 wifi-only 拦下按硬失败收口）。
   */
  private async loadLocalFile(
    track: Track,
    path: string,
    autoplay: boolean,
    startAt: number,
    token: number
  ): Promise<LocalPlayOutcome> {
    // 与 loadAndPlay 同源的重建计数快照（本地链路同样可能加载失败需要回滚）
    const seqBeforeLoad: number = this.playerRebuildSeq;
    try {
      this.setStore(STORE_CURRENT_TRACK, track);
      // 与在线链一致：轻元数据（标题/歌手）即时上报，封面延迟到出声再补
      // （见 pendingMetadataTrack 字段注释）
      this.pendingMetadataTrack = track;
      this.updateSessionMetadata(track);
      if (!autoplay) {
        this.flushPendingMetadata();
      }
      if (startAt > 0) {
        this.pendingSeekTo = startAt;
        this.pendingAutoPlayAfterSeek = autoplay;
        this.shouldAutoplay = false;
      } else {
        this.pendingSeekTo = -1;
        this.pendingAutoPlayAfterSeek = false;
        this.shouldAutoplay = autoplay;
      }
      const attached: LocalAttachOutcome = await this.switchSourceLocal(path, token);
      if (attached === 'superseded') {
        return 'superseded';
      }
      if (attached === 'ok') {
        this.recordRecent(track);
        this.isPreparing = false;
        this.setStore(STORE_LOADING_AUDIO, false);
        this.lastPlayableTrack = track;
        if (autoplay && startAt <= 0) {
          this.setStore(STORE_IS_PLAYING, true);
        }
        try {
          // 本地链路同理——进度传意图位置，不用清零的中间态
          this.savePlayerStateNow(startAt);
        } catch (e) {
          console.error(`persist local playback side effects failed: ${JSON.stringify(e)}`);
        }
        // 本地链路同样预取下一首（下一首可能是在线曲目）
        this.scheduleNextSourcePrefetch();
        return 'played';
      }
      if (attached === 'failed') {
        // 播放器层失败：switchSourceLocal 已 toast，这里补回滚收口（原行为）
        this.recoverAfterLoadFailure(track, seqBeforeLoad);
        return 'failed';
      }
      // badFile：不做任何收尾，由 loadAndPlay 决定回退在线还是按硬失败收口
      return 'badFile';
    } catch (e) {
      this.isPreparing = false;
      if (token !== this.loadToken) {
        return 'superseded';
      }
      // ⚠️ 不要用 JSON.stringify(e)：Error 实例的 message / stack 都是不可枚举属性，
      // 序列化出来只有 {}，等于把真正的错误信息丢掉。
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      // 本地音源加载失败同样转 plogError 汇聚留档
      plogError(`load local audio failed: ${detail}`);
      this.setStore(STORE_LOADING_AUDIO, false);
      this.setStore(STORE_IS_PLAYING, false);
      this.recoverAfterLoadFailure(track, seqBeforeLoad);
      return 'failed';
    }
  }

  /**
   * 加载失败统一收口：解除准备态、清 loading、停播放态、（可选）提示用户。
   *
   * @param quiet true = 不弹提示。恢复链内部专用（见 switchSource 的 quiet 说明）。
   */
  private failLoad(message: string, quiet: boolean = false): void {
    this.isPreparing = false;
    this.setStore(STORE_LOADING_AUDIO, false);
    this.setStore(STORE_IS_PLAYING, false);
    if (!quiet) {
      this.notifyHint(message);
    }
  }

  /** 判定解析错误是否为 B 站风控 / 限流（码表见 RISK_CONTROL_CODES） */
  private isRiskControlError(e: Object): boolean {
    return e instanceof BiliApiError && RISK_CONTROL_CODES.indexOf(e.code) >= 0;
  }

  /**
   * 风控自愈：把 buvid Cookie 升级成官方指纹（兜底假 buvid 被风控盯死的对症解）。
   * 升级是异步的、不阻塞任何链路；完成后由后续解析 / AppContainer 的延迟重试
   * 自然用上新指纹。返回 false = 冷却期内已自愈过，调用方据此不再叠加自动重试。
   */
  private healBuvidForRiskControl(): boolean {
    if (Date.now() - this.lastRiskControlSelfHealAt < RISK_SELF_HEAL_COOLDOWN_MS) {
      return false;
    }
    this.lastRiskControlSelfHealAt = Date.now();
    plogWarn('risk control detected, upgrading buvid cookie');
    upgradeBuvidCookie()
      .then((): void => {
        plogInfo('buvid cookie upgraded after risk control');
      })
      .catch((e: Error): void => {
        plogWarn(`buvid upgrade after risk control failed: ${e.message}`);
      });
    return true;
  }

  /** 关闭本地播放文件句柄。重复调用安全（换源 / 回收播放器都会走到这里） */
  private closeLocalFile(): void {
    const file: fs.File | null = this.localFile;
    this.localFile = null;
    // 句柄回收 = 本地音源生命周期结束，反算用的文件大小一并作废
    this.localSourceSize = 0;
    if (!file) {
      return;
    }
    // 先摘引用再异步 close，重复调用安全
    fs.close(file.fd).catch((e: object): void => {
      console.error(`close local audio failed: ${JSON.stringify(e)}`);
    });
  }

  /**
   * 本地文件实测码率反算：durationUpdate 给出真实时长后，按
   * 「文件字节数 × 8 ÷ 秒数」回写 `STORE_CURRENT_TRACK.audioBandwidth`，
   * 播放页据此显示「本地文件 · xxx kbps」（本地条目没经过 playurl 解析，
   * 不反算就永远显示不出码率）。口径与 durlToAudioSelection 的反算一致。
   *
   * 为什么不在挂载时就算：两个因子里的时长只有播放器 prepared 之后才可信
   * （曲目自带 duration 对本地条目常为 0 或粗略值），durationUpdate 正是它就位的时刻。
   *
   * 回写必须克隆新对象：setStore 塞同一引用不触发 @StorageLink 重渲染，
   * 播放页码率文案不会翻新。buildTrack 不覆盖 addedAt / audioBackupUrls，
   * 克隆后手工回填（同 sanitizePersistedTrack 的兜底口径）。克隆只进
   * STORE_CURRENT_TRACK，队列 / 最近播放等共享引用不受影响；随后的例行
   * 落盘经 slimTrack 带上 audioBandwidth，重启后无需重算。
   */
  private backfillLocalBitrate(durationMs: number): void {
    if (!this.lastSourceLocal || !(this.localSourceSize > 0) || !(durationMs > 0)) {
      return;
    }
    const track: Track | null = (AppStorage.get(STORE_CURRENT_TRACK) as Track) ?? null;
    // 类型保护：@StorageLink 的 Track | null 运行时可能被写入 undefined
    if (track === null || track === undefined) {
      return;
    }
    // 只补本地条目；已有真实码率（在线解析回写 / 重启快照恢复）的不覆盖
    if ((track.localFilePath ?? '').length === 0 || track.audioBandwidth > 0) {
      return;
    }
    const bandwidth: number = Math.round((this.localSourceSize * 8) / (durationMs / 1000));
    if (!(bandwidth > 0)) {
      return;
    }
    const updated: Track = buildTrack(track);
    updated.audioBandwidth = bandwidth;
    updated.addedAt = track.addedAt;
    updated.audioBackupUrls = track.audioBackupUrls;
    this.setStore(STORE_CURRENT_TRACK, updated);
    plogInfo(`local audio bitrate backfilled: ${bandwidth} bps`);
  }

  /**
   * 新建一个干净的 AVPlayer。
   * 先把旧实例的监听**全部摘掉**再 release —— 摘监听是关键，否则旧实例在释放过程中
   * 上报的 error 会被当成「新音源加载失败」，弹出一个莫名其妙的提示。
   * 新实例是全新默认值，音频流类型改由状态机在**合法时机**补上
   * （见 applyRendererInfoInInitialized）。
   */
  /**
   * 串行化入口：同一时刻只允许一个「摘监听 → release 旧的 → createAVPlayer 新的」
   * 在执行，后来的调用排队等前一个做完再开工（理由见 playerRebuildChain 注释）。
   * 真正的重建逻辑在 rebuildPlayerLocked 里。
   */
  private ensurePlayer(): Promise<media.AVPlayer | null> {
    const previous: Promise<void> = this.playerRebuildChain;
    const result: Promise<media.AVPlayer | null> = previous.then((): Promise<media.AVPlayer | null> => {
      return this.rebuildPlayerLocked();
    });
    // 挂 noop 的失败处理：rebuildPlayerLocked 内部已兜住全部异常，这里只是
    // 保证互斥链在任何意外下都不断裂（链一旦 reject，后续重建会全部死锁）
    this.playerRebuildChain = result.then((): void => {
    }, (): void => {
    });
    return result;
  }

  private async rebuildPlayerLocked(): Promise<media.AVPlayer | null> {
    const old: media.AVPlayer | null = this.detachAndClearPlayer();
    if (old) {
      // 切歌淡出在途（淡入淡出档位开启，旧曲还在出声降坡）：此刻 release 会把
      // 淡出拦腰斩断（半坡音量瞬停）。押后到淡出收尾再 release + 关 fd
      // （见 startFadeOutRamp 斜坡完成分支 / finishDeferredRelease）；
      // 旧实例的本地 fd 引用一并移交淡出引擎，防止新音源的 closeLocalFile 把它泄漏。
      if (this.fadeOutTimer !== -1 && this.fadeOutPlayer === old) {
        this.fadeOutReleaseOnDone = true;
        this.fadeOutDeferredFd = this.localFile;
        this.localFile = null;
      } else {
        try {
          await old.release();
        } catch (e) {
          console.error(`release old avPlayer failed: ${JSON.stringify(e)}`);
        }
        // 旧播放器已释放，它读着的本地文件句柄这时才能安全关闭（顺序不能提前）
        this.closeLocalFile();
      }
    } else {
      this.closeLocalFile();
    }
    try {
      // @SuppressWarnings syscap
      const player: media.AVPlayer = await media.createAVPlayer();
      this.avPlayer = player;
      this.playerState = 'idle';
      this.registerAvPlayerEvents(player);
      return player;
    } catch (e) {
      console.error(`create avPlayer failed: ${JSON.stringify(e)}`);
      return null;
    }
  }

  /**
   * 设置音频流类型（音乐）。合法窗口是 idle/initialized，但**不能**在新播放器的
   * idle 态调用：部分系统版本直接报 5400102「unsupport to set audio renderer info」。
   * 改到 stateChange('initialized')（setMediaSource 已被接受之后）再设，
   * 见 registerAvPlayerEvents。
   */
  private applyRendererInfoInInitialized(player: media.AVPlayer): void {
    try {
      player.audioRendererInfo = {
        usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
        rendererFlags: 0
      };
    } catch (e) {
      // 配置音频流类型失败不影响播放，系统会退回默认值
      console.error(`set audioRendererInfo failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 淡入淡出时长档位（AppSettings.fadeDurationMs，0 = 关）：
   * 切歌旧曲淡出 / 新曲淡入、暂停淡出 / 恢复淡入共用一份。
   * 读偏好层内存缓存即可，无需 AppStorage 镜像（仅播放内核消费）。
   */
  private crossFadeMs(): number {
    return AppPreferences.getSettings().fadeDurationMs;
  }

  /**
   * 出声前的淡入准备（一）：prepared 时把音量归零并武装淡入。
   *
   * 档位开启：每个新音源起播都淡入（时长 = 档位值），首播一次性 800ms
   * 淡入被涵盖（首播标记一并消费，防双跑）。
   * 档位关闭：保持会话级首播一次性淡入的现状行为（pending 未消费前每个
   * 新实例 prepared 都会归零——未播即弃的实例释放后无副作用，真正首次
   * 出声的实例必然已归零）。
   * 投播（casting）本地不出声，跳过。volume 设不进去（异常）就放弃淡入：
   * 归零失败满音量出声，绝不静音卡死。
   */
  private zeroVolumeForFirstFade(player: media.AVPlayer): void {
    if (this.casting) {
      return;
    }
    const fadeMs: number = this.crossFadeMs();
    if (fadeMs > 0) {
      this.armFadeIn(player, fadeMs);
      return;
    }
    if (!this.firstPlayFadePending) {
      return;
    }
    try {
      player.setVolume(0);
      this.lastEngineVolume = 0;
      this.fadeInArmed = true;
      this.fadeInDurationMs = FIRST_PLAY_FADE_MS;
    } catch (e) {
      this.firstPlayFadePending = false;
      console.error(`set volume for first-play fade failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 归零音量并武装淡入（'playing' 状态事件起斜坡）。首播 / 切歌新曲 /
   * 暂停恢复共用；归零失败只记日志（音量维持原值满音量出声，绝不静音卡死）。
   */
  private armFadeIn(player: media.AVPlayer, durationMs: number): void {
    this.firstPlayFadePending = false;
    this.fadeInArmed = false;
    try {
      player.setVolume(0);
      this.lastEngineVolume = 0;
      this.fadeInArmed = true;
      this.fadeInDurationMs = durationMs;
    } catch (e) {
      console.error(`arm fade-in (set volume 0) failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 出声时的淡入（二）：playing（真正出声）时消费武装标记、启动斜坡定时器，
   * 把音量线性爬到有效音量（effectiveVolume：正常通路恒 1，降级通路的
   * 单曲增益衰减）。
   *
   * 斜坡期间的守卫（任一命中即收尾）：
   *   · 实例被换 / 释放（avPlayer !== player）：清定时器即可——武装标记已消费，
   *     新实例起步音量由它自己的 prepared 决定，不存在「归零后无人爬坡」的静音窗口；
   *   · 被暂停 / 打断（playerState !== 'playing'）：立即恢复到有效音量再清
   *     定时器，保证恢复播放时正常音量即时出声、不卡无声。
   */
  private startFirstFadeRamp(player: media.AVPlayer): void {
    if (!this.fadeInArmed || this.casting || player !== this.avPlayer) {
      return;
    }
    // 一次性消费：武装标记只允许触发一次斜坡（首播 pending 随之消费，本会话只淡一次）
    this.fadeInArmed = false;
    this.firstPlayFadePending = false;
    this.runFadeInRamp(player, this.fadeInDurationMs);
  }

  /**
   * 淡入斜坡定时器体：lastEngineVolume → effectiveVolume 线性爬坡。
   * 首播 / 切歌新曲 / 常规暂停恢复（武装路径，音量已归零、从 0 爬起）与
   * 暂停淡出反悔（play() 直接调用，从半坡值回爬）共用。
   */
  private runFadeInRamp(player: media.AVPlayer, durationMs: number): void {
    const startedAt: number = Date.now();
    const fromVol: number = this.lastEngineVolume;
    if (this.firstPlayFadeTimer !== -1) {
      clearInterval(this.firstPlayFadeTimer);
    }
    this.firstPlayFadeTimer = setInterval((): void => {
      const cur: media.AVPlayer | null = this.avPlayer;
      if (cur === null || cur !== player) {
        clearInterval(this.firstPlayFadeTimer);
        this.firstPlayFadeTimer = -1;
        return;
      }
      if (this.playerState !== 'playing') {
        // 暂停 / 打断：恢复到有效音量（降级通路的单曲增益衰减），之后恢复播放不再淡入
        try {
          cur.setVolume(this.effectiveVolume());
          this.lastEngineVolume = this.effectiveVolume();
        } catch (e) {
          console.error(`restore volume after fade interrupt failed: ${JSON.stringify(e)}`);
        }
        clearInterval(this.firstPlayFadeTimer);
        this.firstPlayFadeTimer = -1;
        return;
      }
      const t: number = (Date.now() - startedAt) / durationMs;
      try {
        // 爬坡目标 = 有效音量（降级通路的单曲增益衰减），不是满音量 1.0——
        // 否则淡入会把降级衰减悄悄冲掉
        const target: number = this.effectiveVolume();
        const vol: number = fromVol + (target - fromVol) * (t >= 1 ? 1 : t);
        cur.setVolume(vol);
        this.lastEngineVolume = vol;
      } catch (e) {
        console.error(`fade ramp set volume failed: ${JSON.stringify(e)}`);
        clearInterval(this.firstPlayFadeTimer);
        this.firstPlayFadeTimer = -1;
        return;
      }
      if (t >= 1) {
        clearInterval(this.firstPlayFadeTimer);
        this.firstPlayFadeTimer = -1;
      }
    }, FIRST_PLAY_FADE_STEP_MS);
  }

  /**
   * 淡出斜坡：durationMs 内把音量从当前值线性降到 0。
   * 切歌淡出（pauseOldSourceOnSwitch，解析完成重建时由 rebuildPlayerLocked
   * 把旧实例的 release 押给淡出收尾）与暂停淡出（pause）共用。
   * 与淡入互斥：启动前先掐掉在途淡入斜坡（音量停在半坡值 lastEngineVolume，
   * 从这里接着往下降，避免从满音量起坡造成跳变）。
   */
  private startFadeOutRamp(player: media.AVPlayer, durationMs: number): void {
    // 在途淡出（另一实例的押后淡出）：立即收掉（含押后 release + fd），
    // 截断处的瞬停被当前声源掩蔽
    const startVol: number = this.firstPlayFadeTimer !== -1 ? this.lastEngineVolume : this.effectiveVolume();
    this.clearFadeOut();
    this.fadeOutPlayer = player;
    const startedAt: number = Date.now();
    this.fadeOutTimer = setInterval((): void => {
      const target: media.AVPlayer | null = this.fadeOutPlayer;
      if (target === null) {
        clearInterval(this.fadeOutTimer);
        this.fadeOutTimer = -1;
        return;
      }
      // 附加态淡出途中被外部停声（系统打断等）：声音已停，无需继续降坡；
      // 押后 release 的实例（已脱离 this.avPlayer）不受此守卫影响，继续淡完
      if (!this.fadeOutReleaseOnDone && this.playerState !== 'playing') {
        clearInterval(this.fadeOutTimer);
        this.fadeOutTimer = -1;
        this.fadeOutPlayer = null;
        return;
      }
      const t: number = (Date.now() - startedAt) / durationMs;
      const vol: number = t >= 1 ? 0 : startVol * (1 - t);
      try {
        target.setVolume(vol);
        this.lastEngineVolume = vol;
      } catch (e) {
        // setVolume 失败（实例被系统释放等）：直接收尾，不留半坡音量
        console.error(`fade-out set volume failed: ${JSON.stringify(e)}`);
        clearInterval(this.fadeOutTimer);
        this.fadeOutTimer = -1;
        this.fadeOutPlayer = null;
        this.finishDeferredRelease(target);
        return;
      }
      if (t >= 1) {
        clearInterval(this.fadeOutTimer);
        this.fadeOutTimer = -1;
        this.fadeOutPlayer = null;
        // 淡到无声：真正落停；押后 release 的实例在此 release + 关 fd
        try {
          target.pause().catch((e: BusinessError): void => {
            console.error(`pause after fade-out failed: ${e.code} ${e.message}`);
          });
        } catch (e) {
          console.error(`pause after fade-out threw: ${JSON.stringify(e)}`);
        }
        this.finishDeferredRelease(target);
      }
    }, FIRST_PLAY_FADE_STEP_MS);
  }

  /** 立即终止在途淡出：押后 release 的实例（切歌重建后旧曲仍出声）在此补收，绝不漏 */
  private clearFadeOut(): void {
    const target: media.AVPlayer | null = this.fadeOutPlayer;
    if (this.fadeOutTimer !== -1) {
      clearInterval(this.fadeOutTimer);
      this.fadeOutTimer = -1;
    }
    this.fadeOutPlayer = null;
    if (target !== null) {
      this.finishDeferredRelease(target);
    }
  }

  /**
   * 押后 release 收尾：rebuildPlayerLocked 把旧实例的 release 押给淡出引擎
   * （fadeOutReleaseOnDone 置位）时，淡出走完 / 被掐都在这里统一收口——
   * release + 关移交过来的本地 fd；非押后场景纯 no-op。
   */
  private finishDeferredRelease(player: media.AVPlayer): void {
    if (!this.fadeOutReleaseOnDone) {
      return;
    }
    this.fadeOutReleaseOnDone = false;
    try {
      player.release().catch((e: BusinessError): void => {
        console.error(`release deferred player failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      console.error(`release deferred player threw: ${JSON.stringify(e)}`);
    }
    const fd: fs.File | null = this.fadeOutDeferredFd;
    this.fadeOutDeferredFd = null;
    if (fd !== null) {
      fs.close(fd.fd).catch((e: object): void => {
        console.error(`close deferred local audio failed: ${JSON.stringify(e)}`);
      });
    }
  }

  /**
    * 补应用倍速到播放器。setSpeed 的合法窗口是 prepared/playing/paused/completed。
     * 换源每次都重建 AVPlayer，倍速必须在新实例 prepared 时重补，
     * 否则「切歌后倍速悄悄变回 1.0」。
   * 开关关闭或倍速为 1.0 时不调——1.0 是系统默认，多调一次反而多一条
   * speedDone 噪音日志；关闭态强制不补，防止异常脏值在重启后复活倍速。
   */
  private applySpeedOnPrepared(player: media.AVPlayer): void {
    const enabled: boolean = (AppStorage.get(STORE_PLAYBACK_SPEED_ENABLED) as boolean) ?? false;
    if (!enabled || this.playbackSpeed === 1.0) {
      return;
    }
    try {
      player.setSpeed(speedToPlaybackSpeed(this.playbackSpeed));
    } catch (e) {
      console.error(`setSpeed on prepared failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 有效音量收口（setVolume 维度）：正常通路恒 1 —— 音量增益（均衡归一 +
   * 单曲音量）全走 setLoudnessGain（dB 域），setVolume 只服务首播淡入斜坡，
   * 绝不超 1.00 上限；仅在增益通路会话级降级（gainUnsupported）且合成增益
   * 为负时，把衰减值换算回线性域经 setVolume 兜底。淡入斜坡 / 打断恢复的
   * setVolume 终值一律经本方法计算，增益维度不会被斜坡冲掉（两者不同维度）。
   */
  private effectiveVolume(): number {
    if (this.gainUnsupported && this.totalGainDb() < 0) {
      return Math.pow(10, this.totalGainDb() / 20);
    }
    return 1;
  }

  /**
   * 换源 prepared 挂点重查当前曲的全部音量增益（单曲音量 TrackVolumeStore
   * + 音量均衡归一）：无记录 = 0dB（默认原始音量）。新实例增益必为
   * 0dB，appliedGainDb 同步归零 —— 差量应用基线从新实例起步。
   */
  private loadTrackVolume(): void {
    this.appliedGainDb = 0;
    const track: Track | null = this.currentTrackSnapshot();
    this.trackVolumeGainDb = track === null ? 0 : trackVolumeGainOf(track.id);
    this.normalizeGainDb = this.computeNormalizeGainDb(track);
  }

  /**
   * 当前曲总增益（dB）= 音量均衡归一 + 单曲音量：setLoudnessGain /
   * effectiveVolume（降级衰减换算）统一按本合成值收口，两个增益来源
   * 独立记账、叠加生效。
   */
  private totalGainDb(): number {
    return this.normalizeGainDb + this.trackVolumeGainDb;
  }

  /**
   * 计算当前曲的「音量均衡」归一增益（dB）：
   * 开关关（AppSettings.volumeNormalizeEnabled）/ 元数据缺失（老视频 durl
   * 兜底、直播流、官方未下发 loudness 字段）/ 值非法 → 0，静默降级，
   * 绝不成为播放链路的问题源；否则 = 目标响度 − loudness，钳
   * [LOUDNESS_NORM_MIN_DB, +LOUDNESS_GAIN_API_MAX_DB]（极轻音源的放大
   * 需求超 +24dB 时按 API 上限截断）。日志兼作真机探针：确认 playurl
   * 是否实际下发 loudness 字段。
   */
  private computeNormalizeGainDb(track: Track | null): number {
    if (track === null) {
      return 0;
    }
    if (!AppPreferences.getSettings().volumeNormalizeEnabled) {
      return 0;
    }
    const lufs: number | undefined = track.audioLoudness;
    if (typeof lufs !== 'number' || !Number.isFinite(lufs)) {
      plogInfo(`loudness normalize: metadata missing, skip (id=${track.id.slice(0, 40)})`);
      return 0;
    }
    const raw: number = LOUDNESS_TARGET_LUFS - lufs;
    const gain: number = Math.min(LOUDNESS_GAIN_API_MAX_DB, Math.max(LOUDNESS_NORM_MIN_DB, raw));
    plogInfo(`loudness normalize: lufs=${lufs} target=${LOUDNESS_TARGET_LUFS} ` +
      `gain=${gain > 0 ? '+' : ''}${gain.toFixed(1)}dB`);
    return gain;
  }

  /**
   * 音量增益补应用（prepared 挂点）：换源重建 AVPlayer 后增益回到默认
   * 0dB，当前曲有增益（均衡归一 + 单曲音量）时重补，否则「切歌后增益
   * 悄悄失效」。正常通路走 setLoudnessGain（3s 归因窗口同步记录）；降级
   * 通路（gainUnsupported：本会话 setLoudnessGain 报错过）仅衰减可用
   * （setVolume 兜底，effectiveVolume 收口），非负增益无效果。
   * 首播淡入未消费时衰减值交给归零 + 斜坡收尾（斜坡目标经
   * effectiveVolume 收口），无需先写一次再归零。
   */
  private applyTrackVolumeOnPrepared(player: media.AVPlayer): void {
    if (this.totalGainDb() === 0) {
      return;
    }
    if (this.gainUnsupported) {
      if (this.totalGainDb() < 0) {
        if (this.firstPlayFadePending) {
          return;
        }
        try {
          player.setVolume(this.effectiveVolume());
        } catch (e) {
          console.error(`apply track volume gain on prepared (degraded) failed: ${JSON.stringify(e)}`);
        }
      } else {
        plogWarn('track volume gain degraded: boost unavailable this session');
      }
      return;
    }
    try {
      const apiDb: number = Math.min(LOUDNESS_GAIN_API_MAX_DB, this.totalGainDb());
      this.gainCallAt = Date.now();
      player.setLoudnessGain(apiDb).catch((e: BusinessError): void => {
        plogWarn(`setLoudnessGain on prepared rejected: ${e.code} ${e.message}`);
      });
      this.appliedGainDb = apiDb;
    } catch (e) {
      console.error(`apply track volume gain on prepared failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 「与其他应用同时播放」的实现：AudioSession 并发模式。
   *
   * ⚠️ 不能把开关映射到 AVPlayer.audioInterruptMode = INDEPENDENT_MODE：该属性
   * 只决定**应用内**多条音频流的焦点粒度，对**跨应用**的焦点抢占不生效。
   *
   * 跨应用混音的官方方案（FAQ「怎么在播放音频时不打断其他APP音频」+ 官方 AudioSessionSample）
   * 是激活音频会话并声明并发策略：
   *   · 开启：activateAudioSession({ concurrencyMode: CONCURRENCY_MIX_WITH_OTHERS })
   *     —— 本应用申请焦点与其他应用后续申请焦点时**均**生效（双向混音，不抢也不被抢）；
   *   · 关闭：deactivateAudioSession() —— 回落系统默认焦点策略（音乐与音乐互相打断）。
   *
   * 策略只对**激活后新起**的音频流生效，且系统可能超时自动停用会话
   * （DEACTIVATED_TIMEOUT）或被更高优先级抢占（DEACTIVATED_LOWER_PRIORITY），
   * 因此除了每次 loadAndPlay 开头，play() 出声前也要对账一次（见 play 的
   * 前置对账），保证每一次「要出声」都起在正确的并发策略下。
   * 对账绝不抛错——混音失败只影响开关本身，不能影响播放。
   */
  private async ensureMixAudioSession(mix: boolean): Promise<void> {
    try {
      const mgr: audio.AudioSessionManager = audio.getAudioManager().getSessionManager();
      const activated: boolean = mgr.isAudioSessionActivated();
      // 三重判据：需开启且（系统侧未激活 或 本地记账不是 MIX）都要（重）开 ——
      // 只判 activated 会漏掉「已激活但策略不是 MIX」的脏态（被抢占后系统
      // 以默认策略重建会话时正好落进这个洞），本地账补上这个盲区。
      if (mix && (!activated || this.mixSessionMode !== true)) {
        // API 20+：激活前先声明媒体场景 —— 不调用它会话级事件
        // （audioSessionDeactivated 等）不派发，且部分策略按非媒体场景处理。
        // 失败不阻断激活（低版本无此接口 / 场景被拒都不该挡住混音本身）。
        try {
          mgr.setAudioSessionScene(audio.AudioSessionScene.AUDIO_SESSION_SCENE_MEDIA);
        } catch (sceneErr) {
          console.error(`set audio session scene failed: ${JSON.stringify(sceneErr)}`);
        }
        const strategy: audio.AudioSessionStrategy = {
          concurrencyMode: audio.AudioConcurrencyMode.CONCURRENCY_MIX_WITH_OTHERS
        };
        await mgr.activateAudioSession(strategy);
        this.mixSessionMode = true;
        plogInfo('audio session activated: mix with others');
      } else if (!mix && activated) {
        await mgr.deactivateAudioSession();
        this.mixSessionMode = null;
        plogInfo('audio session deactivated: mix off');
      }
    } catch (e) {
      // 激活 / 停用失败：记账必须置 null（下次对账必然重试，不能「以为成功了」），
      // 且用 warn 级留痕 —— 「用户开了开关但实际没生效」必须可见，只进 console 不可见。
      this.mixSessionMode = null;
      plogWarn(`ensure mix audio session failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 挂 audioSessionDeactivated 监听（对账点 C）：系统停用会话（超时 / 被抢占）
   * 即刻把 mixSessionMode 记账置 null —— 这是 isAudioSessionActivated() 之外
   * 唯一的实时失效信号，没有它，下一次 play 的前置对账就不知道该重开会话。
   * 监听挂在 sessionManager（进程级），与 AVPlayer 实例无关：只能挂一次，
   * 换源重建播放器 / 重复 init 不得重复挂（audioSessionListenerAttached 哨兵去重）。
   */
  private attachAudioSessionDeactivatedListener(): void {
    if (this.audioSessionListenerAttached) {
      return;
    }
    try {
      const mgr: audio.AudioSessionManager = audio.getAudioManager().getSessionManager();
      mgr.on('audioSessionDeactivated', (event: audio.AudioSessionDeactivatedEvent): void => {
        // 无论什么原因停用，记账即刻失效：下一次对账（play / loadAndPlay）必然重开
        this.mixSessionMode = null;
        plogInfo(`audio session deactivated by system, reason=${event.reason}`);
        // TIMEOUT（用户没动，系统回收）且仍在播、开关仍开：立刻补回 MIX，
        // 否则正在出声的流会以默认焦点策略裸奔。LOWER_PRIORITY（被抢）只留痕
        // 不自动抢回 —— 被更高优先级抢占是用户可感知的另一件事。
        const mix: boolean = AppStorage.get<boolean>(STORE_AUDIO_MIX_ENABLED) ?? false;
        const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
        if (event.reason === audio.AudioSessionDeactivatedReason.DEACTIVATED_TIMEOUT
          && mix && playing) {
          this.ensureMixAudioSession(true).catch((): void => {
          });
        }
      });
      this.audioSessionListenerAttached = true;
    } catch (e) {
      console.error(`attach audioSessionDeactivated listener failed: ${JSON.stringify(e)}`);
    }
  }

  /** 摘掉某个播放器实例上的全部监听（换源前必做，避免旧实例的错误污染新音源） */
  private detachPlayerEvents(player: media.AVPlayer): void {
    try {
      player.off('stateChange');
      player.off('timeUpdate');
      player.off('durationUpdate');
      player.off('error');
      player.off('seekDone');
      player.off('audioInterrupt');
    } catch (e) {
      console.error(`detach player events failed: ${JSON.stringify(e)}`);
    }
  }

  /** 摘监听 + 把实例字段置空，返回被摘下来的旧实例（调用方决定同步/异步 release） */
  private detachAndClearPlayer(): media.AVPlayer | null {
    const old: media.AVPlayer | null = this.avPlayer;
    this.avPlayer = null;
    // 旧实例即将被 release：它握着的音源从此不再可能出声，重建计数 +1
    this.playerRebuildSeq++;
    this.playerState = 'idle';
    // 旧实例名下的 prepare 看门狗一并取消：不取消的话，它超时触发时面对的
    // 已是新实例 / 新状态，recoverFromStall 会在错误的时机横插一脚
    this.cancelPrepareWatchdog();
    // 旧实例名下的「seek 后补播」挂起与兜底定时器一并取消——
    // 定时器闭包捕获的是旧实例，2.5s 内发生换源 / 重建时不取消的话，
    // 它会对一个已 release 的实例调 play()，新实例的加载节奏被旧定时器搅乱。
    // pendingSeekTo 不在此清：它属于「下一次 prepared 的定位意图」，与实例无关。
    this.playAfterSeekPending = false;
    if (this.playAfterSeekTimer !== -1) {
      clearTimeout(this.playAfterSeekTimer);
      this.playAfterSeekTimer = -1;
    }
    // 旧实例名下的淡入斜坡定时器一并取消：闭包捕获旧实例，换源后继续跑只会
    // 对已释放实例写 volume（必抛）；pending 已在斜坡启动时消费，新实例满音量起步
    if (this.firstPlayFadeTimer !== -1) {
      clearInterval(this.firstPlayFadeTimer);
      this.firstPlayFadeTimer = -1;
    }
    // 旧实例从此不再出声，听歌计时游标必须一并复位，
    // 否则换源 / 重建播放器期间的静默空窗会被下一拍误计入时长
    this.lastListenTickAt = -1;
    if (old) {
      this.detachPlayerEvents(old);
    }
    return old;
  }

  /** 彻底回收播放器实例；下一次播放会在 switchSource 里重新建一个干净的 */
  private dropPlayer(): void {
    // 在途淡出一并收掉：切歌押后 release 的实例引用只存在于淡出引擎里，
    // 不在此补收会变孤儿（进程结束前无人释放）；押后移交的 fd 一并关闭
    this.clearFadeOut();
    const old: media.AVPlayer | null = this.detachAndClearPlayer();
    if (old) {
      try {
        old.release();
      } catch (e) {
        console.error(`release avPlayer failed: ${JSON.stringify(e)}`);
      }
    }
    // 走到这里说明用户明确不播了（清空队列），本地句柄一并回收，别漏 fd
    this.closeLocalFile();
  }

  /**
   * 「本地优先」：曲目已下载完成时，克隆一份带本地路径的 Track
   * 交给 loadLocalFile 走本地播放链路。
   *
   * 刻意**逐字段拷贝**而不是改写原对象的 localFilePath：队列 / 最近播放 / 歌单 /
   * 页面列表共享同一份 Track 引用，原地改写会把「在线条目」永久变成「本地条目」
   * —— 之后用户删掉下载文件，这条曲目就再也播不出来了（localFilePath 非空直接
   * 走本地分支，不再回在线解析）。克隆只影响本次播放链路，与下载页 toLocalTrack
   * 的做法一致。不用 buildTrack({...track}) 的展开写法：ArkTS 禁用 spread。
   */
  private withLocalPath(track: Track, localPath: string): Track {
    return {
      id: track.id,
      title: track.title,
      artist: track.artist,
      coverUrl: track.coverUrl,
      duration: track.duration,
      videoUrl: track.videoUrl,
      bvid: track.bvid,
      aid: track.aid,
      cid: track.cid,
      upMid: track.upMid,
      playCount: track.playCount,
      pubdate: track.pubdate,
      playedAt: track.playedAt ?? 0,
      lastPosSec: track.lastPosSec ?? 0,
      isLiked: track.isLiked,
      likedAt: track.likedAt,
      audioUrl: track.audioUrl,
      audioQuality: track.audioQuality,
      audioBandwidth: track.audioBandwidth,
      audioMimeType: track.audioMimeType,
      localFilePath: localPath
    };
  }

  private async loadAndPlay(track: Track, autoplay: boolean, startAt: number = 0): Promise<void> {
    // 类型保护：队列经反序列化恢复（JSON 数组里的坏元素运行时可能是
    // null/undefined，编译期 Track 类型拦不住），track 无效时后续读
    // localFilePath 会抛 TypeError（Cannot read property of undefined）
    if (track === null || track === undefined) {
      console.error('loadAndPlay ignored: track is null/undefined');
      return;
    }
    const token: number = ++this.loadToken;
    // 「与其他应用同时播放」会话对账（见 ensureMixAudioSession）：AudioSession 并发
    // 策略只对激活后**新起**的音频流生效，必须赶在音源解析 / 播放器重建之前就位。
    // 混音开关关闭且会话未激活时这是一次纯本地的快速 no-op。
    await this.ensureMixAudioSession(AppStorage.get<boolean>(STORE_AUDIO_MIX_ENABLED) ?? false);
    if (token !== this.loadToken) {
      // 对账等待期间被更新的点歌取代：静默作废，状态由获胜方接管
      return;
    }
    // 本次加载开始前的重建计数快照：recoverAfterLoadFailure 据此判断播放器
    // 握着的音源属于本次点歌还是上一首（见该方法的闸门说明）
    const seqBeforeLoad: number = this.playerRebuildSeq;
    // 首次播放才申请蓝牙权限（审核合规：使用对应功能时才弹窗，见方法注释）
    if (autoplay) {
      this.requestBluetoothPermissionOnce();
    }
    this.shouldAutoplay = autoplay;
    this.retryCount = 0;
    // 片尾限定点触发标志随每轮起播复位：新一轮播放重新拥有「到达终点自动切歌」资格
    this.outroSkipFired = false;
    // 备用直链计数跟着每轮点歌一起归零：新一轮加载重新拥有完整的恢复梯度
    this.triedBackupCount = 0;
    // 降档游标与「恢复进行中」标志同样归零：新一轮点歌必须从用户偏好档、
    // 从恢复链第 0 级重新开始（否则上一首降档到 64K 会传染给下一首）
    this.qualityStep = 0;
    this.recovering = false;
    this.recoverExhausted = false;
    // CDN 线路探测标志同样归零：新一轮加载重新拥有完整的恢复梯度
    this.cdnProbeTried = false;
    this.lastRecoverError = '';
    // 旧歌的进度 / 时长先存一份：下面会立刻清零给新歌腾显示位，
    // 加载失败回滚时靠它把旧歌的显示还原（见 recoverAfterLoadFailure）
    this.preLoadProgress = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
    this.preLoadDuration = (AppStorage.get(STORE_DURATION) as number) ?? 0;
    // 换曲：时长与进度分桶游标必须一起复位，否则新曲会沿用上一首的总时长
    // （拖动进度条按旧时长换算，seek 到的位置完全不对）
    this.lastDuration = 0;
    this.lastProgressBucket = -1;
    this.setStore(STORE_LOADING_AUDIO, true);
    this.setStore(STORE_PROGRESS, 0);
    this.setStore(STORE_DURATION, 0);
    // 切歌瞬间先把上一段已听的时长收尾落盘：
    // 准备新音源可能耗时数秒且进程随时可能被杀，不能等攒满阈值再写
    this.finalizeListenSegment();
    // 进入「准备中」：解析音源 + 重建播放器期间，旧音源的 timeUpdate
    // 必须被忽略（理由见 isPreparing 字段注释）
    this.isPreparing = true;
    // 压声：点歌到新音源挂载之间的空窗（数百 ms 到数秒）不能让旧歌继续
    // 出声——用户听到的是「点了 A 还在播 B」。空窗静音，UI 由
    // LOADING 态交代加载中；快速连点时每个新点歌都作废上一个在途解析，
    // 若不压声，旧不相关歌曲会一直响到某个解析最终落地为止。
    this.pauseOldSourceOnSwitch();
    // 记录本次起始定位——准备期间 STORE_PROGRESS 已清零、
    // seek 未生效，这段时间内的落盘（如缓冲中按暂停）都必须用这个「意图位置」
    this.loadStartAt = startAt > 0 ? startAt : 0;
    // 上一轮加载若失败，可能残留一个待上报的元数据；先清掉，下面按新曲目重新登记
    this.pendingMetadataTrack = null;

    // ── 本地优先链（三条，选路优先级：track.localFilePath > 下载记录 > 听后缓存）──
    //   · 「准备中」标志已置位后才走这里（loadLocalFile 同样要维护 isPreparing 语义：
    //     它也会重建播放器，旧音源已在上面压静音）；
    //   · 歌单 / 队列 / 最近播放里的条目落盘时被剥掉了 localFilePath（slimTrack
    //     为省 Preferences 体积会清理字段），在线解析之前先查下载任务表 ——
    //     放在 MusicPlayer 层（而不是页面层）是为了所有入口统一生效；
    //   · 听后缓存命中与「已下载」同级：重播免解析、不耗流量、离线可用，
    //     命中同时刷新 mtime（LRU 访问时间）。
    const localPath: string = track.localFilePath ?? '';
    let localPathToTry: string = localPath;
    let fromListenCache: boolean = false;
    if (localPathToTry.length === 0) {
      // 查不到（未下载 / 载入未完成）返回空串，继续看听后缓存，都无则照走在线流
      const downloadedPath: string = DownloadManager.getInstance().completedLocalPath(track.id);
      if (downloadedPath.length > 0) {
        localPathToTry = downloadedPath;
      }
    }
    if (localPathToTry.length === 0) {
      const listenCachedPath: string = cachedListenPath(track.id);
      if (listenCachedPath.length > 0) {
        touchListenCache(track.id);
        localPathToTry = listenCachedPath;
        fromListenCache = true;
      }
    }
    // 投播中绕过本地优先链：本地文件跨设备不可访问，远端需要在线直链；
    // 不投播时行为不变（本地优先照旧）
    if (localPathToTry.length > 0 && !this.casting) {
      const trackToPlay: Track = localPathToTry === localPath ? track : this.withLocalPath(track, localPathToTry);
      const outcome: LocalPlayOutcome = await this.loadLocalFile(trackToPlay, localPathToTry, autoplay, startAt, token);
      if (token !== this.loadToken) {
        // 本地加载期间被更新的点歌取代：静默作废，状态由获胜方接管
        return;
      }
      if (outcome !== 'badFile') {
        // played=已本地播出 / superseded=被取代（token 已在上面拦住）/ failed=已收尾
        return;
      }
      // ── badFile：本地文件不可播（被外部删除 / 损坏），回退判定 ──
      // 删除与损坏分流：access 探测文件是否还在。badFile 是失败路径，
      // 一次探测开销可忽略，不进切歌热路径。
      let fileMissing: boolean = true;
      try {
        fileMissing = !(await fs.access(localPathToTry));
      } catch (e) {
        // access 抛错按「文件不在」处理（与下载页丢失检测同口径）
      }
      if (fileMissing && !fromListenCache) {
        // COMPLETED 下载记录清理（内存 + 落库）：completedLocalPath 从此不再
        // 命中坏路径（这首歌以后直接走在线），歌单「已下载」徽标同步消失；
        // 记录转 ERROR 保留在下载页，可走既有「失败重试」。fire-and-forget：
        // 清理失败不影响本次回退在线。
        DownloadManager.getInstance().markFileMissing(track.id, localPathToTry).catch((e: Error): void => {
          plogWarn(`mark download file missing failed: ${e.message}`);
        });
      }
      if (AppPreferences.getSettings().wifiOnlyPlay && !isUnmeteredNetwork()) {
        // 「仅 WiFi 播放」+ 蜂窝网：回退在线 = 偷跑流量，违背用户省流意图，
        // 保留原硬失败口径（提示重下 + 回滚收口）
        this.notifyHint(fileMissing ? '下载文件已被删除，请重新下载' : '本地文件无法播放，请重新下载');
        this.recoverAfterLoadFailure(track, seqBeforeLoad);
        return;
      }
      plogWarn(`local file unplayable, falling back to online: ${track.id} (${localPathToTry})`);
      this.notifyHint(fileMissing ? '下载文件已被删除，已切换为在线播放' : '本地文件已损坏，已切换为在线播放');
      if (fromListenCache) {
        // 听后缓存坏文件顺手清理：内部缓存无用户态，删掉后这首不再反复撞坏文件
        removeListenCacheFile(track.id).catch((e: Error): void => {
          plogWarn(`remove bad listen cache failed: ${e.message}`);
        });
      }
      // 恢复在线加载准备态（switchSourceLocal 的 quiet failLoad 已清），
      // 不 return —— 自然落入下方在线解析代码继续播
      this.isPreparing = true;
      this.setStore(STORE_LOADING_AUDIO, true);
    }
    // 「音源是否已经交给播放器」。只有它为 false 时，下面的 catch 才认为
    // 这次点歌真的失败了；否则说明音频这一侧已经有着落，catch 到的异常
    // 只是收尾环节的岔子，绝不能据此回滚界面并弹「加载失败」。
    let attached: boolean = false;
    try {
      // ── 直播分支（isLive）：音源是直播间实时流（HLS m3u8 / FLV），不走
      // extractAudioFromVideo 的 bvid 点播解析（直播没有 bvid），更不进
      // sourceCache —— 直播地址几分钟就过期，缓存即过期。audioUrl 为空 =
      // 队列快照 / 最近播放恢复的旧直播条目，按 roomId 重新取流。──
      let updated: Track = track;
      if (track.isLive === true) {
        if (track.audioUrl.length === 0) {
          const liveUrls: LiveStreamUrls = await fetchLiveStreamUrls(track.roomId ?? 0);
          if (token !== this.loadToken) {
            return;
          }
          updated = this.buildLiveTrack(track, liveUrls);
        }
      } else if (track.isAudioArea === true) {
        // ── 音频区分支（isAudioArea）：音源是音乐中心外独立音频投稿的
        // m4a/flac 直链（music-service-c/web/url 下发，约 3 小时时效），
        // 不走 extractAudioFromVideo 的 bvid 点播解析（音频区没有 bvid），
        // 更不进 sourceCache —— 直链时效短，缓存即过期。audioUrl 为空 =
        // 深链/队列快照刚构建的音频区条目，按 auId 实时取流。──
        if (track.audioUrl.length === 0) {
          const auUrls: AudioAreaPlayUrls = await fetchAudioAreaPlayUrls(track.auId ?? '');
          if (token !== this.loadToken) {
            return;
          }
          updated = this.buildAudioAreaTrack(track, auUrls);
        }
      } else {
        // ⚠️ 播放音质跟随用户设置（AppSettings.playQuality）：
        // 标准档用户会真的听到 64k（这是他选的）。
        // 服务端没有该档时仍按 audioQualityCandidates 的预定义顺序降级，绝不会失败。
        // `sourceCache` 的 cacheKey 含 preferredQuality（见 BilibiliApi
        // extractAudioFromVideo），改设置后缓存自然分裂，无需手动清缓存。
        const source = await extractAudioFromVideo(track.bvid || track.id, {
          aid: track.aid,
          cid: track.cid
        }, this.currentPlayQualityId());
        if (token !== this.loadToken) {
          return;
        }
        updated = this.mergeTrack(track, source);
      }
      this.setStore(STORE_CURRENT_TRACK, updated);
      // 会话元数据轻字段（标题/歌手/时长）即时上报：纯 IPC 不抢音频首包带宽，
      // 实况窗随 UI 即时换信息，不再滞后到出声。封面 PixelMap 需网络下载 + 解码，
      // 仍延迟到真正出声（'playing'，见 pendingMetadataTrack 字段注释），保出声快。
      this.pendingMetadataTrack = updated;
      this.updateSessionMetadata(updated);
      if (!autoplay) {
        this.flushPendingMetadata();
      }
      if (startAt > 0) {
        // 续播：必须在 prepared 之后再 seek，否则 seek 会被丢弃，这里先登记待定位
        this.pendingSeekTo = startAt;
        this.pendingAutoPlayAfterSeek = autoplay;
        this.shouldAutoplay = false;
      } else {
        this.pendingSeekTo = -1;
        this.pendingAutoPlayAfterSeek = false;
        this.shouldAutoplay = autoplay;
      }
      attached = await this.switchSource(updated.audioUrl, token);
      if (!attached) {
        if (token !== this.loadToken) {
          // 作废原因是被更新的点歌取代（switchSource 内的 token 校验拦截），
          // 不是真的加载失败：新一次加载正持有全部状态，这里回滚界面必然串台
          return;
        }
        // 换源自身就失败了（空直链 / 播放器建不出来 / createMediaSourceWithUrl 抛错）。
        // 它已经把状态和提示处理过了，这里补一步失败收尾：把界面回滚到真实在播的那首，
        // 避免出现「封面歌名换了、声音还是上一首」的不一致。
        this.recoverAfterLoadFailure(track, seqBeforeLoad);
        return;
      }
      if (token !== this.loadToken) {
        return;
      }
      // ⚠️ 记「最近播放」必须紧贴在这里 —— 音源已挂上、且本次加载没有被新的一次取代，
      // 从这一刻起这一首就算「听过了」。放到收尾的最后一步会出事：收尾里任何一次
      // setStore / 会话落盘抛异常，都会被整段跳过，症状正是
      // 「歌照常播放，但最近播放里永远没有一项记录」。
      this.recordRecent(updated);
      this.isPreparing = false;
      if (autoplay && startAt <= 0) {
        this.setStore(STORE_IS_PLAYING, true);
      }
      this.setStore(STORE_LOADING_AUDIO, false);
      this.lastPlayableTrack = updated;
      // 投播中：本机换源只为解析直链（prepared 分支已抑制出声），
      // 直链到手推给远端，从意图位置起播
      if (this.casting) {
        this.pushCastItem(startAt > 0 ? Math.round(startAt * 1000) : 0).catch((e: Error): void => {
          console.error(`[Cast] pushCastItem threw: ${e.message}`);
        });
      }
      // 会话落盘只是附带副作用，单独兜底：写不进去也绝不能反过来影响播放。
        // 进度显式传 startAt——此刻 STORE_PROGRESS 还是清零的加载中间态，
      // 按 0 落盘会把磁盘上的续播点覆盖掉（缓冲中退出 / 解析失败即永久从头播）
      try {
        this.savePlayerStateNow(startAt);
      } catch (e) {
        console.error(`persist playback side effects failed: ${JSON.stringify(e)}`);
      }
      // 出声已有着落：悄悄预取下一首的直链，切歌 / 自动续播时直接命中缓存
      this.scheduleNextSourcePrefetch();
    } catch (e) {
      this.isPreparing = false;
      if (token !== this.loadToken) {
        return;
      }
      // ⚠️ 不要用 JSON.stringify(e)：Error 实例的 message / stack 都是不可枚举属性，
      // 序列化出来只有 {}，等于把真正的错误信息丢掉。
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      // 转 plogError 汇聚（hilog 统一 tag + app 内日志页留档）
      plogError(`load audio failed (attached=${attached}): ${detail}`);
      this.setStore(STORE_LOADING_AUDIO, false);
      this.setStore(STORE_IS_PLAYING, false);
      if (!attached && this.isRiskControlError(e)) {
        if (this.healBuvidForRiskControl()) {
          // 升级已发起：自动重试一轮。冷却闸门保证这条递归最多一层 ——
          // 重试仍撞风控时，那次 catch 落在冷却期内，转为下面的常规失败收口。
          this.notifyHint('触发 B 站风控，正在自动恢复，请稍后重试');
          this.loadAndPlay(track, autoplay, startAt).catch((retryErr: Error): void => {
            plogWarn(`risk-control retry threw: ${retryErr.message}`);
          });
          return;
        }
        // 冷却期内：不再叠加自动重试
      }
      if (!attached) {
        // -404：B 站侧查无此稿件（已被删除 / 仅特定用户可见）—— 与「网络抖动
        // 稍后可试」不同文案，避免用户对已失效的稿件反复重试
        const gone: boolean = e instanceof BiliApiError && e.code === -404;
        // 风控拦截（含 buvid 自愈重试后仍失败）时提示分化：引导切换播放线路
        this.recoverAfterLoadFailure(track, seqBeforeLoad, gone,
          !gone && this.isRiskControlError(e));
      } else {
        // 音源已经交给播放器了（这一首其实已经在出声），异常只发生在收尾环节，
        // 对播放没有任何影响。此时**既不回滚界面、也不弹「加载失败」**
        // —— 否则就会出现「明明在播，却每次点歌都提示加载失败」的误报。
        // 但要**补记一次最近播放**：异常可能发生在 recordRecent 之前，
        // 那条记录就丢了。重复记录无害——
        // addRecentTrack 按 id 去重后置顶，天然幂等。
        this.recordRecent(track);
        console.error(`post-attach failure ignored: ${track.id}`);
      }
    }
  }

  /**
   * 记一条「最近播放」。
   *
   * 双重保险：① 调用点必须在音源挂上之后立刻执行（见 loadAndPlay 内注释）；
   * ② 自身吞掉全部异常 —— 记历史失败绝不能影响播放，也不能让调用方以为加载失败。
   */
  private recordRecent(track: Track): void {
    try {
      LibraryStore.addRecentTrack(track);
      // 新曲目的进度不能被上一首的节流时间戳拦住：紧接着的 startAt 写
      // （savePlayerStateNow(startAt)）与首个 5s 落盘必须立即可写，
      // 否则新歌开头 10s 内划走 = 进度整段丢失。
      // 附带修正：重播一首 lastPosSec=120 的歌（非续播入口，startAt=0），
      // 起播即写 0，kill 在几秒内也不会错误续到旧的 120s 位置
      this.lastRecentProgressAt = 0;
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`record recent track failed: ${detail}`);
    }
  }

  /**
   * 节流记录当前曲目的「上次听到」位置（秒）到最近播放条目
   * （LibraryStore.updateRecentProgress，静默落盘不触发列表刷新）。
   *
   * - isPreparing 且无 override 时跳过：旧音源的 timeUpdate 位置属于上一首，
   *   写进新歌条目就是串数据（同 savePlayerStateNow 的 progressOverride 语义）。
   * - 默认按 RECENT_PROGRESS_THROTTLE_MS 节流；关键事件（暂停 / completed /
   *   release / 退后台 persistPlaybackSnapshotNow / 切歌前 playTrack）传 force 立写。
   * - 节流时间戳只在写入成功（条目命中）时消耗：条目缺失时静默 no-op，
   *   若仍盖章，后续 10s 内的合法写入会被白白拦掉。
   * - 听完（completed）由调用方显式传 0：条目不再显示「上次听到」、下次从头播。
   * - 失败只记日志：位置记忆绝不影响播放。
   */
  private recordRecentProgress(progressOverride?: number, force: boolean = false): void {
    const cur: Track | null = (AppStorage.get(STORE_CURRENT_TRACK) as Track) ?? null;
    if (!cur) {
      return;
    }
    // 直播条目不记「上次听到」位置：实时流的位置没有续播意义，
    // 写入只会让最近播放页出现误导性的「上次听到 x:xx」
    if (cur.isLive === true) {
      return;
    }
    const hasOverride: boolean = progressOverride !== undefined && progressOverride >= 0;
    // 准备新音源期间只有带意图位置（loadStartAt / 续播点）的调用才可信
    if (this.isPreparing && !hasOverride) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.lastRecentProgressAt < RECENT_PROGRESS_THROTTLE_MS) {
      return;
    }
    let pos: number = hasOverride ? (progressOverride as number)
      : (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
    // 片尾限定感知（写侧收口）：位置落在限定点（时长 − 片尾秒数）及之后 =
    // 该曲「有效结尾」已到达，视同听完记 0（与 timeUpdate 触发条件同边界）。
    // 防停播残留：片尾限定触发后播放器停在限定点，退后台 / release / 暂停的
    // 「记当前位置」不再把限定点写回 lastPosSec —— 否则下次从限定点续播，
    // 起播即触发片尾跳过自动切歌，形成这首歌无法播放的死循环。
    // 时长优先用解码后的 lastDuration，回落列表侧 cur.duration，均未知不收口。
    if (pos > 0) {
      const outroGuardSec: number = skipOutroSecOf(cur.id);
      if (outroGuardSec > 0) {
        const guardDur: number = this.lastDuration > 0 ? this.lastDuration
          : (cur.duration > 0 ? cur.duration : 0);
        if (guardDur > 0 && pos >= guardDur - outroGuardSec) {
          pos = 0;
        }
      }
    }
    try {
      const wrote: boolean = LibraryStore.updateRecentProgress(cur.id, pos);
      if (wrote) {
        this.lastRecentProgressAt = now;
      }
    } catch (e) {
      const detail: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`record recent progress failed: ${detail}`);
    }
  }

  /**
   * 音源解析失败后的收尾：把界面回滚到真实在播的那首，并明确告知用户。
   *
   * 为什么必须有这一步：`playTrack` 会**先**把 STORE_CURRENT_TRACK 写成目标曲目再解析音源
   * （为了让界面立刻响应，不等网络）。解析失败时若不回滚，界面就会停在
   * 「封面歌名都换了、声音还是上一首」的不一致状态 —— 用户完全看不出发生了什么。
   * 回滚前要确认界面确实还停在失败的那首：用户可能已经手动切到别的歌，那就不该动。
   */
  private recoverAfterLoadFailure(failed: Track, seqBeforeLoad: number, gone: boolean = false,
    riskControlled: boolean = false): void {
    // 加载失败：挂着的待上报元数据属于失败的那首，留着只会在下次 'playing'
    // 时把错误曲目的封面 / 标题报给系统，必须清掉。
    this.pendingMetadataTrack = null;
    // ⚠️ 最后一道闸门：状态机是 AVPlayer 亲自上报的，比任何标志位都可信 ——
    // 但必须连同重建计数（seqBeforeLoad）一起看。playerState 反映的是**当前
    // 挂着监听的实例**：若本次加载在「重建播放器」之前就失败了（音源解析抛错 /
    // 直链为空），挂着监听的仍是**上一首歌**的实例，playerState 照样是
    // prepared/playing。只看状态机就把回滚跳过，界面会停在「封面已切过去、
    // 声音还是旧歌」的不一致状态，且没有任何提示。
    // seq 门槛保证：只有「本次加载确实重建过播放器」（旧音源绝无可能还在响，
    // 握着的音源属于本次点歌或同 token 的并发重载）时才跳过回滚。
    if (this.playerHoldsSource() && this.playerRebuildSeq !== seqBeforeLoad) {
      console.error(`recover skipped, player already holds a source: ${this.playerState}`);
      return;
    }
    const current: Track | null = (AppStorage.get(STORE_CURRENT_TRACK) as Track) ?? null;
    const stillOnFailed: boolean = current !== null && current.id === failed.id;
    const fallback: Track | null = this.lastPlayableTrack;
    let rolledBack: boolean = false;
    if (stillOnFailed && fallback !== null && fallback.id !== failed.id) {
      this.setStore(STORE_CURRENT_TRACK, fallback);
      this.currentIndex = this.findIndexInDisplay(fallback.id);
      rolledBack = true;
      // 旧歌的播放从未被打断（本次加载没重建过播放器）：切歌瞬间被清零的
      // 时长 / 进度 / 播放态要按旧歌的真实状态还原，否则播放页会显示 0:00、
      // 总时长丢失、播放键状态与声音对不上。
      const restoreDur: number = fallback.duration > 0 ? fallback.duration : this.preLoadDuration;
      if (restoreDur > 0) {
        this.lastDuration = restoreDur;
        this.setStore(STORE_DURATION, restoreDur);
      }
      if (this.preLoadProgress > 0) {
        this.lastProgressBucket = -1;
        this.setStore(STORE_PROGRESS, this.preLoadProgress);
      }
      this.setStore(STORE_IS_PLAYING, this.playerState === 'playing');
      this.updateSessionState();
      // 界面回滚到旧歌后，把回滚曲目的元数据补报给 AVSession：否则实况窗
      // 停留在刚失败的那首，又出现「与 App 不一致」。轻报 / 歌词补报均按曲
      // 去重，重复调用安全；回滚曲刚播过，歌词缓存大概率命中，零网络。
      this.updateSessionMetadata(fallback);
      this.publishSessionLyric(fallback);
    }
    // 文案必须说清「切回了哪首」，否则用户看到界面上的封面歌名跟他刚点的那首
    // 不一样，会以为是「信息加载错了」。
    const title: string = failed.title.length > 0 ? failed.title : '这首歌';
    if (rolledBack && fallback !== null) {
      const back: string = fallback.title.length > 0 ? fallback.title : '上一首';
      this.notifyHint(`「${title}」${gone ? '已在 B 站失效' : '无法播放'}，已切回「${back}」`);
    } else {
      // 这种情况**必须**给提示：解析层失败（view/playurl 抛错、服务端 404、
      // 无音轨）时**没有 AVPlayer 参与**，永远不会有 error 回调 —— 不提示的话
      // 界面停在用户点的那首、loading 圈消失、没有声音、也没有任何说明。
      // 标题已写明是哪一首，重复点它不会更糟。
      plogWarn(`audio unavailable without rollback: ${failed.id}`);
      this.notifyHint(gone
        ? `「${title}」已在 B 站失效（可能已被删除或仅限特定用户）`
        : (riskControlled
          // 风控拦截（-352/-412/-799 / HTTP 412）：「稍后重试」多半还会撞墙，
          // 明确引导切换播放线路（不同线路 / 通道的组合常常能绕开）
          ? `「${title}」取流被 B 站限制，可在「设置 → 播放 → 播放线路」切换线路后重试`
          : `「${title}」暂时无法播放，请稍后重试`));
    }
  }

  private playerHoldsSource(): boolean {
    const s: string = this.playerState;
    return s === 'prepared' || s === 'playing' || s === 'paused' || s === 'completed';
  }

  playTrack(track: Track, startAtSec: number = 0): void {
    // 类型保护（同 loadAndPlay）：本方法是所有播放入口的汇聚点
    //（playNow / playAll / next / prev / 页面点播全走这里），队列元素运行时
    // 可能为 null/undefined（反序列化产物），必须先拦后读 localFilePath
    if (track === null || track === undefined) {
      console.error('playTrack ignored: track is null/undefined');
      return;
    }
    // 「仅 WiFi 播放」：在线音源在蜂窝网络下不启动播放（本地已下载曲目不耗流量，放行）。
    // 探测失败一律放行（isUnmeteredNetwork 的约定：拦错了比放行更伤用户）。
    // 拦截点选在 playTrack：playNow / playAll / 自动切下一首全部经由这里，一处拦截全覆盖。
    const localPath: string = track.localFilePath ?? '';
    if (localPath.length === 0
      && AppPreferences.getSettings().wifiOnlyPlay
      && !isUnmeteredNetwork()) {
      this.notifyHint('已开启「仅 WiFi 播放」，当前为移动网络');
      return;
    }
    // 切歌前强制落盘离场曲目的位置：手动 next/prev/点另一首都不经过
    // paused/completed 事件，旧曲位置只能等 10s 节流，切走即丢最后一拍。
    // isPreparing 期间 STORE_PROGRESS 是上一首的陈旧值、CURRENT_TRACK 已被
    // 在途加载切走，写入会串数据，跳过（该曲目的 startAt 已在其起播时落盘）。
    if (!this.isPreparing) {
      this.recordRecentProgress(undefined, true);
    }
    // 离场曲目留影必须在 CURRENT_TRACK 改写前取：下面的记忆位置续播判定
    // 要拿「点歌前在播的是哪首」做同曲守卫，改写后再取就恒等于新曲了。
    const prevTrack: Track | null = this.currentTrackSnapshot();
    this.shouldAutoplay = true;
    this.setStore(STORE_CURRENT_TRACK, track);
    this.currentIndex = this.findIndexInDisplay(track.id);
    // 必须接住：loadAndPlay 内部的 catch 还要做回滚与提示，那部分若再抛异常，
    // 未处理的 Promise rejection 会让整条切歌链路静默中断，界面毫无反馈
    // startAt 优先级（所有起播路径在此汇聚）：
    //   1. 显式位置 startAtSec（最近播放续播入口传入）；
    //   2. 本曲「上次听到」记忆位置（rememberedStartSec 阈值判定）——
    //      仅点的是他曲时生效：同曲重播（单曲队列手动 next / playAll 首曲
    //      恰为当前曲）保持从头/跳过开头语义，不被记忆位置拦住；
    //   3. 按曲「跳过开头」（IntroSkipStore）/ UP 默认起播规则（replayStartSec）。
    // 显式位置优先，不叠加。
    let startAt: number = startAtSec > 0 ? startAtSec : 0;
    if (track.isLive === true) {
      // 直播没有「续播位置 / 跳过开头」概念：任何记忆位置对实时流都无意义，
      // 一律从最新直播点开始听
      startAt = 0;
    } else {
      if (startAt <= 0 && (prevTrack === null || prevTrack.id !== track.id)) {
        startAt = this.rememberedStartSec(track);
      }
      if (startAt <= 0) {
        startAt = this.replayStartSec(track);
      }
    }
    this.loadAndPlay(track, true, startAt).catch((e: Error): void => {
      console.error(`playTrack failed: ${e.message}`);
    });
  }

  play(): void {
    // 新播放周期开始：作废上一打断周期的续播意图（RESUME 自动续播消费的是
    // 「系统打断那一刻正在播」这一事实，用户手动开播后旧事实不再成立；
    // 也拦掉迟到 / 重复派发的 RESUME 二次拉起）。
    this.wasPlayingBeforeInterrupt = false;
    // 用户手动开播（含通话中主动播放）：作废「因通话暂停」的恢复意图，
    // 挂断后不重复 play（本就在播）。
    this.pausedForCall = false;
    // 「与其他应用同时播放」前置对账（对账点 A）：暂停后长时任务已停
    // （pause 末尾 syncBackgroundTask(false)），系统会以 DEACTIVATED_TIMEOUT
    // 停用会话；这条「继续播放」路径不经过 loadAndPlay，若不在出声前补回
    // MIX 策略，正在播的其他应用必然被打断（锁屏 / 车机 / 线控恢复同走这里）。
    // 开关关 / 记账已对齐时零成本直达 playInternal（不多任何 await 或异步跳）。
    const mix: boolean = AppStorage.get<boolean>(STORE_AUDIO_MIX_ENABLED) ?? false;
    if (mix && this.mixSessionMode !== true) {
      // 会话已被系统停用（或从未激活 / 上次激活失败）：必须先把 MIX 策略打上
      // 再让流出声；激活失败也要能播（playInternal 照常执行，只是不混音）。
      this.ensureMixAudioSession(true)
        .then((): void => {
          this.playInternal();
        })
        .catch((): void => {
          this.playInternal();
        });
      return;
    }
    this.playInternal();
  }

  private playInternal(): void {
    this.shouldAutoplay = true;
    // 首次播放才申请蓝牙权限（审核合规：使用对应功能时才弹窗）
    this.requestBluetoothPermissionOnce();
    // 投播中：远端为播放引擎，播放命令转发远端（本机早已停声）
    if (this.casting && this.castController !== null) {
      console.info('[Cast] forward play');
      this.sendCastCommand('play');
      this.setStore(STORE_IS_PLAYING, true);
      this.updateSessionState();
      this.syncBackgroundTask(true);
      this.savePlayerStateNow();
      return;
    }
    // 正在解析音源 / 重建播放器：此刻 avPlayer 可能为空、也可能正在被释放。
    // 只登记「要播放」的意图即可 —— 新音源进入 prepared 时会读 shouldAutoplay 自动开播。
    if (this.isPreparing) {
      return;
    }
    const s: string = this.playerState;
    // 需要「重新解析音源 + 重建播放器」的几种情形，统一走 loadAndPlay：
    //   idle     —— 冷启动恢复后尚未加载过音源；
    //   error    —— 上一次播放失败，不处理的话播放键会彻底变成死键
    //               （点一下毫无反应，也没有任何提示）；
    //   released —— 播放器实例已被回收（清空队列 / 队列清空后）。
    // 播放器指针为空时同理：不能直接 return，否则同样是死键。
    if (!this.avPlayer || s === 'idle' || s === 'error' || s === 'released') {
      const track: Track | null = this.currentTrackSnapshot();
      if (track) {
        const pos: number = this.pendingResumePosition >= 0 ? this.pendingResumePosition : ((AppStorage.get(STORE_PROGRESS) as number) ?? 0);
        this.pendingResumePosition = -1;
        this.loadAndPlay(track, true, pos).catch((e: Error): void => {
          console.error(`reload and play failed: ${e.message}`);
        });
      }
      return;
    }
    if (s === 'prepared' || s === 'paused' || s === 'completed' || s === 'playing') {
      // 'completed' 状态下直接 play() 会立刻再次触发结束事件（表现为「点了播放没反应」），
      // 需要先回到起点。但若用户刚把进度拖到中间（进度不在末尾），则保留其位置。
      const dur: number = this.knownDuration();
      const pos: number = (AppStorage.get(STORE_PROGRESS) as number) ?? 0;
      if (s === 'completed' && (dur <= 0 || pos >= dur - 1)) {
        // 起点与首次起播同口径：按曲「跳过开头」设置（0 = 从头）。
        // completed 态不能背靠背 seek+play——部分系统版本 seek 未完成就 play 会把
        // seek 丢弃（起点错乱），改走与 handleEnded 单曲循环分支同一套
        // 「挂起等 seekDone 再播」链路（seekDone 处理器补播），
        // seekDone 2.5s 不来则兜底播放（兜底时长与续播分支对齐）。
        const replayTrack: Track | null = this.currentTrackSnapshot();
        const replayStart: number = replayTrack !== null ? this.replayStartSec(replayTrack) : 0;
        const player: media.AVPlayer | null = this.avPlayer;
        if (player) {
          this.seeking = true;
          this.seekStartedAt = Date.now();
          this.playAfterSeekPending = true;
          if (this.playAfterSeekTimer !== -1) {
            clearTimeout(this.playAfterSeekTimer);
          }
          this.playAfterSeekTimer = setTimeout((): void => {
            this.playAfterSeekTimer = -1;
            if (this.playAfterSeekPending && player === this.avPlayer) {
              this.playAfterSeekPending = false;
              this.seeking = false;
              this.lastProgressBucket = -1;
              player.play().catch((e: BusinessError): void => {
                console.error(`replay after seek (fallback timer) failed: ${e.code} ${e.message}`);
              });
            }
          }, 2500);
          try {
            player.seek(replayStart * 1000);
          } catch (e) {
            console.error(`replay seek threw: ${JSON.stringify(e)}`);
            // seek 没发出去：撤掉挂起与兜底，回退成直接重播（宁可起点存疑也不能卡在无声）
            this.seeking = false;
            this.playAfterSeekPending = false;
            if (this.playAfterSeekTimer !== -1) {
              clearTimeout(this.playAfterSeekTimer);
              this.playAfterSeekTimer = -1;
            }
            player.play().catch((e2: BusinessError): void => {
              console.error(`replay fallback play failed: ${e2.code} ${e2.message}`);
            });
          }
        }
        // 进度镜像与 seek 起点一致：进度条/时间显示不从跳过点跳回 0
        this.lastProgressBucket = Math.floor((replayStart * 1000) / PROGRESS_PUSH_INTERVAL_MS);
        this.setStore(STORE_PROGRESS, replayStart);
      } else {
        // 淡入淡出开启：恢复播放从无声平滑爬起。两条路径：
        // · 常规暂停恢复（paused → play）：归零武装，'playing' 状态事件起斜坡；
        // · 暂停淡出途中反悔（state 仍 playing，'playing' 事件不会再派发）：
        //   掐掉淡出，从当前音量（lastEngineVolume）直接回爬。
        const resumePlayer: media.AVPlayer | null = this.avPlayer;
        const resumeFadeMs: number = this.crossFadeMs();
        if (resumePlayer !== null && resumeFadeMs > 0 && !this.casting) {
          if (this.fadeOutTimer !== -1 && this.fadeOutPlayer === resumePlayer) {
            this.clearFadeOut();
            this.runFadeInRamp(resumePlayer, resumeFadeMs);
          } else if (s === 'paused') {
            this.armFadeIn(resumePlayer, resumeFadeMs);
          }
        }
        try {
          // play() 返回 Promise，拒绝必须接住，否则未处理的 rejection 会让
          // 「点了播放但没出声」这件事完全不可见
          this.avPlayer.play().catch((e: BusinessError): void => {
            console.error(`avPlayer.play failed: ${e.code} ${e.message}`);
          });
        } catch (e) {
          console.error(`avPlayer.play threw: ${JSON.stringify(e)}`);
        }
      }
    }
    this.setStore(STORE_IS_PLAYING, true);
    this.updateSessionState();
    this.syncBackgroundTask(true);
    this.savePlayerStateNow();
  }

  pause(fade: boolean = false): void {
    // 用户主动暂停（锁屏媒体卡片 / 迷你条 / 播放页 / 耳机线控…全走这里）：
    // 作废「打断前在播放」的自动续播意图 —— 否则上一个打断周期残留的意图
    // 会在下一次焦点归还（如微信消息提示音结束）时把已暂停的音乐错误拉起。
    this.wasPlayingBeforeInterrupt = false;
    // 同时作废「因通话暂停」的恢复意图：用户在通话中主动按了暂停，
    // 挂断后不再自动拉起（尊重用户的明确操作）。通话暂停流程本身
    // （startCallStateWatch）是先 pause() 后置标志，不会被这里误清。
    if (this.pausedForCall) {
      this.pausedForCall = false;
    }
    // 投播中：暂停命令转发远端（本机实例早已停声）
    if (this.casting && this.castController !== null) {
      console.info('[Cast] forward pause');
      this.shouldAutoplay = false;
      this.sendCastCommand('pause');
      this.setStore(STORE_IS_PLAYING, false);
      this.updateSessionState();
      this.syncBackgroundTask(false);
      this.savePlayerStateNow();
      return;
    }
    this.shouldAutoplay = false;
    // 准备中：播放器可能在释放/重建，直接操作有空指针风险。
    // 把播放意图置 false 就够了 —— 音源就绪后 prepared 分支不会再自动播放。
    if (this.isPreparing) {
      this.setStore(STORE_IS_PLAYING, false);
      this.updateSessionState();
      this.syncBackgroundTask(false);
      // 缓冲中暂停同样要落盘——否则「刚点播放又反悔，随后退出」
      // 时磁盘上还是旧快照。进度用 loadStartAt 意图位置（STORE_PROGRESS 此时是清零的中间态）。
      // 同时取消「seek 后自动播放」意图：不取消的话 prepared 分支仍会出声，
      // 表现为「缓冲中按了暂停，缓冲完却自己唱起来」。
      this.pendingAutoPlayAfterSeek = false;
      this.savePlayerStateNow(this.loadStartAt);
      return;
    }
    // 续播定位窗口（prepared → seek → 挂起等 seekDone 补播）内暂停：
    // 必须取消挂起的 play 与 2.5s 兜底定时器（对齐 error 处理器的清理），
    // 否则暂停后 seekDone 一到仍会自动唱起来（「点了暂停却又自己播」）。
    this.playAfterSeekPending = false;
    if (this.playAfterSeekTimer !== -1) {
      clearTimeout(this.playAfterSeekTimer);
      this.playAfterSeekTimer = -1;
    }
    if (this.avPlayer) {
      const s: string = this.playerState;
      // pause() 仅在 playing 态合法（AVPlayer 状态机约束）；prepared/paused/
      // completed 态播放器本就不出声，硬调只会报 5400102
      // 「Pause operation only supports playing」刷脏报错记录。
      // 挂起 play 已在上面取消，这些态下不存在残留出声路径。
      if (s === 'playing') {
        // 淡入淡出档位开启且为用户操作（fade=true）：先斜坡淡到 0 再真正落停。
        // 状态簿记（IS_PLAYING / 会话 / 后台任务 / 落盘）保持即时，停声延后 ≤ 档位时长。
        // 系统打断（fade=false，来电 / 蓝牙断开 / 清空队列）：掐掉在途淡出立即停。
        const fadeMs: number = fade ? this.crossFadeMs() : 0;
        if (fadeMs > 0) {
          // 同实例淡出已在途（快速连按）：目标一致（淡到 0 落停），不重启斜坡
          if (!(this.fadeOutTimer !== -1 && this.fadeOutPlayer === this.avPlayer)) {
            this.startFadeOutRamp(this.avPlayer, fadeMs);
          }
        } else {
          this.clearFadeOut();
          try {
            this.avPlayer.pause().catch((e: BusinessError): void => {
              console.error(`avPlayer.pause failed: ${e.code} ${e.message}`);
            });
          } catch (e) {
            console.error(`avPlayer.pause threw: ${JSON.stringify(e)}`);
          }
        }
      }
    }
    this.setStore(STORE_IS_PLAYING, false);
    this.updateSessionState();
    this.syncBackgroundTask(false);
    this.savePlayerStateNow();
  }

  togglePlay(): void {
    const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
    if (playing) {
      this.pause(true);
    } else {
      this.play();
    }
  }

  /**
   * 列表条目点击的统一入口：点的是**当前曲目** → 切换播放/暂停
   * （播放中再点同一行 = 暂停，暂停中再点 = 续播）；否则从头播放该曲。
   */
  playOrToggle(track: Track): void {
    const cur: Track | null = this.currentTrackSnapshot();
    if (cur && cur.id === track.id) {
      this.togglePlay();
      return;
    }
    this.playNow(track);
  }

  /**
   * 最近播放页点击单条的入口：
   * 点的是**当前曲目** → 切换播放/暂停（与 playOrToggle 一致）；
   * 否则按条目记录的上次播放位置续播（阈值判定收敛在 rememberedStartSec，
   * 与 playTrack 切歌续播 / RecentPage「上次听到」显示三端共用一份）。
   * 「播放全部」不经过这里（首曲若有记忆位置，由 playTrack 的判定接管续播）。
   * 续播定位复用 loadAndPlay 的 startAt → pendingSeekTo 机制（prepared 后 seek）。
   */
  playRecentFromHistory(track: Track): void {
    const cur: Track | null = this.currentTrackSnapshot();
    if (cur && cur.id === track.id) {
      this.togglePlay();
      return;
    }
    this.playNow(track, this.rememberedStartSec(track));
  }

  /**
   * 本曲「上次听到」记忆位置（秒），不满足续播阈值返回 0：
   * 位置 ≥ RESUME_MIN_SEC 视为听过、距结尾 ≥ RESUME_TAIL_SEC 视为没听完
   *（与 RecentPage「上次听到 x:xx」显示判定完全一致 —— 阈值常量共享，
   * 判定必须各端一致，否则出现「显示了提示却从头播」的错位）。
   * 数据源：LibraryStore 最近播放条目的 lastPosSec（10s 节流 + 暂停 / 切歌 /
   * 退后台强制落盘，见 recordRecentProgress），条目过期（7 天窗口）/ 移除 /
   * 清空即自然失忆，零额外清理逻辑。
   */
  private rememberedStartSec(track: Track): number {
    // 「续播」总开关（设置 → 播放，默认开）：关闭后切歌 / 新播放一律不取
    // 「上次听到」记忆位置，从头起播 —— playTrack 自然落到 replayStartSec，
    // 「限定播放进度·跳过片头」不受影响仍生效。记录侧不受影响：位置照常记，
    // 重新打开开关续播立即恢复。所有消费方（playTrack 切歌点播 /
    // playRecentFromHistory 最近播放续播入口）都经本方法取位置，单点封禁全覆盖。
    if (!AppPreferences.getSettings().resumeFromProgress) {
      return 0;
    }
    const posSec: number = LibraryStore.getRecentProgressSec(track.id);
    const dur: number = track.duration > 0 ? track.duration : 0;
    // 片尾限定感知（读侧兜底）：限定点（时长 − 片尾秒数）即该曲「有效结尾」，
    // 落在限定点及之后的位置（停播残留 / 旧脏数据）一律视为听完 → 不续播，
    // 否则从限定点起播即触发片尾跳过自动切歌（无法播放的死循环）。
    // outroSec = 0 时退化为既有 RESUME_TAIL_SEC 保护，无限定歌曲零影响。
    const tailGuardSec: number = Math.max(RESUME_TAIL_SEC, skipOutroSecOf(track.id));
    if (posSec >= RESUME_MIN_SEC && (dur <= 0 || posSec <= dur - tailGuardSec)) {
      return posSec;
    }
    return 0;
  }

  /**
   * 起播秒数（所有起播路径在此汇聚）：
   *   优先级 1 —— 按曲「限定播放进度」片头跳过（播放页设置，IntroSkipStore 持久化，重启不丢）；
   *   优先级 2 —— 按 UP 默认起播规则（Constants.UP_DEFAULT_START_RULES，
   *               upMid 精确匹配为主键，upMid 为空时用 UP 名兜底）。
   * （更上游的优先级见 playTrack：显式续播位置 > 上次听到记忆位置 > 本方法。）
   * 短歌保护：时长已知且起播量距时长不足 RESUME_TAIL_SEC 时不起播跳转
   * （否则一开场就撞结尾、立刻触发自动切歌）；时长未知（=0）信任规则值。
   */
  private replayStartSec(track: Track): number {
    const skip: number = skipIntroSecOf(track.id);
    if (skip > 0) {
      const dur: number = track.duration > 0 ? track.duration : 0;
      if (dur > 0 && skip >= dur - RESUME_TAIL_SEC) {
        return 0;
      }
      return skip;
    }
    const upStart: number = MusicPlayer.upDefaultStartSec(track);
    if (upStart > 0) {
      const dur: number = track.duration > 0 ? track.duration : 0;
      if (dur > 0 && upStart >= dur - RESUME_TAIL_SEC) {
        return 0;
      }
      return upStart;
    }
    return 0;
  }

  /**
   * 按 UP 默认起播秒数（Constants.UP_DEFAULT_START_RULES 查表）：
   * upMid 命中（B 站用户 id 精确匹配）即返回；upMid 为空的存量曲目
   * （音乐中心 / 已下载 slimTrack）用 UP 名兜底命中。无规则返回 0。
   */
  private static upDefaultStartSec(track: Track): number {
    for (let i = 0; i < UP_DEFAULT_START_RULES.length; i++) {
      const rule: UpStartRule = UP_DEFAULT_START_RULES[i];
      if (track.upMid === rule.upMid
        || (track.upMid.length === 0 && track.artist === rule.upName)) {
        return rule.startSec;
      }
    }
    return 0;
  }

  private knownDuration(): number {
    if (this.lastDuration > 0) {
      return this.lastDuration;
    }
    return (AppStorage.get(STORE_DURATION) as number) ?? 0;
  }

  /**
   * 跳转到指定秒数。
   * - 目标值按已知时长裁剪，避免拖到末尾后 AVPlayer 直接判定播放结束；
   * - 同步重置进度分桶游标，否则 seek 后的第一条 timeUpdate 可能因落在同一桶被丢弃，
   *   界面进度会「停在旧位置不动」。
   */
  seek(seconds: number): void {
    const dur: number = this.knownDuration();
    let target: number = seconds;
    if (!(target >= 0)) {
      target = 0;
    }
    if (dur > 0 && target > dur) {
      target = dur;
    }
    if (this.casting && this.castController !== null) {
      // 投播中：seek 转发远端（毫秒）；本机实例不在出声，无需本地 seek。
      // 回显统一走远端 seekDone 镜像，这里不抢写进度，避免与远端真实位置跳变
      console.info(`[Cast] forward seek: ${target}s`);
      this.sendCastCommand('seek', Math.round(target * 1000));
    } else if (this.avPlayer) {
      const s: string = this.playerState;
      if (s === 'prepared' || s === 'playing' || s === 'paused' || s === 'completed') {
        // 标记 seeking：seek 异步生效前 timeUpdate 仍按旧位置回调，
        // 抑制其回传防止滑块被拽回（配合 seekDone 解除抑制）。
        this.seeking = true;
        this.seekStartedAt = Date.now();
        try {
          // 注意：本机 SDK 的 `AVPlayer.seek(timeMs, mode?)` 返回 void（不是 Promise），
          // 所以只能用 try/catch 拦同步异常，异步结果靠 seekDone / error 事件体现。
          this.avPlayer.seek(target * 1000);
        } catch (e) {
          this.seeking = false;
          this.lastProgressBucket = -1;
          console.error(`avPlayer.seek failed: ${JSON.stringify(e)}`);
        }
      } else {
        // 状态机里没有可 seek 的状态：留一条日志，否则问题会完全不可见
        console.error(`seek skipped, unexpected playerState: ${s}`);
        // 不可 seek 的状态（error 等）——登记续播定位，
        // 播放键走重载分支时从新位置开始。准备中除外：新音源有自己的 pendingSeekTo
        if (!this.isPreparing) {
          this.pendingResumePosition = target > 0 ? target : -1;
        }
      }
    } else if (!this.isPreparing) {
      // 播放器未加载（冷启动恢复后的暂停态）——只写 STORE_PROGRESS
      // 的话，play() 的续播分支会优先消费旧的 pendingResumePosition（restoreState 登记的），
      // 拖动被静默回退到旧位置。必须同步登记，点播放才会从新位置开始。
      this.pendingResumePosition = target > 0 ? target : -1;
    }
    // 章节（分段）：跳转后立即按目标位置判章（暂停态 / 投播中不会有本地 timeUpdate 补判）
    this.lastPositionSec = target;
    this.recomputeChapterIndex(target);
    if (this.casting && this.castController !== null) {
      // 投播中 seek：远端 seekDone 会镜像真实位置，这里跳过本地回显写入
      return;
    }
    this.lastProgressBucket = Math.floor((target * 1000) / PROGRESS_PUSH_INTERVAL_MS);
    this.setStore(STORE_PROGRESS, target);
    this.updateSessionState();
    // 跳转高频（拖动进度条时连续触发），落盘加 2s 粗节流，避免反复写 Preferences
    const nowSeek: number = Date.now();
    if (nowSeek - this.lastStatePersistAt >= 2000) {
      this.lastStatePersistAt = nowSeek;
      this.savePlayerStateNow();
    }
  }

  next(): void {
    const dq: Track[] = this.displayQueue();
    if (dq.length === 0) {
      return;
    }
    const idx: number = this.currentIndex + 1 >= dq.length ? 0 : this.currentIndex + 1;
    this.currentIndex = idx;
    this.shouldAutoplay = true;
    this.playTrack(dq[idx]);
  }

  prev(): void {
    const dq: Track[] = this.displayQueue();
    if (dq.length === 0) {
      return;
    }
    const idx: number = this.currentIndex - 1 < 0 ? dq.length - 1 : this.currentIndex - 1;
    this.currentIndex = idx;
    this.shouldAutoplay = true;
    this.playTrack(dq[idx]);
  }

  private findIndexInDisplay(id: string): number {
    const dq: Track[] = this.displayQueue();
    for (let i = 0; i < dq.length; i++) {
      if (dq[i].id === id) {
        return i;
      }
    }
    return 0;
  }

  setQueue(tracks: Track[]): void {
    this.queue = tracks.slice();
    this.shuffledQueue = this.shuffle(tracks);
    this.syncQueue();
    this.markQueueDirty();
    this.savePlayerStateNow();
  }

  playAll(tracks: Track[]): void {
    if (tracks.length === 0) {
      return;
    }
    this.setQueue(tracks);
    this.currentIndex = 0;
    this.playTrack(tracks[0]);
    this.savePlayerStateNow();
  }

  playNow(track: Track, startAtSec: number = 0): void {
    // 点播曲已在当前队列（典型：歌单播放中手点另一首）：保持队列顺序不动，
    // 只由 playTrack 把播放游标（currentIndex）对准该曲位置——播完后 next()
    // 从它的下一首继续。旧实现无条件把点播曲挪到队首并置游标 0，队列顺序被
    // 打乱，第十首播完回到第二首（上次点播被挪到队首的曲）就是这么来的。
    // 队列外的点播（搜索结果 / 首页推荐等）：正在播歌时插到当前播放曲的
    // 下一首位置（队列弹层里紧跟当前曲，原有顺序不被顶到队首），没有在播
    // 的曲时才落到队首。
    const inQueue: boolean = this.queue.some((t: Track): boolean => t.id === track.id);
    if (!inQueue) {
      const filtered: Track[] = this.queue.filter((t: Track): boolean => t.id !== track.id);
      const curId: string = this.currentTrackSnapshot()?.id ?? '';
      let at: number = curId.length > 0 ? filtered.findIndex((t: Track): boolean => t.id === curId) : -1;
      if (at < 0 && this.currentIndex >= 0 && this.currentIndex < filtered.length) {
        at = this.currentIndex;
      }
      const insertAt: number = at >= 0 ? Math.min(at + 1, filtered.length) : 0;
      this.queue = [...filtered.slice(0, insertAt), track, ...filtered.slice(insertAt)];
      this.shuffledQueue = this.shuffle(this.queue);
      this.syncQueue();
      this.markQueueDirty();
    }
    this.playTrack(track, startAtSec);
    this.savePlayerStateNow();
    // B 站的音乐「合集」是同一视频的多个分 P，每个分 P 一首歌。
    // 只按 bvid 解析音频的话永远停在第一个分 P，所以顺带把整张合集铺进队列。
    // ⚠️ 必须延后执行：它内部要再发一次 view 请求，与音源解析（view + playurl）
    // 同一刻发出会互相挤占连接，首包被拒就是「点了歌提示无法播放」的成因之一。
    setTimeout((): void => {
      this.expandMultiParts(track).catch((e: Error): void => {
        console.error(`expandMultiParts failed: ${e.message}`);
      });
    }, EXPAND_PARTS_DELAY_MS);
  }

  /**
   * 轻提示（后台任务拿不到 UIContext，经 common/ToastChannel 走全局 AppToast）。
   * toast 与「日志记录」页留痕统一在 notifyPlaybackHint —— 多副本手抄会漂移，
   * 见 ToastChannel.ts。
   */
  private notifyHint(message: string): void {
    notifyPlaybackHint(message);
  }

  /**
   * 累计听歌时长。
   *
   * timeUpdate 只在出声期间回调（约 100ms 一次），每次按真实时间差累加；
   * 单次增量超过 LISTEN_TICK_MAX_GAP_MS 的部分截断丢弃，挂起/恢复的空洞不虚计，
   * 后台被拉稀的回调也能按上限持续累计。
   * 攒满 LISTEN_FLUSH_SECONDS 落盘一次，其余在暂停/播完/切歌/出错/退出时补写。
   */
  private accumulateListenTime(): void {
    const now: number = Date.now();
    if (this.lastListenTickAt > 0) {
      const deltaMs: number = Math.min(now - this.lastListenTickAt, LISTEN_TICK_MAX_GAP_MS);
      if (deltaMs > 0) {
        this.listenAccumSeconds += deltaMs / 1000;
        this.accumulateDiarySession(now, deltaMs);
      }
    }
    this.lastListenTickAt = now;
    if (this.listenAccumSeconds >= LISTEN_FLUSH_SECONDS) {
      this.flushListenTime();
    }
  }

  /**
   * 结束当前计时段：补上最后一拍的真实增量后复位游标，并把整数部分立即落盘。
   * 「不是正常停止」的路径（暂停 / 播完 / 出错 / 切歌 / 进程退出）都从这里收尾，
   * 避免攒在内存里的余量随进程被杀一起丢掉。
   */
  private finalizeListenSegment(): void {
    const now: number = Date.now();
    if (this.lastListenTickAt > 0) {
      const deltaMs: number = Math.min(now - this.lastListenTickAt, LISTEN_TICK_MAX_GAP_MS);
      if (deltaMs > 0) {
        this.listenAccumSeconds += deltaMs / 1000;
        this.accumulateDiarySession(now, deltaMs);
      }
    }
    this.lastListenTickAt = -1;
    this.flushListenTime();
    // 所有结算点（暂停/播完/片尾限定/出错/切歌/退出）都汇聚到这里，
    // 听歌日记的会话随听歌时长一并收口，无需在各分支重复埋点
    this.closeDiarySession();
  }

  /**
   * 听歌日记：累计当前播放会话的有效收听毫秒。
   * 会话首拍顺带快照曲目与起始时间 —— 快照只取一次，切歌准备期
   * （旧音源仍在出声、STORE_CURRENT_TRACK 已换新）不会把整段听量
   * 归属到还没出声的新歌上。
   */
  private accumulateDiarySession(now: number, deltaMs: number): void {
    if (this.diarySessionStartAt === -1) {
      this.diarySessionStartAt = now - deltaMs;
      this.diarySessionTrack = this.currentTrackSnapshot();
    }
    this.diarySessionMs += deltaMs;
  }

  /**
   * 听歌日记：结算并落库当前播放会话（PlaySessionStore 追加写）。
   * 不足 1s 的会话由 appendSession 内部丢弃；落库失败在 store 内部
   * 只记日志，绝不影响播放主链路。
   */
  private closeDiarySession(): void {
    const track: Track | null = this.diarySessionTrack;
    if (this.diarySessionStartAt > 0 && this.diarySessionMs > 0 && track !== null) {
      appendSession({
        trackId: track.id,
        title: track.title,
        artist: track.artist,
        upMid: track.upMid,
        coverUrl: track.coverUrl,
        bvid: track.bvid,
        durationMs: Math.round(track.duration * 1000),
        startedAt: this.diarySessionStartAt,
        ms: Math.round(this.diarySessionMs),
        completed: this.diarySessionCompleted
      });
    }
    this.diarySessionStartAt = -1;
    this.diarySessionMs = 0;
    this.diarySessionTrack = null;
    this.diarySessionCompleted = false;
  }

  /** 把会话内累计的听歌秒数（整数部分）落盘，失败只留日志不影响播放 */
  private flushListenTime(): void {
    const add: number = Math.floor(this.listenAccumSeconds);
    if (add < 1) {
      return;
    }
    this.listenAccumSeconds -= add;
    AppPreferences.addListenSeconds(add).catch((e: Error): void => {
      console.error(`save listen seconds failed: ${e.message}`);
    });
  }

  /**
   * 展开多 P 合集并追加到当前曲目之后。
   * 只在首次播放该 bvid 时请求一次 view 接口；单 P 视频直接返回，不产生额外开销。
   */
  private async expandMultiParts(track: Track): Promise<void> {
    const bvid: string = track.bvid ? track.bvid : track.id;
    // 音乐中心用的是音乐 id，不是 bvid，展开没有意义
    if (bvid.length === 0 || bvid.indexOf('BV') !== 0) {
      plogInfo(`[Collection] 跳过展开：非 BV 条目（${bvid.slice(0, 20)}）`);
      return;
    }
    if (this.expandedBvids.has(bvid)) {
      plogInfo(`[Collection] 已展开过，跳过 bvid=${bvid}`);
      return;
    }
    this.expandedBvids.add(bvid);
    try {
      const parts: Track[] = await expandVideoParts(bvid, track);
      if (parts.length <= 1) {
        plogInfo(`[Collection] 单 P 视频，无需展开 bvid=${bvid}`);
        return;
      }
      // 全量交给 insertAfterCurrent：它按 id 对队列去重（见该方法）——
      // base 是合集入口条目时 parts[0] 与当前曲同 id 被去重（等价于旧 slice(1)）；
      // base 是中间分 P（歌单 / 最近播放进来）时 base 自身被去重、P1 不再缺失
      //（旧写法 slice(1) 会把 P1 永远挡在队列外，从中间分 P 播起就永远听不到 P1）。
      const inserted: number = this.insertAfterCurrent(parts);
      this.notifyHint(`已加载合集，共 ${parts.length} 首`);
      // 合集诊断摘要：进 App 内「日志记录」页 —— 播放内核读不到
      // hilog 的用户复现「合集加载不完整」时，靠这条对照「展开总数 vs 实际插入」。
      recordPlaybackLog(PLAYBACK_LOG_INFO,
        `已加载合集「${track.title.slice(0, 30)}」：共 ${parts.length} 首，插入 ${inserted} 首`);
    } catch (e) {
      // 失败时移出缓存，下次播放还可以再试
      this.expandedBvids.delete(bvid);
      const reason: string = e instanceof Error ? e.message : JSON.stringify(e);
      plogError(`[Collection] 合集展开失败 ${bvid}：${reason}`);
    }
  }

  /**
    * 把曲目插到当前曲目之后：按 id 去重，并保持 currentIndex 仍指向正在播放的那首。
    * 随机播放下 shuffledQueue 会重排，必须按当前曲目 id 重新定位，否则「下一首」会跳错。
    *
     * 返回**实际插入条数**（去重后），调用方用它对照展开总数，
     * 暴露「合集加载不完整」的另一根因——队列已有同 id 条目被去重吃掉。
    */
  private insertAfterCurrent(tracks: Track[]): number {
    if (tracks.length === 0) {
      return 0;
    }
    const existing: Set<string> = new Set<string>(this.queue.map((t: Track): string => t.id));
    const fresh: Track[] = tracks.filter((t: Track): boolean => !existing.has(t.id));
    if (fresh.length === 0) {
      plogWarn(`[Collection] 队列插入：输入 ${tracks.length} 条全被去重跳过（队列已有同 id 条目）`);
      return 0;
    }
    const curId: string = this.currentTrackSnapshot()?.id ?? '';
    let at: number = curId.length > 0 ? this.queue.findIndex((t: Track): boolean => t.id === curId) : -1;
    if (at < 0) {
      at = this.currentIndex >= 0 && this.currentIndex < this.queue.length ? this.currentIndex : this.queue.length - 1;
    }
    const insertAt: number = Math.min(at + 1, this.queue.length);
    this.queue = [...this.queue.slice(0, insertAt), ...fresh, ...this.queue.slice(insertAt)];
    this.shuffledQueue = this.shuffle(this.queue);
    this.syncQueue();
    this.markQueueDirty();
    if (curId.length > 0) {
      const dq: Track[] = this.displayQueue();
      const idx: number = dq.findIndex((t: Track): boolean => t.id === curId);
      if (idx >= 0) {
        this.currentIndex = idx;
      }
    }
    const dedupSkipped: number = tracks.length - fresh.length;
    if (dedupSkipped > 0) {
      plogWarn(`[Collection] 队列插入：输入=${tracks.length} 去重跳过=${dedupSkipped} 实际插入=${fresh.length}`);
    } else {
      plogInfo(`[Collection] 队列插入：输入=${tracks.length} 全部插入，队列=${this.queue.length}`);
    }
    return fresh.length;
  }

  addToQueue(track: Track): void {
    const exists: boolean = this.queue.some((t: Track): boolean => t.id === track.id);
    if (!exists) {
      this.queue = [...this.queue, track];
      this.shuffledQueue = this.shuffle(this.queue);
      this.syncQueue();
      this.markQueueDirty();
    }
    if (this.currentIndex < 0 && this.queue.length > 0) {
      this.currentIndex = 0;
      this.setStore(STORE_CURRENT_TRACK, this.queue[0]);
    }
  }

  removeFromQueue(trackId: string): void {
    this.queue = this.queue.filter((t: Track): boolean => t.id !== trackId);
    this.shuffledQueue = this.shuffle(this.queue);
    this.syncQueue();
    this.markQueueDirty();
  }

  /**
   * 播放列表拖拽排序（QueueSheet 的 LazyForEach.onMove 落手回调）：
   * 把队列 from 下标条目移到 to 下标。播放中的曲目不受影响（不触碰播放器，
   * 只动顺序）；currentIndex 按当前曲 id 重对准 —— 顺序模式下 queue 顺序
   * 变化会挪动当前曲下标，不重对准会让 next/prev 走错歌。
   * shuffledQueue 整体重洗（addToQueue / removeFromQueue 同口径：随机模式
   * 下 upcoming 顺序随之变化，非新增行为）；立即落盘（setQueue 同款，
   * 拖动是明确的用户操作，重启后必须保持新顺序）。
   */
  moveQueueItem(from: number, to: number): void {
    if (from < 0 || from >= this.queue.length || to < 0 || to >= this.queue.length || from === to) {
      return;
    }
    const next: Track[] = [...this.queue];
    const moved: Track = next.splice(from, 1)[0];
    next.splice(to, 0, moved);
    this.queue = next;
    this.shuffledQueue = this.shuffle(this.queue);
    this.syncQueue();
    this.markQueueDirty();
    this.savePlayerStateNow();
    // currentIndex 重对准当前曲（insertToQueue 同款模板）：
    // 顺序模式 = queue 新下标；随机模式 = 重洗后 shuffledQueue 新下标。
    const curId: string = this.currentTrackSnapshot()?.id ?? '';
    if (curId.length > 0) {
      const dq: Track[] = this.displayQueue();
      const idx: number = dq.findIndex((t: Track): boolean => t.id === curId);
      if (idx >= 0) {
        this.currentIndex = idx;
      }
    }
  }

  clearQueue(): void {
    // 作废一切在途加载：否则清空后网络解析才回来，会把刚 drop 掉的播放器
    // 重建出来继续放歌（队列已空、STORE_CURRENT_TRACK 已 null，歌却还在响）
    this.loadToken++;
    this.queue = [];
    this.shuffledQueue = [];
    this.currentIndex = -1;
    this.syncQueue();
    this.setStore(STORE_CURRENT_TRACK, null);
    // 章态随队列清空复位：否则残留的上曲章节会继续影响歌词展示
    this.chaptersTrackId = '';
    this.setStore(STORE_CHAPTERS_TRACK_ID, '');
    this.clearChapterState();
    this.pause();
    // 空队列也要落盘：否则磁盘上仍是旧队列，重启后又整队「复活」
    this.markQueueDirty();
    this.savePlayerStateNow();
    // 回收播放器实例而不是原地 reset()：reset 会触发一次旧音源的 error，
    // 而此时 STORE_CURRENT_TRACK 已是 null，error 回调会弹一句莫名其妙的
    // 「音频加载失败」。摘监听后 release 就没有这个副作用。
    this.dropPlayer();
  }

  /**
    * 设置播放模式（顺序 / 列表循环 / 单曲循环 / 单曲停止 / 随机）。
   *
   * 随机播放并入模式枚举，所以这里要同步维护 `isShuffled` 与洗牌队列：
   * 进入随机时重新洗牌并把 currentIndex 重新对准当前曲目，
   * 否则「下一首」会从洗牌队列的第 0 位开始，跳成另一首歌。
   */
  setRepeatMode(mode: RepeatMode): void {
    this.repeatMode = mode;
    const wantShuffle: boolean = mode === RepeatMode.SHUFFLE;
    if (wantShuffle !== this.isShuffled) {
      this.isShuffled = wantShuffle;
      if (wantShuffle) {
        this.shuffledQueue = this.shuffle(this.queue);
      }
      const cur: Track | null = this.currentTrackSnapshot();
      if (cur) {
        this.currentIndex = this.findIndexInDisplay(cur.id);
      }
    }
    this.setStore(STORE_REPEAT_MODE, mode);
    this.setStore(STORE_SHUFFLE, this.isShuffled);
    // 投播中：循环模式 best-effort 转发远端（失败仅日志，本机记账不受影响）
    if (this.casting && this.castController !== null) {
      this.sendCastCommand('setLoopMode', repeatModeToLoopMode(this.repeatMode));
    }
    this.savePlayerStateNow();
    // 播放模式变了：媒体中心/车机卡片的模式图标要联动
    this.updateSessionState();
  }

  /**
   * 设置播放倍速（档位见 PLAYBACK_SPEED_OPTIONS，非法值归 1.0）。
   * persist=false 供设置页关开关时复用运行时归位逻辑——偏好里两个字段由
   * 设置页的 update 一次性写好，这里再写会因 setObject 的 put 未落内存
   * 产生读-改-写覆盖竞态；播放页菜单选档走默认 persist=true 自行持久化。
   */
  setPlaybackSpeed(speed: number, persist: boolean = true): void {
    const normalized: number = PLAYBACK_SPEED_OPTIONS.includes(speed) ? speed : 1.0;
    this.playbackSpeed = normalized;
    this.setStore(STORE_PLAYBACK_SPEED, normalized);
    if (persist) {
      const s: AppSettings = AppPreferences.getSettings();
      s.playbackSpeed = normalized;
      AppPreferences.saveSettings(s).catch((e: Error): void => {
        console.error(`persist playbackSpeed failed: ${e.message}`);
      });
    }
    // setSpeed 只在 prepared/playing/paused/completed 合法；
    // idle/initialized 态先记账，prepared 后由 applySpeedOnPrepared 补上
    if (this.avPlayer && this.playerHoldsSource()) {
      try {
        this.avPlayer.setSpeed(speedToPlaybackSpeed(normalized));
      } catch (e) {
        console.error(`setSpeed failed: ${JSON.stringify(e)}`);
      }
    }
    // 投播中：倍速 best-effort 转发远端（部分协议如 DLNA 不支持，失败仅日志）
    if (this.casting && this.castController !== null) {
      this.sendCastCommand('setSpeed', speedToPlaybackSpeed(normalized));
    }
    // 倍速变了：媒体中心/车机卡片的倍速状态要联动
    this.updateSessionState();
  }

  /**
   * 设置当前曲的「单曲音量」增益（±30dB，归一 1dB 网格，0 = 恢复默认）。
   * 播放页 VolumeChip 滑条实时调用：增益记账（dB 域，与 setLoudnessGain
   * 参数同域无换算）+ 写 TrackVolumeStore（归零删记录）+ 经
   * applyTotalGainToPlayer 对当前 avPlayer 即时生效（与音量均衡归一增益
   * 合成后差量应用，见 totalGainDb）。查不到当前曲时只记账（不入库，
   * 防止脏 id 串曲）。
   */
  setTrackVolumeGain(gainDb: number): void {
    const clamped: number = Math.min(30, Math.max(-30, gainDb));
    const normalized: number = Math.round(clamped);
    this.trackVolumeGainDb = normalized;
    const track: Track | null = this.currentTrackSnapshot();
    if (track !== null) {
      setTrackVolumeRecord(track.id, normalized);
      plogInfo(`track volume gain set: id=${track.id.slice(0, 40)} gain=${normalized}dB`);
    }
    this.applyTotalGainToPlayer();
  }

  /**
   * 把当前合成增益（totalGainDb = 音量均衡归一 + 单曲音量）差量应用到当前
   * AVPlayer 实例。setTrackVolumeGain（滑条实时）与 applyVolumeNormalizeNow
   * （设置页切换「音量均衡」）共用：状态机不可写（idle/initialized 等）时只
   * 记账，交给下一次 prepared 挂点补上；降级通路（gainUnsupported）仅衰减
   * 可用（setVolume 兜底，effectiveVolume 收口）。正常通路走 setLoudnessGain
   * 差量应用（+24dB API 硬上限先钳，与 appliedGainDb 相同则跳过，避免重复
   * 派发制造归因窗口噪音）。
   */
  private applyTotalGainToPlayer(): void {
    const player: media.AVPlayer | null = this.avPlayer;
    if (player === null) {
      return;
    }
    const writableState: boolean = this.playerState === 'prepared' || this.playerState === 'playing'
      || this.playerState === 'paused' || this.playerState === 'completed';
    if (!writableState) {
      return;
    }
    if (this.gainUnsupported) {
      try {
        player.setVolume(this.effectiveVolume());
      } catch (e) {
        console.error(`apply total gain (degraded) failed: ${JSON.stringify(e)}`);
      }
      return;
    }
    if (this.totalGainDb() === this.appliedGainDb) {
      return;
    }
    try {
      const apiDb: number = Math.min(LOUDNESS_GAIN_API_MAX_DB, this.totalGainDb());
      this.gainCallAt = Date.now();
      player.setLoudnessGain(apiDb).catch((e: BusinessError): void => {
        plogWarn(`setLoudnessGain rejected: ${e.code} ${e.message}`);
      });
      this.appliedGainDb = apiDb;
    } catch (e) {
      console.error(`apply total gain failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 设置页切换「音量均衡」时对当前实例立即生效：按新开关值重算当前曲的
   * 归一增益并差量补应用（日志随 computeNormalizeGainDb）；下一首歌起由
   * 换源 prepared 挂点（loadTrackVolume）自然接管。查不到当前曲时只重算
   * 记账（结果 0），不动播放器。
   */
  applyVolumeNormalizeNow(): void {
    const track: Track | null = this.currentTrackSnapshot();
    this.normalizeGainDb = this.computeNormalizeGainDb(track);
    this.applyTotalGainToPlayer();
  }

  /**
   * 设置页切换「与其他应用同时播放」时对当前实例立即生效（best-effort）。
   * AudioSession 并发策略只对**激活后新起**的音频流完全生效：正在出声的这一首
   * 是 best-effort；本 App 每次切歌都重建 AVPlayer，loadAndPlay 开头的
   * ensureMixAudioSession 对账保证下一首歌起必然完全生效。
   */
  setAudioMixEnabled(enabled: boolean): void {
    this.ensureMixAudioSession(enabled).catch((e: Error): void => {
      console.error(`set audio mix enabled failed: ${e.message}`);
    });
  }

  /**
   * 定时停止播放的定时器句柄（-1 = 未开启）。
   *
   * 计时器放在播放内核（单例）而不是设置页：到点要停的是**播放**，
   * 跟着播放器走生命周期更合理，页面重建也不会丢定时。
   */
  private sleepTimer: number = -1;

  /**
   * 设置「定时停止播放」。
   * @param minutes 多少分钟后自动暂停；<= 0 表示取消定时
   */
  setSleepTimer(minutes: number): void {
    this.clearSleepTimer();
    if (minutes <= 0) {
      this.setStore(STORE_SLEEP_TIMER_END, 0);
      this.persistSleepTimerEnd(0);
      this.notifyHint('已取消定时停止');
      return;
    }
    const delayMs: number = minutes * 60 * 1000;
    // 只发布**结束时刻**：剩余时间由设置页现算，内核不必每秒写一次 AppStorage
    const end: number = Date.now() + delayMs;
    this.setStore(STORE_SLEEP_TIMER_END, end);
    // 定时状态同步落盘（AppSettings.sleepTimerEnd）：AppStorage 不跨进程，
    // LockScreenCard 的 chip 文案（Form 扩展进程读偏好）以此为准
    this.persistSleepTimerEnd(end);
    this.sleepTimer = setTimeout((): void => {
      this.sleepTimer = -1;
      this.setStore(STORE_SLEEP_TIMER_END, 0);
      this.persistSleepTimerEnd(0);
      this.pause(true);
      this.notifyHint('定时结束，已停止播放');
    }, delayMs);
    const label: string = (minutes >= 60 && minutes % 60 === 0)
      ? `${minutes / 60} 小时`
      : `${minutes} 分钟`;
    this.notifyHint(`已设置 ${label} 后停止播放`);
  }

  /**
   * 锁屏卡片定时停止 chip 的开关入口：定时活跃 → 取消；未开启 → 按固定
   * 默认档位（LOCK_CARD_SLEEP_MINUTES，30 分钟）开启。
   */
  toggleSleepTimer(): void {
    const end: number = (AppStorage.get(STORE_SLEEP_TIMER_END) as number) ?? 0;
    if (end > Date.now()) {
      this.setSleepTimer(0);
      return;
    }
    this.setSleepTimer(LOCK_CARD_SLEEP_MINUTES);
  }

  /** 定时结束时刻写穿到偏好层（跨进程可见；写失败只记日志不阻断播放链） */
  private persistSleepTimerEnd(end: number): void {
    try {
      AppPreferences.updateSettings((s: AppSettings): void => {
        s.sleepTimerEnd = end;
      });
    } catch (e) {
      console.error(`persist sleepTimerEnd failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 启动时恢复定时停止：进程被杀（划卡）会让 setTimeout 随进程消失，而
   * AppSettings.sleepTimerEnd 已落盘 —— 结束时刻在未来就按剩余时长静默重挂
   * 定时器（同时发布 AppStorage 供 SleepTimerChip / 锁屏卡片恢复显示），
   * 已过期则清掉落盘残留（卡片不会显示一个早已死掉的定时）。
   */
  private restoreSleepTimer(): void {
    const end: number = AppPreferences.getSettings().sleepTimerEnd;
    if (end <= Date.now()) {
      if (end !== 0) {
        this.persistSleepTimerEnd(0);
      }
      return;
    }
    const delayMs: number = end - Date.now();
    this.setStore(STORE_SLEEP_TIMER_END, end);
    this.sleepTimer = setTimeout((): void => {
      this.sleepTimer = -1;
      this.setStore(STORE_SLEEP_TIMER_END, 0);
      this.persistSleepTimerEnd(0);
      this.pause(true);
      this.notifyHint('定时结束，已停止播放');
    }, delayMs);
  }

  private clearSleepTimer(): void {
    if (this.sleepTimer !== -1) {
      clearTimeout(this.sleepTimer);
      this.sleepTimer = -1;
    }
  }

  toggleLike(track: Track): void {
    // 这里只是翻一个布尔位：显式复制一份，不要借道 mergeTrack。
    // mergeTrack 的职责是「把音源解析结果并回来」，用它做这件小事会把列表侧元数据
    // 按音源侧的值重写一遍，反而容易把信息写坏。
    const updated: Track = {
      id: track.id,
      title: track.title,
      artist: track.artist,
      coverUrl: track.coverUrl,
      duration: track.duration,
      videoUrl: track.videoUrl,
      bvid: track.bvid,
      aid: track.aid,
      cid: track.cid,
      upMid: track.upMid ?? '',
      playCount: track.playCount,
      pubdate: track.pubdate,
      playedAt: track.playedAt ?? 0,
      lastPosSec: track.lastPosSec ?? 0,
      isLiked: !track.isLiked,
      likedAt: track.likedAt,
      audioUrl: track.audioUrl,
      audioQuality: track.audioQuality,
      audioBandwidth: track.audioBandwidth,
      audioMimeType: track.audioMimeType
    };
    this.setStore(STORE_CURRENT_TRACK, updated);
    // ⚠️ 同步调用，内部自己 catch 落盘失败（见 LibraryStore.persistFavoriteTracks）：
    // 收藏是单 key，撞 8192 字节上限时会抛错。这里绝不能让它冒成 unhandled rejection ——
    // 症状是「界面已显示收藏（isLiked 已翻 true）、重启后什么都没了」。
    LibraryStore.toggleFavoriteTrack(updated);
    // 收藏态变了：媒体中心/车机卡片的心形图标要联动
    this.updateSessionState();
  }

  private shuffle<T>(arr: T[]): T[] {
    const a: T[] = arr.slice();
    for (let i = a.length - 1; i > 0; i--) {
      const j: number = Math.floor(Math.random() * (i + 1));
      const tmp: T = a[i];
      a[i] = a[j];
      a[j] = tmp;
    }
    return a;
  }

  /**
   * 播放结束（AVPlayer 进入 completed）时的走向。播放模式是唯一判据：
   *   单曲循环 → 回到 0 秒重放当前曲
   *   单曲停止 → 停在本曲末尾，不自动续播
   *   列表循环 → 无条件下一首（末尾回到第一首）
   *   随机播放 → 洗牌队列里下一首（天然无穷）
   *   顺序播放 → 有下一首就继续，到列表末尾就停在本曲
   *
   * 注意：不能再拿 settings.autoPlay 兜底成「永远下一首」，
   * 否则「顺序播放」会退化成「列表循环」，用户永远等不到停止。
   */
  /**
    * 听后缓存触发：曲目自然播完（completed 状态）时
   * 把整首音频入队缓存到 listen_cache。
   *
   * 门控：开关关闭 / 已缓存 / 已下载 / 正在播本地文件（已下载或缓存命中）一律跳过；
   * 单曲循环每轮 completed 都会触发，幂等由 ListenCacheStore 的索引 + 排队去重拦下。
   * 优先传**刚播的直链**（免一次 playurl 解析），过期由缓存链路兜底重解析；
   * 档位沿用当前播放档 —— 缓存下来的就是用户听到的那一版品质。
   */
  private tryCacheListenedTrack(): void {
    try {
      if (!AppPreferences.getSettings().listenCacheEnabled) {
        return;
      }
      const track: Track | null = this.currentTrackSnapshot();
      if (track === null || track.id.length === 0) {
        return;
      }
      // 直播流不做听后缓存：m3u8 是动态播放列表，缓存到手即已过期
      if (track.isLive === true) {
        return;
      }
      // 正在播本地文件（已下载 / 缓存命中）无需再缓存
      if ((track.localFilePath ?? '').length > 0) {
        return;
      }
      // 已下载的曲目走下载目录（completedLocalPath 链路），不占缓存配额
      if (DownloadManager.getInstance().completedLocalPath(track.id).length > 0) {
        return;
      }
      enqueueListenCache(track, track.audioUrl, this.currentPlayQualityId());
    } catch (e) {
      console.error(`tryCacheListenedTrack failed: ${JSON.stringify(e)}`);
    }
  }

  private handleEnded(): void {
    // 直播条目 completed = 流结束（下播 / 断流收口），不是「播完切下一首」：
    // 不推进队列、不单曲循环 —— 停在当前并明确提示（卡顿恢复链
    // recoverLiveStream 已按房间号重取过流，仍走到这里说明流真的结束了）
    const endedLive: Track | null = this.currentTrackSnapshot();
    if (endedLive !== null && endedLive.isLive === true) {
      this.notifyHint('直播已结束');
      this.stopAtCurrent();
      return;
    }
    const dq: Track[] = this.displayQueue();
    if (dq.length === 0) {
      this.stopAtCurrent();
      return;
    }
    if (this.repeatMode === RepeatMode.ONE) {
      // 按曲「限定播放进度」：单曲循环重播起点与首次起播同口径（不把用户跳过的片头放回来）
      const replayTrack: Track | null = this.currentTrackSnapshot();
      const replayStart: number = replayTrack !== null ? this.replayStartSec(replayTrack) : 0;
      const player: media.AVPlayer | null = this.avPlayer;
      if (player) {
        // completed 态不能背靠背 seek(0)+play——
        // 部分系统版本 seek 尚未生效就 play 会与 seek 竞态（play 被丢弃 /
        // 重播起点错乱）。改走与续播同一套「挂起等 seekDone 再播」链路，
        // seekDone 2.5s 不来则兜底播放（兜底时长与续播分支对齐）。
        this.seeking = true;
        this.seekStartedAt = Date.now();
        this.playAfterSeekPending = true;
        if (this.playAfterSeekTimer !== -1) {
          clearTimeout(this.playAfterSeekTimer);
        }
        this.playAfterSeekTimer = setTimeout((): void => {
          this.playAfterSeekTimer = -1;
          if (this.playAfterSeekPending && player === this.avPlayer) {
            this.playAfterSeekPending = false;
            this.seeking = false;
            this.lastProgressBucket = -1;
            player.play().catch((e: BusinessError): void => {
              console.error(`replay after seek (fallback timer) failed: ${e.code} ${e.message}`);
            });
          }
        }, 2500);
        try {
          // 重播起点：按曲「跳过开头」设置（0 = 从头），seek 单位 ms
          player.seek(replayStart * 1000);
        } catch (e) {
          console.error(`replay seek threw: ${JSON.stringify(e)}`);
          // seek 没发出去：撤掉挂起与兜底，回退成直接重播（宁可起点存疑也不能卡在无声）
          this.seeking = false;
          this.playAfterSeekPending = false;
          if (this.playAfterSeekTimer !== -1) {
            clearTimeout(this.playAfterSeekTimer);
            this.playAfterSeekTimer = -1;
          }
          player.play().catch((e2: BusinessError): void => {
            console.error(`replay fallback play failed: ${e2.code} ${e2.message}`);
          });
        }
      }
      // 进度镜像与 seek 起点一致：进度条/时间显示不从跳过点跳回 0
      this.lastProgressBucket = Math.floor((replayStart * 1000) / PROGRESS_PUSH_INTERVAL_MS);
      this.setStore(STORE_PROGRESS, replayStart);
      this.updateSessionState();
      this.syncBackgroundTask(true);
      return;
    }
    // 「自动播放下一首」关闭时，任何模式都停在当前曲（含列表循环，尊重用户的显式设置）
    const autoPlay: boolean = AppPreferences.getSettings().autoPlay;
    if (!autoPlay) {
      this.stopAtCurrent();
      return;
    }
    // 单曲停止：本曲播完即停，不推进队列（也不受「自动播放下一首」影响——
    // 该模式的存在意义就是「播完这首就停」，开了自动续播也拦不住它）
    if (this.repeatMode === RepeatMode.ONE_STOP) {
      this.stopAtCurrent();
      return;
    }
    if (this.repeatMode === RepeatMode.ALL || this.repeatMode === RepeatMode.SHUFFLE) {
      this.next();
      return;
    }
    if (this.currentIndex + 1 < dq.length) {
      this.next();
      return;
    }
    this.stopAtCurrent();
  }

  /**
   * 停在当前曲目末尾（不切歌）。
   * 不得把 STORE_CURRENT_TRACK 换成下一首却不加载音频——
   * 否则界面上歌名变了、实际音轨还是上一首，点播放也放不出来。
   */
  private stopAtCurrent(): void {
    this.shouldAutoplay = false;
    // 「停在当前」必须真正停声：片尾限定触发后本曲仍处 playing 态，
    // 不暂停会越过限定点播完真实片尾，才等来系统 completed。
    // 仅 playing 态 pause（与 pause() 的状态机约束同口径，completed/paused
    // 态本就无声，硬调只会刷 5400102 脏报错）；投播中本机实例早已停声
    // （playerState 非 playing），自然跳过、远端不受影响。
    const player: media.AVPlayer | null = this.avPlayer;
    if (player && this.playerState === 'playing') {
      this.stoppingAtCurrent = true;
      try {
        player.pause().catch((e: BusinessError): void => {
          // pause 被拒：标志撤掉，不留给下一次意外暂停吞掉合法的进度记录
          this.stoppingAtCurrent = false;
          console.error(`pause on stopAtCurrent failed: ${e.code} ${e.message}`);
        });
      } catch (e) {
        this.stoppingAtCurrent = false;
        console.error(`pause on stopAtCurrent threw: ${JSON.stringify(e)}`);
      }
    }
    this.setStore(STORE_IS_PLAYING, false);
    this.updateSessionState();
    this.syncBackgroundTask(false);
  }

  release(): void {
    // 投播收口：进程即将销毁，控制器随会话一起释放（不恢复本机播放）
    this.teardownCast(false);
    // 退出兜底——播放快照落盘。onDestroy / onBackground 都不保证
    // 在划卡杀进程时被调，但能调到时就别丢「播放中直接退出」的最后一拍进度
    //（timeUpdate 落盘有 5s 粗节流窗口）
    this.savePlayerStateNow();
    // 杀进程前最后一拍「上次听到」位置强制落盘（savePlayerStateNow 内是 10s 节流版，
    // 这里 force 立写，保证退出时的位置精确在盘）
    this.recordRecentProgress(undefined, true);
    // 进程即将销毁：把最后一拍的增量和不足落盘阈值的余量一并补写掉
    this.finalizeListenSegment();
    if (this.context) {
      BackgroundPlayback.getInstance().stop(this.context).catch((e: Error): void => {
        console.error(`stop continuousTask on release failed: ${JSON.stringify(e)}`);
      });
    }
    this.isPreparing = false;
    this.pendingMetadataTrack = null;
    // 续播 seek→play 的挂起与兜底定时器一并清掉
    this.playAfterSeekPending = false;
    if (this.playAfterSeekTimer !== -1) {
      clearTimeout(this.playAfterSeekTimer);
      this.playAfterSeekTimer = -1;
    }
    this.clearSleepTimer();
    if (this.prefetchTimer !== -1) {
      clearTimeout(this.prefetchTimer);
      this.prefetchTimer = -1;
    }
    this.dropPlayer();
    this.playerState = 'released';
    if (this.session) {
      try {
        this.session.destroy();
      } catch (e) {
        console.error(`destroy avSession failed: ${JSON.stringify(e)}`);
      }
      this.session = null;
    }
    // 会话销毁后封面缓存已无消费方，最后释放一次
    //（放在 session.destroy 之后：避免与 AVSession 内部对 mediaImage 的引用竞争）
    if (this.coverCache !== undefined) {
      this.releaseCoverPixelMapSafe(this.coverCache);
      this.coverCache = undefined;
      this.coverCacheAssetId = '';
    }
  }
}
