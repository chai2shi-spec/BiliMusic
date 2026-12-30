/**
 * 最近播放页：展示**本机播放记录**。
 *
 * 条数上限 100（LibraryStore 分片存储的真实上限），超出挤掉最旧的；
 * 只保留最近 7 天（LibraryStore.RECENT_KEEP_MS，按 playedAt 过滤）。
 * 页面上用 「最近 7 天 · N 首」显示真实条数。
 * 条目加载（PlaylistDetail 同款前端切片）：全量在 allTracks
 * （本地数据，不发请求），@State tracks 只装已揭示切片，onReachEnd 每次多放
 * RECENT_REVEAL_PAGE_SIZE 条；refresh() 重载保留已揭示条数（至少一批），
 * 移除 / 新增记录后列表不跳回第一批。
 * 历史由 MusicPlayer.loadAndPlay → LibraryStore.addRecentTrack 自动写入，
 * 这里只负责展示与回放：播放全部 / 单曲播放 / 加入队列 / 单条移除 / 清空。
 *
 * 顶栏为 HDS 沉浸光感标题栏（HdsNavDestination.titleBar，stackBuilder 承载
 * 标题 + 按钮行；返回键为 HDS 默认键）：avoidLayoutSafeArea 挡状态栏重叠，
 * 列表穿透让位（下载页同款顶部占位条目），滚动模糊由 HDS scrollEffectOpts 接管；
 * 侧滑返回是 Navigation 级能力，不受影响。
 *
 * 钉顶按钮行：「播放全部 / 清空」（仅在有播放记录时渲染）接在标题行下，
 * 不随内容滚出视口。
 */

import { Track, ITEM_DISPLAY_GRID, ITEM_DISPLAY_WIDE } from '../model/MusicModels';
import { ITEM_WIDE_CARD_EDGE } from '../common/constants/ItemWideCardTokens';
import { LibraryStore } from '../service/LibraryStore';
import { MusicPlayer } from '../player/MusicPlayer';
import { TrackItem } from '../components/TrackItem';
import { TrackCard } from '../components/TrackCard';
import { formatDurationText } from '../utils/TextUtil';
import { NAV_TITLE_BAR_HEIGHT } from '../utils/NavTitleStyle';
import {
  ButtonMaterialModifier,
  makeButtonMaterialModifier
} from '../utils/HeaderBarMaterial';
import { HdsNavDestination, BottomBuilderShowType } from '@kit.UIDesignKit';
import { HdsTitleBarStyle } from '../utils/HdsTitleBarStyle';
import {
  RESUME_MIN_SEC,
  RESUME_TAIL_SEC,
  CONTENT_END_OFFSET
} from '../common/Constants';
import { LayoutState } from '../common/state/LayoutState';
import { ThemeState } from '../common/state/ThemeState';
import { SignalsState } from '../common/state/SignalsState';
import { UiSettingsState } from '../common/state/UiSettingsState';
import {
  PairOf,
  PairDataSource,
  TWO_COL_GAP_VP,
  GRID_EDGE_PADDING_VP,
  TwoColumnLayout
} from '../common/utils/TwoColumnList';
import { ArrayDataSource } from '../utils/ArrayDataSource';
import { NAV_TRANSITION_MS, BUTTON_RADIUS_VP } from '../common/constants/InteractionConstants';
import { showAppToast } from '../components/AppToast';
import { showConfirm } from '../components/AppAlertDialog';
import { NavTitleRow } from '../components/NavTitleRow';
import { handleSubPageBackPress } from '../utils/SubPageBackPress';
import { TopGradientBlurOverlay, TopBlurProgressUpdater } from '../components/TopGradientBlurOverlay';
import { MaterialTokens } from '../common/style/MaterialTokens';
import { skipOutroSecOf } from '../service/IntroSkipStore';
import { AppPreferences } from '../preferences/AppPreferences';

/**
 * 标题栏按钮行（播放全部 / 清空）固定高：padding 4/8 + 按钮 32 = 44。
 * bottomBuilder 高度不自适应（官方约束），必须与行内容定高一致。
 */
const RECENT_ACTIONS_ROW_HEIGHT: number = 44;

