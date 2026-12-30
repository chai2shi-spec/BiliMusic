/**
 * ASR 转写总调度（只服务第三方转写模型；系统 speechRecognizer 链路已移除）。
 *
 * 链路（对齐 Pilink MusicAsrRunner）：
 *   本地音频优先（已下载 / 听后缓存 / localFilePath），否则在线临时获取整首音频
 *   → native 解码 16kHz PCM → 分段流式读取 + sherpa-onnx Worker 推理
 *   → manual 歌词缓存落库。
 * 进度发布走 AppStorage 五键（STORE_TRANSCRIBE_*），播放页进度横幅 /
 * 完成刷新订阅同一组键即可工作。
 *
 * 单任务制 + 结构化结果：发起前抢占 AsrGate，抢不到返回 busy；取消是终局
 * （立即复位 running / 闸门 / 进度键），否则旧任务 finally 的 seq 守卫永不复位。
 */

import fs from '@ohos.file.fs';
import { Track, LyricLine, LyricResult } from '../../model/MusicModels';
import { LyricsApi } from '../../api/LyricsApi';
import { DownloadManager } from '../DownloadManager';
import { cachedListenPath } from '../ListenCacheStore';
import { decodeAudioToPcm } from 'libentry.so';
import { postAppToast } from '../../common/ToastChannel';
import { hasNetwork } from '../../utils/NetworkUtil';
import {
  AsrEngine, AsrEngineId, AsrInitOptions, AsrLine, AsrTranscribeResult
} from './AsrEngine';
import {
  currentEngineId, currentModelDir, currentEngineLabel
} from './AsrEngineRegistry';
import { SherpaOnnxAsrEngine } from './SherpaOnnxAsrEngine';
import { findModel } from './AsrModelCatalog';
import { getModelState } from './AsrModelManager';
import { asrTranscribeDir } from './AsrPaths';
import { claimAsr, releaseAsr } from './AsrGate';
import { fetchOnlineAudioToTempFile } from './AsrAudioFetcher';
import {
  STORE_TRANSCRIBE_RUNNING, STORE_TRANSCRIBE_PHASE, STORE_TRANSCRIBE_PROGRESS,
  STORE_TRANSCRIBE_TRACK_ID, STORE_TRANSCRIBE_DONE_SEQ
} from '../../common/Constants';

/** 失败分类：调用方据此给不同文案与动作，而不是甩一坨错误报文 */
export type AsrFailKind =
  | 'no-model'    // 模型没下载 / 未选择
  | 'no-audio'    // 曲目缺 bvid / 没有可用音源
  | 'dump'        // 音频下载或解码失败
  | 'crashed'     // 识别 Worker 异常退出（多半内存不足）
  | 'empty'       // 没识别出歌词（纯音乐 / 无人声）
  | 'cancelled'   // 用户取消
  | 'busy'        // 已有其它转写任务在跑
  | 'unknown';

/** 一次转写的结果 */
export interface AsrTranscribeOutcome {
  ok: boolean;
  cancelled: boolean;
  lineCount: number;
  failKind: AsrFailKind;
  /** 给用户看的失败说明（ok / cancelled 时为空） */
  message: string;
}

let running: boolean = false;
let runSeq: number = 0;
let activeEngine: AsrEngine | null = null;

const GATE_KIND: string = 'music';

function fail(kind: AsrFailKind, message: string): AsrTranscribeOutcome {
  return { ok: false, cancelled: false, lineCount: 0, failKind: kind, message: message };
}

function cancelledOutcome(): AsrTranscribeOutcome {
  return { ok: false, cancelled: true, lineCount: 0, failKind: 'cancelled', message: '' };
}

function classifyEngineError(message: string): AsrFailKind {
  return message.indexOf('识别线程异常') >= 0 ? 'crashed' : 'unknown';
}

/**
 * 从 Track 解析本地音频（track.localFilePath > 下载完成文件 > 听后缓存）。
 */
function resolveAudioPath(track: Track): string {
  const local: string = track.localFilePath ?? '';
  if (local.length > 0 && fs.accessSync(local)) {
    return local;
  }
  const downloaded: string = DownloadManager.getInstance().completedLocalPath(track.id);
  if (downloaded.length > 0 && fs.accessSync(downloaded)) {
    return downloaded;
  }
  const cached: string = cachedListenPath(track.id);
  if (cached.length > 0 && fs.accessSync(cached)) {
    return cached;
  }
  return '';
}

