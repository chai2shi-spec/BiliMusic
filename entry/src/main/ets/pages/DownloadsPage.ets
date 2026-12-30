/**
 * 下载管理页：任务列表（实时进度 / 速度 / **实际码率**）、点击播放已下载音频、
 * 全部暂停 · 全部开始、多选批量删除。
 * 条目右侧「⋯」更多菜单（歌单页同款）：加入队列 / 加入歌单 /
 * 进入 UP 主页 / 删除（破坏性操作放最后）；单曲行、分P子行与合集/歌单组头统一。
 *
 * 数据订阅 AppStorage(STORE_DOWNLOAD_TASKS)：DownloadManager 持有内存态任务表，
 * 插入 / 进度 / 完成 / 失败都会推一份新快照，因此无需轮询，也不必重启才看得到状态。
 *
 * 简约 iOS 风格：HdsNavDestination 二级页（歌单页标题行 ↓ 图标钮进入）；
 * 标题栏在 HDS titleBar stackBuilder（下载 + 统计副行 + [⏸][☑][⋮] 图标钮，
 * 下载页重新设计 · 对齐歌单页语言：状态进徽章、类型徽章 + 展开箭头、
 * 未完成组置顶、空态引导卡），多选态标题改「已选 N」。
 *
 * ⚠️⚠️ **ForEach 的 key（见 rowKey / groupRowKey）是本页最容易改坏、且症状最迷惑的地方。**
 * `DownloadTask` 是普通 interface 对象而不是 `@Observed` 类，ForEach 只按 key 判等：
 * key 不变就**复用旧节点**，而复用出来的节点里 itemGenerator 的入参 `t` 冻结在
 * 首次渲染那一刻 —— 只读 `t` 的字段，属性怎么变界面都不动。
 * 但保留节点并非死节点：**组件 @State 的读取是活的**，快照/选择/按压状态变化会触发
 * 保留节点局部重渲染（本页的按压缩放 pressedKey、排队中的
 * 「已暂停」后缀都靠这个机制工作，下载中的行则靠下述动画镜像）。
 * 因此 key 只需编入「不靠镜像/局部状态刷新」的变化；改渲染逻辑务必连带检查两个 key：
 *   · status / totalBytes 未知→已知：结构性分支（进度环↔进度条），必须重建；
 *   · 未被镜像接管的下载行：进度 5% 分桶兜底（防未来并发下载时镜像外的行冻结）；
 *   · 选择模式（selecting / 选中态）**刻意不进 key**：多选进出要对保留节点做
 *     250ms 槽位展开动画，key 一变就是整节点重建、无从动画（见 TaskRow）。
 */

import { DownloadTask, DownloadStatus, Playlist, Track, VideoDetail, buildTrack } from '../model/MusicModels';
import {
  DownloadManager,
  DownloadStartResult,
  WIFI_ONLY_BLOCKED
} from '../service/DownloadManager';
import { MusicPlayer } from '../player/MusicPlayer';
import {
  CONTENT_END_OFFSET,
  STORE_DL_BAR_ALL_SELECTED,
  STORE_DL_BAR_CAN_RETRY,
  STORE_DL_BAR_HAS_TASKS,
  STORE_DL_BAR_QUEUE_ACTIVE,
  STORE_DL_BAR_QUEUE_PAUSED,
  STORE_DL_BAR_SELECTING,
  STORE_DL_BAR_SELECTED_COUNT,
  formatTrackQuality
} from '../common/Constants';
import { LayoutState } from '../common/state/LayoutState';
import { ThemeState } from '../common/state/ThemeState';
import { DownloadsState } from '../common/state/DownloadsState';
import { PlayerState } from '../common/state/PlayerState';
import {
  RowOf,
  makeRows,
  TWO_COL_GAP_VP,
  TwoColumnLayout
} from '../common/utils/TwoColumnList';
import { dialogBodyMaxHeightVp } from '../common/utils/DeviceForm';
import { TabScrollerHolder } from '../service/TabScrollerHolder';
import { PRESS_SCALE, PRESS_ANIM_MS, SELECT_SLOT_VP, SELECT_TOGGLE_MS, DOWNLOAD_SMOOTH_MS, NAV_TRANSITION_MS } from '../common/constants/InteractionConstants';
import { NAV_TITLE_BAR_HEIGHT } from '../utils/NavTitleStyle';
import { HdsNavDestination } from '@kit.UIDesignKit';
import { HdsTitleBarStyle } from '../utils/HdsTitleBarStyle';
import { BarNarrowShell } from '../components/BarNarrowShell';
import { NavTitleRow } from '../components/NavTitleRow';
import { handleSubPageBackPress } from '../utils/SubPageBackPress';
import { DlSelectToggle, DlQueueActions } from '../components/DownloadsTabBar';
import { showAppToast } from '../components/AppToast';
import { CoverImage } from '../components/CoverImage';
import { showConfirm } from '../components/AppAlertDialog';
import { toThumbUrl } from '../utils/TextUtil';
import { ButtonMaterialModifier, makeButtonMaterialModifier } from '../utils/HeaderBarMaterial';
import fs from '@ohos.file.fs';
import { CustomContentDialog } from '@kit.ArkUI';
// 「⋯」菜单：进入 UP 主页要 getVideoDetail 解析 mid，
// 加入歌单要 LibraryStore / 弹层，跳转要 NavStackHolder —— 与歌单详情页同一套
import * as BilibiliApi from '../api/BilibiliApi';
import { NavStackHolder } from '../service/NavStackHolder';
import { UpSpaceRouteParam, CollectionDetailRouteParam } from '../service/NavRouteParams';
import { LibraryStore } from '../service/LibraryStore';
import { AsrTranscribeOutcome, startThirdPartyTranscribe } from '../service/asr/AsrTranscribeCoordinator';
import { hasReadyAsrEngine, currentEngineLabel } from '../service/asr/AsrEngineRegistry';
import { STORE_TRANSCRIBE_RUNNING } from '../common/Constants';
import { TopGradientBlurOverlay, TopBlurProgressUpdater } from '../components/TopGradientBlurOverlay';
import { MaterialTokens } from '../common/style/MaterialTokens';

/**
 * 行内图标按钮的命中区边长。
 *
 * 视觉上图标只有 18px，但手指可靠触达的下限是 44vp（约 7mm）——
 * 直接把图标做到 44px 会破坏版面，正确做法是**视觉不变、命中区撑开**
 * （外层容器 44×44 + 图标居中）。列表行右侧的删除按钮即用此值。
 */
const ROW_ACTION_HIT: number = 44;

/** DownloadsPage 实例序号：dl* 静态回调的归属校验用（searchSubmitOwner 同款手法） */
let dlPageInstanceSeq: number = 0;

function mbText(bytes: number): string {
  return `${(bytes / (1024 * 1024)).toFixed(1)}MB`;
}

function speedText(bytesPerSecond: number): string {
  if (bytesPerSecond < 1024) {
    return `${bytesPerSecond} B/s`;
  }
  const kb: number = bytesPerSecond / 1024;
  if (kb < 1024) {
    return `${kb.toFixed(1)} KB/s`;
  }
  return `${(kb / 1024).toFixed(2)} MB/s`;
}

/**
 * 自适应体积文案（标题副行 / 组头「已缓存」用）：< 1GB 用 MB（1 位小数），
 * 否则 GB（2 位小数）。刻意**不动 mbText**（状态行文案大量使用，格式变化
 * 会连带改变所有已核算的文案宽度）；与设置页 cacheText（临时缓存目录统计）
 * 是两个口径，不要互相替代。
 */
function sizeText(bytes: number): string {
  const mb: number = bytes / (1024 * 1024);
  if (mb < 1024) {
    return `${mb.toFixed(1)}MB`;
  }
  return `${(mb / 1024).toFixed(2)}GB`;
}

/**
 * 下载列表的分组视图模型：多 P 合集展开出的 N 个分 P 任务归成**一个**条目显示，
 * 点开才看到每个分 P 各自的进度（分组的推导见 groupKeyOf）。
 */
interface DownloadGroup {
  /** 分组键：合集的 bvid；非合集条目为任务 id（永不与 bvid 撞车） */
  key: string;
  /** 组头标题：取组内最早创建任务的标题（下载入口保证首个分 P 带的是合集标题） */
  title: string;
  coverUrl: string;
  /** 组内任务（按创建时间升序 = 分 P 的排队顺序） */
  tasks: DownloadTask[];
  /**
   * 组内各状态计数：buildGroups 归组时一次算好，组头文案与 groupRowKey 直读缓存，
   * 渲染热路径不做全组遍历（多 P 合集下载时 5Hz 快照 × 若干组都在热路径上）。
   */
  counts: GroupCounts;
  /** 是否合集（多 P）组（判定逻辑见 isCollectionGroup，归组时一次算好） */
  isCollection: boolean;
}

/** 合组的各状态计数，供组头文案与 ForEach key 共用 */
interface GroupCounts {
  done: number;
  downloading: number;
  pending: number;
  paused: number;
  failed: number;
}

@ComponentV2
export struct DownloadsPage {
  layout: LayoutState = LayoutState.instance();
  theme: ThemeState = ThemeState.instance();
  downloads: DownloadsState = DownloadsState.instance();
  playerState: PlayerState = PlayerState.instance();

