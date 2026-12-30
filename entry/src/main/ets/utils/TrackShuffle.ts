/**
 * 通用 Fisher-Yates 洗牌副本：返回新数组，不修改入参。
 *
 * 用途：歌单详情页 / 网易云歌单页 / B 站合集页的「随机播放」按钮 ——
 * 只在页面层洗一份列表副本交给播放器铺队列，不改 MusicPlayer 内核
 * （内核的 shuffle 私有，且随机播放模式与「一次性随机铺队」语义不同）。
 *
 * 泛型而非 Track[]：网易云预览页的歌曲是 ExternalSong[]，与本地 Track[]
 * 结构不同，洗牌逻辑本身与元素类型无关。
 */
export function shuffledCopy<T>(list: T[]): T[] {
  const out: T[] = list.slice();
  for (let i: number = out.length - 1; i > 0; i--) {
    const j: number = Math.floor(Math.random() * (i + 1));
    const tmp: T = out[i];
    out[i] = out[j];
    out[j] = tmp;
  }
  return out;
}
