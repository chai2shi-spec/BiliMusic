/**
 * 歌单页「唱片架」视图（对应 design/歌单页-唱片架-原型.html）：
 *
 * 歌单是立在层板上的唱片封套 —— 曲目越多脊背越厚越高，竖排歌单名 + 曲目数；
 * 末尾虚线槽新建歌单。交互契约（与原型一致）：
 *   · 点脊背 → 封套从脊背位置「抽」出来放大成方形大封面（FLIP 飞行动画），
 *     其余封套压暗、架子锁定滚动、遮罩接管点击；
 *   · 取碟态左右拖动大封面 → 松手超过阈值换上一张 / 下一张（收一张再抽一张）；
 *   · 取碟态上滑 / 点大封面 / 点「打开歌单」→ 进入歌单详情（onOpen）；
 *   · 取碟态点其它任意位置（遮罩：空白 / 层板 / 其它脊背 / 提示）→ 放回架上；
 *   · 信息区（架子下方）：空手显示统计与指引；取碟后显示歌单名 / N 首 · 时长 /
 *     播放全部 / 打开歌单 / ⋯ 菜单（页面 playlistMenuItems 直通）。
 *
 * 布局：根 Stack 全屏；内部 Column = 顶部让位（barHeight）+ 架子区（rackZoneH）+
 * 信息区（layoutWeight 1）+ 底部让位（bottomInset，让开全局迷你播放栏与页签栏）。
 * 大图作为根 Stack 直接子节点绝对定位（position），坐标以根 Stack 原点为基准；
 * 取碟起点用 componentUtils.getRectangleById 现取脊背矩形（px → vp）。
 *
 * ⚠️ 所有延时回调先判 alive（aboutToDisappear 置 false）与状态是否已变 ——
 * 换碟 / 收碟 / 切视图都存在「定时器还没跑完状态已被外部改掉」的竞态。
 */

import { componentUtils } from '@kit.ArkUI';
import { Playlist, Track } from '../model/MusicModels';
import { CoverImage } from './CoverImage';
import { DownloadsShelfCard } from './DownloadsShelfCard';
import { DiaryShelfCards } from './DiaryShelfCards';
import { toThumbUrl, formatDurationText } from '../utils/TextUtil';
import { ThemeState } from '../common/state/ThemeState';
import { UiSettingsState } from '../common/state/UiSettingsState';

/** 封套矩形（vp，相对唱片架根 Stack 左上角） */
interface SleeveRect {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** 脊背间距（vp，与原型的 5px 缝一致） */
const SLEEVE_GAP_VP: number = 5;
/** 层板厚（vp） */
const SHELF_BAR_H: number = 18;
/** 层板底距架子区底（vp） */
const SHELF_BAR_BOTTOM: number = 40;
/** 架子区底部预留给层板 + 提示的总高（Scroll 区高度 = 架子区高 - 此值） */
const SHELF_RESERVED: number = 58;
/** 大图（取出的封套）最大边长（vp） */
const FEATURE_MAX_VP: number = 236;
/** 黑胶可见比例：圆盘直径 = 封面边长，圆心对齐封面右缘 → 右方露出半圆 */
const VINYL_PEEK: number = 0.5;
/** 黑胶同心纹路（相对圆盘直径的百分比；偶数亮线 / 奇数暗线；只画封面挡不住的 80%~98.8% 环带） */
const VINYL_RINGS: string[] = [
  '80%', '81.6%', '83.2%', '84.8%', '86.4%', '88%',
  '89.6%', '91.2%', '92.8%', '94.4%', '96%', '97.6%', '98.8%'
];
/** 脊背封面原图绘制边长（vp，与原型 background-size:250px auto 一致） */
const SPINE_COVER_ART_VP: number = 250;
/** 原型 PLAYSLISTS 的横向裁切位（取 24%~72%，按 id 稳定散列取值） */
const SPINE_CROPS: number[] = [0.24, 0.34, 0.66, 0.52, 0.42, 0.58, 0.50, 0.72, 0.46];
/** 拖动换碟阈值：横向位移超过该值即换上一张 / 下一张（vp） */
const SWITCH_THRESHOLD_VP: number = 56;
/** 上滑进入歌单阈值：纵向上滑超过该值即进入详情（vp） */
const OPEN_THRESHOLD_VP: number = 56;
/** 换碟 / 上滑收尾后抑制 click 的时长（ms） */
const TAP_SUPPRESS_MS: number = 350;
/** 「最近播放」虚拟封套 id（与 hover/active key 同值；取碟/换碟复用同一套动画与信息区） */
const RECENT_ID: string = '__recent__';

@ComponentV2
export struct PlaylistShelf {
  /** 歌单数据（页面 this.playlists 透传，只读） */
  @Param playlists: Playlist[] = [];
  /** 顶部让位（safeTop + 标题行 56）：内容从 HDS 标题栏下方起排 */
  @Param barHeight: number = 0;
  /** 底部让位（CONTENT_END_OFFSET + safeBottom）：让开迷你播放栏与页签栏 */
  @Param bottomInset: number = 0;
  /** 底部安全区高度（vp）：取碟态曲目列表延伸到安全区上沿 */
  @Param safeBottom: number = 0;
  /** 歌单菜单项（页面 playlistMenuItems 直通：重命名 / 下载 / 删除等） */
  @Param menuItems: (p: Playlist) => MenuElement[] = (_p: Playlist): MenuElement[] => [];
  /** 进入歌单（点大图 / 「打开歌单」/ 上滑）：页面走 openPlaylist（含订阅歌单分流） */
  @Param onOpen: (p: Playlist) => void = (_p: Playlist): void => {};
  /** 播放全部：页面负责 MusicPlayer.playAll + toast（空歌单由页面提示） */
  @Param onPlay: (p: Playlist) => void = (_p: Playlist): void => {};
  /** 播放单曲：取碟态曲目列表条目点击，页面负责 openCollectionOrPlay / playTrack */
  @Param onPlayTrack: (p: Playlist, t: Track) => void = (_p: Playlist, _t: Track): void => {};
  /** 新建歌单：架子末尾虚线槽 → 页面新建弹窗 */
  @Param onCreate: () => void = (): void => {};
  /** 系统返回放回请求 seq（Index.onBackPress 递增，取碟态下消费 → 收碟） */
  @Param exitRequest: number = 0;
  /** 取碟态变化通知（页面写 AppStorage 供 Index.onBackPress 判定返回语义） */
  @Param onTakenChanged: (taken: boolean) => void = (_taken: boolean): void => {};
  /** 是否在架子下方显示搜索入口（隐藏首页页签时由页面开启） */
  @Param showSearchEntry: boolean = false;
  /** 点击搜索入口：页面跳转搜索二级页 */
  @Param onSearch: () => void = (): void => {};
  /** 最近播放曲目数（架子最左的「最近播放」唱片显示用） */
  @Param recentCount: number = 0;
  /** 最近播放曲目（取碟时封面 = 第一首封面，曲目列表 / 播放全部用；最近在前） */
  @Param recentTracks: Track[] = [];
  /** 打开「最近播放」页（点大图 / 「打开」/ 上滑） */
  @Param onOpenRecent: () => void = (): void => {};
  /** 长按拖动脊背调整歌单顺序（只能在最近播放与新建槽之间移动）：页面落库 */
  @Param onReorderPlaylist: (id: string, toIndex: number) => void = (_id: string, _to: number): void => {};
  theme: ThemeState = ThemeState.instance();
  uiSettings: UiSettingsState = UiSettingsState.instance();

  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }

  @Computed
  get themeOn(): string {
    return this.theme.themeOn;
  }

  @Computed
  get themeSurface(): string {
    return this.theme.themeSurface;
  }

