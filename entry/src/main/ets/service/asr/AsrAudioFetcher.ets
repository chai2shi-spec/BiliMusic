/**
 * ASR 在线音频临时获取。
 *
 * 「AI 转写歌词」不再要求曲目已下载 / 已缓存：无本地音频时在线解析直链、
 * 流式下载整首音频到转写临时目录，解码推理完成后由调用方删除（用完即弃）。
 *
 *   · 档位固定取「标准」30216（64K）：ASR 目标是 16kHz 单声道 PCM，64K 足够，
 *     一首 4 分钟约 2MB 省流量；解析走匿名通道（非 Hi-Res 档不带登录 Cookie，
 *     与播放 / 听后缓存同一套风控容错）。
 *   · 失败梯度对齐听后缓存链：主直链 → 备用直链（≤3 条）→ refresh 重解析
 *     （绕过 30 分钟 sourceCache，否则会把刚失败的直链原样再下一遍）→
 *     新解析的备用直链。魔数校验（ListenCacheStore.isValidAudioFile）防
 *     「HTTP 200 + 错误页」当音频存下来。
 *   · 流式下载三铁律（照抄 ListenCacheStore.downloadTo）：requestInStream 的
 *     Promise 只代表响应头、事件回调绝不抛异常、关文件 / 销毁请求前先等写链；
 *     写分片先拷贝再入链并补齐短写（照抄 AsrModelManager，防网络层复用
 *     ArrayBuffer 与短写留空洞）。
 *   · 进度：headersReceive 取 Content-Length → 按字节推百分比；拿不到长度
 *     不回调（UI 落回不定态转圈）。取消由调用方 seq 失效表达，轮询感知即中止。
 */

import fs from '@ohos.file.fs';
import http from '@ohos.net.http';
import { extractAudioFromVideo, VideoIdFallback } from '../../api/BilibiliApi';
import { isValidAudioFile } from '../ListenCacheStore';
import { audioFileExt } from '../../utils/TextUtil';
import { sleep } from '../../utils/AsyncUtil';
import { HttpUtil } from '../../utils/HttpUtil';
import { BILI_REFERER } from '../../common/Constants';
import { Track, TrackSource, AudioQuality, downloadQualityId } from '../../model/MusicModels';

/** 取流档位：标准 30216（64K mp3），见文件头注释 */
const ASR_AUDIO_QUALITY_ID: number = downloadQualityId(AudioQuality.STANDARD);
/** 流式下载「停滞」判定（对齐 ListenCacheStore：连续无数据即失败，固定总超时会误杀大文件） */
const STREAM_IDLE_TIMEOUT_MS: number = 30000;
const STREAM_POLL_INTERVAL_MS: number = 500;
/** 备用直链最多尝试条数（对齐听后缓存 / 播放恢复链） */
const MAX_BACKUP_URLS: number = 3;

function throwIfCancelled(cancelled: boolean): void {
  if (cancelled) {
    throw new Error('已取消');
  }
}

