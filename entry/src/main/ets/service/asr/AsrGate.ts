/**
 * ASR 转写忙闲闸门（对齐 Pilink LocalAsrGate）。
 *
 * 本地转写跑 SenseVoice（约 228MB，推理内存峰值不小），且音频解码与推理都是
 * CPU 密集；同时跑两个任务既容易 OOM 也会把界面拖卡。单任务制下这里只记
 * 「谁占着」：发起前查一次，取消 / 结束 / 失败时释放（kind 不匹配不误清，
 * 避免旧任务收尾放掉新任务的锁）。
 */

let activeKind: string = '';

/** 是否有 ASR 转写任务在进行 */
export function asrBusy(): boolean {
  return activeKind.length > 0;
}

/** 占锁：已有任务返回 false（调用方据此给出「已有转写任务」提示） */
export function claimAsr(kind: string): boolean {
  if (activeKind.length > 0) {
    return false;
  }
  activeKind = kind;
  return true;
}

/** 放锁：只放自己持有的那把 */
export function releaseAsr(kind: string): void {
  if (activeKind === kind) {
    activeKind = '';
  }
}