  /** 取出的封套 id（'' = 空手架子态）：驱动遮罩 / 其余压暗 / 信息区 */
  @Local selectedId: string = '';
  /** 大图对应歌单 id（收碟动画期间 selectedId 已清、flyId 仍保留到飞回结束） */
  @Local flyId: string = '';
  /** 大图是否挂载 */
  @Local flyShown: boolean = false;
  /** 大图几何（vp，绝对定位在根 Stack，坐标含顶部让位） */
  @Local flyX: number = 0;
  @Local flyY: number = 0;
  @Local flyW: number = 0;
  @Local flyH: number = 0;
  /** 大图绕 Y 轴倾角：展开前 -58°（像脊背侧立）→ 0° */
  @Local flyRot: number = 0;
  /** 大图收尾淡出透明度（1 = 正常；收碟末段交叉淡出，避免卸载瞬间突兀） */
  @Local flyAlpha: number = 1;
  /** 黑胶相对封面宽度的横向位置系数：VINYL_PEEK = 右方露出半圆，0 = 完全移入封面背后 */
  @Local vinylShift: number = VINYL_PEEK;
  /** 收碟过渡进行中：期间禁点击/手势与重入 */
  @Local flyClosing: boolean = false;
  /** 拖动跟手偏移（vp） */
  @Local dragDx: number = 0;
  @Local dragDy: number = 0;
  /** 手势方向：0 未定 / 1 横向换碟 / 2 纵向进详情 */
  @Local dragMode: number = 0;
  /** 根容器实测宽高（vp，onAreaChange 回写） */
  @Local rootW: number = 0;
  @Local rootH: number = 0;
  /** 「⋯」菜单开关（展开锚点的歌单 id，'' = 关） */
  @Local menuOpenId: string = '';
  /** 鼠标悬停 / 按压中的脊背 id（PC 上还原原型 hover 提亮与 active 缩放） */
  @Local hoverId: string = '';
  @Local activeId: string = '';
  /** 长按拖动排序：被拖歌单 id（'' = 未拖） */
  @Local shelfDragId: string = '';
  /** 长按拖动：跟手横向位移（vp） */
  @Local shelfDragDx: number = 0;
  /** 长按拖动：其余脊背让位偏移（按 playlists 下标，数组整体换表驱动刷新） */
  @Local shelfDragShifts: number[] = [];
  /** 长按拖动：起始 / 当前目标下标（-1 = 无） */
  @Local shelfDragFrom: number = -1;
  @Local shelfDragOver: number = -1;
  /** 长按拖动是否已产生位移（长按后原地松手不算拖动） */
  private shelfDragMoved: boolean = false;
  /** 拖动排序落库延时计时器（-1 = 无） */
  private shelfDragTimer: number = -1;

  private rackScroller: Scroller = new Scroller();
  /** 组件存活标记：延时回调先判它（切到列表视图时本组件被卸载） */
  private alive: boolean = true;
  /** 大图动画计时器（-1 = 无）：expand / deselect / switchTo 共用一个槽 */
  private flyTimer: number = -1;
  /** 拖动 / 上滑收尾后抑制 click（松开手指的 click 不误触「打开歌单」） */
  private suppressTapUntil: number = 0;

  aboutToAppear(): void {
    this.onTakenChanged(this.selectedId.length > 0);
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.clearFlyTimer();
    this.clearShelfDragTimer();
    this.onTakenChanged(false);
  }

  /** 取碟态变化：同步到 AppStorage，供 Index.onBackPress 判定返回 = 放回唱片架 */
  @Monitor('selectedId')
  onSelectedChanged(m: IMonitor): void {
    this.onTakenChanged(this.selectedId.length > 0);
  }

  /** 系统返回（Index.onBackPress 派发）：取碟态先放回唱片架，不退出应用 */
  @Monitor('exitRequest')
  onExitRequestChanged(m: IMonitor): void {
    if (this.selectedId.length > 0) {
      this.deselect();
    }
  }

  /** 歌单被删 / 改名 / 曲目变化（refresh 后）：选中项不在列表里就强制收碟 */
  @Monitor('playlists')
  onPlaylistsChanged(m: IMonitor): void {
    if (this.selectedId.length > 0 && this.byId(this.selectedId) === null) {
      this.clearFlyTimer();
      this.selectedId = '';
      this.flyId = '';
      this.flyShown = false;
      this.flyAlpha = 1;
      this.menuOpenId = '';
      return;
    }
    if (this.menuOpenId.length > 0 && this.byId(this.menuOpenId) === null) {
      this.menuOpenId = '';
    }
  }

  /** 最近播放清空（refresh 后）：正在看「最近播放」就强制收碟 */
  @Monitor('recentTracks')
  onRecentTracksChanged(m: IMonitor): void {
    if (this.selectedId === RECENT_ID && this.recentTracks.length === 0) {
      this.clearFlyTimer();
      this.selectedId = '';
      this.flyId = '';
      this.flyShown = false;
      this.flyAlpha = 1;
      this.menuOpenId = '';
    }
  }

  private clearFlyTimer(): void {
    if (this.flyTimer >= 0) {
      clearTimeout(this.flyTimer);
      this.flyTimer = -1;
    }
  }

  private clearShelfDragTimer(): void {
    if (this.shelfDragTimer >= 0) {
      clearTimeout(this.shelfDragTimer);
      this.shelfDragTimer = -1;
    }
  }

  // ================= 长按拖动排序（最近播放与新建槽固定，移动范围仅限中间的普通歌单） =================

  private indexOfPlaylist(id: string): number {
    for (let i: number = 0; i < this.playlists.length; i++) {
      if (this.playlists[i].id === id) {
        return i;
      }
    }
    return -1;
  }

  /** 若把 from 号歌单移动到 to 号位置，其最终左缘相对歌单列表起点的 x（vp） */
  private shelfLeftAfterMove(from: number, to: number): number {
    let x: number = 0;
    let count: number = 0;
    for (let k: number = 0; k < this.playlists.length; k++) {
      if (k === from) {
        continue;
      }
      if (count === to) {
        break;
      }
      x += this.sleeveWOf(this.playlists[k], this.maxSleeveH) + SLEEVE_GAP_VP;
      count++;
    }
    return x;
  }

  /** 拖动位移 dx 下应落到的目标下标（按与各候选槽中心最近判定） */
  private shelfDragTargetIndex(dx: number): number {
    const n: number = this.playlists.length;
    const from: number = this.shelfDragFrom;
    if (n <= 1 || from < 0 || from >= n) {
      return from;
    }
    const w: number = this.sleeveWOf(this.playlists[from], this.maxSleeveH);
    const origLeft: number = this.shelfLeftAfterMove(from, from);
    const center: number = origLeft + w / 2 + dx;
    let best: number = from;
    let bestDist: number = Number.MAX_VALUE;
    for (let j: number = 0; j < n; j++) {
      const left: number = this.shelfLeftAfterMove(from, j);
      const dist: number = Math.abs(center - (left + w / 2));
      if (dist < bestDist) {
        bestDist = dist;
        best = j;
      }
    }
    return best;
  }

  /** 其余脊背让位偏移数组：目标在右则区间左移一格，在左则区间右移一格 */
  private computeShelfShifts(from: number, to: number): number[] {
    const n: number = this.playlists.length;
    const shifts: number[] = [];
    for (let i: number = 0; i < n; i++) {
      shifts.push(0);
    }
    if (from < 0 || from >= n || to < 0 || to >= n || to === from) {
      return shifts;
    }
    const span: number = this.sleeveWOf(this.playlists[from], this.maxSleeveH) + SLEEVE_GAP_VP;
    if (to > from) {
      for (let k: number = from + 1; k <= to; k++) {
        shifts[k] = -span;
      }
    } else {
      for (let k: number = to; k < from; k++) {
        shifts[k] = span;
      }
    }
    return shifts;
  }

  /** 长按触发：进入拖动排序（取碟态 / 收碟中不响应） */
  private startShelfDrag(p: Playlist): void {
    if (this.selectedId.length > 0 || this.flyShown || this.flyClosing) {
      return;
    }
    const index: number = this.indexOfPlaylist(p.id);
    if (index < 0) {
      return;
    }
    this.clearShelfDragTimer();
    this.suppressTapUntil = Date.now() + 600;
    this.hoverId = '';
    this.activeId = '';
    this.shelfDragId = p.id;
    this.shelfDragFrom = index;
    this.shelfDragOver = index;
    this.shelfDragDx = 0;
    this.shelfDragMoved = false;
    this.shelfDragShifts = this.computeShelfShifts(index, index);
  }

