/**
 * PCM 工具：16kHz / 单声道 / s16le 分段流式读取 → Float32 样本，以及 token
 * 时间戳 → 带起止区间的歌词行（对齐 Pilink LocalAsrPcm.ts）。
 *
 * 与旧版整文件读入的两处关键差异：
 *   1. PcmSegmentReader 按 28s 一段读，内存恒定在一块约 3.5MB 的 Float32 上，
 *      与音频时长无关（旧版 readPcmFile 整首读入 + splitPcm 再切副本，长音频易 OOM）。
 *   2. 行结果带 endSec（下一行起点或段尾封顶），落歌词只用 time 保持兼容。
 */

import fs from '@ohos.file.fs';
import { AsrLine } from './AsrEngine';

/**
 * 每段时长（秒）：28s 留余量 —— sherpa 多数模型输入硬上限 30s，真机日志曾报
 * 「Only waves less than 30 seconds are supported…discard remaining」，留 2s
 * 余量避免段尾被截断丢词（2026-11-19 真机验证时发现）。
 */
export const SEGMENT_SECONDS: number = 28;

/** 采样率（与 native 解码输出必须一致） */
export const PCM_SAMPLE_RATE: number = 16000;

/** 每秒字节数（16bit 单声道 = 32000） */
export const PCM_BYTES_PER_SEC: number = PCM_SAMPLE_RATE * 2;

/** 一段的字节数（28s） */
export const SEGMENT_BYTES: number = SEGMENT_SECONDS * PCM_BYTES_PER_SEC;

/** 段尾短于多久直接丢弃（0.5s，避免尾部噪声单独成句） */
const MIN_SEGMENT_BYTES: number = PCM_BYTES_PER_SEC / 2;

/** 一行字幕的时长上限（秒），仅用于「最后一行没有下一行起点」时封顶 */
const LINE_MAX_SEC: number = 5;

/** 一段 PCM（Float32 样本 + 在整段音频中的起止秒） */
export interface PcmSegment {
  samples: Float32Array;
  startSec: number;
  endSec: number;
}

/** 行中间态：先只记起点，最后一次性回填终点 */
interface PendingLine {
  startSec: number;
  text: string;
}

/**
 * s16le Uint8Array → Float32Array（÷32768）。
 * 必须按小端序逐字节拼，不能 new Int16Array(buffer)：本机字节序不保证且
 * ArrayBuffer 起点不对齐到 2 字节会抛 RangeError。
 */
export function pcmBytesToFloat(input: Uint8Array): Float32Array {
  const count: number = Math.floor(input.length / 2);
  const out: Float32Array = new Float32Array(count);
  for (let i = 0; i < count; i++) {
    const lo: number = input[i * 2];
    const hi: number = input[i * 2 + 1];
    let v: number = lo | (hi << 8);
    if (v >= 32768) {
      v -= 65536;
    }
    out[i] = v / 32768.0;
  }
  return out;
}

/**
 * PCM 文件分块读取器：一次只把一段（28s）读进内存。
 * Worker 内用法：
 *   const reader = new PcmSegmentReader(pcmPath);
 *   while (reader.hasNext()) { const seg = reader.next(); ... }
 *   reader.close();   // 必须关，否则 fd 泄漏
 */
export class PcmSegmentReader {
  private fd: number = -1;
  private totalBytes: number = 0;
  private offset: number = 0;
  private buffer: ArrayBuffer;

  constructor(path: string) {
    this.buffer = new ArrayBuffer(SEGMENT_BYTES);
    const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
    this.fd = file.fd;
    this.totalBytes = Number(fs.statSync(path).size);
  }

  /** 总时长（秒），进度与「预计剩余」用 */
  totalSeconds(): number {
    return this.totalBytes / PCM_BYTES_PER_SEC;
  }

  /** 是否还有一段（尾部不足 0.5s 的碎块直接视为结束） */
  hasNext(): boolean {
    return this.fd >= 0 && this.totalBytes - this.offset >= MIN_SEGMENT_BYTES;
  }

