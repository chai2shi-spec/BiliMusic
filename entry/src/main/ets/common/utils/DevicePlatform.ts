/**
 * 设备平台判定（PC / 2in1 适配统一入口）。
 * deviceInfo.deviceType 在进程生命周期内只读不变，模块加载时读一次即可。
 */

import { deviceInfo } from '@kit.BasicServicesKit';

/** 是否 PC / 2in1（HarmonyOS 电脑，自由窗口形态） */
export const IS_PC_DEVICE: boolean = deviceInfo.deviceType === '2in1';

/** 是否平板（deviceType 'tablet'）；折叠屏展开态 deviceType 仍报 'phone' */
export const IS_TABLET_DEVICE: boolean = deviceInfo.deviceType === 'tablet';
