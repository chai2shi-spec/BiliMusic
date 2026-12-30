/**
 * USB DAC 输出 · 数据模型（USB 独占传输音频方案）。
 *
 * 只描述「设备能力画像」与「路由状态」，不涉及 bit-perfect（三方应用不可达）。
 * 能力字段来源：AudioDeviceDescriptor（API 9/11/22）。注意运行时 JSON 的
 * capabilities 元素字段名（encoding/format）与 d.ts 声明（encodingType/sampleFormat）
 * 不一致 —— UsbDacManager 解析时两种都要兼容。
 */

import { audio } from '@kit.AudioKit';

/** 单条流能力（从 capabilities[] 解析，运行时字段名兼容两套） */
export interface UsbDacStreamCapability {
  samplingRate: number;
  channels: number;
  /** 位深（16/24/32），由 sampleFormat/format 映射；未知为 0 */
  bitDepth: number;
  encoding: number;
}

/** 一台 USB DAC 的能力画像 */
export interface UsbDacInfo {
  /** 设备 id（AudioDeviceDescriptor.id），唯一标识 */
  id: number;
  /** 设备类型（USB_HEADSET / USB_DEVICE） */
  deviceType: audio.DeviceType;
  /** 展示名：model → displayName → name */
  name: string;
  /** 支持采样率（Hz），升序去重 */
  sampleRates: number[];
  /** 支持位深（bit），升序去重 */
  bitDepths: number[];
  /** 最大声道数（未知时按 2 处理，避免给 DAC 建单声道流） */
  maxChannels: number;
  /** 官方直通播放能力（isDirectPlaybackSupported，API 26；按本机最高规格查询） */
  directPlaybackSupported: boolean;
  /** 能力打分（位深 > 采样率 > 声道），选优用 */
  score: number;
}

/** 一台设备原始描述符 + 画像（内部持有，供 selectOutputDevice 用） */
export interface UsbDacCandidate {
  descriptor: audio.AudioDeviceDescriptor;
  info: UsbDacInfo;
}

/** 路由结果（对外发布） */
export interface UsbDacRouteState {
  /** 机型是否支持增强路由 */
  supported: boolean;
  /** 当前是否路由到 DAC */
  routed: boolean;
  /** 当前选中 DAC 画像（null = 无） */
  current: UsbDacInfo | null;
  /** 状态展示文案（设置页副标题 / 播放页图标用） */
  label: string;
}

/** 采样率格式化：48000 → '48kHz'，96000 → '96kHz' */
export function formatSampleRate(hz: number): string {
  if (hz <= 0) {
    return '';
  }
  const khz: number = hz / 1000;
  return `${Number.isInteger(khz) ? khz : khz.toFixed(1)}kHz`;
}

/** 能力画像 → 一行摘要：'192kHz · 32bit · 2ch'（单档采样率不重复列两遍） */
export function describeDac(info: UsbDacInfo): string {
  const parts: string[] = [];
  if (info.sampleRates.length > 0) {
    const best: number = info.sampleRates[info.sampleRates.length - 1];
    // 只有一档时只写一次（曾经输出成 '48kHz · 48kHz'）
    parts.push(info.sampleRates.length === 1
      ? formatSampleRate(best)
      : `${formatSampleRate(best)} · 共 ${info.sampleRates.length} 档`);
  }
  if (info.bitDepths.length > 0) {
    parts.push(`${info.bitDepths[info.bitDepths.length - 1]}bit`);
  }
  if (info.maxChannels > 0) {
    parts.push(`${info.maxChannels}ch`);
  }
  if (info.directPlaybackSupported) {
    parts.push('直通可用');
  }
  return parts.join(' · ');
}

/** 位深枚举 → bit 数：S16LE=1→16 / S24LE=2→24 / S32LE=3→32；未知 0 */
export function sampleFormatToBitDepth(format: number): number {
  if (format === 1) {
    return 16;
  }
  if (format === 2) {
    return 24;
  }
  if (format === 3) {
    return 32;
  }
  if (format === 0) {
    return 8;
  }
  return 0;
}