  /** 读下一段；返回 null 表示结束 */
  next(): PcmSegment | null {
    if (!this.hasNext()) {
      return null;
    }
    const want: number = Math.min(SEGMENT_BYTES, this.totalBytes - this.offset);
    let read: number = 0;
    // fs.readSync 可能短读，循环补齐（与下载器同一处教训）
    while (read < want) {
      const n: number = fs.readSync(this.fd, this.buffer, {
        offset: this.offset + read,
        length: want - read
      });
      if (n <= 0) {
        break;
      }
      read += n;
    }
    if (read < MIN_SEGMENT_BYTES) {
      return null;
    }
    const startSec: number = this.offset / PCM_BYTES_PER_SEC;
    this.offset += read;
    const samples: Float32Array = pcmBytesToFloat(new Uint8Array(this.buffer, 0, read));
    return {
      samples: samples,
      startSec: startSec,
      endSec: startSec + read / PCM_BYTES_PER_SEC
    };
  }

  /** 释放文件句柄（必须调用） */
  close(): void {
    if (this.fd >= 0) {
      try {
        fs.closeSync(this.fd);
      } catch (e) {
        // 已关闭
      }
      this.fd = -1;
    }
  }
}

/**
 * token → 歌词行（带起止区间）。
 * sherpa_onnx 的 result.timestamps 与 result.tokens 一一对应（单位秒、
 * 相对本段起点）。相邻 token 间隔 > gapSec 或累计字符超 maxChars 断行。
 */
export function tokensToLines(
  tokens: string[], timestamps: number[], segmentStartSec: number,
  segmentEndSec: number, gapSec: number, maxChars: number
): AsrLine[] {
  const pending: PendingLine[] = [];
  let buf: string = '';
  let lineStart: number = 0;
  let lastTs: number = -1;
  const count: number = Math.min(tokens.length, timestamps.length);
  for (let i = 0; i < count; i++) {
    const token: string = tokens[i];
    const ts: number = timestamps[i];
    if (token.length === 0) {
      continue;
    }
    const shouldBreak: boolean = buf.length > 0
      && ((lastTs >= 0 && ts - lastTs > gapSec) || buf.length >= maxChars);
    if (shouldBreak) {
      const text: string = buf.trim();
      if (text.length > 0) {
        pending.push({ startSec: segmentStartSec + lineStart, text: text });
      }
      buf = '';
    }
    if (buf.length === 0) {
      lineStart = ts;
    }
    buf += token;
    lastTs = ts;
  }
  const tail: string = buf.trim();
  if (tail.length > 0) {
    pending.push({ startSec: segmentStartSec + lineStart, text: tail });
  }
  return fillLineEnds(pending, segmentEndSec);
}

/** 无时间戳时的兜底：整段文本按字符数在 [startSec,endSec] 内均匀分布成 N 行 */
export function textToLinesEvenly(
  text: string, startSec: number, endSec: number, charsPerLine: number
): AsrLine[] {
  const clean: string = text.trim();
  if (clean.length === 0) {
    return [];
  }
  const lineCount: number = Math.max(1, Math.ceil(clean.length / charsPerLine));
  const step: number = clean.length / lineCount;
  const duration: number = Math.max(0.5, endSec - startSec);
  const pending: PendingLine[] = [];
  for (let i = 0; i < lineCount; i++) {
    const begin: number = Math.floor(i * step);
    const end: number = Math.floor((i + 1) * step);
    const part: string = clean.slice(begin, end).trim();
    if (part.length > 0) {
      pending.push({ startSec: startSec + duration * i / lineCount, text: part });
    }
  }
  return fillLineEnds(pending, endSec);
}

/**
 * 回填每行终点：本行终点 = 下一行起点；最后一行 = 段尾（但不超过 LINE_MAX_SEC）。
 * 同时保证 endSec 至少比 startSec 大 0.3s —— 播放器按区间显示，长度 0 的
 * 字幕会一闪而过看不见。
 */
function fillLineEnds(pending: PendingLine[], segmentEndSec: number): AsrLine[] {
  const out: AsrLine[] = [];
  for (let i = 0; i < pending.length; i++) {
    const start: number = pending[i].startSec;
    let end: number = i + 1 < pending.length ? pending[i + 1].startSec
      : Math.min(segmentEndSec, start + LINE_MAX_SEC);
    if (end < start + 0.3) {
      end = start + 0.3;
    }
    out.push({ time: start, endSec: end, text: pending[i].text });
  }
  return out;
}
