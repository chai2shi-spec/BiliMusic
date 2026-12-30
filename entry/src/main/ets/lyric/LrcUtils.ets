/**
 * 歌词解析工具。
 *
 * 本项目歌词由 LyricsApi（QQ 音乐 LRC）提供行级时间轴，行级数据在
 * LyricsComponent 里直接转 LrcEntry；这里的 LRC 解析器保留备用。
 */

import { LrcEntry } from './LrcEntry';

/** LRC 行时间标签，如 [00:21.98] */
const lrcLineRegex: RegExp = new RegExp('\\[\\d{2,}:\\d{2}((\\.|:)\\d{2,})\\]', 'g');
const lrcTimeRegex1: RegExp = new RegExp('\\[\\d{2,}', 'i');
const lrcTimeRegex2: RegExp = new RegExp('\\d{2}\\.\\d{2,}', 'i');

/**
 * 解析 LRC 格式歌词（[00:21.98] 歌词文本）。
 * 行时长 = 下一行起始 - 本行起始（最后一行无限长，保证唱完后仍高亮）。
 */
export function parseLrcLyric(text: string): Array<LrcEntry> {
  if (!text) {
    return [];
  }
  let lyric: string[] = text.split('\n');
  let lrc = new Array<LrcEntry>();
  for (let i = 0; i < lyric.length; i++) {
    let lineTime = lyric[i].match(lrcLineRegex);
    let lineText = lyric[i].replace(lrcLineRegex, '');
    if (lineTime && lineText) {
      for (let j = 0; j < lineTime.length; j++) {
        let min = Number(String(lineTime[j].match(lrcTimeRegex1)).slice(1));
        let sec = Number.parseFloat(String(lineTime[j].match(lrcTimeRegex2)));
        let timeInSeconds = (min * 60 + sec) * 1000;
        lrc.push({
          lineStartTime: timeInSeconds,
          lineDuration: 0,
          lineWords: lineText,
          words: []
        });
      }
    }
  }
  if (lrc && lrc.length > 0) {
    lrc.sort((a: LrcEntry, b: LrcEntry): number => {
      return a.lineStartTime - b.lineStartTime;
    });
    for (let i = 0; i < lrc.length; i++) {
      if (i === lrc.length - 1) {
        lrc[i].lineDuration = Number.MAX_VALUE;
      } else {
        lrc[i].lineDuration = lrc[i + 1].lineStartTime - lrc[i].lineStartTime;
      }
    }
  } else {
    console.error('Failed to parse the lyrics.');
  }
  return lrc;
}

export function angleToRadian(angle: number): number {
  return angle * Math.PI / 180;
}

/**
 * 秒 → 播放时间显示文本（m:ss，如 83 → "1:23"）。
 * 负值钳 0；口径同 PlayerProgressArea 的 formatTime（模块内函数不便跨组件
 * 文件复用，抽到歌词工具层供 LrcView 拖动跳转的时间胶囊使用）。
 */
export function formatLrcTime(sec: number): string {
  const s: number = Math.max(0, Math.floor(sec));
  const m: number = Math.floor(s / 60);
  const r: number = s % 60;
  return `${m}:${r < 10 ? '0' : ''}${r}`;
}

/**
 * 毫秒 → 分钟文本（至少两位补零：01、02 …；超 99 分为三位）。
 */
export function formatLrcMinutes(ms: number): string {
  const clamped = ms > 0 ? Math.floor(ms) : 0;
  const totalCentis = Math.floor(clamped / 10);
  const minutes = Math.floor(totalCentis / 6000);
  return minutes < 10 ? `0${minutes}` : `${minutes}`;
}

/**
 * 毫秒 → 秒文本（秒两位 + 厘秒两位，如 23.45）。
 */
export function formatLrcSeconds(ms: number): string {
  const clamped = ms > 0 ? Math.floor(ms) : 0;
  const totalCentis = Math.floor(clamped / 10);
  const seconds = Math.floor((totalCentis % 6000) / 100);
  const centis = totalCentis % 100;
  const secText = seconds < 10 ? `0${seconds}` : `${seconds}`;
  const centiText = centis < 10 ? `0${centis}` : `${centis}`;
  return `${secText}.${centiText}`;
}

/**
 * 毫秒 → LRC 时间标签字符串（[mm:ss.cc]，分钟两位补零、厘秒两位）。
 * 负值钳 0；超 99 分进位为三位分钟（解析器 \d{2,} 兼容）。
 */
export function formatLrcTimeMs(ms: number): string {
  return `[${formatLrcMinutes(ms)}:${formatLrcSeconds(ms)}]`;
}

/** 编辑歌词分钟输入：仅保留数字，最多 3 位 */
export function sanitizeEditMinuteInput(raw: string): string {
  let out: string = '';
  for (let i = 0; i < raw.length && out.length < 3; i++) {
    const ch: string = raw.charAt(i);
    if (ch >= '0' && ch <= '9') {
      out += ch;
    }
  }
  return out;
}

/** 编辑歌词秒输入：仅保留数字与一个小数点，整数最多 2 位、小数最多 2 位 */
export function sanitizeEditSecondInput(raw: string): string {
  let out: string = '';
  let dotSeen: boolean = false;
  let fracLen: number = 0;
  for (let i: number = 0; i < raw.length; i++) {
    const ch: string = raw.charAt(i);
    if (ch >= '0' && ch <= '9') {
      if (!dotSeen) {
        if (out.length >= 2) {
          continue;
        }
      } else {
        if (fracLen >= 2) {
          continue;
        }
        fracLen++;
      }
      out += ch;
    } else if ((ch === '.' || ch === '，') && !dotSeen) {
      dotSeen = true;
      out += '.';
    }
  }
  return out;
}

/**
 * 编辑歌词「分 + 秒」输入 → 毫秒。
 * 格式非法返回 -1（分钟需为非负整数，秒需在 0 ~ 59.99 之间）。
 */
export function editTimeToMs(minuteText: string, secondText: string): number {
  const minRaw: string = minuteText.trim();
  const secRaw: string = secondText.trim();
  if (minRaw.length === 0 || secRaw.length === 0) {
    return -1;
  }
  const min: number = Number(minRaw);
  const sec: number = Number(secRaw);
  if (Number.isNaN(min) || Number.isNaN(sec)) {
    return -1;
  }
  if (!Number.isInteger(min) || min < 0 || min > 999) {
    return -1;
  }
  if (sec < 0 || sec >= 60) {
    return -1;
  }
  return Math.round((min * 60 + sec) * 1000);
}

/**
 * LrcEntry 列表 → LRC 文本（每行 `${时间标签}${行文本}`，分钟两位补零）。
 * 供转写结果人工修正 / 调试导出。
 */
export function serializeLrcEntries(entries: Array<LrcEntry>): string {
  const lines: string[] = [];
  for (let i = 0; i < entries.length; i++) {
    const text = entries[i].lineWords;
    if (!text) {
      continue;
    }
    lines.push(`${formatLrcTimeMs(entries[i].lineStartTime)}${text}`);
  }
  return lines.join('\n');
}