/**
 * 前端切片每批揭示条数（PlaylistDetail.PD_REVEAL_PAGE_SIZE 同款）：
 * 全量在 allTracks（本地数据），@State tracks 只装切片，onReachEnd 多放一批。
 * 20 与歌单详情 / 排行榜页签口径一致。
 */
const RECENT_REVEAL_PAGE_SIZE: number = 20;

/** 配对行 LazyForEach 的 key：两列 id 拼接（缺右列用 'x' 占位） */
function pairKeyOf(pair: PairOf<Track>): string {
  return `${pair.first.id}|${pair.second !== null ? pair.second.id : 'x'}`;
}

@ComponentV2
export struct RecentPage {
  /**
   * 列表已揭示的曲目切片（PlaylistDetail 同款前端分页）：
   * 全量在 allTracks（LibraryStore 本地数据，不发请求），onReachEnd 每次多放
   * RECENT_REVEAL_PAGE_SIZE 条；refresh() 重载时保留已揭示的条数（至少一批），
   * 移除 / 新增记录后列表不跳回第一批。
   */
  @Local tracks: Track[] = [];
  /** 最近播放全量（读取真源）：播放全部 / 条数文案 / 空态判断都按全量算 */
  private allTracks: Track[] = [];
  /**
   * LazyForEach 驱动源：与 tracks 切片保持同步 —— refresh() 走整表重载
   * （libraryRev 变化 = 数据换新，含 lastPosSec 变化后的 heardText 刷新），
   * onReachEnd 走 append（只通知新增下标，滚动中不重建、不跳变）。
   */
  private trackSource: ArrayDataSource<Track> = new ArrayDataSource<Track>([]);
  /** 两列视图数据源（无状态视图）：trackSource 变化处显式 sync() */
  private trackPairs: PairDataSource<Track> = new PairDataSource<Track>(this.trackSource);
  /**
   * HDS 标题栏整体让位量（vp）= safeTop + 标题行 56 + 按钮行 44（有记录时）。
   * 标题行与 bottomBuilder 按钮行高度均为定值，无需实测——
   * 顶部占位条目（下载页同款）与空态 padding 直接绑定该值。
   */
  private barTotalHeight(): number {
    return this.safeTop + NAV_TITLE_BAR_HEIGHT
      + (this.allTracks.length > 0 ? RECENT_ACTIONS_ROW_HEIGHT : 0);
  }

  /**
   * 自绘顶栏渐变模糊层进度更新器 + 校准：onDidScroll / onScrollStop 命令式
   * 驱动 opacity（不标 @State，滚动高频回调零重建）；yOffset 0 →
   * TITLE_BLUR_END_VP 线性映射 0 → 1（updater 内截断，边缘回弹负偏移
   * 归零为死区）。
   */
  private topBlurUpdater: TopBlurProgressUpdater = new TopBlurProgressUpdater();

  private syncTopBlurProgress(): void {
    this.topBlurUpdater.setProgress(
      (this.listScroller.currentOffset()?.yOffset ?? 0) / MaterialTokens.TITLE_BLUR_END_VP);
  }

  layout: LayoutState = LayoutState.instance();
  theme: ThemeState = ThemeState.instance();
  signals: SignalsState = SignalsState.instance();
  uiSettings: UiSettingsState = UiSettingsState.instance();

  /**
   * 媒体库版本号：Storage 的写入是异步落盘，若本页在写入完成前就渲染过，
   * 只靠 aboutToAppear 那一次读取会一直停在空态。订阅版本号后，
   * 任何播放记录变更（新增 / 删除 / 清空）都会把本页重新拉一次。
   */
  @Computed get libraryRev(): number {
    return this.signals.libraryRev;
  }
  /** 状态栏高度（vp）：标题栏要整体落在状态栏下方，由本页自己顶下来 */
  @Computed get safeTop(): number {
    return this.layout.safeTop;
  }
  /** 底部安全区高度（vp）：NavDestination 默认扩到屏幕底，列表末尾要自己让开手势区 */
  @Computed get safeBottom(): number {
    return this.layout.safeBottom;
  }