  /**
   * 下载任务表（5Hz 快照，@Computed 只读镜像 DownloadsState.downloadTasks）：
   * DownloadManager 持有内存态任务表，插入 / 进度 / 完成 / 失败都会推一份新快照，
   * 因此无需轮询，也不必重启才看得到状态。@SyncMonitor('tasks') 落地每份快照。
   */
  @Computed get tasks(): DownloadTask[] {
    return this.downloads.downloadTasks;
  }
  /** 主题色运行时值：删除确认弹层与全选 Checkbox 跟随切色刷新 */
  @Computed get themePrimary(): string {
    return this.theme.themePrimary;
  }
  @Computed get themeDeep(): string {
    return this.theme.themeDeep;
  }
  /** 主题色运行时值：标题行 ⋮ 钮浅底 / 下载中状态徽章底 / 空态引导卡序号圆点跟随切色刷新 */
  @Computed get themeSurface(): string {
    return this.theme.themeSurface;
  }
  /** 当前断点（Index 常驻注册写入）：大屏上内容列收窄居中 */
  @Computed get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }
  /** 横竖屏（Index 常驻注册写入）：横屏宽屏时下载组两列显示 */
  @Computed get isLandscape(): boolean {
    return this.layout.isLandscape;
  }

  /**
   * 窗口宽（vp，Index 常驻回写）：平板横屏按它反推下载组列数。
   * ForEach 路径无需 @SyncMonitor——@Computed 变化直接触发 build 重跑。
   */
  @Computed get windowWidthVp(): number {
    return this.layout.windowWidthVp;
  }

  /**
   * 窗口高（vp，Index 常驻回写）：弹窗正文列表的高度上限在矮窗口
   * （Pura X 折叠外屏 326×326 等）按窗口高 90% 收口防截断，
   * 见 dialogBodyMaxHeightVp。
   */
  @Computed get windowHeightVp(): number {
    return this.layout.windowHeightVp;
  }

  /** 下载组行数：非两列态 1；两列激活 clamp(floor((w-32)/400), 2, 4) */
  private listCols(): number {
    return TwoColumnLayout.listColumns(this.currentBreakpoint, this.isLandscape, this.windowWidthVp);
  }

  /**
   * 多列下载组行的 ForEach 键（组键 groupRowKey 的行级拼接）：
   * 空槽记 'x'，键含全部槽 → 列数变化 / 组内容变化都会重排行。
   */
  private groupSlotRowKey(row: RowOf<DownloadGroup>): string {
    let key: string = '';
    for (let i: number = 0; i < row.slots.length; i++) {
      const slot: DownloadGroup | null = row.slots[i];
      if (i > 0) {
        key += '|';
      }
      key += slot !== null ? this.groupRowKey(slot) : 'x';
    }
    return key;
  }
  /** 队列级暂停状态（@Computed 只读镜像 DownloadsState.downloadPaused）：单条任务的 PAUSED 只说明它自己停了，这里表示整条队列都不动了 */
  @Computed get queuePaused(): boolean {
    return this.downloads.downloadPaused;
  }
  /** 底部安全区高度（vp）：根容器不再统一避让，列表末尾让位要自己叠上这一份 */
  @Computed get safeBottom(): number {
    return this.layout.safeBottom;
  }
  /**
   * 状态栏高度（vp）：根 HdsNavigation 标题栏的材质从 y=0 铺起覆盖状态栏
   * （avoidLayoutSafeArea 覆盖式渲染）；本页内容避让是常量表达式（无 onAreaChange
   * 实测），需显式 +safeTop。
   */
  @Computed get safeTop(): number {
    return this.layout.safeTop;
  }
  /** 正在播放的曲目（@Computed 只读镜像 PlayerState.currentTrack）：play() 判定点击是否当前曲目（切换播放/暂停） */
  @Computed get currentTrack(): Track | null {
    return this.playerState.currentTrack;
  }

  /**
   * 列表滚动控制器：List 挂本页私有实例，HdsNavDestination 的
   * bindToScrollable 绑定驱动顶栏滚动模糊（模糊由 HDS 承担）。
   */
  private listScroller: Scroller = new Scroller();

  /**
    * ControlBar 字色派生缓存：「全部暂停 / 全部开始」的可用状态每份快照算一次，
   * 避免镜像动画期间每帧对全任务表重求值。
   * canResume 里的 queuePaused 部分刻意**不**并入缓存 —— queuePaused 是
   * @Computed，它自身变化就能驱动重渲染，绑定处写 `queuePaused || queueHasPaused`
   * 保证「全部暂停」按下立即点亮「全部开始」。
   */
  @Local queueHasActive: boolean = false;
  @Local queueHasPaused: boolean = false;

  /**
   * 多选模式开关（V2：@Computed 只读镜像 DownloadsState.dlBarSelecting）：
   * 根栏「选择/完成」按钮（components/DownloadsTabBar.ets）经 AppStorage 订阅；
   * 本页回写一律走 AppStorage.setOrCreate（StoreSync 自动镜像回域类）。
   */
  @Computed get selecting(): boolean {
    return this.downloads.dlBarSelecting;
  }
  /**
   * 已选中的任务 id。刻意用数组而不是 Set —— @Local 感知不到 Set 的内容变化。
   * @SyncMonitor 同步顶栏派生镜像（选中数 / 全选态 / 可重试态），根栏工具条据此刷新。
   */
  @Local selectedIds: string[] = [];

  /** 子页转场的横移量（相对页面自身宽度）：常驻 '0%'，转场代理按 push/pop 方向临时改写 */
  @Local navTransX: string = '0%';
  /** 已展开的合集分组键（bvid）。默认收起：列表里一个合集只占一行，点开才铺开分 P */
  @Local expandedGroups: string[] = [];
  /**
   * 分组视图缓存：buildGroups 是全量重算（Map 归组 + 两次排序），写在 ForEach 参数里
   * 会在每次重渲染时执行，因此只在 tasks 快照到达时重算一次（onTasksSnapshot），
   * 镜像动画（animPercent 等）驱动的每帧重渲染直接复用这份缓存。
   */
  @Local groups: DownloadGroup[] = [];
  /**
   * 用户拖动后的组键顺序（下载优先级排序的页面侧存储）。
   * 空数组 = 自动模式（快照默认「新在前」排序）；首次拖动后非空，
   * buildGroups 改为：不在序列中的新组按默认序置顶，其余按本序列排。
   * 每次重算后从最终结果回写（陈旧键自愈、新组吸收进序列）。
   * 刻意不落库：顺序随进程退出丢失，与「队列不落库」边界一致。
   * 普通 @Local 之外的字段即可：只在 onGroupMove 写、buildGroups 读，
   * UI 由 @Local groups 驱动，本字段自身无需触发渲染。
   */
  private manualGroupOrder: string[] = [];

  /**
   * 按压缩放（TrackItem 模式）：当前被按下行的稳定标识，空串＝无按压。
   * 单指操作同一时刻只有一行被按下，一个变量即可驱动任意行缩放，
   * 不必给每个 @Builder 行配独立组件/独立状态。
   * 刻意用稳定 id（任务 id / 合集 bvid）而不是 rowKey —— rowKey 编入了
   * 进度档位，下载中每秒都在变，按住期间 key 漂移会让缩放中途弹回 1.0。
   */
  @Local pressedKey: string = '';
  /** 重试请求进行中：防止连点重复发（重试是「删旧记录 + 重新入队」，重复发会互相踩） */
  @Local retrying: boolean = false;
  /**
   * 文件丢失（被第三方从文件管理器删除/移动）的任务 id 集：
   * 丢失行显示「文件已丢失」+ 重下入口；仅下载页可见时检测。
   * 刻意用 Set 但每次变更**重建新 Set 整体赋值** —— @State 感知不到 Set 内部变更。
   */
  @Local lostFileTaskIds: Set<string> = new Set<string>();
  /** 上次快照已 stat 过的 completed id（增量检测：每份快照只 stat 新完成的） */
  private knownCompletedIds: Set<string> = new Set<string>();
  /** 重下请求进行中：防止连点重复发（重下同 retryTasks 是「删旧记录 + 重新入队」） */
  @Local redownloading: boolean = false;
  /**
   * 标题统计副行文案（「23 首 · 1.24 GB · 2 个下载中」；空串 = 无任务不渲染）。
   * ⚠️ 由 recomputeDlSubtitle 在每份快照内**算好后赋值**（值没变不赋值）——
   * 绝不能在 dlBar() 里直读 this.tasks 做 reduce，tasks 是 5Hz 快照 @Computed 镜像，
   * 那会让标题行每 200ms 重算一次（§9.2 红线）。
   */
  @Local dlSubtitleText: string = '';
  /** 常规态 ⋮（下载设置）菜单开关（isShow 态驱动 bindMenu；onDisappear 复位） */
  @Local moreMenuOpen: boolean = false;
  /** 标题行 ⋮（下载设置）按钮材质：按压态与 DownloadsTabBar 各钮同款 */
  private barButtonMaterial: ButtonMaterialModifier = makeButtonMaterialModifier();
  /** 本实例在 dlPageInstanceSeq 里的序号：静态回调解绑的归属校验用 */
  private instanceId: number = 0;

  // ── 「加入歌单」弹窗（官方 CustomContentDialog，多曲支持） ──
  @Local playlistOptions: Playlist[] = [];
  @Local pickerTracks: Track[] = [];
  /**
   * 「加入歌单」弹窗 controller：官方 CustomContentDialog 标准对话框
   * （默认遮罩 + 官方按钮槽，替代原根 Stack 内自绘弹层）。标题/按钮为
   * 常量 → 建一次永不重建（faqs-arkui-555 只定格构造参数，动态内容经
   * contentBuilder 闭包在 open() 时读当次状态）。
   */
  private playlistPickerController: CustomDialogController | undefined = undefined;

  /** 按压状态回写：Down 记录、Up/Cancel 清除；只清自己，避免误清别的行的按压 */
  private setPressed(type: TouchType, key: string): void {
    if (type === TouchType.Down) {
      this.pressedKey = key;
    } else if ((type === TouchType.Up || type === TouchType.Cancel) && this.pressedKey === key) {
      this.pressedKey = '';
    }
  }

  /**
   * ══════════ 下载中数值的动画镜像 ══════════
   *
   * 快照里的数字是瞬时值，直接渲染会让进度条按 5% 分桶跳档、速度/体积长时间冻结后
   * 突跳。快照到达时（onTasksSnapshot）用 animateTo 把镜像平滑推到新值；下载中的行
   * 读镜像而非冻结的 t（见 percent / statusText / groupPercent），进度条因此连续滑动。
   * 串行下载队列同时最多一条在传，单任务镜像 + 单分组镜像即可覆盖。
   */
  /** 镜像接管的在传任务 id（空串 = 无在传任务，全部行回落到冻结快照渲染） */
  @Local animTaskId: string = '';
  /** 0~100 连续浮点（不取整：进度条交给 animateTo 插值，文案展示处再取整） */
  @Local animPercent: number = 0;
  @Local animSpeed: number = 0;
  @Local animBytes: number = 0;
  /** 镜像接管的分组键（bvid）；分组聚合进度/速度同理 */
  @Local animGroupKey: string = '';
  /** -1 = 分组总大小未知（界面据此显示不确定进度环） */
  @Local animGroupPercent: number = -1;
  @Local animGroupSpeed: number = 0;

  /**
   * 快照到达：把在传任务（及其所在分组）的目标值用 fast(150ms) Linear animateTo
   * 推给镜像。animateTo 重定目标时从**当前视觉值**起算，快照连发时进度条连续滑动
   * 不回跳（与播放页进度条同一套手法，见 ControlAreaComponent）。
   * 文本数字不吃插值（Text 内容非动画属性），但镜像每份快照都更新，数字从
   * 「每 5% 一档」细化到「每份快照一小步」，配合进度条已足够平滑。
   */
  /**
   * 快照到达：直接落地（本页是 NavDestination 二级页，弹即销毁，无需 Tab 门控；
   * 被 CollectionDetail 等更深层页短暂盖住的窗口期照算，成本可接受）。
   */
  @SyncMonitor('tasks')
  onTasksSnapshot(m: IMonitor): void {
    this.applyTasksSnapshot();
  }

  /**
    * 快照落地：分组重算 + ControlBar 派生缓存 + 镜像动画重定目标。
    */
  private applyTasksSnapshot(): void {
    // 选区剪枝：重试走「删旧任务 + 建新任务」，selectedIds
    // 里的旧 id 无人清理 → 选中计数虚高、「全选」误判为已全选、删除选中空转。
      // 每份快照对照当前任务表过滤一次死 id（@SyncMonitor(selectedIds) 联动 syncBarState 同步顶栏镜像）。
    if (this.selectedIds.length > 0) {
      const aliveIds: Set<string> = new Set<string>();
      for (let i = 0; i < this.tasks.length; i++) {
        aliveIds.add(this.tasks[i].id);
      }
      const alive: string[] = this.selectedIds.filter((id: string): boolean => aliveIds.has(id));
      if (alive.length !== this.selectedIds.length) {
        this.selectedIds = alive;
      }
    }
    // tasks 每变一次就重算一次分组缓存：放在 active 判断之前，
    // 否则「无在传任务就 return」会把增删/完成引起的列表变化漏掉
    this.rebuildGroups();
    this.refreshQueueFlags();
    // 标题统计副行跟着每份快照刷新（在下方 active===undefined 提前 return 之前）
    this.recomputeDlSubtitle();
    // 顶栏镜像跟着每份快照刷新（有无任务 / 可重试态都随 tasks 变化）
    this.syncBarState();
    // 文件丢失增量检测：只 stat 本次快照**新出现**的 completed id ——
    // 进度 notify 每份快照都触发，全量 stat 是刷屏级开销；丢失集非空时也进一次，
    // 让 detectLostFiles 顺带清理「不再 completed」的死 id（重下中变 PENDING 等）。
    const freshIds: Set<string> = new Set<string>();
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status === DownloadStatus.COMPLETED
        && t.localFilePath.length > 0
        && !this.knownCompletedIds.has(t.id)) {
        freshIds.add(t.id);
      }
    }
    if (freshIds.size > 0 || this.lostFileTaskIds.size > 0) {
      this.detectLostFiles(freshIds).catch((e: Error): void => {
        console.error(`detect lost files failed: ${e.message}`);
      });
    }
    const active: DownloadTask | undefined =
      this.tasks.find((t: DownloadTask): boolean => t.status === DownloadStatus.DOWNLOADING);
    if (active === undefined) {
      // 无在传任务：清掉镜像归属即可；刚停下的行会因 status 变化走重建渲染最终文案
      this.animTaskId = '';
      this.animGroupKey = '';
      return;
    }
    // 组字节聚合**复用刚算好的 groups**，不对全表逐条 groupKeyOf（字符串推导 ×N）。
    // active 必然落在这份 groups 里（同一快照归组），
    // find 不到只可能是逻辑 bug，全 0 兜底表现为「不确定进度环」，无害可观测。
    const gk: string = this.groupKeyOf(active);
    const grp: DownloadGroup | undefined =
      this.groups.find((g: DownloadGroup): boolean => g.key === gk);
    let doneBytes: number = 0;
    let totalBytes: number = 0;
    let groupSpeed: number = 0;
    if (grp !== undefined) {
      for (let i = 0; i < grp.tasks.length; i++) {
        doneBytes += grp.tasks[i].downloadedBytes;
        totalBytes += grp.tasks[i].totalBytes;
        groupSpeed += grp.tasks[i].speed;
      }
    }
    // 下载字节数可能略超 Content-Length，夹住避免出现 100.x%
    const rawPercent: number = active.totalBytes > 0
      ? (active.downloadedBytes / active.totalBytes) * 100 : 0;
    const targetPercent: number = rawPercent > 100 ? 100 : rawPercent;
    const targetGroupPercent: number = totalBytes > 0 ? (doneBytes / totalBytes) * 100 : -1;
    this.getUIContext().animateTo({ duration: DOWNLOAD_SMOOTH_MS, curve: Curve.Linear }, (): void => {
      this.animTaskId = active.id;
      this.animPercent = targetPercent;
      this.animSpeed = active.speed;
      this.animBytes = active.downloadedBytes;
      this.animGroupKey = gk;
      this.animGroupPercent = targetGroupPercent;
      this.animGroupSpeed = groupSpeed;
    });
  }

  /**
   * 文件丢失检测。
   *
   * `onlyIds` 缺省 = 全量 sweep（aboutToAppear 一次）；传参 = 增量（快照里新完成
   * 的 id）。stat 目标是 `localFilePath`（指向公共绝对路径），
   * 两种落点（沙箱 / Download/BiliMusic）天然都被覆盖。
   * 文件不在（fs.access 抛错或返回 false）→ 计入丢失；文件回来了 → 移出。
   * 两个集合的更新一律**重建新 Set 整体赋值**（@State 不追踪 Set 内部变更）。
   */
  private async detectLostFiles(onlyIds?: Set<string>): Promise<void> {
    const targets: DownloadTask[] = [];
    const completedIds: Set<string> = new Set<string>();
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status !== DownloadStatus.COMPLETED) {
        continue;
      }
      completedIds.add(t.id);
      // 无路径的完成条目（异常数据）不参与检测：没文件可丢，也不该出重下入口
      if (t.localFilePath.length === 0) {
        continue;
      }
      if (onlyIds === undefined || onlyIds.has(t.id)) {
        targets.push(t);
      }
    }
    const lost: Set<string> = new Set<string>(this.lostFileTaskIds);
    // 清理「不再 completed」的 id：重下中（变 PENDING）/ 被删除的任务不该留在丢失集
    lost.forEach((id: string): void => {
      if (!completedIds.has(id)) {
        lost.delete(id);
      }
    });
    const known: Set<string> = new Set<string>(this.knownCompletedIds);
    known.forEach((id: string): void => {
      if (!completedIds.has(id)) {
        known.delete(id);
      }
    });
    for (let i = 0; i < targets.length; i++) {
      const t: DownloadTask = targets[i];
      let missing: boolean = false;
      try {
        missing = !(await fs.access(t.localFilePath));
      } catch (e) {
        missing = true;
      }
      if (missing) {
        lost.add(t.id);
      } else {
        lost.delete(t.id);
      }
      known.add(t.id);
    }
    this.knownCompletedIds = known;
    this.lostFileTaskIds = lost;
  }

  /** ControlBar 派生缓存唯一写入口：每份快照扫一遍全表，双条件短路提前退出 */
  private refreshQueueFlags(): void {
    let hasActive: boolean = false;
    let hasPaused: boolean = false;
    for (let i = 0; i < this.tasks.length; i++) {
      const s: DownloadStatus = this.tasks[i].status;
      if (s === DownloadStatus.PENDING || s === DownloadStatus.DOWNLOADING) {
        hasActive = true;
      } else if (s === DownloadStatus.PAUSED) {
        hasPaused = true;
      }
      if (hasActive && hasPaused) {
        break;
      }
    }
    this.queueHasActive = hasActive;
    this.queueHasPaused = hasPaused;
    // 顶栏镜像：根栏工具条「全部开始 / 全部暂停」的可用色读这两份镜像
    AppStorage.setOrCreate(STORE_DL_BAR_QUEUE_ACTIVE, hasActive);
    AppStorage.setOrCreate(STORE_DL_BAR_QUEUE_PAUSED, hasPaused);
  }

  /**
   * 顶栏派生镜像唯一写入口：把根栏渲染所需的派生状态
   * （有无任务 / 全选态）推到 AppStorage，根栏侧组件
   * （components/DownloadsTabBar.ets）@StorageProp 订阅。
   * 触发点：selectedIds @SyncMonitor + applyTasksSnapshot（tasks 每份快照）+ aboutToAppear 初值。
   */
  private syncBarState(): void {
    AppStorage.setOrCreate(STORE_DL_BAR_HAS_TASKS, this.tasks.length > 0);
    AppStorage.setOrCreate(STORE_DL_BAR_ALL_SELECTED, this.allSelected());
    // 多选 ⋮ 菜单门控镜像：已选数量（加入歌单 / 删除置灰）、任务表存在失败项（重试置灰）
    AppStorage.setOrCreate(STORE_DL_BAR_SELECTED_COUNT, this.selectedIds.length);
    let canRetry: boolean = false;
    for (let i: number = 0; i < this.tasks.length; i++) {
      if (this.tasks[i].status === DownloadStatus.ERROR) {
        canRetry = true;
        break;
      }
    }
    AppStorage.setOrCreate(STORE_DL_BAR_CAN_RETRY, canRetry);
  }

  /** 选区变化：联动顶栏派生镜像（对齐 V1 selectedIds @Watch 联动） */
  @SyncMonitor('selectedIds')
  onSelectedIdsChanged(m: IMonitor): void {
    this.syncBarState();
  }

  /**
   * 标题统计副行重算（「N 首 · X GB · M 个下载中」）：
   * · N = COMPLETED 任务数；X = Σ totalBytes（**只算 COMPLETED**，与设置页
   *   cacheText 的临时缓存口径不同）；M = DOWNLOADING 任务数，仅 >0 时拼尾段。
   * · 每份快照调用一次，**值没变就不赋值** —— 副行渲染只在实际变化时刷新。
   */
  private recomputeDlSubtitle(): void {
    if (this.tasks.length === 0) {
      if (this.dlSubtitleText !== '') {
        this.dlSubtitleText = '';
      }
      return;
    }
    let done: number = 0;
    let totalBytes: number = 0;
    let active: number = 0;
    for (let i: number = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      if (t.status === DownloadStatus.COMPLETED) {
        done += 1;
        totalBytes += t.totalBytes;
      } else if (t.status === DownloadStatus.DOWNLOADING) {
        active += 1;
      }
    }
    const parts: string[] = [`${done} 首`];
    if (totalBytes > 0) {
      parts.push(sizeText(totalBytes));
    }
    if (active > 0) {
      parts.push(`${active} 个下载中`);
    }
    const text: string = parts.join(' · ');
    if (text !== this.dlSubtitleText) {
      this.dlSubtitleText = text;
    }
  }

  /**
   * 自绘顶栏渐变模糊层进度更新器 + 校准：
   * onDidScroll / onScrollStop 命令式驱动 opacity（不标 @State，滚动高频
   * 回调零重建）；yOffset 0 → TITLE_BLUR_END_VP 线性映射 0 → 1（updater
   * 内截断，边缘回弹负偏移归零 = 死区）。
   */
  private topBlurUpdater: TopBlurProgressUpdater = new TopBlurProgressUpdater();

  private syncTopBlurProgress(): void {
    this.topBlurUpdater.setProgress(
      (this.listScroller.currentOffset()?.yOffset ?? 0) / MaterialTokens.TITLE_BLUR_END_VP);
  }

  aboutToAppear(): void {
    // 栏内按钮动作注册进持有器（TabScrollerHolder.dl* 静态回调，
    // 标题栏侧组件 DlSelectToggle / DlQueueActions 经持有器转发点击动作）。
    // 登记实例号，销毁时据此做归属校验解绑（见 aboutToDisappear）
    this.instanceId = ++dlPageInstanceSeq;
    // 挂载前先存当前偏移对应的进度（updater 未挂载只存值，挂载时
    // initializeModifier 补上），防「已滚过再进页签」首帧缺模糊。
    this.syncTopBlurProgress();
    // 「加入歌单」弹窗：官方标准对话框，标题/按钮常量（见成员声明处注释）。
    // 关闭路径刻意不清暂存数据：关闭有退场动画，清了会让正文在淡出途中
    // 先变空；pickerTracks / playlistOptions 每次打开前都会重写，残留值
    // 无消费方。
    this.playlistPickerController = new CustomDialogController({
      builder: CustomContentDialog({
        primaryTitle: '加入歌单',
        contentBuilder: (): void => {
          this.PlaylistPickerBody();
        },
        buttons: [
          {
            value: '取消',
            buttonStyle: ButtonStyleMode.TEXTUAL,
            action: (): void => {
              this.playlistPickerController?.close();
            }
          }
        ]
      }),
      autoCancel: true,
      alignment: DialogAlignment.Center
    });
    TabScrollerHolder.dlCallbacksOwner = this.instanceId;
    TabScrollerHolder.dlToggleSelecting = (): void => {
      this.toggleSelecting();
    };
    TabScrollerHolder.dlToggleSelectAll = (): void => {
      this.toggleSelectAll();
    };
    TabScrollerHolder.dlRetrySelected = (): void => {
      this.retryFailed(this.selectedIds);
    };
    TabScrollerHolder.dlRemoveSelected = (): void => {
      this.confirmRemoveSelected();
    };
    TabScrollerHolder.dlAddSelectedToPlaylist = (): void => {
      this.addSelectedToPlaylist();
    };
    TabScrollerHolder.dlResumeAll = (): void => {
      this.resumeAll();
    };
    TabScrollerHolder.dlPauseAll = (): void => {
      this.pauseAll();
    };
    // @SyncMonitor 不响应初始化：DownloadManager 可能早在别的 Tab 就推过快照，
    // 镜像在挂载前已就位，这里必须补一次分组缓存初始化。
    this.rebuildGroups();
    // ControlBar 派生缓存同理（与分组缓存同一次初始化）
    this.refreshQueueFlags();
    // 标题统计副行初值同理（@SyncMonitor 不响应初始化，快照镜像不触发回调）
    this.recomputeDlSubtitle();
    // 顶栏镜像初值同理（根栏可能在页面 aboutToAppear 前就已渲染）
    this.syncBarState();
    // 载入历史任务；后续所有进度/状态变化由 DownloadManager 推送到同一个 AppStorage 键
    DownloadManager.getInstance().ensureLoaded().catch((e: Error): void => {
      console.error(`load downloads failed: ${JSON.stringify(e)}`);
    });
    // 文件丢失全量 sweep：首屏一次；
    // ensureLoaded 之前到达的快照已由镜像同步进 tasks，这里能查到；
    // 之后到达的快照走 applyTasksSnapshot 里的增量检测。
    this.detectLostFiles().catch((e: Error): void => {
      console.error(`detect lost files failed: ${e.message}`);
    });
  }

  /**
   * 静态回调解绑：dl* 槽位的闭包捕获 this，实例销毁后
   * 不清理会持续持有已销毁组件（无法 GC）且触发时往死实例的 @State 写值——
   * 平板/横竖屏分支存在「临时实例先建后销毁」。
   * 归属校验：只有「最后注册的实例」才有权清空，防止先销毁的旧实例误清
   * 后注册新实例的回调（并发实例窗口期）。
   */
  aboutToDisappear(): void {
    if (TabScrollerHolder.dlCallbacksOwner === this.instanceId) {
      TabScrollerHolder.dlCallbacksOwner = -1;
      TabScrollerHolder.dlToggleSelecting = (): void => {};
      TabScrollerHolder.dlToggleSelectAll = (): void => {};
      TabScrollerHolder.dlRetrySelected = (): void => {};
      TabScrollerHolder.dlRemoveSelected = (): void => {};
      TabScrollerHolder.dlAddSelectedToPlaylist = (): void => {};
      TabScrollerHolder.dlResumeAll = (): void => {};
      TabScrollerHolder.dlPauseAll = (): void => {};
    }
  }

  private percent(t: DownloadTask): number {
    if (t.status === DownloadStatus.COMPLETED) {
      return 100;
    }
    // 镜像接管的在传任务：返回连续浮点，进度条由 animateTo 插值平滑推进；
    // 文案展示处再取整（见 statusText）。
    if (this.animTaskId === t.id && t.status === DownloadStatus.DOWNLOADING) {
      return this.animPercent;
    }
    if (t.totalBytes <= 0) {
      return 0;
    }
    const p: number = Math.floor((t.downloadedBytes / t.totalBytes) * 100);
    return p > 100 ? 100 : p;
  }

  /**
   * 实际码率文案。**优先实测带宽**：低码率源会给 30280 这个「192K」标签
   * 配上只有 66k 的实测带宽（B 站侧只有一份低码率音源时三个档位指向同一份数据），
   * 直接显示档位标签就是在骗用户。
   *
   * 逻辑已抽成公共函数 `formatTrackQuality`（`common/Constants.ts`），
   * 播放页显示同一首歌时要给出一致的文案，不要在这里另写一份。
   */
  private qualityText(t: DownloadTask): string {
    return formatTrackQuality(t.audioQuality, t.audioBandwidth);
  }

  /**
   * 状态行文案（只留数据，状态词由标题行右端的状态徽章承担）：
   * 下载中拼成「1.2 MB/s · 3.4MB/8.0MB」—— 速度给「是不是卡住了」的判断依据，
   * 两个体积给精确进度；速度缺失（刚开始的 1s 内 / 已断流归零）时该段自动省略。
   * 已完成「320kbps · 8.4MB」；排队「等待开始」；暂停只剩「已下/总量」。
   */
  private statusText(t: DownloadTask): string {
    switch (t.status) {
      case DownloadStatus.DOWNLOADING: {
        // 速度/体积同样读镜像：每份快照都刷新，不再随 5% 分桶冻结后突跳
        const tracked: boolean = this.animTaskId === t.id;
        const speed: number = tracked ? this.animSpeed : t.speed;
        const bytes: number = tracked ? this.animBytes : t.downloadedBytes;
        const parts: string[] = [];
        if (speed > 0) {
          parts.push(speedText(speed));
        }
        if (t.totalBytes > 0) {
          parts.push(`${mbText(bytes)}/${mbText(t.totalBytes)}`);
        } else if (bytes > 0) {
          parts.push(`已下载 ${mbText(bytes)}`);
        }
        return parts.join(' · ');
      }
      case DownloadStatus.COMPLETED: {
        // 文件丢失（第三方删除/移动）：覆盖「音质 · 大小」，
        // 引导用户走行内重试图标 / 菜单「重新下载」恢复
        if (this.lostFileTaskIds.has(t.id)) {
          return '文件已丢失，请重新下载';
        }
        const parts: string[] = [];
        const q: string = this.qualityText(t);
        if (q.length > 0) {
          parts.push(q);
        }
        if (t.totalBytes > 0) {
          parts.push(mbText(t.totalBytes));
        }
        return parts.join(' · ');
      }
      case DownloadStatus.ERROR:
        return t.errorMessage.length > 0 ? t.errorMessage : '下载失败';
      case DownloadStatus.PENDING:
        return '等待开始';
      case DownloadStatus.PAUSED:
        // 暂停时把已下到哪儿也说出来，用户才知道「继续」是从这儿接着走的；
        // 总大小未知时空串（「暂停」态由徽章表达，空 Text 占位保持行高）
        return t.totalBytes > 0
          ? `${mbText(t.downloadedBytes)}/${mbText(t.totalBytes)}` : '';
      default:
        return '';
    }
  }

  private isCurrent(t: DownloadTask): boolean {
    const cur: Track | null = this.currentTrack;
    if (!cur) {
      return false;
    }
    return cur.id === (t.musicId.length > 0 ? t.musicId : t.id);
  }

  private isSelected(id: string): boolean {
    return this.selectedIds.indexOf(id) >= 0;
  }

  /**
   * ForEach 的 key。**只编入不靠镜像/局部状态刷新的变化** —— 理由见文件头注释。
   *   · status：任何状态迁移都要重建（文案/结构全变）；
   *   · hasTotal：totalBytes 未知→已知切换「不确定进度环 ↔ 进度条」结构分支；
   *   · bucket：**仅未被镜像接管的下载行**编入 5% 分桶兜底；镜像行若也编入，
   *     每 5% 一次的重建会把进度条打回目标值，animateTo 就断了。
   * 选择模式（selecting / 选中态）刻意不进 key：多选进出要对保留节点做
   * 槽位展开动画（见 TaskRow），选中 ✓ 由保留节点读 @Local selectedIds 局部刷新。
   */
  private rowKey(t: DownloadTask): string {
    const tracked: boolean = this.animTaskId === t.id && t.status === DownloadStatus.DOWNLOADING;
    const bucket: number = !tracked && t.status === DownloadStatus.DOWNLOADING
      ? Math.floor(this.percent(t) / 5) : 0;
    const hasTotal: number = t.totalBytes > 0 ? 1 : 0;
    return `${t.id}|${t.status}|${hasTotal}${bucket}`;
  }

  /**
   * 行标题展示：合集子行带 P 序号前缀，展开后一眼看出「第几个分 P」；
   * 普通行 / 老任务（无序号标记）原样显示。序号随任务不变，无需进 rowKey。
   */
  private taskTitleText(t: DownloadTask, nested: boolean): string {
    if (nested && t.partTotal > 1 && t.partNo > 0) {
      // 标题本身已是合成的 P 序号（纯序号分 P 名，见 expandVideoParts 的
      // 「P{序号}」回落）时不再叠前缀，避免出现「P3 · P3」。
      if (t.title === `P${t.partNo}`) {
        return t.title;
      }
      return `P${t.partNo} · ${t.title}`;
    }
    return t.title;
  }

  // ===== 合集（多 P）分组 =====

  /**
   * 推导一条任务所属的分组键。
   *
   * 分 P 任务由 expandVideoParts 展开，musicId 形如 `BV1xx…#cid`（首个分 P 复用
   * 原条目 id，即纯 bvid）。因此：BV 开头的 musicId 取 `#` 前的 bvid 归组；
   * 音乐中心那类音乐 id 一条任务自成一组，用任务 id 保证绝不与别人合并。
   * 单 P 视频的组里只有它自己，渲染上与普通行完全一致（见 buildGroups 后的分支）。
   */
  private groupKeyOf(t: DownloadTask): string {
    // ⚠️ 歌单组**优先级最高**：整单下载的曲目既可能与别人同 bvid（不会），
    // 也可能自身是分 P（会），但只要带 playlistId 就必须按歌单归组 ——
    // 用户看到的是「一张歌单卡片」，不是一堆单曲行。
    if (t.playlistId.length > 0) {
      return `pl:${t.playlistId}`;
    }
    const mid: string = t.musicId.length > 0 ? t.musicId : t.id;
    if (mid.indexOf('BV') === 0) {
      const hash: number = mid.indexOf('#');
      return hash > 0 ? mid.substring(0, hash) : mid;
    }
    return t.id;
  }

  /**
   * 组内第一个非空的合集标题。多 P 任务入库时每条都带同一份
   * collectionTitle，取第一个即可；老任务（无该字段）返回空串。
   */
  private collectionTitleOf(g: DownloadGroup): string {
    for (let i = 0; i < g.tasks.length; i++) {
      const ct: string = g.tasks[i].collectionTitle;
      if (ct.length > 0) {
        return ct;
      }
    }
    return '';
  }

  /**
   * 是否是合集（多 P）组。
   *
   * 新任务看显式 `partTotal > 1` 标记；兼容升级前的在途/历史任务——
   * BV 键 + 组内多条也按合集处理（旧推导方式兜底）。
   * 歌单组（`pl:` 键）不算：它的聚合语义是「歌单卡片」，不是分 P 合集。
   * **组内仅剩 1 条的合集也返回 true**：渲染分支用它判定组头，
   * 避免合集删到只剩一首后退化和普通行无法区分。
   *
   * 本方法含全组 some()，**只允许 buildGroups 归组时调用**
   * （结果缓存进 g.isCollection）；渲染热路径一律读缓存，别再直接调这里。
   */
  private isCollectionGroup(g: DownloadGroup): boolean {
    if (g.key.indexOf('pl:') === 0) {
      return false;
    }
    if (g.tasks.length > 1) {
      return true;
    }
    return g.tasks.some((t: DownloadTask): boolean => t.partTotal > 1);
  }

  /**
   * 歌单组（`pl:` 键）是否按歌单卡片渲染：组内 >1 条时渲染为带组头的歌单卡片
   * （标题=歌单名、可展开子行）；只剩 1 条退回普通行，
   * 保持单曲下载的既有观感。
   */
  private isPlaylistCard(g: DownloadGroup): boolean {
    return g.key.indexOf('pl:') === 0 && g.tasks.length > 1;
  }

  /**
   * 把扁平任务表归成分组视图。
   * 组内按创建时间升序（= 分 P 排队顺序）；组间按组内最新任务的创建时间降序，
   * 与原列表「新在前」的观感保持一致。
   */
  private buildGroups(): DownloadGroup[] {
    // 列表清空即退出手动排序模式：回到默认「新在前」，
    // 避免空序列外的陈旧键影响下一轮归组排序
    if (this.tasks.length === 0) {
      this.manualGroupOrder = [];
    }
    const map: Map<string, DownloadGroup> = new Map<string, DownloadGroup>();
    for (let i = 0; i < this.tasks.length; i++) {
      const t: DownloadTask = this.tasks[i];
      const key: string = this.groupKeyOf(t);
      let g: DownloadGroup | undefined = map.get(key);
      if (g === undefined) {
        // 占位派生字段（counts/isCollection）：map.forEach 里逐组重算覆盖。
        // 对象字面量必须补全这两个字段（DownloadGroup 必填）。
        const created: DownloadGroup = {
          key: key,
          title: '',
          coverUrl: '',
          tasks: [],
          counts: { done: 0, downloading: 0, pending: 0, paused: 0, failed: 0 },
          isCollection: false
        };
        map.set(key, created);
        g = created;
      }
      g.tasks.push(t);
    }
    const groups: DownloadGroup[] = [];
    map.forEach((g: DownloadGroup): void => {
      g.tasks.sort((a: DownloadTask, b: DownloadTask): number => a.createdAt - b.createdAt);
      const head: DownloadTask = g.tasks[0];
      // 歌单组的标题用**歌单名**（组头要能一眼看出是哪张歌单，而不是组内第一首歌名）；
      // 合集组优先用显式 collectionTitle —— 依赖「首条任务标题恰为合集标题」的
      // 隐式约定会在首 P 被删后退化成分 P 名；老任务无字段时回退该约定。
      const collectionTitle: string = this.collectionTitleOf(g);
      g.title = head.playlistName.length > 0
        ? head.playlistName
        : (collectionTitle.length > 0 ? collectionTitle : head.title);
      g.coverUrl = head.coverUrl;
      // 派生字段缓存：每份快照每组各算一次，
      // 渲染热路径（组头文案 / key 生成 / 渲染分支）全部读缓存，O(组大小) → O(1)。
      g.counts = this.countGroup(g);
      g.isCollection = this.isCollectionGroup(g);
      groups.push(g);
    });
    // 未完成组置顶（下载页重新设计 方案B）：有进行中/排队/暂停/失败任务的组排前，
    // 段内仍「新在前」。手动拖动序优先（下方 manualGroupOrder 分支），用户显式
    // 排过的顺序不被自动置顶打乱。刻意不加「正在下载 · N」段标题 —— 插非
    // DownloadGroup 的条目会让 onMove 下标错位、拖动删错组（§5 红线）。
    groups.sort((a: DownloadGroup, b: DownloadGroup): number => {
      const ua: number = (a.counts.downloading + a.counts.pending + a.counts.paused + a.counts.failed) > 0 ? 0 : 1;
      const ub: number = (b.counts.downloading + b.counts.pending + b.counts.paused + b.counts.failed) > 0 ? 0 : 1;
      if (ua !== ub) {
        return ua - ub;
      }
      const la: number = a.tasks[a.tasks.length - 1].createdAt;
      const lb: number = b.tasks[b.tasks.length - 1].createdAt;
      return lb - la;
    });
    // 手动组序应用：拖动过的列表停止自动重排，新组（重下/新请求产生的
    // 新组键）仍按默认「新在前」置顶——否则下载中途插入一条会让整列跳序。
    if (this.manualGroupOrder.length > 0) {
      const ordered: Set<string> = new Set<string>(this.manualGroupOrder);
      const byKey: Map<string, DownloadGroup> = new Map<string, DownloadGroup>();
      const fresh: DownloadGroup[] = [];
      for (let i = 0; i < groups.length; i++) {
        byKey.set(groups[i].key, groups[i]);
        if (!ordered.has(groups[i].key)) {
          fresh.push(groups[i]);
        }
      }
      const result: DownloadGroup[] = fresh.slice();
      for (let i = 0; i < this.manualGroupOrder.length; i++) {
        const g: DownloadGroup | undefined = byKey.get(this.manualGroupOrder[i]);
        if (g !== undefined) {
          result.push(g);
        }
      }
      // 回写：丢弃已删组的陈旧键、吸收新组键，序列与可视顺序恒一致
      this.manualGroupOrder = result.map((g: DownloadGroup): string => g.key);
      return result;
    }
    return groups;
  }

  /** 分组缓存唯一写入口：aboutToAppear 初始化 + onTasksSnapshot 每次快照重算 */
  private rebuildGroups(): void {
    this.groups = this.buildGroups();
  }

  /**
   * 长按拖动整组重排（ForEach.onMove 回调，仅单列分支注册）。
   *
   * onMove 由系统在拖拽**松手后**触发一次（from = 拖起下标，to = 落点下标），
   * 下标限定在 ForEach 数据（this.groups）内 —— 不含列表顶部的占位条目。
   *
   * 一次拖动做三件事：本地 groups 对齐（与系统已完成的视觉移动一致）、
   * manualGroupOrder 记录（让下一次 500ms 快照重算不冲掉顺序）、
   * 摊平任务 id 序交给 DownloadManager.reorderQueue（真正改变下载先后）。
   * 组内 tasks 已按 createdAt 升序（= 分 P 排队顺序），摊平即保持组内顺序。
   */
  private onGroupMove(from: number, to: number): void {
    // 多选态禁用（双保险之二，onMove 注册处已不注册）：
    // 多选态条目点击语义已让位点选，不允许再拖动。
    if (this.selecting || from < 0 || from >= this.groups.length) {
      return;
    }
    const moved: DownloadGroup = this.groups[from];
    const next: DownloadGroup[] = [...this.groups];
    next.splice(from, 1);
    const target: number = Math.max(0, Math.min(to, next.length));
    next.splice(target, 0, moved);
    this.groups = next;
    this.manualGroupOrder = next.map((g: DownloadGroup): string => g.key);
    const taskIds: string[] = [];
    next.forEach((g: DownloadGroup): void => {
      g.tasks.forEach((t: DownloadTask): void => {
        taskIds.push(t.id);
      });
    });
    DownloadManager.getInstance().reorderQueue(taskIds);
  }

  /**
   * 组内各状态计数。**只允许 buildGroups 归组时调用**
   * （结果缓存进 g.counts）；渲染热路径读缓存，别再直接调这里。
   */
  private countGroup(g: DownloadGroup): GroupCounts {
    const c: GroupCounts = { done: 0, downloading: 0, pending: 0, paused: 0, failed: 0 };
    for (let i = 0; i < g.tasks.length; i++) {
      switch (g.tasks[i].status) {
        case DownloadStatus.COMPLETED:
          c.done += 1;
          break;
        case DownloadStatus.DOWNLOADING:
          c.downloading += 1;
          break;
        case DownloadStatus.PENDING:
          c.pending += 1;
          break;
        case DownloadStatus.PAUSED:
          c.paused += 1;
          break;
        case DownloadStatus.ERROR:
          c.failed += 1;
          break;
        default:
          break;
      }
    }
    return c;
  }

  /** 整组进度（0~100）。任何一条的总大小未知时返回 -1（界面据此显示不确定态） */
  private groupPercent(g: DownloadGroup): number {
    // 镜像接管的在传分组：返回连续浮点，进度条由 animateTo 插值平滑推进
    if (this.animGroupKey === g.key) {
      return this.animGroupPercent;
    }
    let doneBytes: number = 0;
    let totalBytes: number = 0;
    for (let i = 0; i < g.tasks.length; i++) {
      doneBytes += g.tasks[i].downloadedBytes;
      totalBytes += g.tasks[i].totalBytes;
    }
    if (totalBytes <= 0) {
      return -1;
    }
    const p: number = Math.floor((doneBytes / totalBytes) * 100);
    return p > 100 ? 100 : p;
  }

  /** 整组实时速度 = 各分 P 速度之和（串行队列里同时最多一条在传，求和即为兼容并发而写） */
  private groupSpeed(g: DownloadGroup): number {
    if (this.animGroupKey === g.key) {
      return this.animGroupSpeed;
    }
    let sum: number = 0;
    for (let i = 0; i < g.tasks.length; i++) {
      sum += g.tasks[i].speed;
    }
    return sum;
  }

  /**
   * 组头状态行（重写修 D6：数字/量词重复、「5 首 · 已完成 · 共 5 首」）。
   * 类型规模由标题行类型徽章承担，前缀整段去掉；完成态「已缓存 N 首 · X」，
   * 未完成态规模只在「已下载 x/N」出现一次。
   * counts / isCollection 读 buildGroups 归组缓存。
   */
  private groupStatusText(g: DownloadGroup): string {
    const c: GroupCounts = g.counts;
    const total: number = g.tasks.length;
    if (c.done === total) {
      // 完成态：不再重复数字（组大小由「N 首/N 个分P」只说一次）；
      // size = 组内已完成任务的 totalBytes 之和（与标题副行同口径）
      let sizeBytes: number = 0;
      for (let i: number = 0; i < g.tasks.length; i++) {
        sizeBytes += g.tasks[i].totalBytes;
      }
      const sizePart: string = sizeBytes > 0 ? ` · ${sizeText(sizeBytes)}` : '';
      return g.isCollection
        ? `已缓存 ${total} 个分P${sizePart}`
        : `已缓存 ${total} 首${sizePart}`;
    }
    const parts: string[] = [];
    if (c.downloading > 0) {
      // 镜像接管时为连续浮点，展示取整
      const p: number = this.groupPercent(g);
      parts.push(p >= 0 ? `${Math.floor(p)}%` : '下载中');
      const sp: number = this.groupSpeed(g);
      if (sp > 0) {
        parts.push(speedText(sp));
      }
    } else if (c.pending > 0) {
      parts.push(this.queuePaused ? '已暂停' : '排队中');
    } else if (c.paused > 0) {
      const p: number = this.groupPercent(g);
      parts.push(p >= 0 ? `已暂停 ${Math.floor(p)}%` : '已暂停');
    }
    parts.push(`已下载 ${c.done}/${total}`);
    if (c.failed > 0) {
      parts.push(`${c.failed} 个失败`);
    }
    return parts.join(' · ');
  }

  /**
   * 分组行的 ForEach key。与 rowKey 同理（见文件头注释）：只编入不靠镜像/局部状态
   * 刷新的变化 —— 状态计数、任务数、总大小未知→已知、展开态。
   * bucket 仅未接管的分组编入；选择模式刻意不进 key（见 rowKey）。
   */
  private groupRowKey(g: DownloadGroup): string {
    const c: GroupCounts = g.counts;
    const tracked: boolean = this.animGroupKey === g.key && c.downloading > 0;
    const pct: number = this.groupPercent(g);
    const hasTotal: number = pct >= 0 ? 1 : 0;
    const bucket: number = tracked ? 0 : (hasTotal ? Math.floor(pct / 5) : 0);
    const expanded: number = this.isExpanded(g.key) ? 1 : 0;
    return `${g.key}|${g.tasks.length}|${c.done},${c.downloading},${c.pending},${c.paused},${c.failed}|${hasTotal}${bucket}|${expanded}`;
  }

  private isExpanded(key: string): boolean {
    return this.expandedGroups.indexOf(key) >= 0;
  }

  private toggleGroup(key: string): void {
    if (this.isExpanded(key)) {
      this.expandedGroups = this.expandedGroups.filter((k: string): boolean => k !== key);
    } else {
      this.expandedGroups = [...this.expandedGroups, key];
    }
  }

  private groupTaskIds(g: DownloadGroup): string[] {
    return g.tasks.map((t: DownloadTask): string => t.id);
  }

  private isGroupSelected(g: DownloadGroup): boolean {
    return g.tasks.every((t: DownloadTask): boolean => this.isSelected(t.id));
  }

  /** 选择模式下点组头：整组全选 / 整组取消，子行仍可单独微调 */
  private toggleSelectGroup(g: DownloadGroup): void {
    const ids: string[] = this.groupTaskIds(g);
    if (this.isGroupSelected(g)) {
      this.selectedIds = this.selectedIds.filter((id: string): boolean => ids.indexOf(id) < 0);
      return;
    }
    const merged: string[] = [...this.selectedIds];
    for (let i = 0; i < ids.length; i++) {
      if (merged.indexOf(ids[i]) < 0) {
        merged.push(ids[i]);
      }
    }
    this.selectedIds = merged;
  }

  /**
   * 把一条已下载任务转成可播放曲目。
   *
   * 关键是带上 `localFilePath` —— 播放内核看到它就完全跳过音源解析，直接播沙箱文件
   * （断网也能放）。id 用 musicId 而不是任务 id，这样行点击的播放/暂停判定（isCurrent）、
   * 以及播放页显示的曲目都和下载条目的音乐身份对得上。
   *
   * 同时从 musicId 反推 bvid/cid 带上：播放仍走本地分支（localFilePath 优先），
   * 但曲目身份不丢 —— 歌词面板的 B 站字幕探测/获取（LyricsComponent 门控看
   * bvid/aid）、「进 UP 主页」等链路照常可用。单 P（musicId 纯 bvid）cid 留空，
   * 由字幕 API 的 resolveSubtitleTarget 经 getVideoDetail 自动补；多 P
   * （`bvid#cid`）直取对应分 P。BV 前缀守卫：musicId 缺失回落任务 id、
   * 或音乐中心任务（musicId 非 BV）时留空，不产假 bvid。
   */
  private toLocalTrack(t: DownloadTask): Track {
    const rawId: string = t.musicId.length > 0 ? t.musicId : t.id;
    const hash: number = rawId.indexOf('#');
    const isBv: boolean = rawId.indexOf('BV') === 0;
    return buildTrack({
      id: rawId,
      bvid: isBv ? (hash > 0 ? rawId.substring(0, hash) : rawId) : '',
      cid: isBv && hash > 0 ? rawId.substring(hash + 1) : '',
      title: t.title,
      artist: t.artist,
      coverUrl: t.coverUrl,
      localFilePath: t.localFilePath
    });
  }

  /** 点击已完成的条目：以「这首打头、其余已下载的跟在后面」组成队列播放 */
  private play(t: DownloadTask): void {
    // 点的就是当前曲目：切换播放/暂停（播放中→暂停，暂停中→续播），
    // 与其它列表页 playOrToggle 的语义一致；不重建队列从头重播。
    // isCurrent 与 toLocalTrack 同一套 id 映射（musicId 优先、回落任务 id）。
    if (this.isCurrent(t)) {
      MusicPlayer.getInstance().togglePlay();
      return;
    }
    const done: DownloadTask[] = this.tasks.filter(
      (x: DownloadTask): boolean =>
        x.status === DownloadStatus.COMPLETED && x.localFilePath.length > 0
    );
    if (done.length === 0) {
      return;
    }
    const list: Track[] = [this.toLocalTrack(t)];
    for (let i = 0; i < done.length; i++) {
      if (done[i].id !== t.id) {
        list.push(this.toLocalTrack(done[i]));
      }
    }
    MusicPlayer.getInstance().playAll(list);
  }

  private deleteFile(t: DownloadTask): void {
    if (t.localFilePath && t.localFilePath.length > 0) {
      // 异步 unlink，不阻塞主线程
      fs.unlink(t.localFilePath).catch((): void => {
        // 文件可能已不存在，忽略
      });
    }
  }

  private remove(t: DownloadTask): void {
    DownloadManager.getInstance().removeTask(t.id).catch((e: Error): void => {
      console.error(`remove download failed: ${JSON.stringify(e)}`);
    });
    this.deleteFile(t);
    this.toast(`已删除「${t.title}」`, 1200);
  }

  /** 删除前二次确认（整组）：一次删掉合集下的全部分 P 任务 / 整张歌单的全部曲目与文件 */
  private confirmRemoveGroup(g: DownloadGroup): void {
    const isPlaylist: boolean = g.tasks[0].playlistId.length > 0;
    showConfirm(this.getUIContext(), {
      title: isPlaylist ? '删除歌单下载' : '删除合集下载',
      message: isPlaylist
        ? `确定删除「${g.title}」下载的全部 ${g.tasks.length} 首吗？已下载的音频文件也会一并移除。`
        : `确定删除「${g.title}」下的 ${g.tasks.length} 个分 P 任务吗？已下载的音频文件也会一并移除。`,
      confirmText: '删除',
      onConfirm: (): void => {
        this.removeGroup(g);
      }
    });
  }

  private removeGroup(g: DownloadGroup): void {
    const ids: string[] = this.groupTaskIds(g);
    // 先删文件：任务快照里有 localFilePath，删完库记录就拿不到了
    for (let i = 0; i < g.tasks.length; i++) {
      this.deleteFile(g.tasks[i]);
    }
    DownloadManager.getInstance().removeTasks(ids).catch((e: Error): void => {
      console.error(`remove downloads failed: ${JSON.stringify(e)}`);
    });
    // 收起该组的展开态，避免残留一个指向空组的记录
    this.expandedGroups = this.expandedGroups.filter((k: string): boolean => k !== g.key);
    this.toast(`已删除「${g.title}」的 ${ids.length} 个任务`, 1200);
  }

  /** 统一 Toast 封装：与设置 / 搜索等页保持同一套回执通道（规范 5.2）。 */
  private toast(message: string, duration: number): void {
    showAppToast(message, duration);
  }

  /** 删除前二次确认：避免误触把已下载的音频一并删掉。 */
  private confirmRemove(t: DownloadTask): void {
    showConfirm(this.getUIContext(), {
      title: '删除下载',
      message: `确定删除「${t.title}」吗？已下载的音频文件也会一并移除。`,
      confirmText: '删除',
      onConfirm: (): void => {
        this.remove(t);
      }
    });
  }

  // ===== 条目「⋯」菜单（与歌单详情页同一套交互） =====

  /** 从任务反推 bvid：musicId 形如 `BV1xx…`（单视频）/ `BV1xx…#cid`（分 P）；非 BV（音乐中心）返回空串 */
  private bvidOfTask(t: DownloadTask): string {
    const rawId: string = t.musicId.length > 0 ? t.musicId : t.id;
    if (rawId.indexOf('BV') !== 0) {
      return '';
    }
    const hash: number = rawId.indexOf('#');
    return hash > 0 ? rawId.substring(0, hash) : rawId;
  }

  /**
   * 菜单动作用 Track（加入队列 / 加入歌单共用）。刻意**不带 localFilePath**：
   * 播放层已有「本地优先」（MusicPlayer.loadAndPlay 按 track.id 查
   * completedLocalPath，命中直接播沙箱文件）—— 带上反而会在下载被删后残留
   * 脏路径（localFilePath 非空直接走本地分支、不再回在线解析）。
   * id = musicId，与 completedLocalPath 的 musicId 精确匹配同源。
   */
  private toMenuTrack(t: DownloadTask): Track {
    const rawId: string = t.musicId.length > 0 ? t.musicId : t.id;
    const hash: number = rawId.indexOf('#');
    // BV 前缀守卫：音乐中心任务（musicId 非 BV）/ musicId 缺失回落任务 id 时
    // bvid 留空 —— 假 bvid 会错误通过字幕探测门控与双向收藏夹的「无 BV 号」过滤。
    const isBv: boolean = rawId.indexOf('BV') === 0;
    return buildTrack({
      id: rawId,
      bvid: isBv ? (hash > 0 ? rawId.substring(0, hash) : rawId) : '',
      cid: isBv && hash > 0 ? rawId.substring(hash + 1) : '',
      title: t.title,
      artist: t.artist,
      coverUrl: t.coverUrl
    });
  }

  /**
   * 「进入 UP 主页」：bvid → getVideoDetail（带 viewCache，TTL 内不重复请求）
   * → owner.mid → push UpSpace（PlaylistDetail.openUpSpace 同款）。
   * 音乐中心条目（musicId 非 BV）没有 UP 信息，toast 后返回。
   */
  private async openUpSpaceFromTask(t: DownloadTask): Promise<void> {
    const bvid: string = this.bvidOfTask(t);
    if (bvid.length === 0) {
      this.toast('这条没有 UP 主信息', 1500);
      return;
    }
    this.toast('正在获取投稿作者…', 1200);
    let mid: string = '';
    try {
      const detail: VideoDetail = await BilibiliApi.getVideoDetail(bvid);
      mid = detail.owner ? String(detail.owner.mid) : '';
    } catch (e) {
      console.error(`openUpSpace resolve mid failed: ${JSON.stringify(e)}`);
    }
    if (mid.length === 0) {
      this.toast('获取 UP 主失败', 1500);
      return;
    }
    NavStackHolder.stack.pushPathByName('UpSpace', new UpSpaceRouteParam(mid, t.artist, ''));
  }

  /** 单条「加入队列」：菜单恒显，未下载完成点选时 toast 拦截（宁可无反应也不播半截文件） */
  private addToQueueFromTask(t: DownloadTask): void {
    if (t.status !== DownloadStatus.COMPLETED || t.localFilePath.length === 0) {
      this.toast('这首歌还没下载完成', 1500);
      return;
    }
    MusicPlayer.getInstance().addToQueue(this.toMenuTrack(t));
    this.toast('已加入播放队列', 1500);
  }

  /** 组头「加入队列」：组内全部已完成任务入队；一首都没有则拦截 */
  private addToQueueFromGroup(g: DownloadGroup): void {
    const done: DownloadTask[] = g.tasks.filter((x: DownloadTask): boolean =>
      x.status === DownloadStatus.COMPLETED && x.localFilePath.length > 0);
    if (done.length === 0) {
      this.toast('组内还没有下载完成的条目', 1500);
      return;
    }
    for (let i = 0; i < done.length; i++) {
      MusicPlayer.getInstance().addToQueue(this.toMenuTrack(done[i]));
    }
    this.toast(done.length > 1 ? `已加入播放队列 ${done.length} 首` : '已加入播放队列', 1500);
  }

  /** 单曲行 / 分 P 子行「⋯」菜单（顺序纪律：破坏性的删除放最后） */
  private taskMenuItems(t: DownloadTask): MenuElement[] {
    const items: MenuElement[] = [
      {
        value: '加入队列',
        action: (): void => {
          this.addToQueueFromTask(t);
        }
      },
      {
        value: '加入歌单',
        action: (): void => {
          this.openPicker([this.toMenuTrack(t)]);
        }
      },
      {
        value: '进入 UP 主页',
        action: (): void => {
          this.openUpSpaceFromTask(t);
        }
      },
      {
        value: 'AI 转写',
        action: (): void => {
          this.transcribeFromTask(t);
        }
      }
    ];
    // 文件丢失条目的「重新下载」：插在删除前（破坏性操作恒最后）；
    // 正常已完成条目不出此入口，防误触重下覆盖好文件
    if (t.status === DownloadStatus.COMPLETED && this.lostFileTaskIds.has(t.id)) {
      items.push({
        value: '重新下载',
        action: (): void => {
          this.doRedownload(t);
        }
      });
    }
    items.push({
      value: '删除',
      action: (): void => {
        this.confirmRemove(t);
      }
    });
    return items;
  }

  /**
   * 条目「AI 转写」（LyricsComponent.confirmTranscribe 同款链路，入口换下载条目）：
   *   · 未下载完成 → toast 拦截（转写需要本地音频，本页没有听后缓存兜底语义）；
   *   · 引擎未就绪 → 确认框引导去「转写模型」页下载；
   *   · 已在转写 → toast 拦截（coordinator 内 running 守卫是静默的，菜单入口补可感知反馈）；
   *   · 就绪 → 确认框 → startThirdPartyTranscribe（进度横幅由 AppStorage 五键驱动）。
   */
  private transcribeFromTask(t: DownloadTask): void {
    if (t.status !== DownloadStatus.COMPLETED || t.localFilePath.length === 0) {
      this.toast('下载完成后才能转写', 1500);
      return;
    }
    if (!hasReadyAsrEngine()) {
      showConfirm(this.getUIContext(), {
        title: '下载转写模型',
        message: 'AI 转写需要先下载第三方转写模型（如 SenseVoice，约 229MB），'
          + '下载到本机后可离线转写歌词。\n\n是否前往「转写模型」页下载？',
        confirmText: '前往下载',
        onConfirm: (): void => {
          NavStackHolder.push('AsrModels', undefined);
        }
      });
      return;
    }
    if (AppStorage.get<boolean>(STORE_TRANSCRIBE_RUNNING) === true) {
      this.toast('已有转写任务进行中', 1500);
      return;
    }
    showConfirm(this.getUIContext(), {
      title: 'AI 转写歌词',
      message: `将用 ${currentEngineLabel()} 模型在本地生成歌词。演唱含伴奏时识别准确率有限，`
        + '结果作为草稿，请用「编辑歌词」修正。首次加载模型需几秒，期间请保持应用在前台。',
      confirmText: '开始转写',
      onConfirm: (): void => {
        void startThirdPartyTranscribe(this.toMenuTrack(t)).then((o: AsrTranscribeOutcome): void => {
          if (!o.ok && !o.cancelled) {
            this.toast(o.message, 2400);
          }
        });
      }
    });
  }

  /** 组头「⋯」菜单：加入队列取组内已完成、加入歌单收组内全部、UP 主页取第一首、删除 = 整组（沿用二次确认） */
  private groupMenuItems(g: DownloadGroup): MenuElement[] {
    return [
      {
        value: '加入队列',
        action: (): void => {
          this.addToQueueFromGroup(g);
        }
      },
      {
        value: '加入歌单',
        action: (): void => {
          this.openPicker(g.tasks.map((x: DownloadTask): Track => this.toMenuTrack(x)));
        }
      },
      {
        value: '进入 UP 主页',
        action: (): void => {
          this.openUpSpaceFromTask(g.tasks[0]);
        }
      },
      {
        value: '删除',
        action: (): void => {
          this.confirmRemoveGroup(g);
        }
      }
    ];
  }

  // ===== 加入歌单（WatchHistoryPage 同款：无歌单自动建单兜底 + 选择弹层；多曲批量走 addTracksToPlaylist） =====

  /** 没有任何歌单时的兜底：新建歌单并直接加入（名字取自第一首） */
  private createPlaylistAndAdd(tracks: Track[], existing: Playlist[]): void {
    const name: string = LibraryStore.nextPlaylistNameForTrack(tracks[0], existing);
    const created: Playlist = LibraryStore.createPlaylist({ name: name });
    const updated: Playlist | null = LibraryStore.addTracksToPlaylist(created.id, tracks);
    this.toast(updated ? `已新建歌单「${name}」并加入` : '加入歌单失败', 1800);
  }

  /** 打开「加入歌单」选择弹层；已有歌单列表为空时跳过弹层直接自动建单 */
  private openPicker(tracks: Track[]): void {
    if (tracks.length === 0) {
      return;
    }
    const options: Playlist[] = LibraryStore.getAddablePlaylists();
    if (options.length === 0) {
      this.createPlaylistAndAdd(tracks, options);
      return;
    }
    this.playlistOptions = options;
    this.pickerTracks = tracks;
    this.playlistPickerController?.open();
  }

  /** 弹层里的「新建歌单并加入」：省掉一次跳转（快照沿用弹层打开时的列表，重名检查基于它即可） */
  private createPlaylistFromPicker(): void {
    const tracks: Track[] = this.pickerTracks;
    const options: Playlist[] = this.playlistOptions;
    this.playlistPickerController?.close();
    if (tracks.length > 0) {
      this.createPlaylistAndAdd(tracks, options);
    }
  }

  private addToPlaylistFromPicker(p: Playlist): void {
    const tracks: Track[] = this.pickerTracks;
    this.playlistPickerController?.close();
    if (tracks.length === 0) {
      return;
    }
    const updated: Playlist | null = LibraryStore.addTracksToPlaylist(p.id, tracks);
    this.toast(updated ? `已加入「${p.name}」` : '加入歌单失败', 1600);
  }

  /**
   * 多选工具条「加入歌单」：选区任务转 Track（组头菜单同款配方，不过滤下载状态 ——
   * 加歌单只是元数据，不依赖本地文件）后开「加入歌单」选择弹层。
   * 加入后保持多选态与选区不变：用户可再点一次连加到多个歌单。
   */
  private addSelectedToPlaylist(): void {
    if (this.selectedIds.length === 0) {
      this.toast('还没有选中条目', 1500);
      return;
    }
    const tracks: Track[] = [];
    for (let i = 0; i < this.selectedIds.length; i++) {
      // taskById 取不到 = 快照与内存表刚好错开一拍（点击瞬间被删），跳过即可
      const t: DownloadTask | undefined = this.taskById(this.selectedIds[i]);
      if (t !== undefined) {
        tracks.push(this.toMenuTrack(t));
      }
    }
    this.openPicker(tracks);
  }

  /**
   * 重试一批失败任务（单条 / 整组 / 多选都走这里）。
   *
   * 只对 **FAILED** 的条目生效：正常进行中 / 已完成的传进来会被 `retryTasks` 跳过，
   * 所以外层不必先过滤一遍（少一处判断就少一处不一致）。
   *
   * 「仅 WiFi 下载」被拦时照样**只问一次**，用户同意后整批以 override 重跑
   * （与歌单整单下载同一套做法，见 PlaylistsPage.enqueuePlaylist）。
   */
  private retryFailed(ids: string[]): void {
    if (this.retrying) {
      // 连点给出反馈，不静默 return
      this.toast('正在重试，请稍候', 1200);
      return;
    }
    if (ids.length === 0) {
      this.toast('没有失败的任务', 1500);
      return;
    }
    this.retrying = true;
    DownloadManager.getInstance().retryTasks(ids, false)
      .then((r: DownloadStartResult): void => {
        if (r.blockedReason.length > 0) {
          // 弹窗是 autoCancel，点遮罩/返回键关闭不触发任何
          // 按钮回调 → retrying 永久卡 true。先释放再弹：retrying 只表达「网络
          // 请求在途」，弹窗等待期不该占用（真正的重试请求由弹窗按钮再次置起）。
          this.retrying = false;
          this.confirmRetryOnCellular(ids);
          return;
        }
        this.retrying = false;
        this.toast(this.retryResultText(r), 2000);
      })
      .catch((e: Error): void => {
        this.retrying = false;
        console.error(`retry failed: ${e.message}`);
        this.toast('重试失败，请稍后再试', 1800);
      });
  }

  /** 「仅 WiFi 下载」拦下的统一询问壳：正文与确认动作由调用方注入 */
  private confirmOnCellular(message: string, confirmText: string, onConfirm: () => void): void {
    showConfirm(this.getUIContext(), {
      title: '仅 WiFi 下载',
      message: message,
      confirmText: confirmText,
      onConfirm: onConfirm
    });
  }

  /** 「仅 WiFi 下载」拦下时的批量重试询问（整批放行，不逐条问） */
  private confirmRetryOnCellular(ids: string[]): void {
    this.confirmOnCellular(
      `${WIFI_ONLY_BLOCKED}\n继续会使用移动数据重试这 ${ids.length} 个失败任务。`,
      '继续重试',
      (): void => {
        // retrying 语义 = 「重试网络请求在途」：真正发请求前重新置起，
        // 弹窗等待期不占用（见 retryFailed 里 blocked 分支的说明）
        this.retrying = true;
        DownloadManager.getInstance().retryTasks(ids, true)
          .then((r: DownloadStartResult): void => {
            this.retrying = false;
            this.toast(this.retryResultText(r), 2000);
          })
          .catch((e: Error): void => {
            this.retrying = false;
            console.error(`retry(ignoreWifiLimit) failed: ${e.message}`);
            this.toast('重试失败，请稍后再试', 1800);
          });
      });
  }

  private retryResultText(r: DownloadStartResult): string {
    if (r.queued === 0 && r.skipped === 0) {
      return '没有可重试的任务';
    }
    if (r.queued === 0) {
      return '选中的任务都不是失败状态';
    }
    const tail: string = r.skipped > 0 ? `，跳过 ${r.skipped} 个非失败任务` : '';
    return `已重新加入队列 ${r.queued} 个${tail}`;
  }

  /**
   * 重新下载一条「已完成但文件丢失」的任务。
   *
   * redownloadTask 内部仿 retryTasks「删旧记录 + trackOfTask 重建」，刻意不走
   * requestDownload —— 其 resolveDownloadTracks 会展开 multi-P，重下一个分 P
   * 会把整视频所有分 P 拉回队列。入口仅对丢失行开放（重试图标 / 菜单项），
   * 正常已完成条目不出，防误触覆盖好文件。
   */
  private doRedownload(t: DownloadTask): void {
    if (this.redownloading) {
      this.toast('正在重新下载，请稍候', 1200);
      return;
    }
    this.redownloading = true;
    DownloadManager.getInstance().redownloadTask(t.id, false)
      .then((r: DownloadStartResult): void => {
        this.redownloading = false;
        this.handleRedownloadResult(t, r);
      })
      .catch((e: Error): void => {
        this.redownloading = false;
        console.error(`redownload failed: ${e.message}`);
        this.toast('重新下载失败，请稍后再试', 1800);
      });
  }

  /** 重下结果的统一收口：WiFi 拦截弹窗、其余 blockedReason 直出、成功移出丢失集 */
  private handleRedownloadResult(t: DownloadTask, r: DownloadStartResult): void {
    if (r.blockedReason === WIFI_ONLY_BLOCKED) {
      this.confirmRedownloadOnCellular(t);
      return;
    }
    if (r.blockedReason.length > 0) {
      // 例：「任务信息不足，无法重新下载」（音乐中心条目拆不出 BV 号）
      this.toast(r.blockedReason, 2000);
      return;
    }
    if (r.queued > 0) {
      // 成功：立即移出丢失集（重建 Set 赋值），行切回排队/下载进度态；
      // 任务已变 PENDING，快照增量检测不会再把它标回丢失。
      const lost: Set<string> = new Set<string>(this.lostFileTaskIds);
      lost.delete(t.id);
      this.lostFileTaskIds = lost;
      const known: Set<string> = new Set<string>(this.knownCompletedIds);
      known.delete(t.id);
      this.knownCompletedIds = known;
      this.toast('已加入重新下载', 1500);
      return;
    }
    this.toast('重新下载失败，请稍后再试', 1800);
  }

  /** 「仅 WiFi 下载」拦下时的重下询问（与 confirmRetryOnCellular 同一套做法） */
  private confirmRedownloadOnCellular(t: DownloadTask): void {
    this.confirmOnCellular(
      `${WIFI_ONLY_BLOCKED}\n继续会使用移动数据重新下载「${t.title}」。`,
      '继续下载',
      (): void => {
        this.redownloading = true;
        DownloadManager.getInstance().redownloadTask(t.id, true)
          .then((r: DownloadStartResult): void => {
            this.redownloading = false;
            this.handleRedownloadResult(t, r);
          })
          .catch((e: Error): void => {
            this.redownloading = false;
            console.error(`redownload(ignoreWifiLimit) failed: ${e.message}`);
            this.toast('重新下载失败，请稍后再试', 1800);
          });
      });
  }

  /** 组内失败项的 id 列表（组级「重试」传参）；计数走 g.counts.failed，这里只负责收集 id */
  private groupFailedIds(g: DownloadGroup): string[] {
    const out: string[] = [];
    for (let i = 0; i < g.tasks.length; i++) {
      if (g.tasks[i].status === DownloadStatus.ERROR) {
        out.push(g.tasks[i].id);
      }
    }
    return out;
  }

  /** 按 id 取任务（取不到返回 undefined —— 快照与内存表可能刚好错开一拍） */
  private taskById(id: string): DownloadTask | undefined {
    return this.tasks.find((t: DownloadTask): boolean => t.id === id);
  }

  private confirmRemoveSelected(): void {
    const count: number = this.selectedIds.length;
    if (count === 0) {
      return;
    }
    showConfirm(this.getUIContext(), {
      title: '删除下载',
      message: `确定删除选中的 ${count} 个任务吗？已下载的音频文件也会一并移除。`,
      confirmText: '删除',
      onConfirm: (): void => {
        this.removeSelected();
      }
    });
  }

  private removeSelected(): void {
    const ids: string[] = this.selectedIds.slice();
    // 先删文件：任务快照里有 localFilePath，删完库记录就拿不到了
    for (let i = 0; i < this.tasks.length; i++) {
      if (ids.indexOf(this.tasks[i].id) >= 0) {
        this.deleteFile(this.tasks[i]);
      }
    }
    DownloadManager.getInstance().removeTasks(ids).catch((e: Error): void => {
      console.error(`remove downloads failed: ${JSON.stringify(e)}`);
    });
    this.selectedIds = [];
    AppStorage.setOrCreate(STORE_DL_BAR_SELECTING, false);
    this.toast(`已删除 ${ids.length} 个任务`, 1200);
  }

  private toggleSelecting(): void {
    AppStorage.setOrCreate(STORE_DL_BAR_SELECTING, !this.selecting);
    this.selectedIds = [];
  }

  private toggleSelect(id: string): void {
    if (this.isSelected(id)) {
      this.selectedIds = this.selectedIds.filter((x: string): boolean => x !== id);
    } else {
      this.selectedIds = [...this.selectedIds, id];
    }
  }

  private allSelected(): boolean {
    return this.tasks.length > 0 && this.selectedIds.length >= this.tasks.length;
  }

  private toggleSelectAll(): void {
    if (this.allSelected()) {
      this.selectedIds = [];
      return;
    }
    const all: string[] = [];
    for (let i = 0; i < this.tasks.length; i++) {
      all.push(this.tasks[i].id);
    }
    this.selectedIds = all;
  }

  private pauseAll(): void {
    DownloadManager.getInstance().pauseAll().catch((e: Error): void => {
      console.error(`pause downloads failed: ${JSON.stringify(e)}`);
    });
  }

  private resumeAll(): void {
    DownloadManager.getInstance().resumeAll().catch((e: Error): void => {
      console.error(`resume downloads failed: ${JSON.stringify(e)}`);
    });
  }

  /**
   * 单条暂停（下载页点「下载中 / 排队中」的行）。
   * 与「全部暂停」共用内核收尾路径：正在传输的那条会被中止并保留半截文件，
   * 恢复时断点续传，不会白下已经拿到的那部分。
   */
  private pauseOne(t: DownloadTask): void {
    DownloadManager.getInstance().pauseTask(t.id).catch((e: Error): void => {
      console.error(`pause download failed: ${JSON.stringify(e)}`);
    });
  }

  /** 单条恢复（点「已暂停」的行）：队列里那条还在（带 Track），直接接着跑 */
  private resumeOne(t: DownloadTask): void {
    DownloadManager.getInstance().resumeTask(t.id).catch((e: Error): void => {
      console.error(`resume download failed: ${JSON.stringify(e)}`);
    });
  }

  /**
   * 徽章通用壳（状态/类型徽章共用规格）：11fp / 高 18 / 圆角 9 / 左右 padding 6。
   * 与歌单页徽章同规格，两页并排看是一家人。
   */
  @Builder
  BadgeText(label: string, bg: ResourceColor, fg: ResourceColor): void {
    Text(label)
      .fontSize(11)
      .fontColor(fg)
      .textAlign(TextAlign.Center)
      .height(18)
      .borderRadius(9)
      .padding({ left: 6, right: 6 })
      .backgroundColor(bg)
      .margin({ left: 6 })
  }

  /**
   * 行状态徽章（下载页重新设计 §4.2）：挂标题行右端（⋯/重试图标左侧），
   * 状态从副行句子提成徽章后，副行整行留给数据。
   * 「已完成不显示」是刻意的：下载页 90% 的行是已完成，一屏绿色 ✓ 只会变噪音；
   * 默认态不装饰，异常态才突出。
   * 徽章内容全由 t.status / percent() 派生（保留节点读 @State 镜像是活的），
   * **不新增 ForEach key 维度**（§9.1 红线）。
   */
  @Builder
  TaskBadge(t: DownloadTask): void {
    if (t.status === DownloadStatus.DOWNLOADING) {
      // 总大小未知时无百分比可显，徽章退化为「下载中」文案
      this.BadgeText(
        t.totalBytes > 0 ? `${Math.floor(this.percent(t))}%` : '下载中',
        this.themeSurface, this.themePrimary)
    } else if (t.status === DownloadStatus.PAUSED) {
      this.BadgeText('暂停', $r('app.color.bg_divider'), $r('app.color.text_secondary'))
    } else if (t.status === DownloadStatus.PENDING) {
      this.BadgeText('排队', $r('app.color.bg_divider'), $r('app.color.text_tertiary'))
    } else if (t.status === DownloadStatus.ERROR) {
      this.BadgeText('失败', $r('app.color.state_error_bg_soft'), $r('app.color.state_error'))
    } else if (t.status === DownloadStatus.COMPLETED && this.lostFileTaskIds.has(t.id)) {
      this.BadgeText('丢失', $r('app.color.state_error_bg_soft'), $r('app.color.state_error'))
    }
  }

  /**
   * 单条任务行。
   * @param nested true = 合集展开后的分 P 子行：左侧缩进一级 + 1.5vp 从属竖线，与组头形成从属关系
   */
  @Builder
  TaskRow(t: DownloadTask, nested: boolean): void {
    Row() {
      // 常驻复选框槽位：进出多选的动画位。绝不能用 if(selecting) 条件挂载 ——
      // 节点增删没有过渡；改为槽位 width 0↔44 的布局动画（行内容随之右移/回位），
      // 复选框本体叠 translate 从右侧滑入，clip 保证槽位收拢时内容不外溢。
      Row() {
        Checkbox({ name: t.id, group: 'dlSelect' })
          .select(this.isSelected(t.id))
          .selectedColor(this.themePrimary)
          .unselectedColor($r('app.color.text_disabled'))
          .shape(CheckBoxShape.CIRCLE)
          .width(20)
          .height(20)
          .translate({ x: this.selecting ? 0 : SELECT_SLOT_VP })
          .animation({ duration: SELECT_TOGGLE_MS, curve: Curve.EaseOut })
          // 选中态指示是装饰：切换入口是整行点击，别让空勾选框占一个读屏焦点，
          // 也不让它吃掉整行的点击
          .hitTestBehavior(HitTestMode.None)
          .accessibilityLevel('no')
      }
      .width(this.selecting ? SELECT_SLOT_VP : 0)
      .height(20)
      .clip(true)
      .justifyContent(FlexAlign.Center)
      .animation({ duration: SELECT_TOGGLE_MS, curve: Curve.EaseOut })

      // 子行缩进竖线（§4.3）：1.5vp bg_divider 竖线让「从属关系」看得见。
      // 不能画进 padding（画不出线）——改为前导三兄弟节点
      // [空隙 27][竖线 1.5][空隙 15.5]，合计 44 与原缩进量一致；
      // 每行自带一段（alignSelf Stretch 拉满行高），行间视觉连续、末子行自然截止。
      // 非嵌套路径零变化（padding 16、无前导节点）。
      if (nested) {
        Blank()
          .width(27)
        Column()
          .width(1.5)
          .backgroundColor($r('app.color.bg_divider'))
          .alignSelf(ItemAlign.Stretch)
        Blank()
          .width(15.5)
      }

      // 64vp 显示位按 2x 请求缩略图（高度预算 = 标题两行 lineHeight(21)×2 + 间距 4 + 状态行 17 = 63 ≤ 64）；
      // 加载中 / 失败由 CoverImage 兜浅粉占位
      CoverImage({
        url: toThumbUrl(t.coverUrl, 128),
        imgWidth: 64,
        imgHeight: 64,
        imgRadius: 8,
        altText: t.title
      })

      Column() {
        Row() {
          // 正在播放标记：主题色波形图标（QueueSheet 同款语言）；细粒度刷新
          //（保留节点读 currentTrack @Computed，不编入 rowKey —— 编入会打断下载进度镜像动画）
          if (this.isCurrent(t)) {
            SymbolGlyph($r('sys.symbol.waveform'))
              .fontSize(14)
              .fontColor([this.themePrimary])
              .margin({ right: 4 })
          }
          // 合集子行带 P 序号前缀（见 taskTitleText）：与组头徽标一起构成「合集」的显式区分
          // 标题双行显示：maxLines(2) + 第二行省略号；
          // 显式 lineHeight(21) 锁行高（默认随字体浮动会破坏「信息 ≤ 封面」硬预算）。
          Text(this.taskTitleText(t, nested))
            .fontSize(16)
            .fontColor(this.isCurrent(t) ? this.themePrimary : $r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(21)
            .layoutWeight(1)
          // 状态徽章：标题行右端（⋯/重试图标是外层 Row 兄弟，天然在徽章右侧）。
          // 已完成正常条目不渲染（TaskBadge 内 if 不进分支）。
          this.TaskBadge(t)
        }
        // 顶对齐（双行标题）
        .width('100%')
        .alignItems(VerticalAlign.Top)

        // 状态行行高锁 17（13sp）：与标题 lineHeight(21) 构成高度预算（见封面注释）
        Text(this.statusText(t))
          .fontSize(13)
          // 文件丢失的已完成条目同样用警示红：与失败态一个层级的信息
          .fontColor(t.status === DownloadStatus.ERROR
            || (t.status === DownloadStatus.COMPLETED && this.lostFileTaskIds.has(t.id))
            ? $r('app.color.state_error') : $r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .lineHeight(17)
          .margin({ top: 4 })

        if (t.status === DownloadStatus.DOWNLOADING || t.status === DownloadStatus.PENDING) {
          if (t.totalBytes > 0) {
            Progress({ value: this.percent(t), total: 100, type: ProgressType.Linear })
              .width('100%')
              .height(4)
              .borderRadius(2)
              .color(this.themePrimary)
              .backgroundColor($r('app.color.progress_track'))
              .margin({ top: 6 })
          } else {
            // 大小未知（服务器没给 Content-Length）：用不确定进度环表达「下载中」，
            // 比画一条永远停在 0% 的空进度条诚实
            LoadingProgress()
              .width(18)
              .height(18)
              .color(this.themePrimary)
              .margin({ top: 6 })
          }
        }
        if (t.status === DownloadStatus.PAUSED && t.totalBytes > 0) {
          Progress({ value: this.percent(t), total: 100, type: ProgressType.Linear })
            .width('100%')
            .height(4)
            .borderRadius(2)
            .color($r('app.color.progress_paused'))
            .backgroundColor($r('app.color.progress_track'))
            .margin({ top: 6 })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 12 })

      // 完成态无右侧标记：状态行文字「已完成 · 音质 · 大小」已承载该信息。
      // 失败条目的「重试」：这是下载失败后**唯一**不用删掉重找的入口，
      // 必须显式可见（只靠「点整行」太隐蔽，用户根本猜不到整行可点）。
      if (t.status === DownloadStatus.ERROR) {
        Row() {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([this.themeDeep])
        }
        .width(ROW_ACTION_HIT)
        .height(ROW_ACTION_HIT)
        .justifyContent(FlexAlign.Center)
        .borderRadius(22)
        .stateStyles({
          pressed: { .backgroundColor($r('app.color.press_overlay')) },
          normal: { .backgroundColor(Color.Transparent) }
        })
        .visibility(this.selecting ? Visibility.None : Visibility.Visible)
        .accessibilityText('重试下载')
        .accessibilityLevel('yes')
        .onClick((): void => {
          this.retryFailed([t.id]);
        })
      }
      // 文件丢失条目的「重新下载」：与失败重试同位置同款图标 ——
      // 丢失行是已完成态里唯一需要显式动作入口的；正常完成条目不出（防误触覆盖好文件）
      if (t.status === DownloadStatus.COMPLETED && this.lostFileTaskIds.has(t.id)) {
        Row() {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([this.themeDeep])
        }
        .width(ROW_ACTION_HIT)
        .height(ROW_ACTION_HIT)
        .justifyContent(FlexAlign.Center)
        .borderRadius(22)
        .stateStyles({
          pressed: { .backgroundColor($r('app.color.press_overlay')) },
          normal: { .backgroundColor(Color.Transparent) }
        })
        .visibility(this.selecting ? Visibility.None : Visibility.Visible)
        .accessibilityText('重新下载')
        .accessibilityLevel('yes')
        .onClick((): void => {
          this.doRedownload(t);
        })
      }
      // 「⋯」更多按钮（歌单页 TrackItem 同款）：删除入口收进标准菜单
      // （加入队列 / 加入歌单 / 进入 UP 主页 / 删除），
      // 破坏性操作多一层菜单路径也降低误触。视觉 20px 文字、44vp 命中区
      //（复用 ROW_ACTION_HIT，与 TrackItem 的 MORE_HIT 等值）。
      // 多选时用 visibility 摘出布局 —— 不用 if(selecting)：属性驱动的显隐
      // 在保留节点上稳定局部刷新，也让槽位动画期间的行结构保持稳定。
      Row() {
        SymbolGlyph($r('sys.symbol.more'))
          .fontSize(20)
          .fontColor([$r('app.color.text_secondary')])
      }
      .width(ROW_ACTION_HIT)
      .height(ROW_ACTION_HIT)
      .justifyContent(FlexAlign.Center)
      .margin({ right: 4 })
      .visibility(this.selecting ? Visibility.None : Visibility.Visible)
      .accessibilityText('更多操作')
      .accessibilityLevel('yes')
      .bindMenu(this.taskMenuItems(t), {
        // 全局统一更多菜单方向：菜单右缘对齐 ⋮ 按钮、从按钮下方向外弹出
        //（PlaylistsTabBar 顶栏 ⋮ 同款 placement 约定）
        placement: Placement.BottomRight
      })
    }
    .width('100%')
    // 嵌套行左 padding 归零：44 缩进改由行首前导三兄弟节点承担（含 1.5vp 从属竖线，见上）
    .padding({ left: nested ? 0 : 16, right: 4, top: 10, bottom: 10 })
    // 按压态（TrackItem 模式）：纯缩放形变 —— 不改底色、
    // 不加蒙层，scale 挂根 Row 零加层；.animation() 紧随其后，链上其余属性
    // （width/padding）恒定不变，动画只作用于 scale。
    .scale({ x: this.pressedKey === t.id ? PRESS_SCALE : 1, y: this.pressedKey === t.id ? PRESS_SCALE : 1 })
    .animation({ duration: PRESS_ANIM_MS, curve: Curve.EaseOut })
    // onTouch 只回写按压状态、不消费事件：onClick 照常触发；列表滚动抢占
    // 手势时系统派发 Cancel，条目自动回弹。
    .onTouch((event: TouchEvent): void => {
      this.setPressed(event.type, t.id);
    })
    .onClick((): void => {
      if (this.selecting) {
        this.toggleSelect(t.id);
        return;
      }
      // 失败条目：整行点击 = 重试（右侧已有显式按钮，这里是第二入口，符合直觉）
      if (t.status === DownloadStatus.ERROR) {
        this.retryFailed([t.id]);
        return;
      }
      // 下载中 / 排队中：整行点击 = **只暂停这一条**
      // （与「全部暂停」同一套收尾：保留半截文件、恢复时断点续传）
      if (t.status === DownloadStatus.DOWNLOADING || t.status === DownloadStatus.PENDING) {
        this.pauseOne(t);
        return;
      }
      // 已暂停：再点 = 继续这一条（与「全部开始」同源，只作用单条）
      if (t.status === DownloadStatus.PAUSED) {
        this.resumeOne(t);
        return;
      }
      // 只有「真的下载完且文件还在」的条目才可播：ERROR / 半截文件点了必然是失败，
      // 不如什么都不做（宁可无反应，也不要弹一个「无法播放」让人困惑）
      if (t.status === DownloadStatus.COMPLETED && t.localFilePath.length > 0) {
        this.play(t);
      }
    })
  }

  /**
   * 一个下载组的完整内容：
   * 合集 / 歌单组 = 组头 + 展开的分 P 子行；单曲 / 单 P = 普通行。
   * 单列分支直接做 ListItem 内容；两列分支由配对 Row 的左右槽各调一次
   * （组与组并排，Row 默认顶对齐，合集组与单曲组高度不齐时右侧留白，可接受）。
   */
  @Builder
  GroupContent(g: DownloadGroup): void {
    Column() {
      // isCollection 读归组缓存。partTotal>1 的显式标记
      // 让「删到只剩一首的合集」仍渲染组头，不会退化成与单视频无异。
      // 批量下载的歌单（pl: 组 >1 条）同样渲染组头卡片；删到剩一首退回普通行
      if (g.isCollection || this.isPlaylistCard(g)) {
        this.GroupHeader(g)
        if (this.isExpanded(g.key)) {
          ForEach(
            g.tasks,
            (t: DownloadTask): void => {
              this.TaskRow(t, true)
            },
            (t: DownloadTask): string => this.rowKey(t)
          )
        }
      } else {
        // 单曲 / 单 P：普通行
        this.TaskRow(g.tasks[0], false)
      }
    }
    .width('100%')
  }

  /**
   * 合集组头行：整组一个条目（封面 + 合集标题 + 聚合状态/进度）。
   * 点击行为分三类：选择模式下点击 = 整组全选/取消；合集组点击 = 跳合集
   * 详情页；歌单卡/其余组点击 = 展开/收起子行。
   */
  @Builder
  GroupHeader(g: DownloadGroup): void {
    Row() {
      // 常驻复选框槽位（与 TaskRow 同款动画：槽位展开 + 复选框右滑入）
      Row() {
        Checkbox({ name: g.key, group: 'dlSelect' })
          .select(this.isGroupSelected(g))
          .selectedColor(this.themePrimary)
          .unselectedColor($r('app.color.text_disabled'))
          .shape(CheckBoxShape.CIRCLE)
          .width(20)
          .height(20)
          .translate({ x: this.selecting ? 0 : SELECT_SLOT_VP })
          .animation({ duration: SELECT_TOGGLE_MS, curve: Curve.EaseOut })
          // 选中态指示是装饰（同 TaskRow）：切换入口是整行点击
          .hitTestBehavior(HitTestMode.None)
          .accessibilityLevel('no')
      }
      .width(this.selecting ? SELECT_SLOT_VP : 0)
      .height(20)
      .clip(true)
      .justifyContent(FlexAlign.Center)
      .animation({ duration: SELECT_TOGGLE_MS, curve: Curve.EaseOut })

      // 64vp 显示位按 2x 请求缩略图（高度预算 = 标题两行 lineHeight(21)×2 + 间距 4 + 状态行 17 = 63 ≤ 64）；
      // 加载中 / 失败由 CoverImage 兜浅粉占位
      CoverImage({
        url: toThumbUrl(g.coverUrl, 128),
        imgWidth: 64,
        imgHeight: 64,
        imgRadius: 8,
        altText: g.title
      })

      Column() {
        Row() {
          // 标题双行显示：maxLines(2) + 第二行省略号；
          // 显式 lineHeight(21) 锁行高（默认随字体浮动会破坏「信息 ≤ 封面」硬预算）。
          Text(g.title)
            .fontSize(16)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(21)
            .layoutWeight(1)
          // 类型徽章（§4.3）：歌单卡「歌单」/ 合集「合集」，中性底 + text_secondary，
          // 与状态徽章同规格（11/18/圆角9/pad6）。单曲行不渲染组头、天然无类型徽章。
          if (this.isPlaylistCard(g)) {
            this.BadgeText('歌单', $r('app.color.bg_divider'), $r('app.color.text_secondary'))
          } else {
            this.BadgeText('合集', $r('app.color.bg_divider'), $r('app.color.text_secondary'))
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)

        // 状态行行高锁 17（13sp）：与标题 lineHeight(21) 构成高度预算（见封面注释）
        Text(this.groupStatusText(g))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .lineHeight(17)
          .margin({ top: 4 })

        // 读归组缓存，不每次渲染全组 some()
        if (g.counts.downloading > 0 || g.counts.pending > 0) {
          if (this.groupPercent(g) >= 0) {
            Progress({ value: this.groupPercent(g), total: 100, type: ProgressType.Linear })
              .width('100%')
              .height(4)
              .borderRadius(2)
              .color(this.themePrimary)
              .backgroundColor($r('app.color.progress_track'))
              .margin({ top: 6 })
          } else {
            // 总大小未知（分块传输）：用不确定进度表达「在动」，不画停在 0% 的假进度
            LoadingProgress()
              .width(18)
              .height(18)
              .color(this.themePrimary)
              .margin({ top: 6 })
          }
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 12 })

      // 组级重试：**只在组内有失败项时出现**（整单下载失败几首时最省事的一次操作）。
      // 不常驻显示 —— 组内全成功时挂一个灰按钮只会让人以为还有别的动作。
      // failed 读归组缓存。
      if (g.counts.failed > 0) {
        Row() {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([this.themeDeep])
        }
        .width(ROW_ACTION_HIT)
        .height(ROW_ACTION_HIT)
        .justifyContent(FlexAlign.Center)
        .borderRadius(22)
        .stateStyles({
          pressed: { .backgroundColor($r('app.color.press_overlay')) },
          normal: { .backgroundColor(Color.Transparent) }
        })
        .visibility(this.selecting ? Visibility.None : Visibility.Visible)
        .accessibilityText('重试本组失败项')
        .accessibilityLevel('yes')
        .onClick((): void => {
          this.retryFailed(this.groupFailedIds(g));
        })
      }
      // 展开箭头（§4.3，仅歌单卡）：合集组点击是跳合集详情、不是展开，
      // 挂「可展开」箭头会误导；歌单卡点击 = 展开/收起子行，箭头如实反映。
      // 同一节点 rotate（-90↔0）+ 200ms 过渡，禁换图标节点中断过渡（§9.5）。
      if (!g.isCollection) {
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(16)
          .fontColor([$r('app.color.text_tertiary')])
          .width(20)
          .rotate({ angle: this.isExpanded(g.key) ? 0 : -90 })
          .animation({ duration: 200, curve: Curve.EaseOut })
      }
      // 组头「⋯」更多按钮（与 TaskRow 同款）：删除收进标准菜单
      // （加入队列 = 组内已完成 / 加入歌单 = 组内全部 /
      // 进入 UP 主页 = 组内第一首 / 删除 = 整组，沿用 confirmRemoveGroup 二次确认）。
      // 多选时 visibility 摘出布局（同 TaskRow 的处理）。
      Row() {
        SymbolGlyph($r('sys.symbol.more'))
          .fontSize(20)
          .fontColor([$r('app.color.text_secondary')])
      }
      .width(ROW_ACTION_HIT)
      .height(ROW_ACTION_HIT)
      .justifyContent(FlexAlign.Center)
      .margin({ right: 4 })
      .visibility(this.selecting ? Visibility.None : Visibility.Visible)
      .accessibilityText('更多操作')
      .accessibilityLevel('yes')
      .bindMenu(this.groupMenuItems(g), {
        // 全局统一更多菜单方向：菜单右缘对齐 ⋮ 按钮、从按钮下方向外弹出
        //（PlaylistsTabBar 顶栏 ⋮ 同款 placement 约定）
        placement: Placement.BottomRight
      })
    }
    .width('100%')
    .padding({ left: 16, right: 4, top: 10, bottom: 10 })
    // 按压态（TrackItem 模式，同 TaskRow）：纯缩放形变。
    .scale({ x: this.pressedKey === g.key ? PRESS_SCALE : 1, y: this.pressedKey === g.key ? PRESS_SCALE : 1 })
    .animation({ duration: PRESS_ANIM_MS, curve: Curve.EaseOut })
    .onTouch((event: TouchEvent): void => {
      this.setPressed(event.type, g.key);
    })
    .onClick((): void => {
      if (this.selecting) {
        this.toggleSelectGroup(g);
        return;
      }
      // 合集组：整卡跳合集详情页（分 P 列表 / 播放全部 / 批量操作都在那边）；
      // 歌单卡（pl: 组）整卡展开/收起。
      if (g.isCollection) {
        this.openCollectionDetail(g);
        return;
      }
      this.toggleGroup(g.key);
    })
  }

  /**
   * 合集组卡 → 合集详情页（路由名 CollectionDetail）。
   * bvid = 组键（BV 组键即 bvid）；标题 / 封面用组头聚合值（collectionTitle
   * 优先，首 P 被删也不退化成分 P 名）；artist 取组头首条任务；upMid 任务
   * 里没有（不落库），传空串由详情页经 view（带缓存）解析。
   * 组键异常（非 BV 开头，理论不可达）兜底回原地展开，行为不缺失。
   */
  private openCollectionDetail(g: DownloadGroup): void {
    const bvid: string = g.key.indexOf('BV') === 0 ? g.key : '';
    if (bvid.length === 0) {
      this.toggleGroup(g.key);
      return;
    }
    const head: DownloadTask = g.tasks[0];
    NavStackHolder.stack.pushPathByName('CollectionDetail',
      new CollectionDetailRouteParam(bvid, g.title, g.coverUrl, head.artist, ''));
  }

  /**
   * 「加入歌单」弹窗正文（官方 CustomContentDialog，多曲时曲名行带
   * 「等 N 首」）。标题在 primaryTitle；取消在 buttons 槽（自动关闭）。
   */
  @Builder
  PlaylistPickerBody(): void {
    Column() {
      // 曲名行：单曲显示曲名；组头批量入单显示「曲名 等 N 首」
      Text(this.pickerTracks.length > 1
        ? `${this.pickerTracks[0].title} 等 ${this.pickerTracks.length} 首`
        : (this.pickerTracks.length > 0 ? this.pickerTracks[0].title : ''))
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .margin({ bottom: 12 })
      // 第一项就是「新建歌单并加入」：想单独存一首歌时不必再跑到歌单页
      Row() {
        Text('＋ 新建歌单并加入')
          .fontSize(16)
          .fontColor(this.themeDeep)
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ top: 12, bottom: 12 })
      .stateStyles({
        pressed: { .backgroundColor($r('app.color.press_overlay')) },
        normal: { .backgroundColor(Color.Transparent) }
      })
      .onClick((): void => {
        this.createPlaylistFromPicker();
      })
      Divider()
        .color($r('app.color.bg_divider'))
      List() {
        ForEach(
          this.playlistOptions,
          (p: Playlist): void => {
            ListItem() {
              Row() {
                Text(p.name)
                  .fontSize(16)
                  .fontColor($r('app.color.text_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text(`${p.tracks.length} 首`)
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
              }
              .width('100%')
              .padding({ top: 12, bottom: 12 })
              .stateStyles({
                pressed: { .backgroundColor($r('app.color.press_overlay')) },
                normal: { .backgroundColor(Color.Transparent) }
              })
              .onClick((): void => {
                this.addToPlaylistFromPicker(p);
              })
            }
          },
          // key 含渲染字段（与 PlaylistsPage 同因）：改名/数量变化后行才会重渲染
          (p: Playlist): string => `${p.id}_${p.name}_${p.tracks.length}`
        )
      }
      .width('100%')
      .edgeEffect(EdgeEffect.Spring)
      // 矮窗口（小方屏外屏）按窗口高 90% 收口，防 AlertDialog 超高截断
      .constraintSize({ maxHeight: dialogBodyMaxHeightVp(this.windowHeightVp, 260) })
    }
    .width('100%')
  }

  /**
    * 标题行内容（titleBar 的 stackBuilder 承载）：复用 NavTitleRow ——
   * HDS stackBuilder 宿主几何的唯一正确锚定（Column('100%') 中间层 +
   * Center 居中 + 行首 Blank 让出默认返回键 48vp），标题才会与返回键
   * 同轴、排在其右侧。手写定高 Row 直接作 stackBuilder 根会被宿主顶锚
   * 到扩边区，「下载」标题跑到返回键上方（真机实证见 NavTitleRow 文件头）。
   *
   * 多选态标题让位（title 传 '' → NavTitleRow 空标题分支 Blank 撑开，
   * 动作组靠行右）：二级页比 Tab 页多 HDS 默认返回键（≈44vp），
   * 391vp 级窄屏「返回 + 标题 + 五颗多选按钮」放不下（约 409vp），
   * 「返回 + 五颗短按钮」≈366vp 可容纳。
   * 常规态：标题 layoutWeight(1) + 有任务时 DlSelectToggle（「选择」）+
   * DlQueueActions（全部开始/暂停）。
   */
  /**
   * 标题行右侧按钮组（常规态 [⏸][☑][⋮]，多选态只留 DlSelectToggle 多选分支）：
   * 队列启停（DlQueueActions）→ 选择（DlSelectToggle 常规分支）→ ⋮ 下载设置。
   * 外层 Row({ space: 8 })：三钮间距与歌单页 PlTitleActions 完全同款（歌单页
   * 也是 Row space 8），各钮不再自带 margin（否则间距不一）。
   * ⚮ 菜单必须 isShow 态驱动 bindMenu + onDisappear 复位（HDS titleBar
   * 手势仲裁，PlaylistsTabBar 同款实证结论）。
   */
  @Builder
  dlTrailing() {
    if (this.tasks.length > 0) {
      Row({ space: 8 }) {
        if (!this.selecting) {
          DlQueueActions()
        }
        DlSelectToggle()
        if (!this.selecting) {
          Button() {
            SymbolGlyph($r('sys.symbol.more'))
              .fontSize(18)
              .fontColor([this.themePrimary])
          }
          .type(ButtonType.Normal)
          .width(36)
          .height(36)
          .borderRadius(10)
          .backgroundColor(this.themeSurface)
          .attributeModifier(this.barButtonMaterial)
          .accessibilityText('更多下载页操作')
          .accessibilityLevel('yes')
          .onClick((): void => {
            this.moreMenuOpen = true;
          })
          .bindMenu(this.moreMenuOpen, [
            {
              value: '下载设置',
              action: (): void => {
                NavStackHolder.push('DownloadSettings', undefined);
              }
            }
          ], {
            // placement 必须显式 BottomRight：默认 BottomLeft 以锚点左缘向右展开，
            // ⋮ 在标题行右缘必超屏 → 走「自动调整」路径，菜单跑到左边弹出
            placement: Placement.BottomRight,
            onDisappear: (): void => {
              this.moreMenuOpen = false;
            }
          })
        }
      }
    }
  }

  @Builder
  dlBar() {
    NavTitleRow({
      // 多选态标题改「已选 N」（不再清空让位——用户进多选仍知道自己在哪页，
      // 360 档宽度账：44 返回 + 「已选 N」≈60 + 全选/完成/⋮ 128 + 间距 ≈ 292 < 360）
      title: this.selecting ? `已选 ${this.selectedIds.length}` : '下载',
      // 统计副行「N 首 · X GB · M 个下载中」：applyTasksSnapshot 算好的 @State
      // （recomputeDlSubtitle），多选态隐藏
      subtitle: this.selecting ? '' : this.dlSubtitleText,
      // 标题行右侧动作组（经 @Builder 委托，PlaylistDetail「定位」按钮同款传法）
      trailing: (): void => {
        this.dlTrailing();
      }
    })
  }

  /** 标题行收窄容器（BarNarrowShell 共用件，平板模式宽度适配） */
  @Builder
  dlBarNarrow() {
    BarNarrowShell({ bar: (): void => {
      this.dlBar()
    } })
  }

  /** 空态引导卡步骤行：18×18 序号圆点（themeSurface 底 + themePrimary 数字）+ 13fp 标签 */
  @Builder
  GuideRow(num: string, label: string): void {
    Row({ space: 8 }) {
      Text(num)
        .fontSize(11)
        .fontColor(this.themePrimary)
        .textAlign(TextAlign.Center)
        .width(18)
        .height(18)
        .borderRadius(9)
        .backgroundColor(this.themeSurface)
      Text(label)
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .layoutWeight(1)
    }
    .width('100%')
  }

  /**
   * 子页转场（customTransition 代理）：从右滑入 slow(400ms) EaseOut
   *（RecentPage 同款样板）。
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

  build() {
    HdsNavDestination() {
    Stack() {
      // 内容层：顶部让出根标题栏（safeTop + 56 常量，与歌单页同节奏）
      Column() {
        if (this.tasks.length === 0) {
          Column() {
            Text('还没有下载任务')
              .fontColor($r('app.color.text_secondary'))
              .fontSize(16)
            Text('下载的歌曲会保存在本机，无网也能听')
              .fontColor($r('app.color.text_tertiary'))
              .fontSize(13)
              .margin({ top: 8 })
            // 行动引导卡（§4.4）：下载动作发生在搜索页/歌单详情页，
            // 本页无可执行入口 —— 放引导卡比放假按钮诚实（不跨层切 tab）
            Column({ space: 10 }) {
              this.GuideRow('1', '搜索歌曲')
              this.GuideRow('2', '点歌曲右侧的 ⋯')
              this.GuideRow('3', '选「下载」')
            }
            .width(260)
            .borderRadius(12)
            .backgroundColor($r('app.color.bg_card'))
            .padding({ top: 14, bottom: 14, left: 16, right: 16 })
            .margin({ top: 24 })
            .alignItems(HorizontalAlign.Start)
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          // 内容列不整体 padding top（列表穿透需要），空态自己补栏高避让
          // （此分支必然 tasks.length === 0，固定栏只有标题行）
          .padding({ top: this.safeTop + NAV_TITLE_BAR_HEIGHT })
        } else {
          List({ scroller: this.listScroller }) {
            // 顶部空白占位条目：列表视口铺满全屏，条目起始位置在屏幕顶端（y=0）。
            // 占位高度 = 根标题栏（safeTop + 56），首个真实条目恰从栏底起排，
            // 滚动时占位与条目一起从模糊板下方穿过。
            ListItem() {
              // Blank 只能嵌在 Row/Column/Flex 内（编译器 10905201），ListItem 直下用定高 Row。
              Row()
                .width('100%')
                .height(this.safeTop + NAV_TITLE_BAR_HEIGHT)
            }
            // 多列（横屏宽屏/平板 2~4 列）：下载组按列排布，每个 ListItem 一行 N 列
            //（组 = GroupContent 的完整内容，含组头与展开的分 P 子行）；
            // 竖屏 / 窄窗口单列。
            // ⚠️ 多列分支**不注册 onMove**：长按拖动排序以 ListItem 为单位，
            // 配对后拖动会以「一行」为单位、组序错乱 —— 横屏宽屏无拖动
            //（PlaylistsPage 多列分支同款取舍）。
            if (this.listCols() > 1) {
              ForEach(
                makeRows<DownloadGroup>(this.groups, this.listCols()),
                (row: RowOf<DownloadGroup>): void => {
                  ListItem() {
                    Row() {
                      ForEach(row.slots, (slot: DownloadGroup | null, slotIndex: number): void => {
                        if (slot !== null) {
                          Column() {
                            this.GroupContent(slot)
                          }
                          .layoutWeight(1)
                          .margin({ left: slotIndex > 0 ? TWO_COL_GAP_VP : 0 })
                        } else {
                          // 尾部空槽：留空占位，已放列行宽与满行一致
                          Blank().layoutWeight(1)
                        }
                      }, (slot: DownloadGroup | null, slotIndex: number): string =>
                        `${slotIndex}_${slot !== null ? this.groupRowKey(slot) : 'x'}`)
                    }
                    .width('100%')
                  }
                },
                (row: RowOf<DownloadGroup>): string => this.groupSlotRowKey(row)
              )
            } else {
              ForEach(
                this.groups,
                (g: DownloadGroup): void => {
                  ListItem() {
                    this.GroupContent(g)
                  }
                },
                (g: DownloadGroup): string => this.groupRowKey(g)
              )
                // 长按拖动整组重排：ForEach.onMove 官方拖拽路线（系统自带
                // 浮起/让位动画 + 拖到边缘自动滚动）。下标限定在 ForEach 数据
                // （this.groups）内，不含顶部占位条目；松手后触发一次，
                // 顺序落定与队列重排见 onGroupMove。
                // 多选态不注册：条目点击语义已让位点选，不允许再拖动。
                .onMove(!this.selecting
                  ? (from: number, to: number): void => {
                    this.onGroupMove(from, to);
                  }
                  : undefined)
            }
          }
          .layoutWeight(1)
          // 边界回弹：到顶/到底的反馈动效
          .edgeEffect(EdgeEffect.Spring)
          .cachedCount(6)
          // 顶部根标题栏让位（Sumy 式穿透）：由 List 首个空白占位 ListItem 负责
          //（见上方占位注释）。
          // 常规态队列控制在标题行（DlQueueActions），不常驻行 2；
          // 多选工具条（行 2）为瞬时覆盖层 —— 占位条目高度恒定（safeTop + 56），
          // 多选时覆盖首项（歌单页同款已接受的行为局限）。
          // 列表末端常规留白：底部不做避让，
          // 视口直接扩展进安全区，末行可滚到悬浮胶囊与手势条下
          .contentEndOffset(CONTENT_END_OFFSET)
          // 逐帧驱动自绘渐变模糊层（onDidScroll 在偏移已应用后回调，
          // onWillScroll 是应用前，快滑时差一帧会让模糊层滞后一跳）。
          .onDidScroll((scrollOffset: number, scrollState: ScrollState): void => {
            this.syncTopBlurProgress();
          })
          .onScrollStop((): void => {
            // Idle 校准终态：兜住 Fling 期丢帧 / 死区过滤累计的偏差。
            this.syncTopBlurProgress();
          })
        }
      }
      .width('100%')
      .height('100%')
      // ⚠️ 不整体 padding top：列表视口要铺满全屏（List 首个空白占位 ListItem
      // 负责让出标题栏 safeTop + 56），否则条目在栏底被裁掉、滑不进模糊板下方。
      // 大屏适配：二级页口径 contentMaxWidth（折叠屏展开 600vp / 平板 720vp，
      // 横屏宽屏 840vp），内容列收窄居中（RecentPage 同款）。
      .constraintSize({ maxWidth: TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })

      // 顶栏渐变模糊层：盖内容列之上（z 序低于 HDS titleBar 与
      // 「加入歌单」选择弹层），进度由列表 onDidScroll/onScrollStop 经
      // topBlurUpdater 命令式驱动。
      TopGradientBlurOverlay({
        barHeightVp: this.safeTop + NAV_TITLE_BAR_HEIGHT,
        updater: this.topBlurUpdater
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_page'))
    }
    // HDS 沉浸光感标题栏（子页标准样板，RecentPage 同款）：
    // avoidLayoutSafeArea 挡状态栏重叠；标题行由 stackBuilder 承载
    //（返回键为 HDS 默认键，平板模式经 BarNarrowShell 收窄对齐内容列）。
    .titleBar({
      avoidLayoutSafeArea: true,
      style: HdsTitleBarStyle.styleOptions(undefined, undefined, false),
      content: {
        stackBuilder: (): void => {
          this.dlBarNarrow();
        }
      }
    })
    // 滚动模糊依赖 scroller 绑定：把本页列表交给 HDS 联动
    .bindToScrollable([this.listScroller])
    // 子页转场：横移量由转场代理驱动（translate 是视觉变换，不改布局）
    .translate({ x: this.navTransX })
    .customTransition((op: NavigationOperation, isEnter: boolean): Array<NavDestinationTransition> | undefined => {
      return this.navTransitionDelegate(op, isEnter);
    })
    // 系统返回拦截：多选态先退多选留在本页（对齐二级页多选优先拦截），
    // 否则走 handleSubPageBackPress（播放页 overlay 收起拦截，详见 utils/SubPageBackPress）
    .onBackPressed((): boolean => {
      if (this.selecting) {
        AppStorage.setOrCreate(STORE_DL_BAR_SELECTING, false);
        this.selectedIds = [];
        return true;
      }
      return handleSubPageBackPress();
    })
    // 内容避让：目的地级声明布局扩展进系统安全区（官方组件级沉浸口径）
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }
}

/**
 * 懒加载注册表入口（见 service/LazyPageRegistry.ets）：
 * Index 不静态 import 本页；动态 import 后经 wrapBuilder 调用本 Builder 渲染。
 */
@Builder
export function DownloadsPageBuilder(): void {
  DownloadsPage()
}

/** 懒加载注册表预包装：wrapBuilder 只接受本文件内的直接 @Builder 引用（编译期校验）。 */
export const DownloadsPageWrapped: WrappedBuilder<[]> = wrapBuilder(DownloadsPageBuilder);