/** 临时音频落盘路径（与临时 PCM 同目录不同扩展名，seq 保证每次运行唯一） */
function tempAudioPath(destDir: string, trackId: string, seq: number, source: TrackSource): string {
  const safeId: string = trackId.replace(/[/\\:*?"<>|#%]/g, '_');
  const ext: string = audioFileExt(source.audioQuality, source.audioMimeType);
  return `${destDir}/${safeId}_asr_${seq}.${ext.length > 0 ? ext : 'm4a'}`;
}

/**
 * 在线获取整首音频到临时文件。
 * @returns 临时文件绝对路径（用完由调用方删除）
 * @throws 无 bvid / 全部直链失败 / 已取消
 */
export async function fetchOnlineAudioToTempFile(
  track: Track,
  destDir: string,
  seq: number,
  onProgress: (pct: number) => void,
  isCancelled: () => boolean
): Promise<string> {
  if (track.bvid.length === 0) {
    throw new Error('缺少音源信息，无法在线获取音频');
  }
  const fallback: VideoIdFallback = { aid: track.aid, cid: track.cid };
  // ① 解析直链（匿名通道 + sourceCache 30 分钟缓存）
  let source: TrackSource = await extractAudioFromVideo(track.bvid, fallback, ASR_AUDIO_QUALITY_ID);
  throwIfCancelled(isCancelled());
  let destPath: string = tempAudioPath(destDir, track.id, seq, source);
  let ok: boolean = await downloadWithProgress(source.audioUrl, destPath, onProgress, isCancelled);
  // ② 备用直链（主直链 503 / 单节点故障时换镜像通常即好，比重解析省一次 playurl）
  const backups: string[] = source.audioBackupUrls;
  for (let i = 0; !ok && i < backups.length && i < MAX_BACKUP_URLS; i++) {
    throwIfCancelled(isCancelled());
    ok = await downloadWithProgress(backups[i], destPath, onProgress, isCancelled);
  }
  // ③ refresh 重解析（绕过 sourceCache 拿新直链）→ 新主直链 + 新备用直链
  if (!ok) {
    throwIfCancelled(isCancelled());
    source = await extractAudioFromVideo(track.bvid, fallback, ASR_AUDIO_QUALITY_ID, true);
    destPath = tempAudioPath(destDir, track.id, seq, source);
    ok = await downloadWithProgress(source.audioUrl, destPath, onProgress, isCancelled);
    const reBackups: string[] = source.audioBackupUrls;
    for (let i = 0; !ok && i < reBackups.length && i < MAX_BACKUP_URLS; i++) {
      throwIfCancelled(isCancelled());
      ok = await downloadWithProgress(reBackups[i], destPath, onProgress, isCancelled);
    }
  }
  if (!ok) {
    throwIfCancelled(isCancelled());
    throw new Error('在线音频获取失败，请检查网络后重试');
  }
  return destPath;
}

/**
 * 流式下载一条直链（失败删半截返回 false；取消经 isCancelled 轮询感知，
 * 返回 false 由外层梯度判取消还是换下一条）。进度按 Content-Length 推算，
 * 未知长度不回调（UI 落回不定态）。
 */
async function downloadWithProgress(
  url: string,
  destPath: string,
  onProgress: (pct: number) => void,
  isCancelled: () => boolean
): Promise<boolean> {
  if (isCancelled()) {
    return false;
  }
  const request: http.HttpRequest = http.createHttp();
  let fd: number = -1;
  let dataEnded: boolean = false;
  let lastActivityAt: number = Date.now();
  let writeOffset: number = 0;
  let writeChain: Promise<void> = Promise.resolve();
  let writeFailed: boolean = false;
  let totalBytes: number = 0;
  let lastReportedPct: number = 0;
  try {
    const file: fs.File = await fs.open(destPath,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fd = file.fd;
  } catch (e) {
    console.error(`asr fetch open dest failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    request.destroy();
    return false;
  }
  request.on('headersReceive', (header: Object): void => {
    try {
      const h: Record<string, Object> = header as Record<string, Object>;
      let raw: Object | undefined = h['content-length'];
      if (raw === undefined) {
        raw = h['Content-Length'];
      }
      if (raw !== undefined && raw !== null) {
        const n: number = Number(raw);
        if (n > 0) {
          totalBytes = n;
        }
      }
    } catch (e) {
      // 头解析失败只影响进度展示，不影响下载本体
    }
  });
  request.on('dataReceive', (data: ArrayBuffer): void => {
    try {
      lastActivityAt = Date.now();
      if (fd < 0 || writeFailed) {
        return;
      }
      const offset: number = writeOffset;
      writeOffset += data.byteLength;
      // 必须拷贝一份再入链：回调的 ArrayBuffer 由网络层持有，写入异步排队，
      // 真正落盘时这块内存可能已被下一批数据覆盖（AsrModelManager 同款教训）
      const chunk: ArrayBuffer = data.slice(0);
      writeChain = writeChain.then(async (): Promise<void> => {
        try {
          let done: number = 0;
          while (done < chunk.byteLength) {
            const rest: ArrayBuffer = done === 0 ? chunk : chunk.slice(done);
            const n: number = await fs.write(fd, rest, {
              offset: offset + done,
              length: rest.byteLength
            });
            if (n <= 0) {
              throw new Error(`write returned ${n}`);
            }
            done += n;
          }
        } catch (e) {
          writeFailed = true;
          console.error(`asr fetch write chunk failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
        }
      });
      if (totalBytes > 0) {
        const pct: number = Math.min(99, Math.floor(writeOffset * 100 / totalBytes));
        if (pct > lastReportedPct) {
          lastReportedPct = pct;
          onProgress(pct);
        }
      }
    } catch (e) {
      console.error(`asr fetch queue chunk failed: ${JSON.stringify(e)}`);
    }
  });
  request.on('dataEnd', (): void => {
    dataEnded = true;
  });
  try {
    const header: Record<string, string> = {
      'Referer': BILI_REFERER,
      'User-Agent': 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Mobile',
      'Accept': '*/*'
    };
    const baseCookie: string = HttpUtil.getBaseCookie();
    if (baseCookie.length > 0) {
      header['Cookie'] = baseCookie;
    }
    const code: number = await request.requestInStream(url, {
      method: http.RequestMethod.GET,
      header: header,
      usingCache: false,
      connectTimeout: 15000,
      readTimeout: 60000
    });
    // 状态码必须校验：直链过期时 CDN 会回 200 + 错误页（魔数校验兜底，这里先拦最明显的）
    if (code !== 200 && code !== 206) {
      throw new Error(`asr fetch HTTP ${code}`);
    }
    while (!dataEnded) {
      if (isCancelled()) {
        throw new Error('已取消');
      }
      if (Date.now() - lastActivityAt > STREAM_IDLE_TIMEOUT_MS) {
        throw new Error('asr fetch stalled');
      }
      await sleep(STREAM_POLL_INTERVAL_MS);
    }
    await writeChain;
    if (writeFailed) {
      throw new Error('asr fetch write chunk failed');
    }
    if (!await isValidAudioFile(destPath)) {
      throw new Error('asr fetch file is not valid audio');
    }
    onProgress(100);
    return true;
  } catch (e) {
    console.error(`asr fetch download failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    try {
      await writeChain;
    } catch (e1) {
      // 链内失败已记 writeFailed，这里只保证时序
    }
    try {
      await fs.unlink(destPath);
    } catch (e2) {
      // 文件可能尚未创建
    }
    return false;
  } finally {
    // 顺序不能变：摘监听 → 等写链 → 关文件 → 销毁请求（反序是 native 崩溃路径）
    try {
      request.off('headersReceive');
      request.off('dataReceive');
      request.off('dataEnd');
    } catch (e) {
      console.error(`asr fetch detach events failed: ${JSON.stringify(e)}`);
    }
    try {
      await writeChain;
    } catch (e1) {
      // 只保证时序
    }
    try {
      if (fd >= 0) {
        await fs.close(fd);
      }
    } catch (e) {
      console.error(`asr fetch close dest failed: ${JSON.stringify(e)}`);
    }
    try {
      request.destroy();
    } catch (e) {
      console.error(`asr fetch destroy request failed: ${JSON.stringify(e)}`);
    }
  }
}