  /** 主题色运行时值：「播放全部」按钮浅底 / 主色 / 深字跟随切色刷新 */
  @Computed get themePrimary(): string {
    return this.theme.themePrimary;
  }
  @Computed get themeSurface(): string {
    return this.theme.themeSurface;
  }
  @Computed get themeDeep(): string {
    return this.theme.themeDeep;
  }
  /** 当前断点（Index 常驻注册写入）：大屏上内容列收窄居中 */
  @Computed get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }
  /** 横竖屏（Index 常驻注册写入）：横屏宽屏时条目两列显示 */
  @Computed get isLandscape(): boolean {
    return this.layout.isLandscape;
  }

  /** 横屏宽屏（窗口 ≥600vp 的横屏）时条目两列显示；竖屏 / 窄窗口单列不变 */
  private isTwoCol(): boolean {
    return TwoColumnLayout.isActive(this.currentBreakpoint, this.isLandscape);
  }

  /** 条目展示（外观设置「条目展示」）：长条（默认）/ 大封面双列网格 */
  @Computed get itemDisplay(): string {
    return this.uiSettings.itemDisplayStyle;
  }

  /** 大封面模式：条目以双列网格卡（TrackCard）渲染，竖屏 / 横屏均双列 */
  private isGrid(): boolean {
    return this.itemDisplay === ITEM_DISPLAY_GRID;
  }

  /** 16:9 长条卡片模式（长条型布局，TrackItem 内部切宽卡片） */
  private isWide(): boolean {
    return this.itemDisplay === ITEM_DISPLAY_WIDE;
  }
  private player: MusicPlayer = MusicPlayer.getInstance();

  /** 曲目列表滚动控制器：bindToScrollable 绑给 HDS 标题栏驱动滚动模糊 */
  private listScroller: Scroller = new Scroller();
  /** 按钮（播放全部 / 清空）沉浸光感材质修饰器：26+ 生效，低版本 no-op 显实色兜底 */
  private buttonMaterial: ButtonMaterialModifier = makeButtonMaterialModifier();

  /**
   * 子页转场的横移量（相对页面自身宽度）：常驻 '0%'，
   * 转场代理里按 push/pop 方向临时改写（见 navTransitionDelegate）。
   */
  @Local navTransX: string = '0%';

  aboutToAppear(): void {
    // 挂载前先存当前偏移对应的进度（updater 未挂载只存值，
    // 挂载时 initializeModifier 补上），防「已滚过再进页」首帧缺模糊。
    this.syncTopBlurProgress();
    this.refresh();
  }

  /**
   * 子页转场（customTransition 代理）：从右滑入 slow(400ms) EaseOut。
   * · push 入场：先把页面挪到屏幕右侧外（'100%'），event 闭包内回到 '0%'，
   *   系统按闭包内的状态变化生成 400ms EaseOut 过渡；
   * · pop 出场（含侧滑返回手势触发的返回）：反向滑回右侧，与手势方向一致；
   * · 其余场景（本页被上层页覆盖 / 上层页返回后重新露出）返回 undefined，
   *   走系统默认转场。
   */
  private navTransitionDelegate(op: NavigationOperation,
    isEnter: boolean): Array<NavDestinationTransition> | undefined {
    if (op === NavigationOperation.PUSH && isEnter) {
      this.navTransX = '100%';
      const enter: NavDestinationTransition = {
        duration: NAV_TRANSITION_MS,
        curve: Curve.EaseOut,
        event: (): void => {
          this.navTransX = '0%';
        }
      };
      const transitions: Array<NavDestinationTransition> = [enter];
      return transitions;
    }
    if (op === NavigationOperation.POP && !isEnter) {
      const exit: NavDestinationTransition = {
        duration: NAV_TRANSITION_MS,
        curve: Curve.EaseOut,
        event: (): void => {
          this.navTransX = '100%';
        }
      };
      const transitions: Array<NavDestinationTransition> = [exit];
      return transitions;
    }
    return undefined;
  }

  /** 媒体库版本号变化（@SyncMonitor 入口，V2）：任何播放记录变更重拉本页 */
  @SyncMonitor('libraryRev')
  onLibraryChanged(m: IMonitor): void {
    this.refresh();
  }

  private refresh(): void {
    const list: Track[] = LibraryStore.getRecentTracks();
    console.info(`recent page refresh: ${list.length} tracks`);
    this.allTracks = list;
    // 揭示切片：保留已看过的条数（移除 / 清空 / 新增记录重载后列表不跳回第一批），
    // 至少一批；清空时 list.length = 0，切片自然归零
    const keep: number = Math.max(this.tracks.length, RECENT_REVEAL_PAGE_SIZE);
    this.tracks = list.slice(0, Math.min(keep, list.length));
    this.trackSource.reload(this.tracks);
    this.trackPairs.sync();
  }

  /** 是否还有未揭示的记录（底部状态行与 onReachEnd 闸门共用） */
  private hasMoreTracks(): boolean {
    return this.tracks.length < this.allTracks.length;
  }

  /**
   * List 的 onReachEnd（PlaylistDetail 同款，纯前端切片不发请求）：
   * 每次多放一批；没有下一批时直接返回（短列表首帧布局触发的空回调不做事）。
   */
  private onReachEnd(): void {
    if (this.tracks.length >= this.allTracks.length) {
      return;
    }
    // 增量揭示（SearchPage.revealMoreRanking 同款）：push 揭示区间，
    // LazyForEach 走 append（只通知新增下标，可视区已建节点不重建），
    // 两列视图无状态、显式 sync。
    const from: number = this.tracks.length;
    const next: number = Math.min(from + RECENT_REVEAL_PAGE_SIZE,
      this.allTracks.length);
    const added: Track[] = [];
    for (let i = from; i < next; i++) {
      this.tracks.push(this.allTracks[i]);
      added.push(this.allTracks[i]);
    }
    this.trackSource.append(added);
    this.trackPairs.sync();
  }

  /**
   * 条目「上次听到 x:xx」文案（位置记忆）。
   * 显示条件与续播阈值（MusicPlayer.playRecentFromHistory）完全一致：
   * ≥ RESUME_MIN_SEC 且距结尾 ≥ RESUME_TAIL_SEC —— 显示的就是会续播的位置；
   * 听完重置为 0 / 没听够 / 临近结尾 / 旧数据无字段 → 空串不渲染。
   */
  private heardTextOf(t: Track): string {
    // 「续播」总开关关闭时不显示：显示的就是会续播的位置，关闭后点击也
    // 从头播，提示留着只会误导（位置记录仍在，重新打开开关即恢复显示）
    if (!AppPreferences.getSettings().resumeFromProgress) {
      return '';
    }
    const pos: number = t.lastPosSec ?? 0;
    if (pos < RESUME_MIN_SEC) {
      return '';
    }
    const dur: number = t.duration > 0 ? t.duration : 0;
    // 片尾限定感知：限定点（时长 − 片尾秒数）即该曲「有效结尾」，
    // 与 rememberedStartSec 续播判定同口径 —— 限定区位置不续播，
    // 也不显示（显示的就是会续播的位置）。
    // outroSec = 0 时退化为既有 RESUME_TAIL_SEC 判定，无限定歌曲零影响。
    const tailGuardSec: number = Math.max(RESUME_TAIL_SEC, skipOutroSecOf(t.id));
    if (dur > 0 && pos > dur - tailGuardSec) {
      return '';
    }
    return `上次听到 ${formatDurationText(pos)}`;
  }

  private toast(message: string, duration: number): void {
    showAppToast(message, duration);
  }

  /** 「⋯」标准菜单项（bindMenu + MenuElement 数组） */
  private trackMenuItems(track: Track): MenuElement[] {
    return [
      {
        value: '加入队列',
        action: (): void => {
          this.player.addToQueue(track);
          this.toast('已加入播放队列', 1500);
        }
      },
      {
        value: '从记录移除',
        action: (): void => {
          LibraryStore.removeRecentTrack(track.id);
          // 统一走 refresh()：全量与揭示切片必须一起换，
          // 只改 allTracks 会出现「空态判断已更新、列表还停着旧数据」
          this.refresh();
        }
      }
    ];
  }

  private clearAll(): void {
    showConfirm(this.getUIContext(), {
      title: '清空播放记录',
      message: '确定清空全部播放记录？此操作不可恢复。',
      confirmText: '清空',
      onConfirm: (): void => {
        LibraryStore.clearRecentTracks();
        this.refresh();
        this.toast('已清空播放记录', 1500);
      }
    });
  }

  /**
   * 标题行内容（titleBar 的 stackBuilder 承载，可用空间仅 56vp，不得超出——
   * 官方约束「不要超出标题栏的可用空间」，超出会溢出与内容区重叠）：
   * 「最近播放」标题（返回键为 HDS 默认键）。材质与滚动模糊由 HDS titleBar 负责。
   */
  @Builder
  recentBar() {
    NavTitleRow({ title: '最近播放' })
  }

  /**
   * 标题行下方自定义区（titleBar 的 bottomBuilder 承载，仅有记录时配置）：
   * 「播放全部 / 清空」按钮行。⚠️ bottomBuilder 高度不自适应，由 titleBar 参数
   * 显式给定（RECENT_ACTIONS_ROW_HEIGHT = padding 4/8 + 按钮 32），行定高排布。
   */
  @Builder
  recentActions() {
    Row() {
      Button('播放全部', { type: ButtonType.Normal })
        .fontSize(13)
        .height(32)
        .borderRadius(BUTTON_RADIUS_VP)
        // 真机要求：浅粉底 + 粉字
        .backgroundColor(this.themeSurface)
        .fontColor(this.themePrimary)
        .attributeModifier(this.buttonMaterial)
        .onClick((): void => {
          // 播放全部按全量（allTracks）算，不受前端切片影响
          this.player.playAll(this.allTracks);
        })
      Button('清空', { type: ButtonType.Normal })
        .fontSize(13)
        .height(32)
        .borderRadius(BUTTON_RADIUS_VP)
        .backgroundColor(this.themeSurface)
        .fontColor(this.themeDeep)
        .attributeModifier(this.buttonMaterial)
        .margin({ left: 12 })
        .onClick((): void => {
          this.clearAll();
        })
      Blank()
        .layoutWeight(1)
      // 保留窗口是「最近 7 天」（LibraryStore.getRecentTracks 按 playedAt 过滤），
      // 把窗口和实际条数直接写出来（条数按全量 allTracks 算，与切片无关）。
      Text(`最近 7 天 · ${this.allTracks.length} 首`)
        .fontSize(11)
        .fontColor($r('app.color.text_tertiary'))
    }
    .width('100%')
    .height(RECENT_ACTIONS_ROW_HEIGHT)
    .padding({ left: 16, right: 16, top: 4, bottom: 8 })
    .alignItems(VerticalAlign.Center)
  }

  /**
   * 标题行收窄容器（平板模式宽度适配）：HDS titleBar 的 stackBuilder
   * 横跨目的地整列全宽，而本页条目内容列被 constraintSize 收窄居中 —— 大屏上
   * 标题行会贴到整列左缘、与居中条目错位（平板横屏每侧 ~220vp）。外层 Row 居中 +
   * 内层 Column constraintSize（上限与本页内容列 constraintSize 完全同口径），
   * 让标题行与条目列同宽对齐；两侧空白区 hitTestBehavior(Transparent) 穿透点击。
   * sm 回退 600（窗口 <600vp）天然无操作，手机零变化。
   */
  @Builder
  recentBarNarrow() {
    Row() {
      Column() {
        this.recentBar()
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)
  }

  /**
   * 「播放全部 / 清空」行收窄容器（平板模式宽度适配）：同
   * recentBarNarrow 口径 —— bottomBuilder 也横跨整列全宽，收窄后按钮行与本页
   * 条目列同宽对齐；bottomBuilder 显式高度（RECENT_ACTIONS_ROW_HEIGHT）不动，
   * 外层 Row 100%×100% 填满槽位。sm 天然无操作，手机零变化。
   */
  @Builder
  recentActionsNarrow() {
    Row() {
      Column() {
        this.recentActions()
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .hitTestBehavior(HitTestMode.Transparent)
  }

  /** 大封面网格配对行（ListItem 内容）：LazyForEach itemGenerator 与占位/状态条共用 */
  @Builder
  GridPairRow(pair: PairOf<Track>): void {
    Row() {
      TrackCard({
        track: pair.first,
        heardText: this.heardTextOf(pair.first),
        onPlay: (tr: Track): void => {
          this.player.playRecentFromHistory(tr);
        },
        moreMenuItems: (tr: Track): MenuElement[] => this.trackMenuItems(tr)
      }).layoutWeight(1)
      // 固定宽间隔条（非 weighted）：两卡均 layoutWeight(1) 且零
      // margin → 左右封面严格等宽（layoutWeight 份额含 margin，
      // margin 挂 weighted 卡会让该卡窄 12vp）；奇数末行也保留
      // 间隔条，末卡与满行卡等宽。
      Blank().width(TWO_COL_GAP_VP)
      if (pair.second !== null) {
        TrackCard({
          track: pair.second,
          heardText: this.heardTextOf(pair.second),
          onPlay: (tr: Track): void => {
            this.player.playRecentFromHistory(tr);
          },
          moreMenuItems: (tr: Track): MenuElement[] => this.trackMenuItems(tr)
        }).layoutWeight(1)
      } else {
        // 奇数末尾：右侧槽留空占位，左列卡宽与前面各行一致
        Blank().layoutWeight(1)
      }
    }
    .width('100%')
    // 网格行页边距：两边留白 + 封面整体
    // 缩小约 15%，见 GRID_EDGE_PADDING_VP 注释。
    .padding({ left: GRID_EDGE_PADDING_VP, right: GRID_EDGE_PADDING_VP })
    // Top 对齐：卡高随标题行数 /
    // heardText 浮动，Row 默认 Center 会把矮卡垂直居中 → 左右
    // 封面错位；Top 让左右封面严格同高起步。
    .alignItems(VerticalAlign.Top)
  }

  /** 横屏宽屏配对行（ListItem 内容） */
  @Builder
  TwoColPairRow(pair: PairOf<Track>, pIndex: number): void {
    Row() {
      TrackItem({
        track: pair.first,
        entranceIndex: pIndex * 2,
        inlineCard: this.isWide(),
        heardText: this.heardTextOf(pair.first),
        onPlay: (tr: Track): void => {
          this.player.playRecentFromHistory(tr);
        },
        moreMenuItems: (tr: Track): MenuElement[] => this.trackMenuItems(tr)
      }).layoutWeight(1)
      if (pair.second !== null) {
        TrackItem({
          track: pair.second,
          entranceIndex: pIndex * 2 + 1,
          inlineCard: this.isWide(),
          heardText: this.heardTextOf(pair.second),
          onPlay: (tr: Track): void => {
            this.player.playRecentFromHistory(tr);
          },
          moreMenuItems: (tr: Track): MenuElement[] => this.trackMenuItems(tr)
        }).layoutWeight(1).margin({ left: TWO_COL_GAP_VP })
      } else {
        // 奇数末尾：右侧槽留空占位，左列行宽与前面各行一致
        Blank().layoutWeight(1)
      }
    }
    .width('100%')
    .padding({
      left: this.isWide() ? ITEM_WIDE_CARD_EDGE : 0,
      right: this.isWide() ? ITEM_WIDE_CARD_EDGE : 0
    })
  }

  /** 单列行（ListItem 内容） */
  @Builder
  SingleTrackRow(t: Track, index: number): void {
    TrackItem({
      track: t,
      entranceIndex: index,
      heardText: this.heardTextOf(t),
      onPlay: (tr: Track): void => {
        // 位置记忆入口：当前曲目 → 播/暂停切换；
        // 其余按记录的上次位置续播（阈值内），否则从头播
        this.player.playRecentFromHistory(tr);
      },
      moreMenuItems: (tr: Track): MenuElement[] => this.trackMenuItems(tr)
    })
  }

  build() {
    HdsNavDestination() {
      Stack() {
        // 内容层：播放全部 / 清空 钉在标题栏下方自定义区（bottomBuilder），列表只装曲目行
        Column() {
          // 列表挂载门控：让位量为定值计算（safeTop 启动即有），挂载即正确
          if (this.allTracks.length > 0 && this.barTotalHeight() > 0) {
            List({ scroller: this.listScroller }) {
              // 顶部空白占位条目（下载页同款）：列表视口铺满全屏，条目起始位置在
              // 屏幕顶端（y=0）。占位高度 = 标题栏总让位量（barTotalHeight：
               // safeTop + 56 + 按钮行 44），首个真实条目恰从栏底起排，
               // 滚动时占位与条目一起从沉浸材质下方穿过。
              ListItem() {
                // Blank 只能嵌在 Row/Column/Flex 内（编译器 10905201），ListItem 直下用定高 Row。
                Row()
                  .width('100%')
                  .height(this.barTotalHeight())
              }
              // 条目渲染（LazyForEach，PlaylistDetail 同款）：trackSource /
              // trackPairs 按需建行（本页无多选态，无需 ForEach 双路径），
              // 追加走 append、换新走 reload（同步点见 refresh / onReachEnd）。
              // 横屏宽屏：条目配对，每个 ListItem 左右两列；
              // 占位 / 尾部状态条保持整行宽（配对方案不动整行结构，见 TwoColumnList 注释）。
              // 大封面模式（外观设置「条目展示」）：条目配对成双列
              // 网格卡（TrackCard），交互契约与行内版一致（整卡点击续播、「⋯」菜单）。
              if (this.isGrid()) {
                LazyForEach(
                  this.trackPairs,
                  (pair: PairOf<Track>): void => {
                    ListItem() {
                      this.GridPairRow(pair)
                    }
                  },
                  pairKeyOf
                )
              } else if (this.isTwoCol()) {
                LazyForEach(
                  this.trackPairs,
                  (pair: PairOf<Track>, pIndex: number): void => {
                    ListItem() {
                      this.TwoColPairRow(pair, pIndex)
                    }
                  },
                  pairKeyOf
                )
              } else {
                LazyForEach(
                  this.trackSource,
                  (t: Track, index: number): void => {
                    ListItem() {
                      this.SingleTrackRow(t, index)
                    }
                  },
                  (t: Track): string => t.id
                )
              }
              // 加载更多状态条（PlaylistDetail 同款）：本地切片即时揭示，没有
              // 加载中态，只区分「上拉加载更多」与「已经到底啦」。
              if (this.tracks.length > 0) {
                ListItem() {
                  Column() {
                    if (!this.hasMoreTracks()) {
                      Text('已经到底啦')
                        .fontSize(13)
                        .fontColor($r('app.color.text_tertiary'))
                    } else {
                      Text('上拉加载更多')
                        .fontSize(13)
                        .fontColor($r('app.color.text_tertiary'))
                    }
                  }
                  .width('100%')
                  .padding({ top: 14, bottom: 14 })
                  .justifyContent(FlexAlign.Center)
                }
              }
            }
            .layoutWeight(1)
            // 边界回弹：到顶/到底的反馈动效
            .edgeEffect(EdgeEffect.Spring)
            .cachedCount(8)
            // 列表末端常规留白 + 前端切片上拉加载（PlaylistDetail 同款）。
            .contentEndOffset(CONTENT_END_OFFSET)
            .onReachEnd((): void => {
              this.onReachEnd();
            })
            // 逐帧驱动自绘渐变模糊层（onDidScroll 在偏移已应用
            // 后回调，onWillScroll 是应用前，快滑时差一帧会让模糊层滞后一跳）。
            .onDidScroll((scrollOffset: number, scrollState: ScrollState): void => {
              this.syncTopBlurProgress();
            })
            .onScrollStop((): void => {
              // Idle 校准终态：兜住 Fling 期丢帧 / 死区过滤累计的偏差。
              this.syncTopBlurProgress();
            })
            // 顶部 HDS 标题栏让位（Sumy 式穿透）：由 List 首个空白占位 ListItem
            // 负责（见上方占位注释，下载页同款）——占位条目不占滚动量，F = raw，
            // (30, 80) 模糊参数直接生效；不使用 contentStartOffset / 整体 padding。
          } else if (this.allTracks.length === 0) {
            Column() {
              Text('最近 7 天还没有播放记录')
                .fontColor($r('app.color.text_secondary'))
                .fontSize(16)
              Text('去搜索页播放一首歌试试吧')
                .fontColor($r('app.color.text_tertiary'))
                .fontSize(13)
                .margin({ top: 8 })
            }
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)
            // 内容列不整体 padding top（列表穿透需要），空态自己补让位（标题栏总让位量）
            .padding({ top: this.barTotalHeight() })
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.bg_page'))
        // ⚠️ 不整体 padding top / safeAreaPadding bottom：列表视口铺满全屏并直接
        // 扩展进底部安全区（不做底部避让，沉浸到底）；
        // （列表自身 padding 负责让出「状态栏+原生栏+条带」），滚动时曲目从
        // 条带材质下穿过。
        // 大屏适配：内容列收窄居中（折叠屏展开 600vp / 平板 720vp），
        // 根 Stack 默认居中对齐，直接给内容列挂上限即可。
        // 横屏宽屏：上限放宽到 840vp，每列行宽约 400vp+。
        .constraintSize({ maxWidth: TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })

        // 顶栏渐变模糊层：盖内容列之上（z 序低于 HDS
        // titleBar，按钮行属标题栏 bottomBuilder、随整栏一起盖），进度由列表
        // onDidScroll/onScrollStop 经 topBlurUpdater 命令式驱动。
        TopGradientBlurOverlay({
          barHeightVp: this.barTotalHeight(),
          updater: this.topBlurUpdater
        })
      }
    }
    // HDS 沉浸光感标题栏（样板同款，真机结论见 AboutPage 注释）：
    // avoidLayoutSafeArea 挡状态栏重叠；enableComponentSafeArea 会杀材质，禁用。
    // 平板模式宽度适配：stackBuilder / bottomBuilder 均走收窄容器
    //（recentBarNarrow / recentActionsNarrow），标题行与按钮行和条目列同宽对齐。
    .titleBar({
      avoidLayoutSafeArea: true,
      style: HdsTitleBarStyle.styleOptions(undefined, undefined, false),
      content: {
        // 标题行（stackBuilder，可用空间 56vp）：标题（收窄容器内；返回键为 HDS 默认键）
        stackBuilder: (): void => {
          this.recentBarNarrow();
        },
        // 标题行下方自定义区：「播放全部 / 清空」按钮行（仅有记录时配置，
        // 收窄容器内与条目列对齐）。
        // ⚠️ 第二行不能塞进 stackBuilder（会溢出 56vp 标题行、与列表内容重叠，
        // 真机复现），必须走 bottomBuilder 显式高度。
        bottomBuilder: this.allTracks.length > 0 ? {
          builder: (): void => {
            this.recentActionsNarrow();
          },
          height: RECENT_ACTIONS_ROW_HEIGHT,
          showType: BottomBuilderShowType.DIRECTLY_SHOW
        } : undefined
      }
    })
    // 返回键：用 HDS 默认返回键（"<" 系统样式，位置由 HDS 管理以避开状态栏）。
    // 滚动模糊（scrollEffectOpts）依赖 scroller 绑定：把本页列表交给 HDS 联动
    .bindToScrollable([this.listScroller])
    // 子页转场：横移量由转场代理驱动（translate 是视觉变换，不改布局）
    .translate({ x: this.navTransX })
    .customTransition((op: NavigationOperation, isEnter: boolean): Array<NavDestinationTransition> | undefined => {
      return this.navTransitionDelegate(op, isEnter);
    })
    // 系统返回拦截：播放页 overlay 打开时
    // 吞掉返回并发收起请求（留在本页），否则走默认 pop —— 详见 utils/SubPageBackPress。
    .onBackPressed((): boolean => handleSubPageBackPress())
    // 内容避让：目的地级声明布局扩展进系统安全区（官方组件级沉浸
    // 口径，faqs-arkui-1095 场景三同款）；窗口全屏下页面级为既成事实，此处显式化
    // 并接管组件级 safeAreaPadding。内容层避让由顶部占位条目 / plain padding 自理。
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }
}

/**
 * 懒加载注册表入口（见 service/LazyPageRegistry.ets）：
 * Index 不静态 import 本页；动态 import 后经 wrapBuilder 调用本 Builder 渲染。
 */
@Builder
export function RecentPageBuilder(): void {
  RecentPage()
}


/** 懒加载注册表预包装：wrapBuilder 只接受本文件内的直接
 * @Builder 引用（编译期校验），注册表经动态 import 取本导出。 */
export const RecentPageWrapped: WrappedBuilder<[]> = wrapBuilder(RecentPageBuilder);