/** 曲目是否有可用于转写的本地音频（歌词面板按钮可用态判定；纯 stat，无副作用） */
export function hasLocalAudioSource(track: Track): boolean {
  return resolveAudioPath(track).length > 0;
}

/** 创建引擎实例（NPU 扩展点：将来在此加 case） */
function makeEngine(id: AsrEngineId): AsrEngine | null {
  const spec = findModel(id);
  if (spec === undefined) {
    return null;
  }
  return new SherpaOnnxAsrEngine(id, spec.displayName);
}

/**
 * 取消当前第三方转写：置位 + terminate Worker + 立即复位状态。
 * 取消即终局：runSeq 已自增，旧任务 finally 的 mySeq === runSeq 守卫不再成立，
 * 不会复位 running / 进度键 —— 必须在此同步复位，否则本地转写会一直卡在
 * 「已有转写任务在进行」直到重启应用（Pilink 真机踩坑同款）。
 */
export function cancelAsrTranscribe(): void {
  runSeq++;
  if (activeEngine !== null) {
    activeEngine.cancel();
  }
  running = false;
  releaseAsr(GATE_KIND);
  AppStorage.setOrCreate(STORE_TRANSCRIBE_RUNNING, false);
  AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, '');
  AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, 0);
}

/** 发起第三方模型转写（单任务制，不抛错，结构化返回） */
export async function startThirdPartyTranscribe(track: Track): Promise<AsrTranscribeOutcome> {
  if (running) {
    return fail('busy', '已有转写任务在进行');
  }
  const contextDir: string = asrTranscribeDir();
  if (contextDir.length === 0) {
    return fail('unknown', '转写服务未就绪，请稍后重试');
  }
  const id: string = currentEngineId();
  if (id.length === 0) {
    return fail('no-model', '尚未选择转写模型，请到「转写模型」页选用');
  }
  if (!getModelState(id).installed) {
    return fail('no-model', '模型尚未下载完成，请到「转写模型」下载');
  }
  // 本地音频优先（已下载 / 听后缓存 / localFilePath）；全都没有且能在线解析
  //（bvid 非空）→ 在线临时获取整首音频（标准音质约 2MB，转写完即删）。
  const localAudioPath: string = resolveAudioPath(track);
  const needOnlineFetch: boolean = localAudioPath.length === 0;
  if (needOnlineFetch && track.bvid.length === 0) {
    return fail('no-audio', '暂无可转写的音源');
  }
  if (needOnlineFetch && !hasNetwork()) {
    return fail('no-audio', '无网络，无法在线获取音频');
  }
  if (!claimAsr(GATE_KIND)) {
    return fail('busy', '已有转写任务在进行');
  }
  // 懒建临时 PCM 目录：native 侧 fopen 只建文件不建目录，目录缺失会报「无法创建临时转写文件」
  try {
    if (!fs.accessSync(contextDir)) {
      fs.mkdirSync(contextDir, true);
    }
  } catch (e) {
    releaseAsr(GATE_KIND);
    return fail('unknown', '转写临时目录创建失败，请稍后重试');
  }

  running = true;
  const mySeq: number = ++runSeq;
  const engine: AsrEngine | null = makeEngine(id);
  if (engine === null) {
    running = false;
    releaseAsr(GATE_KIND);
    return fail('no-model', '转写引擎不可用');
  }
  activeEngine = engine;
  const pcmPath: string = `${contextDir}/${track.id.replace(/[/\\:*?"<>|#%]/g, '_')}_asr_${mySeq}.pcm`;
  AppStorage.setOrCreate(STORE_TRANSCRIBE_RUNNING, true);
  AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, needOnlineFetch ? 'downloading' : 'decoding');
  AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, 0);
  AppStorage.setOrCreate(STORE_TRANSCRIBE_TRACK_ID, track.id);

  // 在线临时音频路径（needOnlineFetch 时在 try 内赋值；finally 里统一删除）
  let tempAudioPath: string = '';

  try {
    let audioPath: string = localAudioPath;
    if (needOnlineFetch) {
      try {
        tempAudioPath = await fetchOnlineAudioToTempFile(track, contextDir, mySeq,
          (pct: number): void => {
            if (mySeq === runSeq) {
              AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, pct);
            }
          },
          (): boolean => mySeq !== runSeq);
      } catch (e) {
        if (mySeq !== runSeq) {
          return cancelledOutcome();
        }
        const msg: string = e instanceof Error ? e.message : '在线音频获取失败';
        return fail('dump', msg);
      }
      if (mySeq !== runSeq) {
        return cancelledOutcome();
      }
      audioPath = tempAudioPath;
      AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, 'decoding');
      AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, 0);
    }

    // ① 解码为 16kHz PCM（复用 native）
    const modelDir: string = currentModelDir();
    const opts: AsrInitOptions = { numThreads: 2 };
    await engine.init(modelDir, opts);
    if (mySeq !== runSeq) {
      return cancelledOutcome();
    }
    try {
      await decodeAudioToPcm(audioPath, pcmPath);
    } catch (e) {
      if (mySeq !== runSeq) {
        return cancelledOutcome();
      }
      const msg: string = e instanceof Error ? e.message : '音频解码失败';
      return fail('dump', msg);
    }
    if (mySeq !== runSeq) {
      return cancelledOutcome();
    }
    let pcmBytes: number = 0;
    try {
      pcmBytes = Number(fs.statSync(pcmPath).size);
    } catch (e) {
      pcmBytes = 0;
    }
    if (pcmBytes <= 0) {
      return fail('dump', '没有取到音频数据（可能是纯视频/互动视频）');
    }
    AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, 'recognizing');

    // ② 引擎推理（Worker 内分段流式读 PCM）
    let result: AsrTranscribeResult;
    try {
      result = await engine.transcribe({
        pcmPath: pcmPath,
        pcmBytes: pcmBytes,
        wantTimestamps: engine.supportsTokenTimestamps,
        onProgress: (phase: string, pct: number): void => {
          if (mySeq === runSeq) {
            AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, phase);
            AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, pct);
          }
        },
        isCancelled: (): boolean => mySeq !== runSeq
      });
    } catch (e) {
      if (mySeq !== runSeq) {
        return cancelledOutcome();
      }
      const msg: string = e instanceof Error ? e.message : '识别失败';
      return fail(classifyEngineError(msg), msg);
    }
    if (mySeq !== runSeq) {
      return cancelledOutcome();
    }

    // ③ 转换为 LyricLine 并落 manual 缓存
    const lines: LyricLine[] = [];
    for (let i = 0; i < result.lines.length; i++) {
      const l: AsrLine = result.lines[i];
      const line: LyricLine = { time: l.time, text: l.text };
      lines.push(line);
    }
    if (lines.length === 0) {
      return fail('empty', '没识别到歌词内容（纯音乐或无人声）');
    }
    AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, 'saving');
    AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, 99);
    const lyric: LyricResult = {
      lines: lines,
      synced: true,
      instrumental: false,
      trackName: track.title,
      artistName: track.artist,
      sourceId: result.engineId,
      source: result.engineId,
      dynamic: false
    };
    await LyricsApi.saveBiliSubtitleChoice(track, lyric);
    postAppToast(`${currentEngineLabel()} 转写完成，歌词已绑定`, 2000);
    const seq: number = AppStorage.get<number>(STORE_TRANSCRIBE_DONE_SEQ) ?? 0;
    AppStorage.setOrCreate(STORE_TRANSCRIBE_DONE_SEQ, seq + 1);
    return { ok: true, cancelled: false, lineCount: lines.length, failKind: 'unknown', message: '' };
  } catch (e) {
    if (mySeq !== runSeq) {
      return cancelledOutcome();
    }
    const msg: string = e instanceof Error ? e.message : '转写失败，请重试';
    return fail('unknown', msg);
  } finally {
    engine.release();
    if (activeEngine === engine) {
      activeEngine = null;
    }
    // 在线临时音频用完即删：成功 / 失败 / 取消三条路径都走这里
    try {
      if (tempAudioPath.length > 0 && fs.accessSync(tempAudioPath)) {
        fs.unlinkSync(tempAudioPath);
      }
    } catch (e) {
      // 忽略临时音频清理失败（cache 目录，系统可回收）
    }
    try {
      if (fs.accessSync(pcmPath)) {
        fs.unlinkSync(pcmPath);
      }
    } catch (e) {
      // 忽略临时文件清理失败
    }
    if (mySeq === runSeq) {
      running = false;
      releaseAsr(GATE_KIND);
      AppStorage.setOrCreate(STORE_TRANSCRIBE_RUNNING, false);
      AppStorage.setOrCreate(STORE_TRANSCRIBE_PHASE, '');
      AppStorage.setOrCreate(STORE_TRANSCRIBE_PROGRESS, 0);
    }
  }
}