  /** 拖动中：跟手位移 + 重算目标槽 → 其余脊背让位动画 */
  private onShelfDragUpdate(event: GestureEvent): void {
    if (this.shelfDragId.length === 0 || this.shelfDragFrom < 0) {
      return;
    }
    const dx: number = event.offsetX;
    this.shelfDragMoved = true;
    this.shelfDragDx = dx;
    const nextOver: number = this.shelfDragTargetIndex(dx);
    if (nextOver !== this.shelfDragOver) {
      const from: number = this.shelfDragFrom;
      const shifts: number[] = this.computeShelfShifts(from, nextOver);
      this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, (): void => {
        this.shelfDragOver = nextOver;
        this.shelfDragShifts = shifts;
      });
    }
  }

  /** 长按手势结束：原地松手（未产生拖动位移）直接复位，不误触取碟 */
  private onShelfDragLongPressEnd(): void {
    if (this.shelfDragId.length > 0 && !this.shelfDragMoved) {
      this.cancelShelfDrag();
    }
  }

  /** 松手落位：立即提交新顺序（拖动节点与让位节点同帧归位，无跳变） */
  private finishShelfDrag(): void {
    if (this.shelfDragId.length === 0) {
      return;
    }
    const id: string = this.shelfDragId;
    const from: number = this.shelfDragFrom;
    const to: number = this.shelfDragOver;
    this.suppressTapUntil = Date.now() + TAP_SUPPRESS_MS;
    this.clearShelfDragTimer();
    this.resetShelfDragState();
    if (from >= 0 && to >= 0 && from !== to) {
      this.onReorderPlaylist(id, to);
    }
  }

  /** 手势取消：不提交顺序，仅复位 */
  private cancelShelfDrag(): void {
    if (this.shelfDragId.length === 0) {
      return;
    }
    this.suppressTapUntil = Date.now() + TAP_SUPPRESS_MS;
    this.clearShelfDragTimer();
    this.resetShelfDragState();
  }

  private resetShelfDragState(): void {
    this.shelfDragId = '';
    this.shelfDragFrom = -1;
    this.shelfDragOver = -1;
    this.shelfDragDx = 0;
    this.shelfDragShifts = [];
    this.shelfDragMoved = false;
  }

  /** 「最近播放」虚拟歌单：封面取第一首最近曲目，曲目为最近播放全量 */
  private recentAsPlaylist(): Playlist | null {
    if (this.recentTracks.length === 0) {
      return null;
    }
    const p: Playlist = {
      id: RECENT_ID,
      name: '最近播放',
      description: '',
      coverUrl: this.recentTracks[0].coverUrl ?? '',
      createdAt: '',
      updatedAt: '',
      tracks: this.recentTracks,
      upMid: '',
      upName: ''
    };
    return p;
  }

  private byId(id: string): Playlist | null {
    if (id === RECENT_ID) {
      return this.recentAsPlaylist();
    }
    for (let i: number = 0; i < this.playlists.length; i++) {
      if (this.playlists[i].id === id) {
        return this.playlists[i];
      }
    }
    return null;
  }

  /** 当前取出的歌单（无选中 / 已被删时 null） */
  private selectedItem(): Playlist | null {
    return this.selectedId.length > 0 ? this.byId(this.selectedId) : null;
  }

  // ================= 尺寸计算（全部由根实测尺寸推导） =================
  // ⚠️ 一律用 @Computed 属性（build / @Builder 内直接读属性，不包方法调用）：
  // ForEach 子项 @Builder 里的属性表达式只对「表达式中直接访问的响应式属性」
  // 建立依赖 —— 包进普通方法（this.xxx()）时 rootH / selectedId 变化不刷新
  // （真机实测：取碟后其余封套不压暗、封套尺寸不随窗口变化）。

  /** 可用高度：屏高扣掉顶栏让位与底部让位 */
  @Computed
  get availH(): number {
    return Math.max(0, this.rootH - this.barHeight - this.bottomInset);
  }

  /** 架子区高：可用高度的 60%，clamp [230, 420]（原型 432/844 的比例） */
  @Computed
  get rackZoneH(): number {
    return Math.round(Math.max(230, Math.min(420, this.availH * 0.60)));
  }

  /** 横向 Scroll 的高度（架子区高 - 层板与提示的预留） */
  @Computed
  get scrollH(): number {
    return Math.max(60, this.rackZoneH - SHELF_RESERVED);
  }

  /** 最厚封套高（曲目 ≥120 首）：clamp 上限 300，滚区留 8vp 呼吸 */
  @Computed
  get maxSleeveH(): number {
    return Math.max(140, Math.min(300, this.scrollH - 8));
  }

  /** 最薄封套高（空 / 少曲目）= 最厚 × 0.82 */
  @Computed
  get minSleeveH(): number {
    return Math.round(this.maxSleeveH * 0.82);
  }

  /** 厚度系数：曲目数 / 120（封顶 1）—— 曲目越多封套越厚越高 */
  private thicknessK(p: Playlist): number {
    return Math.min(p.tracks.length, 120) / 120;
  }

  /** 封套高（vp）：调用处把 this.maxSleeveH / this.minSleeveH 作为参数传入（见上方 ⚠️） */
  private sleeveHOf(p: Playlist, minH: number, maxH: number): number {
    const k: number = this.thicknessK(p);
    return Math.round(minH + (maxH - minH) * k);
  }

  /** 封套宽（vp）：同上，maxH 由调用处直接读 this.maxSleeveH 传入 */
  private sleeveWOf(p: Playlist, maxH: number): number {
    const k: number = this.thicknessK(p);
    return Math.round(maxH * (0.105 + k * 0.085));
  }

  /**
   * 竖排标题行高（vp）：按封套实高自适应。
   * 矮封套（横屏 / 小窗，封套仅 ~134vp）里 8 行 × 14vp 放不下会被裁成 5 字，
   * 这里按「可用高度 / 字数」压行高（clamp [9, 14]），字号 = 行高 - 1。
   * 调用处把 this.sleeveHOf(...) 结果作参数传入（保持 @Computed 依赖可见）。
   */
  /** 竖排标题字号：不再为塞下长标题压到 9fp（糊成一团），保底 11fp 超出用省略号 */
  private titleFontSize(p: Playlist, sleeveH: number): number {
    if (sleeveH >= 190) {
      return 13;
    }
    if (sleeveH >= 150) {
      return 12;
    }
    return 11;
  }

  /** 竖排行高：字号 × 1.15 吃下原型 letter-spacing .12em，同时给汉字留足笔画间隙 */
  private titleLineH(p: Playlist, sleeveH: number): number {
    return Math.round(this.titleFontSize(p, sleeveH) * 1.15);
  }

  /** 竖排标题最多显示行数：原型 max-height:calc(100% - 52px) */
  private titleMaxLines(p: Playlist, sleeveH: number): number {
    const lineH: number = this.titleLineH(p, sleeveH);
    return Math.max(2, Math.floor(Math.max(0, sleeveH - 52) / lineH));
  }

  /** 稳定裁切位：同一歌单每次进入脊背封面构图一致 */
  private spineCropOf(p: Playlist): number {
    let h: number = 0;
    for (let i: number = 0; i < p.id.length; i++) {
      h = (h * 31 + p.id.charCodeAt(i)) & 0xffff;
    }
    return SPINE_CROPS[h % SPINE_CROPS.length];
  }

  /** 封面左偏移：模拟 background-position: <crop>% 50% + background-size:250px auto */
  private spineCoverX(sleeveW: number, crop: number): number {
    return (sleeveW - SPINE_COVER_ART_VP) * crop;
  }

  /** 封面垂直居中偏移 */
  private spineCoverY(sleeveH: number): number {
    return (sleeveH - SPINE_COVER_ART_VP) / 2;
  }

  /** 选中态其余封套向两侧让位：按在选中项左/右决定 ±8vp（原型 push-l / push-r） */
  private spinePushOf(p: Playlist): number {
    if (this.selectedId.length === 0 || this.selectedId === p.id) {
      return 0;
    }
    if (this.selectedId === RECENT_ID) {
      return 8;
    }
    let selIdx: number = -1;
    let curIdx: number = -1;
    for (let i: number = 0; i < this.playlists.length; i++) {
      if (this.playlists[i].id === this.selectedId) {
        selIdx = i;
      }
      if (this.playlists[i].id === p.id) {
        curIdx = i;
      }
    }
    if (selIdx < 0 || curIdx < 0) {
      return 0;
    }
    return curIdx < selIdx ? -8 : 8;
  }

  /**
   * 竖排标题：逐字换行（ArkTS Text 无 writing-mode，中文逐字换行最接近竖排）。
   * 去掉空白字符：「Lo-fi 自习室」→「Lo-fi自习室」8 字，恰好不因空格行浪费一行。
   */
  private verticalName(name: string): string {
    const compact: string = name.replace(/\s+/g, '');
    return compact.split('').join('\n');
  }

  private countText(p: Playlist): string {
    return p.tracks.length > 0 ? `${p.tracks.length}` : '空';
  }

  /** 取碟态大图边长：根宽的 58%、可用高的 42%、架子区高度适配、上限 236，下限 120 */
  private featureSize(): number {
    return Math.max(120, Math.min(FEATURE_MAX_VP,
      Math.min(this.rootW * 0.58, this.availH * 0.42, this.rackZoneH - 12)));
  }

  /** 大图目标位置：封面 + 右半黑胶整体水平居中，落在架子区偏上 */
  private featureTargetX(s: number): number {
    return Math.round((this.rootW - s * (1 + VINYL_PEEK)) / 2);
  }

  /** 大图目标纵坐标：架子区内垂直适配，上下各留 8vp */
  private featureTargetY(s: number): number {
    const offset: number = Math.round((this.rackZoneH - s) * 0.30);
    const maxOffset: number = Math.max(8, this.rackZoneH - s - 8);
    return this.barHeight + Math.max(8, Math.min(maxOffset, offset));
  }

  // ================= 矩形测量（px → vp） =================

  /** 按组件 id 取窗口矩形（vp）；未挂载 / 不可见返回 null（getRectangleById 异常也兜住） */
  private rectOfId(id: string): SleeveRect | null {
    try {
      const info: componentUtils.ComponentInfo =
        this.getUIContext().getComponentUtils().getRectangleById(id);
      const w: number = this.getUIContext().px2vp(info.size.width);
      const h: number = this.getUIContext().px2vp(info.size.height);
      if (w <= 0 || h <= 0) {
        return null;
      }
      const r: SleeveRect = {
        x: this.getUIContext().px2vp(info.windowOffset.x),
        y: this.getUIContext().px2vp(info.windowOffset.y),
        w: w,
        h: h
      };
      return r;
    } catch (err) {
      return null;
    }
  }

  /** 某张脊背相对根 Stack 的矩形（飞行起止点）；取不到返回 null */
  private sleeveRect(id: string): SleeveRect | null {
    const root: SleeveRect | null = this.rectOfId('pl_shelf_root');
    const compId: string = id === RECENT_ID ? 'pl_shelf_recent' : 'pl_shelf_' + id;
    const s: SleeveRect | null = this.rectOfId(compId);
    if (root === null || s === null) {
      return null;
    }
    const r: SleeveRect = { x: s.x - root.x, y: s.y - root.y, w: s.w, h: s.h };
    return r;
  }

  // ================= 取碟 / 收碟 / 换碟 =================

  /** 点脊背：取碟（已取碟时由遮罩接管，不会走到这里） */
  private onSleeveTap(p: Playlist): void {
    if (Date.now() < this.suppressTapUntil || this.flyShown || this.shelfDragId.length > 0) {
      return;
    }
    this.expandFrom(p);
  }

  /** 抽出：大图从脊背矩形（rotateY -58°）飞到居中的方形大图（rotateY 0°） */
  private expandFrom(p: Playlist): void {
    this.clearFlyTimer();
    const s: number = this.featureSize();
    const tx: number = this.featureTargetX(s);
    const ty: number = this.featureTargetY(s);
    const home: SleeveRect | null = this.sleeveRect(p.id);
    this.selectedId = p.id;
    this.flyId = p.id;
    this.flyShown = true;
    this.flyAlpha = 1;
    this.flyClosing = false;
    // 黑胶先藏于封面背后（vinylShift=0），待封面飞至大图落位后再向右滑出半圆
    this.vinylShift = 0;
    this.dragMode = 0;
    this.dragDx = 0;
    this.dragDy = 0;
    this.menuOpenId = '';
    if (home === null) {
      // 兜底：取不到脊背矩形（极少数未布局场景）→ 原地按大图尺寸直接出现
      this.flyX = tx;
      this.flyY = ty;
      this.flyW = s;
      this.flyH = s;
      this.flyRot = 0;
      this.flyTimer = setTimeout((): void => {
        this.flyTimer = -1;
        if (!this.alive || this.selectedId !== p.id || this.flyClosing) {
          return;
        }
        this.getUIContext().animateTo({ duration: 200, curve: Curve.FastOutSlowIn }, (): void => {
          this.vinylShift = VINYL_PEEK;
        });
      }, 20);
      return;
    }
    this.flyX = home.x;
    this.flyY = home.y;
    this.flyW = home.w;
    this.flyH = home.h;
    this.flyRot = -58;
    // 下一拍起过渡：先让「脊背起点帧」真正落树，animateTo 才有可动画的起点
    this.flyTimer = setTimeout((): void => {
      this.flyTimer = -1;
      if (!this.alive || this.selectedId !== p.id) {
        return;
      }
      this.getUIContext().animateTo({ duration: 360, curve: Curve.FastOutSlowIn }, (): void => {
        this.flyX = tx;
        this.flyY = ty;
        this.flyW = s;
        this.flyH = s;
        this.flyRot = 0;
      });
      // 封面落位后黑胶再从封面右侧滑出半圆（固定尺寸纯平移，不随 FLIP 由小变大）
      this.flyTimer = setTimeout((): void => {
        this.flyTimer = -1;
        if (!this.alive || this.selectedId !== p.id || this.flyClosing || !this.flyShown) {
          return;
        }
        this.getUIContext().animateTo({ duration: 200, curve: Curve.FastOutSlowIn }, (): void => {
          this.vinylShift = VINYL_PEEK;
        });
      }, 360);
    }, 20);
  }

  /**
   * 收碟（点遮罩 / 点其它任意位置 / 播放后）：取碟展开的反向过渡。
   * 与 expandFrom 同构：先保留选中态让当前帧落树（20ms），再把半圆黑胶滑入封面背后，
   * 然后 animateTo 飞回脊背、归位倾角；落位后末段淡出并清选中态卸载，避免点击事件里
   * 同步 animateTo + 大范围重建导致过渡被跳过而瞬间收起。
   */
  private deselect(): void {
    if (this.selectedId.length === 0 || this.flyClosing) {
      return;
    }
    this.menuOpenId = '';
    this.dragMode = 0;
    const cur: string = this.flyId;
    const home: SleeveRect | null = cur.length > 0 ? this.sleeveRect(cur) : null;
    if (!this.flyShown || home === null) {
      this.clearFlyTimer();
      this.selectedId = '';
      this.flyShown = false;
      this.flyId = '';
      this.flyAlpha = 1;
      this.flyClosing = false;
      this.vinylShift = VINYL_PEEK;
      this.dragDx = 0;
      this.dragDy = 0;
      return;
    }
    this.clearFlyTimer();
    this.flyClosing = true;
    this.flyTimer = setTimeout((): void => {
      if (!this.alive || this.selectedId !== cur || this.flyId !== cur) {
        this.flyTimer = -1;
        this.flyClosing = false;
        return;
      }
      // 先 200ms 把半圆黑胶滑入封面背后，再 320ms 飞回脊背并归位倾角
      this.getUIContext().animateTo({ duration: 200, curve: Curve.FastOutSlowIn }, (): void => {
        this.vinylShift = 0;
      });
      this.flyTimer = setTimeout((): void => {
        this.flyTimer = -1;
        if (!this.alive || this.selectedId !== cur || this.flyId !== cur) {
          this.flyClosing = false;
          return;
        }
        this.getUIContext().animateTo({ duration: 320, curve: Curve.FastOutSlowIn }, (): void => {
          this.flyX = home.x;
          this.flyY = home.y;
          this.flyW = home.w;
          this.flyH = home.h;
          this.flyRot = -58;
          this.dragDx = 0;
          this.dragDy = 0;
        });
        this.flyTimer = setTimeout((): void => {
          if (!this.alive) {
            this.flyTimer = -1;
            return;
          }
          this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, (): void => {
            this.flyAlpha = 0;
          });
          this.flyTimer = setTimeout((): void => {
            this.flyTimer = -1;
            if (!this.alive) {
              return;
            }
            if (this.flyId === cur) {
              this.selectedId = '';
              this.flyShown = false;
              this.flyId = '';
              this.flyAlpha = 1;
              this.flyClosing = false;
              this.vinylShift = VINYL_PEEK;
              this.dragDx = 0;
              this.dragDy = 0;
            }
          }, 170);
        }, 190);
      }, 200);
    }, 20);
  }

  /** 换碟：先把当前封套收回到它的脊背，再从下一张的脊背抽出（原型 collapse → expand） */
  private switchTo(nextId: string): void {
    const cur: string = this.flyId;
    const next: Playlist | null = this.byId(nextId);
    if (cur.length === 0 || next === null) {
      this.springBack();
      return;
    }
    if (cur === nextId) {
      this.springBack();
      return;
    }
    this.clearFlyTimer();
    this.suppressTapUntil = Date.now() + TAP_SUPPRESS_MS;
    this.menuOpenId = '';
    const home: SleeveRect | null = this.sleeveRect(cur);
    if (home === null) {
      this.flyShown = false;
      this.flyId = '';
      this.expandFrom(next);
      return;
    }
    this.getUIContext().animateTo({ duration: 230, curve: Curve.EaseIn }, (): void => {
      this.flyX = home.x;
      this.flyY = home.y;
      this.flyW = home.w;
      this.flyH = home.h;
      this.flyRot = -58;
      this.vinylShift = 0;
      this.dragDx = 0;
      this.dragDy = 0;
    });
    this.flyTimer = setTimeout((): void => {
      this.flyTimer = -1;
      if (!this.alive || this.selectedId !== cur) {
        return;
      }
      this.flyShown = false;
      this.flyId = '';
      this.expandFrom(next);
    }, 240);
  }

  /** 前后一张唱片 id（dir = 1 下一张 / -1 上一张，首尾循环；最近播放排在最前，空则跳过） */
  private neighborOf(id: string, dir: number): string {
    const ids: string[] = [];
    if (this.recentTracks.length > 0) {
      ids.push(RECENT_ID);
    }
    for (let i: number = 0; i < this.playlists.length; i++) {
      ids.push(this.playlists[i].id);
    }
    const n: number = ids.length;
    if (n === 0) {
      return '';
    }
    let idx: number = -1;
    for (let i: number = 0; i < n; i++) {
      if (ids[i] === id) {
        idx = i;
        break;
      }
    }
    if (idx < 0) {
      return '';
    }
    return ids[(idx + dir + n) % n];
  }

  /** 打开当前取出的歌单（点大图 / 「打开歌单」/ 上滑）：先收起大图再回调页面 */
  private openSelected(): void {
    const p: Playlist | null = this.selectedItem();
    if (p === null) {
      return;
    }
    this.clearFlyTimer();
    this.selectedId = '';
    this.flyId = '';
    this.flyShown = false;
    this.dragDx = 0;
    this.dragDy = 0;
    this.dragMode = 0;
    this.menuOpenId = '';
    if (p.id === RECENT_ID) {
      this.onOpenRecent();
    } else {
      this.onOpen(p);
    }
  }

  /** 播放全部：通知页面开始播放，封套落回架上 */
  private playSelected(): void {
    const p: Playlist | null = this.selectedItem();
    if (p === null) {
      return;
    }
    this.onPlay(p);
    this.deselect();
  }

  /** 取碟态点曲目条目：播放该曲并收碟（与「播放全部」同口径落回架上） */
  private playTrackAt(t: Track): void {
    if (this.flyClosing) {
      return;
    }
    const p: Playlist | null = this.selectedItem();
    if (p === null) {
      return;
    }
    this.onPlayTrack(p, t);
    this.deselect();
  }

  // ================= 大图手势（PanGesture：横向换碟 / 上滑进详情） =================

  private onPanStart(): void {
    if (this.flyClosing) {
      return;
    }
    this.dragMode = 0;
    this.dragDx = 0;
    this.dragDy = 0;
  }

  private onPanUpdate(event: GestureEvent): void {
    if (this.flyClosing) {
      return;
    }
    const dx: number = event.offsetX;
    const dy: number = event.offsetY;
    if (this.dragMode === 0) {
      if (Math.abs(dx) < 6 && Math.abs(dy) < 6) {
        return;
      }
      // 横竖分流：明显纵向（|dy| > |dx| × 1.15）→ 上滑进详情；否则横向换碟
      this.dragMode = Math.abs(dy) > Math.abs(dx) * 1.15 ? 2 : 1;
    }
    if (this.dragMode === 1) {
      this.dragDx = dx;
      this.dragDy = 0;
    } else {
      // 纵向只跟手上滑（下滑不跟手，松手原地不动）
      this.dragDx = 0;
      this.dragDy = dy < 0 ? dy : 0;
    }
  }

  private onPanEnd(): void {
    if (this.flyClosing) {
      return;
    }
    const mode: number = this.dragMode;
    const dx: number = this.dragDx;
    const dy: number = this.dragDy;
    this.dragMode = 0;
    if (mode === 1 && Math.abs(dx) > SWITCH_THRESHOLD_VP) {
      const nextId: string = this.neighborOf(this.flyId, dx < 0 ? 1 : -1);
      if (nextId.length > 0) {
        this.switchTo(nextId);
        return;
      }
    }
    if (mode === 2 && dy < -OPEN_THRESHOLD_VP) {
      this.suppressTapUntil = Date.now() + TAP_SUPPRESS_MS;
      this.openSelected();
      return;
    }
    this.springBack();
  }

  /** 拖拽回弹：未过阈值时把跟手位移动画归零 */
  private springBack(): void {
    this.dragMode = 0;
    if (this.dragDx === 0 && this.dragDy === 0) {
      return;
    }
    this.getUIContext().animateTo({ duration: 260, curve: Curve.FastOutSlowIn }, (): void => {
      this.dragDx = 0;
      this.dragDy = 0;
    });
  }

  // ================= 信息区文案 =================

  private idleText(): string {
    const n: number = this.playlists.length;
    let total: number = 0;
    for (let i: number = 0; i < n; i++) {
      total += this.playlists[i].tracks.length;
    }
    return `共 ${n} 张唱片 · ${total} 首`;
  }

  /** 当前取出的歌单曲目（未选中返回空数组） */
  private selectedTracks(): Track[] {
    const p: Playlist | null = this.selectedItem();
    return p !== null ? p.tracks : [];
  }

  private activeName(): string {
    const p: Playlist | null = this.selectedItem();
    return p !== null ? p.name : '';
  }

  /** 总时长文案：「N 首 · X 小时 Y 分 / Z 分钟」；曲目时长未知则只显示首数 */
  private activeMeta(): string {
    const p: Playlist | null = this.selectedItem();
    if (p === null) {
      return '';
    }
    if (p.tracks.length === 0) {
      return '空歌单 · 等你填歌';
    }
    let sec: number = 0;
    for (let i: number = 0; i < p.tracks.length; i++) {
      const d: number = p.tracks[i].duration;
      if (d > 0) {
        sec += d;
      }
    }
    const mins: number = Math.round(sec / 60);
    if (mins <= 0) {
      return `${p.tracks.length} 首`;
    }
    if (mins >= 60) {
      const h: number = Math.floor(mins / 60);
      const m: number = mins % 60;
      return `${p.tracks.length} 首 · ${h} 小时${m > 0 ? ' ' + m + ' 分' : ''}`;
    }
    return `${p.tracks.length} 首 · ${mins} 分钟`;
  }

  private selectedMenuItems(): MenuElement[] {
    const p: Playlist | null = this.selectedItem();
    return p !== null ? this.menuItems(p) : [];
  }

  private flyCoverUrl(): string {
    const p: Playlist | null = this.byId(this.flyId);
    return p !== null ? toThumbUrl(p.coverUrl, 512) : '';
  }

  // ================= UI =================

  /**
   * 单张脊背封套（可点击）：
   * 封面全出血作底色（横向窄条 → 天然像封套侧脊）+ 竖向暗角保证白字可读 +
   * 竖排歌单名 + 底部曲目数。整张封套 id 供 getRectangleById 取飞行起点。
   */
  @Builder
  Sleeve(p: Playlist): void {
    Stack({ alignContent: Alignment.Top }) {
      // 原型 .sleeve 底：#241f2b 深底上叠 0.96 不透明封面（250px 原尺寸 + 稳定裁切位）
      Row()
        .width('100%')
        .height('100%')
        .backgroundColor('#241F2B')
        .hitTestBehavior(HitTestMode.None)
      CoverImage({
        url: toThumbUrl(p.coverUrl, 512),
        imgWidth: SPINE_COVER_ART_VP,
        imgHeight: SPINE_COVER_ART_VP,
        imgRadius: 0,
        altText: ''
      })
        .position({
          x: this.spineCoverX(this.sleeveWOf(p, this.maxSleeveH), this.spineCropOf(p)),
          y: this.spineCoverY(this.sleeveHOf(p, this.minSleeveH, this.maxSleeveH))
        })
        .opacity(0.96)
        .hitTestBehavior(HitTestMode.None)
      // 原型 ::after 横向光泽：左缘 22% 白 → 16% 消失，58% 起向右渐入 50% 黑
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 90,
          colors: [
            ['rgba(255, 255, 255, 0.22)', 0.0],
            ['rgba(255, 255, 255, 0)', 0.16],
            ['rgba(0, 0, 0, 0)', 0.58],
            ['rgba(0, 0, 0, 0.5)', 1.0]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
      // 原型 ::after 纵向光泽：顶 10% 白 → 9% 消失，80% 起底部压黑 42%
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [
            ['rgba(255, 255, 255, 0.1)', 0.0],
            ['rgba(0, 0, 0, 0)', 0.09],
            ['rgba(0, 0, 0, 0)', 0.80],
            ['rgba(0, 0, 0, 0.42)', 1.0]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
      // 文字区局部暗带：中段 28% 黑，亮封面上的白字也保持对比度（两侧保留高光/暗角）
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 90,
          colors: [
            ['rgba(0, 0, 0, 0)', 0.0],
            ['rgba(0, 0, 0, 0.28)', 0.22],
            ['rgba(0, 0, 0, 0.28)', 0.78],
            ['rgba(0, 0, 0, 0)', 1.0]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
      // 原型 inset 1px 0 0 rgba(255,255,255,.16)：左侧 1vp 高光脊线
      Row()
        .width(1)
        .height('100%')
        .backgroundColor('rgba(255, 255, 255, 0.16)')
        .hitTestBehavior(HitTestMode.None)
      Column() {
        Text(this.verticalName(p.name))
          .fontSize(this.titleFontSize(p, this.sleeveHOf(p, this.minSleeveH, this.maxSleeveH)))
          .fontWeight(600)
          .fontColor('#FFFFFF')
          .lineHeight(this.titleLineH(p, this.sleeveHOf(p, this.minSleeveH, this.maxSleeveH)))
          .maxLines(this.titleMaxLines(p, this.sleeveHOf(p, this.minSleeveH, this.maxSleeveH)))
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .shadow({ radius: 4, color: 'rgba(0, 0, 0, 0.8)', offsetX: 0, offsetY: 1 })
        Blank()
        Text(this.countText(p))
          .fontSize(11)
          .fontWeight(600)
          .fontColor('rgba(255, 255, 255, 0.94)')
          .letterSpacing(0.4)
          .shadow({ radius: 3, color: 'rgba(0, 0, 0, 0.78)', offsetX: 0, offsetY: 1 })
      }
      .width('100%')
      .height('100%')
      .padding({ top: 12, bottom: 11, left: 1, right: 1 })
      .alignItems(HorizontalAlign.Center)
      .hitTestBehavior(HitTestMode.None)
    }
    .id('pl_shelf_' + p.id)
    .width(this.sleeveWOf(p, this.maxSleeveH))
    .height(this.sleeveHOf(p, this.minSleeveH, this.maxSleeveH))
    .borderRadius({ topLeft: 3, topRight: 3, bottomLeft: 1, bottomRight: 1 })
    .clip(true)
    .backgroundColor('#241F2B')
    .shadow({ radius: 14, color: 'rgba(0, 0, 0, 0.55)', offsetX: 0, offsetY: 8 })
    .translate({
      x: this.selectedId.length > 0 && this.selectedId !== p.id ? this.spinePushOf(p) : 0
    })
    .scale({
      x: this.activeId === p.id ? 0.97 : 1,
      y: this.activeId === p.id ? 0.97 : 1
    })
    // 原型选中态：其余封套 brightness(.42) saturate(.85) opacity(.62) + 向两侧让位；
    // hover 提亮 1.14、按压 0.97
    // ⚠️ 必须直接读 this.selectedId（不要包进方法）：ForEach 子项 @Builder 里的
    // 属性表达式只追踪「表达式中直接访问」的响应式属性（方法内读取不刷新）
    .brightness(this.selectedId.length > 0 && this.selectedId !== p.id
      ? 0.42 : (this.hoverId === p.id ? 1.14 : 1))
    .saturate(this.selectedId.length > 0 && this.selectedId !== p.id ? 0.85 : 1)
    .opacity(this.selectedId === p.id ? 0 : (this.selectedId.length > 0 ? 0.62 : 1))
    .animation({ duration: 280, curve: Curve.EaseOut })
    .onHover((isHover: boolean): void => {
      if (isHover) {
        this.hoverId = p.id;
      } else if (this.hoverId === p.id) {
        this.hoverId = '';
      }
    })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.activeId = p.id;
      } else if (this.activeId === p.id
        && (event.type === TouchType.Up || event.type === TouchType.Cancel)) {
        this.activeId = '';
      }
    })
    .onClick((): void => {
      this.onSleeveTap(p);
    })
    // 长按拖动排序：长按抬起 + 横向跟手；与 Scroll 并行（未长按时 Pan 不生效，正常横滑不受影响）
    .parallelGesture(
      GestureGroup(GestureMode.Parallel,
        LongPressGesture({ fingers: 1, repeat: false, duration: 380 })
          .onAction((): void => {
            this.startShelfDrag(p);
          })
          .onActionEnd((): void => {
            this.onShelfDragLongPressEnd();
          }),
        PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 1 })
          .onActionUpdate((event: GestureEvent): void => {
            this.onShelfDragUpdate(event);
          })
          .onActionEnd((): void => {
            this.finishShelfDrag();
          })
          .onActionCancel((): void => {
            this.cancelShelfDrag();
          })
      )
    )
    .accessibilityText(`${p.name}，${p.tracks.length > 0 ? p.tracks.length + ' 首' : '空歌单'}`)
    .accessibilityLevel('yes')
  }

  /** 架子最左的「最近播放」唱片：无封面，用主题色深底 + 时钟图标，点按进入最近播放页 */
  @Builder
  RecentSleeve(): void {
    Stack({ alignContent: Alignment.Top }) {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 180,
          colors: [
            [this.themePrimary, 0.0],
            ['rgba(0, 0, 0, 0.45)', 1.0]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
      // 左侧高光脊线（与普通封套同款语言）
      Row()
        .width(1)
        .height('100%')
        .backgroundColor('rgba(255, 255, 255, 0.24)')
        .hitTestBehavior(HitTestMode.None)
      Column() {
        SymbolGlyph($r('sys.symbol.clock'))
          .fontSize(16)
          .fontColor([Color.White])
          .shadow({ radius: 3, color: 'rgba(0, 0, 0, 0.6)', offsetX: 0, offsetY: 1 })
        Text(this.verticalName('最近播放'))
          .fontSize(this.recentTitleFontSize())
          .fontWeight(600)
          .fontColor('#FFFFFF')
          .lineHeight(this.recentTitleLineH())
          .maxLines(this.recentTitleMaxLines())
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .shadow({ radius: 4, color: 'rgba(0, 0, 0, 0.8)', offsetX: 0, offsetY: 1 })
        Blank()
        Text(this.recentCount > 0 ? `${this.recentCount}` : '空')
          .fontSize(11)
          .fontWeight(600)
          .fontColor('rgba(255, 255, 255, 0.94)')
          .letterSpacing(0.4)
          .shadow({ radius: 3, color: 'rgba(0, 0, 0, 0.78)', offsetX: 0, offsetY: 1 })
      }
      .width('100%')
      .height('100%')
      .padding({ top: 12, bottom: 11, left: 1, right: 1 })
      .alignItems(HorizontalAlign.Center)
      .hitTestBehavior(HitTestMode.None)
    }
    .id('pl_shelf_recent')
    .width(this.recentSleeveW())
    .height(this.recentSleeveH())
    .borderRadius({ topLeft: 3, topRight: 3, bottomLeft: 1, bottomRight: 1 })
    .clip(true)
    .backgroundColor('#241F2B')
    .shadow({ radius: 14, color: 'rgba(0, 0, 0, 0.55)', offsetX: 0, offsetY: 8 })
    .translate({
      x: this.selectedId.length > 0 && this.selectedId !== RECENT_ID ? -8 : 0
    })
    .scale({
      x: this.activeId === RECENT_ID ? 0.97 : 1,
      y: this.activeId === RECENT_ID ? 0.97 : 1
    })
    .brightness(this.selectedId.length > 0 && this.selectedId !== RECENT_ID
      ? 0.42 : (this.hoverId === RECENT_ID ? 1.14 : 1))
    .saturate(this.selectedId.length > 0 && this.selectedId !== RECENT_ID ? 0.85 : 1)
    .opacity(this.selectedId === RECENT_ID ? 0 : (this.selectedId.length > 0 ? 0.62 : 1))
    .animation({ duration: 280, curve: Curve.EaseOut })
    .onHover((isHover: boolean): void => {
      if (isHover) {
        this.hoverId = RECENT_ID;
      } else if (this.hoverId === RECENT_ID) {
        this.hoverId = '';
      }
    })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.activeId = RECENT_ID;
      } else if (this.activeId === RECENT_ID
        && (event.type === TouchType.Up || event.type === TouchType.Cancel)) {
        this.activeId = '';
      }
    })
    .onClick((): void => {
      // 无最近记录时仍直接进最近播放页（空态）；有记录时按唱片取碟（大图封面 = 第一首封面）
      const recent: Playlist | null = this.recentAsPlaylist();
      if (recent === null) {
        this.onOpenRecent();
        return;
      }
      this.onSleeveTap(recent);
    })
    .accessibilityText(`最近播放，${this.recentCount} 首`)
    .accessibilityLevel('yes')
  }

  /** 最近播放唱片高度：取最厚与最薄之间的固定中等厚度 */
  private recentSleeveH(): number {
    return Math.round(this.minSleeveH + (this.maxSleeveH - this.minSleeveH) * 0.55);
  }

  /** 最近播放唱片宽度：按与普通封套同一条厚度公式推导 */
  private recentSleeveW(): number {
    return Math.round(this.maxSleeveH * (0.105 + 0.55 * 0.085));
  }

  private recentTitleFontSize(): number {
    const h: number = this.recentSleeveH();
    if (h >= 190) {
      return 13;
    }
    if (h >= 150) {
      return 12;
    }
    return 11;
  }

  private recentTitleLineH(): number {
    return Math.round(this.recentTitleFontSize() * 1.15);
  }

  private recentTitleMaxLines(): number {
    const lineH: number = this.recentTitleLineH();
    return Math.max(2, Math.floor(Math.max(0, this.recentSleeveH() - 52) / lineH));
  }

  /** 架子末尾的虚线「＋ 新建」槽 */
  @Builder
  AddSleeve(): void {
    Column({ space: 4 }) {
      SymbolGlyph($r('sys.symbol.plus'))
        .fontSize(16)
        .fontColor([$r('app.color.text_tertiary')])
      Text('新建')
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'))
    }
    .width(46)
    .height(Math.round(this.maxSleeveH * 0.62))
    .justifyContent(FlexAlign.Center)
    .border({ width: 1, style: BorderStyle.Dashed, color: $r('app.color.text_disabled') })
    .borderRadius(4)
    .backgroundColor($r('app.color.bg_card'))
    .onClick((): void => {
      this.onCreate();
    })
    .accessibilityText('新建歌单')
    .accessibilityLevel('yes')
  }

  /** 层板：暖木色横条（顶亮底暗 + 内侧高光/暗边）+ 下方投影（原型 .shelf / .shelf::after） */
  @Builder
  ShelfBoard(): void {
    Column() {
      Stack({ alignContent: Alignment.TopStart }) {
        // 木纹底色：#57443b → #3a2c2c(32%) → #241b1f
        Row()
          .width('100%')
          .height('100%')
          .linearGradient({
            angle: 180,
            colors: [['#57443B', 0.0], ['#3A2C2C', 0.32], ['#241B1F', 1.0]]
          })
        // 顶缘 1px 暖白高光（原型 inset 0 1px 0 rgba(255,235,220,.3)）+ 底缘暗线
        Column() {
          Row()
            .width('100%')
            .height(1)
            .backgroundColor('rgba(255, 235, 220, 0.3)')
          Blank()
          Row()
            .width('100%')
            .height(1)
            .backgroundColor('rgba(0, 0, 0, 0.55)')
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.None)
      }
      .width('100%')
      .height(SHELF_BAR_H)
      .borderRadius(2)
      .shadow({ radius: 22, color: 'rgba(0, 0, 0, 0.55)', offsetX: 0, offsetY: 12 })

      // 原型 shelf::after：层板下 16vp 椭圆落影带
      Row()
        .width('100%')
        .height(16)
        .linearGradient({
          angle: 180,
          colors: [['rgba(0, 0, 0, 0.46)', 0.0], ['rgba(0, 0, 0, 0.18)', 0.45], ['rgba(0, 0, 0, 0)', 1.0]]
        })
    }
    .width('100%')
    .margin({ bottom: SHELF_BAR_BOTTOM - 16 })
  }

  /**
   * 取碟态黑胶圆盘：径向底色 + 角度反光 + 同心纹路 + 亮边 + 投影。
   * 直径 = 封面边长（flyW），圆心对齐封面右缘（x = flyW * 0.5）→ 封面右方露出半圆；
   * 取碟时先与封面重合（vinylShift=0）随 FLIP 一起抽出（藏于封面背后不露），
   * 落位后由 translate 向右滑出半圆；收碟反向先滑入再飞回。hitTestBehavior(None) 不抢点击/手势。
   */
  @Builder
  VinylDisc(): void {
    Stack({ alignContent: Alignment.Center }) {
      // 斜向高光（角度渐变）：两道主反光 + 两道弱反光，透明段留黑
      Column()
        .width('100%')
        .height('100%')
        .borderRadius('50%')
        .sweepGradient({
          center: ['50%', '50%'],
          start: 0,
          end: 360,
          rotation: 18,
          colors: [
            ['rgba(255, 255, 255, 0.26)', 0.0],
            ['rgba(255, 255, 255, 0)', 0.09],
            ['rgba(255, 255, 255, 0.13)', 0.24],
            ['rgba(255, 255, 255, 0)', 0.33],
            ['rgba(255, 255, 255, 0.22)', 0.53],
            ['rgba(255, 255, 255, 0)', 0.62],
            ['rgba(255, 255, 255, 0.11)', 0.795],
            ['rgba(255, 255, 255, 0)', 0.885],
            ['rgba(255, 255, 255, 0.26)', 1.0]
          ]
        })
      // 同心纹路：一明一暗交替；只覆盖 80%~98.8%，中心被封面遮住不需要画
      ForEach(VINYL_RINGS, (pct: string, i: number): void => {
        Column()
          .width(pct)
          .height(pct)
          .borderRadius('50%')
          .border({
            width: 1,
            color: i % 2 === 0 ? 'rgba(255, 255, 255, 0.105)' : 'rgba(0, 0, 0, 0.62)'
          })
      }, (pct: string, i: number): string => `${i}_${pct}`)
    }
    .id('pl_vinyl_disc')
    .width(this.flyW)
    .height(this.flyW)
    // 位置固定按露出半圆摆放；取碟/收碟由 translate 在封面背后与露出半圆间平移（position 组合值不参与过渡）
    .position({ x: this.flyW * VINYL_PEEK, y: 0 })
    .translate({ x: this.flyW * (this.vinylShift - VINYL_PEEK), y: 0 })
    .borderRadius('50%')
    .radialGradient({
      center: ['50%', '36%'],
      radius: '72%',
      colors: [
        ['#3a3542', 0.0],
        ['#1d1a22', 0.36],
        ['#0b0a0e', 1.0]
      ]
    })
    .border({ width: 1.5, color: 'rgba(255, 255, 255, 0.18)' })
    .shadow({ radius: 24, color: 'rgba(0, 0, 0, 0.9)', offsetX: 0, offsetY: 14 })
    .hitTestBehavior(HitTestMode.None)
  }

  /** 取碟大图：绝对定位在根 Stack 上（FLIP 飞行 + 拖动跟手 + 上滑/横向手势） */
  @Builder
  FlyCard(): void {
    Stack({ alignContent: Alignment.TopStart }) {
      // ① 黑胶：圆心对齐封面右缘（x = flyW * 0.5），右方露出半圆，垫在封面下层
      this.VinylDisc()
      // ② 封面：外层 Stack 负责圆角投影（落在黑胶上）；CoverImage 自身不变
      Stack() {
        CoverImage({
          url: this.flyCoverUrl(),
          fillParent: true,
          imgRadius: 10,
          altText: ''
        })
      }
      .width(this.flyW)
      .height(this.flyH)
      .borderRadius(10)
      .shadow({ radius: 18, color: 'rgba(0, 0, 0, 0.62)', offsetX: 6, offsetY: 8 })
    }
    .width(this.flyW)
    .height(this.flyH)
    .position({ x: this.flyX, y: this.flyY })
    .translate({ x: this.dragDx * 0.82, y: this.dragDy * 0.4 })
    .rotate({
      y: 1,
      angle: this.flyRot + this.dragDx * 0.035,
      centerX: '50%',
      centerY: '50%',
      perspective: 900
    })
    // 拖动跟手透明度：横向滑出 / 上滑越远越淡（最低 0.5）；收尾叠加 flyAlpha 淡出
    .opacity(Math.max(0.5,
      1 - Math.min(0.45, Math.abs(this.dragDx) / 620 + Math.max(0, -this.dragDy) / 420)) * this.flyAlpha)
    .shadow({ radius: 30, color: 'rgba(0, 0, 0, 0.55)', offsetX: 0, offsetY: 18 })
    .zIndex(30)
    .onClick((): void => {
      if (this.flyClosing || Date.now() < this.suppressTapUntil) {
        return;
      }
      this.openSelected();
    })
    .gesture(
      PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
        .onActionStart((): void => {
          this.onPanStart();
        })
        .onActionUpdate((event: GestureEvent): void => {
          this.onPanUpdate(event);
        })
        .onActionEnd((): void => {
          this.onPanEnd();
        })
        .onActionCancel((): void => {
          this.springBack();
        })
    )
  }

  /** 信息区：空手 = 统计指引；取碟 = 歌单名 / 副行 / 按钮 / 上滑提示（叠放交叉淡入） */
  @Builder
  InfoArea(): void {
    Stack({ alignContent: Alignment.TopStart }) {
      Scroll() {
        Column({ space: 12 }) {
        Row({ space: 8 }) {
          Row()
            .width(6)
            .height(6)
            .borderRadius(3)
            .backgroundColor(this.themePrimary)
          Text(this.idleText())
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        // 隐藏首页页签时：架子下方补一个入口式搜索框（样式同首页 SearchEntryRow）
        if (this.showSearchEntry) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.magnifyingglass'))
              .fontSize(18)
              .height(18)
              .fontColor([$r('app.color.text_secondary')])
            Text('搜索歌曲、歌单、UP主')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(1)
              .layoutWeight(1)
          }
          .width('100%')
          .height(44)
          .padding({ left: 16, right: 16 })
          .borderRadius(22)
          .backgroundColor($r('app.color.bg_card'))
          .border({ width: 0.5, color: $r('app.color.bg_divider') })
          .alignItems(VerticalAlign.Center)
          .stateStyles({
            pressed: { .backgroundColor($r('app.color.press_overlay')) },
            normal: { .backgroundColor($r('app.color.bg_card')) }
          })
          .onClick((): void => {
            this.onSearch();
          })
          .accessibilityText('搜索歌曲、歌单、UP主')
          .accessibilityLevel('yes')
        }

        // 下载卡片（顶栏下载图标移位至此）：搜索框下方，显示已下载首数与文件大小
        DownloadsShelfCard()

        // 关闭拾音页签后：已下载歌曲卡片下方补拾音摘要两卡（听歌节奏 + 本周标签）
        if (!this.uiSettings.showDiaryTabOn) {
          DiaryShelfCards()
        }
        }
        .width('100%')
        // 内容底部留出让位：滚到底时末张卡片仍能停在悬浮页签栏/手势区上方
        .padding({ left: 24, right: 24, top: 8, bottom: this.bottomInset })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height('100%')
      .align(Alignment.TopStart)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .opacity(this.selectedId.length > 0 ? 0 : 1)
      .visibility(this.selectedId.length > 0 ? Visibility.Hidden : Visibility.Visible)
      .animation({ duration: 200, curve: Curve.EaseOut })

      Column() {
        Text(this.activeName())
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Row({ space: 6 }) {
          Text(this.activeMeta())
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Button('播放全部')
            .type(ButtonType.Capsule)
            .height(30)
            .padding({ left: 12, right: 12 })
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .backgroundColor(this.themePrimary)
            .fontColor(this.themeOn)
            .onClick((): void => {
              this.playSelected();
            })
          Button(this.selectedId === RECENT_ID ? '打开最近' : '打开歌单')
            .type(ButtonType.Capsule)
            .height(30)
            .padding({ left: 12, right: 12 })
            .fontSize(12.5)
            .fontWeight(FontWeight.Medium)
            .backgroundColor(this.themeSurface)
            .fontColor(this.themePrimary)
            .onClick((): void => {
              this.openSelected();
            })
          if (this.selectedId !== RECENT_ID) {
            Button() {
              SymbolGlyph($r('sys.symbol.more'))
                .fontSize(15)
                .fontColor([this.themePrimary])
            }
            .type(ButtonType.Normal)
            .width(30)
            .height(30)
            .borderRadius(15)
            .backgroundColor(this.themeSurface)
            .accessibilityText('歌单操作')
            .onClick((): void => {
              this.menuOpenId = this.selectedId;
            })
            .bindMenu(this.menuOpenId.length > 0 && this.menuOpenId === this.selectedId,
              this.selectedMenuItems(), {
                placement: Placement.BottomRight,
                onDisappear: (): void => {
                  this.menuOpenId = '';
                }
              })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        .margin({ top: 4 })

        // 播放全部下方直接展示歌单曲目（取碟态）
        List() {
          ForEach(this.selectedTracks(), (t: Track, idx: number): void => {
            ListItem() {
              Row() {
                Text(`${idx + 1}`)
                  .fontSize(12)
                  .fontColor($r('app.color.text_tertiary'))
                  .width(24)
                Column() {
                  Text(t.title)
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  if (t.artist.length > 0) {
                    Text(t.artist)
                      .fontSize(12)
                      .fontColor($r('app.color.text_tertiary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .width('100%')
                      .margin({ top: 2 })
                  }
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                if (t.duration > 0) {
                  Text(formatDurationText(t.duration))
                    .fontSize(12)
                    .fontColor($r('app.color.text_tertiary'))
                    .margin({ left: 8 })
                }
              }
              .width('100%')
              .padding({ top: 7, bottom: 7 })
              .alignItems(VerticalAlign.Center)
              .stateStyles({
                pressed: { .backgroundColor('rgba(128, 128, 128, 0.12)') },
                normal: { .backgroundColor(Color.Transparent) }
              })
              .onClick((): void => {
                this.playTrackAt(t);
              })
            }
          }, (t: Track, idx: number): string => `${t.id}_${idx}`)
        }
        .layoutWeight(1)
        .width('100%')
        .margin({ top: 8 })
        .cachedCount(8)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        // 列表沉浸扩展进底部安全区后，末条仍需能滚出悬浮胶囊与手势区上方
        .contentEndOffset(this.bottomInset)
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 24, right: 24, top: 4 })
      .opacity(this.selectedId.length > 0 ? 1 : 0)
      .visibility(this.selectedId.length > 0 ? Visibility.Visible : Visibility.Hidden)
      .translate({ y: this.selectedId.length > 0 ? 0 : 10 })
      .animation({ duration: 240, curve: Curve.EaseOut })
    }
    .width('100%')
    .layoutWeight(1)
    // 取碟看封面态：标题上提收窄与书架的距离（层板位置保持不动，负外边距由剩余高度吃回，列表仍到底）
    .margin({ top: this.selectedId.length > 0 ? -28 : 0 })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        // 顶部让位：内容从 HDS 标题栏下方起排（透明占位，标题栏材质在其上方）
        Row()
          .width('100%')
          .height(this.barHeight)
          .flexShrink(0)

        // 架子区：横向滚动封套架 + 层板 + 提示 + 取碟遮罩
        Stack({ alignContent: Alignment.Bottom }) {
          Scroll(this.rackScroller) {
            Row({ space: SLEEVE_GAP_VP }) {
              this.RecentSleeve()
              ForEach(this.playlists, (p: Playlist, index: number): void => {
                // 外层包裹只负责长按拖动位移 / 让位 / 抬升层级（不带动画，跟手即时；内层选中动效不变）
                Stack({ alignContent: Alignment.TopStart }) {
                  this.Sleeve(p)
                }
                .translate({
                  x: this.shelfDragId === p.id ? this.shelfDragDx : (this.shelfDragShifts[index] ?? 0)
                })
                .scale({
                  x: this.shelfDragId === p.id ? 1.05 : 1,
                  y: this.shelfDragId === p.id ? 1.05 : 1
                })
                .zIndex(this.shelfDragId === p.id ? 10 : 0)
              }, (p: Playlist): string => `${p.id}_${p.name}_${p.tracks.length}`)
              this.AddSleeve()
            }
            .height('100%')
            .padding({ left: 22, right: 22 })
            .alignItems(VerticalAlign.Bottom)
          }
          .width('100%')
          .height(this.scrollH)
          .margin({ bottom: SHELF_RESERVED })
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
          // 取碟态 / 长按拖动排序期间锁定横向滚动
          .enableScrollInteraction(this.selectedId.length === 0 && this.shelfDragId.length === 0)

          this.ShelfBoard()

          // 取碟遮罩：盖住整个架子区（空白 / 层板 / 其它脊背）→ 点击即放回架上
          if (this.selectedId.length > 0) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('#01000000')
              .onClick((): void => {
                this.deselect();
              })
          }
        }
        .width('100%')
        .height(this.rackZoneH)

        this.InfoArea()
      }
      .width('100%')
      .height('100%')
      // 空手态信息区与取碟态曲目列表一并沉浸延伸进底部安全区（到底），
      // 底部让位由各自滚动内容尾部 padding / contentEndOffset 承担

      // 取碟大图：在根 Stack 顶层，坐标以根 Stack 原点为基准
      if (this.flyShown) {
        this.FlyCard()
        // 黑胶右半圆交互层：FlyCard 根宽只有封面宽，右半圆溢出其外，
        // 单独铺一层透明手势区承接同一套左右滑换碟 / 上滑进详情 / 点击打开歌单
        Column()
          .width(this.flyW * VINYL_PEEK)
          .height(this.flyH)
          .borderRadius({ topRight: this.flyW * VINYL_PEEK, bottomRight: this.flyW * VINYL_PEEK })
          .position({ x: this.flyX + this.flyW, y: this.flyY })
          .opacity(Math.max(0.5,
            1 - Math.min(0.45, Math.abs(this.dragDx) / 620 + Math.max(0, -this.dragDy) / 420)) * this.flyAlpha)
          .hitTestBehavior(this.selectedId.length > 0 && !this.flyClosing
            ? HitTestMode.Default : HitTestMode.None)
          .zIndex(31)
          .onClick((): void => {
            if (this.flyClosing || Date.now() < this.suppressTapUntil) {
              return;
            }
            this.openSelected();
          })
          .gesture(
            PanGesture({ fingers: 1, direction: PanDirection.All, distance: 5 })
              .onActionStart((): void => {
                this.onPanStart();
              })
              .onActionUpdate((event: GestureEvent): void => {
                this.onPanUpdate(event);
              })
              .onActionEnd((): void => {
                this.onPanEnd();
              })
              .onActionCancel((): void => {
                this.springBack();
              })
          )
      }
    }
    .id('pl_shelf_root')
    .width('100%')
    .height('100%')
    .onAreaChange((_old: Area, n: Area): void => {
      const w: Length = n.width;
      const h: Length = n.height;
      if (typeof w === 'number' && w !== this.rootW) {
        this.rootW = w;
      }
      if (typeof h === 'number' && h !== this.rootH) {
        this.rootH = h;
      }
    })
  }
}
