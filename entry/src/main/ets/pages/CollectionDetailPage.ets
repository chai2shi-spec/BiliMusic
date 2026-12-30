/**
 * 合集详情页（路由名 CollectionDetail）：多 P 合集（同一视频的多个分 P，
 * B 站音乐「N 首精选」这类）的分 P 列表页。
 *
 * 入口（都经 CollectionDetailRouteParam 携 bvid + 首帧兜底值进来）：
 *  · 下载页「合集」组卡片点击（原地展开保留给右侧箭头）；
 *  · utils/CollectionNavigator 分流（搜索 / 首页 / UP 主页在线条目点击
 *    「先查后分流」：videos > 1 跳本页，否则回落直接播放）。
 *
 * 功能（PlaylistDetail 同款口径）：
 *  · 分 P 列表（expandVideoParts 数据源，揭示切片 20/批）+ 已下载徽标
 *   （musicId 精确匹配，P1 与 `bvid#cid` 各自独立判定）；
 *  · 播放全部 / 随机播放（页内洗牌副本 + playAll，不动播放内核）；
 *  · 多选批量：加入歌单 / 串行下载（每首间隔节流）；
 *  · 页内搜索（标题 / 歌手本地过滤）；「⋯」菜单（加入队列 / 下载 / 进 UP 主页）；
 *  · 保存为歌单；合集可作为单曲（1 条 bvid-only 条目）加入已有歌单；头部 UP 主可跳转。
 *
 * 页面结构照抄 PlaylistDetail：HDS 沉浸标题栏（stackBuilder 空占位 +
 * bottomBuilder 头部区实测高度），列表视口铺满全屏 + 首个空白占位条目让位，
 * 滚动模糊由 TopGradientBlurOverlay 命令式驱动。
 * 与 PlaylistDetail 的差异（有意）：
 *  · 数据源是远端 view（一次性拉全量分 P），不是本地歌单 —— 失败态 + 重试；
 *  · 条目不可移除 / 拖动排序（分 P 顺序由服务端决定）；
 *  · 批量下载不标记 playlistId —— 任务按 musicId 的 bvid 归组，
 *    下载页仍聚成本合集的组卡（点组卡即回到本页）。
 */

import { Track, VideoDetail, DownloadTask, DownloadStatus, Playlist, buildTrack, RepeatMode } from '../model/MusicModels';
import * as BilibiliApi from '../api/BilibiliApi';
import { expandVideoParts } from '../api/BilibiliApi';
import { formatDurationText, toHttpsUrl } from '../utils/TextUtil';
import { LibraryStore } from '../service/LibraryStore';
import { MusicPlayer } from '../player/MusicPlayer';
import { TrackItem } from '../components/TrackItem';
import { SkeletonTrackItem } from '../components/SkeletonTrackItem';
import { CoverImage } from '../components/CoverImage';
import { showConfirm } from '../components/AppAlertDialog';
import { DownloadManager, DownloadStartResult, WIFI_ONLY_BLOCKED } from '../service/DownloadManager';
import { currentNetworkLabel } from '../utils/NetworkUtil';
import { NavStackHolder } from '../service/NavStackHolder';
import { CollectionDetailRouteParam, NavRouteParamReader, UpSpaceRouteParam } from '../service/NavRouteParams';
import { NAV_TITLE_BAR_HEIGHT } from '../utils/NavTitleStyle';
import { NAV_TRANSITION_MS, BUTTON_RADIUS_VP, SEARCH_FILTER_DEBOUNCE_MS, ACTION_ROW_H, SEARCH_MODE_MS } from '../common/constants/InteractionConstants';
import { HdsNavDestination, BottomBuilderShowType } from '@kit.UIDesignKit';
import { HdsTitleBarStyle } from '../utils/HdsTitleBarStyle';
import { CustomContentDialog } from '@kit.ArkUI';
import {
  ButtonMaterialModifier,
  makeButtonMaterialModifier
} from '../utils/HeaderBarMaterial';
import { SearchBox } from '../components/SearchBox';
import { HeaderIconButton } from '../components/HeaderIconButton';
import { filterTracksByKeyword } from '../utils/TrackFilter';
import { shuffledCopy } from '../utils/TrackShuffle';
import {
  CONTENT_END_OFFSET,
  STORE_SELECT_ICONS_HINT_SHOWN
} from '../common/Constants';
import { TwoColumnLayout } from '../common/utils/TwoColumnList';
import { ArrayDataSource } from '../utils/ArrayDataSource';
import { dialogBodyMaxHeightVp } from '../common/utils/DeviceForm';
import { showAppToast } from '../components/AppToast';
import { NavTitleRow } from '../components/NavTitleRow';
import { handleSubPageBackPress } from '../utils/SubPageBackPress';
import { TopGradientBlurOverlay, TopBlurProgressUpdater } from '../components/TopGradientBlurOverlay';
import { MaterialTokens } from '../common/style/MaterialTokens';
import { LayoutState } from '../common/state/LayoutState';
import { ThemeState } from '../common/state/ThemeState';
import { PlayerState } from '../common/state/PlayerState';
import { DownloadsState } from '../common/state/DownloadsState';

/**
 * 分 P 列表揭示切片的每批条数（PlaylistDetail PD_REVEAL_PAGE_SIZE 同款）：
 * 分 P 数据经 expandVideoParts 一次性全量拉回（本地持有，不发分页请求），
 * onReachEnd 每次多放一批，首屏只建第一批的行。
 */
const CD_REVEAL_PAGE_SIZE: number = 20;

/**
 * 多选批量下载串行入队的每首间隔：requestDownload 内部每首选一次 view 请求，
 * 密集连发会被 B 站匿名限流（PlaylistDetail / PlaylistsPage 同一条经验）。
 */
const CD_ENQUEUE_GAP_MS: number = 350;

/** 头部区（bottomBuilder 承载）实测前的估计高度：封面行 + 操作行 + padding
 *（按钮行 A 与槽位行 B 已按设计方案 §3 合并为单个 36 高三层 Stack） */
const COLLECTION_HEADER_ESTIMATE_HEIGHT: number = 180;

/** ArkTS 没有原生 sleep，用 setTimeout 包一个 Promise（批量下载串行节流用） */
function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout((): void => {
      resolve();
    }, ms);
  });
}

/** 播放量人话化：1.2万 / 3.4亿（PlaylistImportPage 同款口径） */
function formatPlayCount(n: number): string {
  if (n >= 100000000) {
    return `${(n / 100000000).toFixed(1)}亿`;
  }
  if (n >= 10000) {
    return `${(n / 10000).toFixed(1)}万`;
  }
  return `${n}`;
}

@ComponentV2
export struct CollectionDetailPage {
  layout: LayoutState = LayoutState.instance();
  theme: ThemeState = ThemeState.instance();
  playerState: PlayerState = PlayerState.instance();
  downloads: DownloadsState = DownloadsState.instance();

  /** 列表滚动控制器：bindToScrollable 绑给 HDS 标题栏驱动滚动模糊 */
  private listScroller: Scroller = new Scroller();
  /** 头部按钮（播放全部等）沉浸光感材质修饰器：26+ 生效，低版本 no-op 显实色兜底 */
  private buttonMaterial: ButtonMaterialModifier = makeButtonMaterialModifier();
  /**
   * 搜索本地过滤防抖定时器 id：按键路径的过滤重算延迟 200ms（分 P 列表可长，
   * 每键同步全量过滤 + 列表 diff 有卡顿风险）；clearSearch / load() 数据刷新
   * 路径直调 applyLocalFilter 不防抖。aboutToDisappear 清理，防回调打进
   * 已销毁实例。
   */
  private filterDebounceTimer: number = -1;
  /** 顶栏渐变模糊层进度更新器（命令式驱动，不标 @State） */
  private topBlurUpdater: TopBlurProgressUpdater = new TopBlurProgressUpdater();
  private player: MusicPlayer = MusicPlayer.getInstance();

  /** 目标合集 bvid（路由参数带入，aboutToAppear 取参一次；空 = 失败态） */
  private bvid: string = '';

  @Local loading: boolean = false;
  @Local loadFailed: boolean = false;
  @Local failReason: string = '';
  /** 分 P 全量（expandVideoParts 一次拉回，本地持有） */
  @Local parts: Track[] = [];
  /** 已揭示切片（渲染数据源，onReachEnd 增量放行） */
  @Local tracks: Track[] = [];
  /** LazyForEach 数据源：与 tracks 同步（load / 搜索 / 排序走 reload，
   * onReachEnd 走 append 只通知新增下标），多选态走 ForEach 双路径 */
  private trackSource: ArrayDataSource<Track> = new ArrayDataSource<Track>([]);
  /** 头部区展示字段（load() 预计算，@Builder 体内不做拼接 / 判空） */
  @Local headerTitle: string = '';
  @Local coverUrl: string = '';
  @Local metaText: string = '';
  @Local ownerName: string = '';
  @Local ownerMid: string = '';
  /** 「保存为歌单」对话框里的歌单名（打开时预填视频标题） */
  @Local collectionName: string = '';
  /** 头部区实测高（bottomBuilder 内层根节点 onAreaChange 回写；0 = 未实测，列表挂载门控） */
  @Local headerAreaHeight: number = 0;

  /** 页内搜索：输入即本地过滤分 P（标题 / 歌手，小写化匹配） */
  @Local searchKeyword: string = '';
  /** 本地过滤全量匹配；空数组 = 无关键词或 0 命中 */
  @Local filteredTracks: Track[] = [];

  /** 搜索态（L2，设计方案 §3.4）：点 🔍 进入，取消 / 返回键退出；搜索框非常驻 */
  @Local searchMode: boolean = false;
  /**
   * ⋯ 更多菜单开关（bindMenu isShow 态驱动，API 11 重载，PlaylistDetail 同款）：
   * 点击 ⋯ 置 true，菜单关闭后经 onDisappear 复位 false（V1 没有 $$ 对
   * bindMenu.isShow 的双向绑定，手动复位是最稳写法；不复位会导致第二次点击
   * true→true 无变化、菜单再也弹不出）。
   */
  @Local moreMenuOpen: boolean = false;
  /**
   * 随机模式开关（V2：PlayerState.shuffle @Computed 只读镜像，由 setRepeatMode 写入）。
   * 点开关须经内核 API（@Computed 不写回），播放页改模式本开关也同步。
   */
  @Computed get shuffleMode(): boolean {
    return this.playerState.shuffle;
  }

  // ===== 多选（PlaylistDetail 同款口径） =====
  @Local selecting: boolean = false;
  @Local selectedIds: string[] = [];
  @Local downloadingSelected: boolean = false;
  /** 「加入歌单」弹窗曲目（多选批量入口专用） */
  private pickerTracks: Track[] = [];
  /** 弹窗打开时的可加歌单快照（「新建歌单并加入」的重名检查基于它即可） */
  private playlistOptions: Playlist[] = [];
  private playlistPickerController: CustomDialogController | undefined = undefined;
  /** 「保存为歌单」对话框 */
  private collectionSaverController: CustomDialogController | undefined = undefined;

  /** 子页转场横移量：常驻 '0%'，转场代理按 push/pop 临时改写 */
  @Local navTransX: string = '0%';

  /** 状态栏高度（vp）：标题栏整体落在状态栏下方 */
  @Computed get safeTop(): number {
    return this.layout.safeTop;
  }
  /** 下载任务快照（V2：DownloadsState @Computed 只读镜像）：派生「哪些分 P 已下载完成」（徽标即时出现 / 消失） */
  @Computed get downloadTasks(): DownloadTask[] {
    return this.downloads.downloadTasks;
  }
  /** 已下载完成的分 P id 集合（数组而非 Set —— @Local 感知不到 Set 内容变化） */
  @Local downloadedIds: string[] = [];
  @Computed get themePrimary(): string {
    return this.theme.themePrimary;
  }
  /**
   * 窗口高（vp，Index 常驻回写）：弹窗正文列表的高度上限在矮窗口
   * （Pura X 折叠外屏 326×326 等）按窗口高 90% 收口防截断，
   * 见 dialogBodyMaxHeightVp。
   */
  @Computed get windowHeightVp(): number {
    return this.layout.windowHeightVp;
  }
  @Computed get themeSurface(): string {
    return this.theme.themeSurface;
  }
  @Computed get themeDeep(): string {
    return this.theme.themeDeep;
  }
  @Computed get themeOn(): string {
    return this.theme.themeOn;
  }
  @Computed get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }
  @Computed get isLandscape(): boolean {
    return this.layout.isLandscape;
  }

  /** HDS 标题栏整体让位量（vp）= safeTop + 标题行 56 + 头部区实测高 */
  private barTotalHeight(): number {
    return this.safeTop + NAV_TITLE_BAR_HEIGHT + this.headerAreaHeight;
  }

  private syncTopBlurProgress(): void {
    this.topBlurUpdater.setProgress(
      (this.listScroller.currentOffset()?.yOffset ?? 0) / MaterialTokens.TITLE_BLUR_END_VP);
  }

  aboutToAppear(): void {
    // 挂载前先存当前偏移对应的进度，防「已滚过再进页」首帧缺模糊
    this.syncTopBlurProgress();
    const routeParam: CollectionDetailRouteParam | null =
      NavRouteParamReader.readCollectionDetailParam(NavStackHolder.stack);
    if (routeParam === null || routeParam.bvid.length === 0) {
      this.loadFailed = true;
      this.failReason = '没有拿到合集信息，请返回重新进入';
      return;
    }
    this.bvid = routeParam.bvid;
    // 首帧兜底值：入口条目已有数据（拉取回来后被 view 真值覆盖）
    this.headerTitle = routeParam.title;
    this.coverUrl = routeParam.cover;
    this.ownerName = routeParam.artist;
    this.ownerMid = routeParam.upMid;
    // @SyncMonitor 不响应初始化（与 V1 @Watch 不为初始同步触发同款坑）：补一次已下载集合初算
    this.rebuildDownloadedIds();
    DownloadManager.getInstance().ensureLoaded().catch((e: Error): void => {
      console.error(`load downloads failed: ${JSON.stringify(e)}`);
    });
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
    this.collectionSaverController = new CustomDialogController({
      builder: CustomContentDialog({
        primaryTitle: '保存为歌单',
        contentBuilder: (): void => {
          this.SaverBody();
        },
        buttons: [
          {
            value: '取消',
            buttonStyle: ButtonStyleMode.TEXTUAL,
            action: (): void => {
              this.cancelSave();
            }
          },
          {
            value: '保存',
            buttonStyle: ButtonStyleMode.EMPHASIZED,
            action: (): void => {
              this.confirmSave();
            }
          }
        ]
      }),
      autoCancel: true,
      alignment: DialogAlignment.Center
    });
    this.load();
  }

  aboutToDisappear(): void {
    // 搜索过滤防抖定时器：销毁前清理，防回调打进已销毁实例。
    if (this.filterDebounceTimer >= 0) {
      clearTimeout(this.filterDebounceTimer);
      this.filterDebounceTimer = -1;
    }
  }

  // ===== 数据加载 =====

  /**
   * 拉取分 P 列表 + 头部资料。expandVideoParts 内部走 getVideoDetail
   * （viewCache 命中不重复发请求），头部资料再取一次 detail 也是缓存命中，
   * 全程只发一次 view 请求（分 P 不完整时多一次 pagelist 补全）。
   */
  private async load(): Promise<void> {
    if (this.loading || this.bvid.length === 0) {
      return;
    }
    this.loading = true;
    try {
      const parts: Track[] = await expandVideoParts(this.bvid);
      const detail: VideoDetail = await BilibiliApi.getVideoDetail(this.bvid);
      // 头部真值（入口兜底值仅在此前显示）
      if (detail.title.length > 0) {
        this.headerTitle = detail.title;
      }
      this.coverUrl = toHttpsUrl(detail.pic);
      if (detail.owner) {
        this.ownerName = detail.owner.name;
        this.ownerMid = String(detail.owner.mid);
      }
      let totalSec: number = 0;
      for (let i = 0; i < parts.length; i++) {
        totalSec += parts[i].duration;
      }
      const durationText: string = formatDurationText(totalSec);
      const playText: string = formatPlayCount(detail.stat ? detail.stat.view : 0);
      this.metaText = `${parts.length} 个分P · 总时长 ${durationText.length > 0 ? durationText : '未知'} · ${playText} 播放`;
      this.parts = parts;
      this.applyLocalFilter();
      this.tracks = this.activeSource().slice(0, CD_REVEAL_PAGE_SIZE);
      this.syncTrackSource();
      this.loadFailed = false;
      this.failReason = '';
    } catch (e) {
      const err: Error = e as Error;
      this.loadFailed = true;
      this.failReason = this.describeError(err);
    }
    this.loading = false;
  }

  /** 把异常翻译成一句能直接决定动作的话（SeasonSeriesDetailPage 同款，仅默认文案随本页语境换词） */
  private describeError(e: Error): string {
    const raw: string = e && e.message ? e.message : '';
    if (raw.length === 0) {
      return '合集加载失败';
    }
    const matched: RegExpMatchArray | null = raw.match(/\[(-?\d+)\]\s*([^(\/]*)/);
    if (matched) {
      const code: string = matched[1];
      const msg: string = (matched[2] || '').trim();
      if (code === '-404') {
        return '视频不存在或已下架';
      }
      if (code === '-352' || code === '-509' || code === '-799') {
        return `B 站限制了当前访问（${code}${msg.length > 0 ? ' ' + msg : ''}），过一会儿再试`;
      }
      if (code === '-403') {
        return `请求被 B 站拒绝（${code}），签名或身份校验未通过`;
      }
      return `加载失败（${code}${msg.length > 0 ? ' ' + msg : ''}）`;
    }
    if (raw.indexOf('HTTP 412') >= 0) {
      return 'B 站拒绝了匿名访问（412），登录后重试通常可解';
    }
    if (raw.indexOf('HTTP') >= 0) {
      return raw;
    }
    return `加载失败：${raw.slice(0, 40)}`;
  }

  /** 失败后的重试：清干净状态重新拉。view 走 biliFetchRetry（自带退避），无需风控冷却。 */
  private retry(): void {
    if (this.loading) {
      return;
    }
    this.loadFailed = false;
    this.failReason = '';
    this.parts = [];
    this.tracks = [];
    this.syncTrackSource();
    this.exitSelecting();
    this.load();
  }

  /** 当前切片源：有关键词 → 全量匹配数组；否则 → 分 P 全量 */
  private activeSource(): Track[] {
    if (this.searchKeyword.trim().length > 0) {
      return this.filteredTracks;
    }
    return this.parts;
  }

  /** 是否还有未揭示的分 P（底部状态行与 onReachEnd 闸门共用） */
  private hasMoreTracks(): boolean {
    return this.tracks.length < this.activeSource().length;
  }

  /** List 的 onReachEnd：每次多放一批（增量 push，不整表重赋值） */
  private onReachEnd(): void {
    const all: Track[] = this.activeSource();
    if (this.tracks.length >= all.length) {
      return;
    }
    // 增量揭示：push 揭示区间，LazyForEach 走 append（只通知新增下标，
    // 滚动中不整表重建、不跳变），PlaylistDetail.revealMore 同款。
    const from: number = this.tracks.length;
    const next: number = Math.min(from + CD_REVEAL_PAGE_SIZE, all.length);
    const added: Track[] = [];
    for (let i = from; i < next; i++) {
      this.tracks.push(all[i]);
      added.push(all[i]);
    }
    this.trackSource.append(added);
  }

  /** tracks 切片整表同步进 LazyForEach 数据源（换源 / 重置 / 徽标集合变化后调用）：
   * 整表 reload，可视区外的节点按需重建，滚动锚点保持。 */
  private syncTrackSource(): void {
    this.trackSource.reload(this.tracks);
  }

  // ===== 页内搜索（纯本地过滤） =====

  /**
   * 本地过滤：标题 / 歌手包含关键词（小写化匹配），输入即生效。
   * 过滤谓词收口在 filterTracksByKeyword（与 PlaylistDetail / UpSpacePage
   * 三页共用同一份实现）。空关键词 → 清空匹配。
   */
  private applyLocalFilter(): void {
    this.filteredTracks = filterTracksByKeyword(this.parts, this.searchKeyword);
  }

  /**
   * 输入变化（按键路径）：过滤重算 + 切片重置走 200ms 防抖 —— 分 P 列表可长，
   * 每键同步全量过滤 + 列表 diff 有卡顿风险；新关键词 = 新列表，防抖回调里
   * 从头揭示第一批。回调读当刻 this.searchKeyword（不捕获旧词），幂等。
   */
  private onKeywordChanged(): void {
    this.exitSelecting();
    if (this.filterDebounceTimer >= 0) {
      clearTimeout(this.filterDebounceTimer);
    }
    this.filterDebounceTimer = setTimeout((): void => {
      this.filterDebounceTimer = -1;
      this.applyLocalFilter();
      this.tracks = this.activeSource().slice(0, CD_REVEAL_PAGE_SIZE);
      this.syncTrackSource();
    }, SEARCH_FILTER_DEBOUNCE_MS);
  }

  /**
   * 框内 × 清除：关键词置空 + 退回全量第一批。取消在途防抖后立即执行 ——
   * 防抖回调若不清，清态后 200ms 会拿旧词把过滤结果复活回来。
   */
  private clearSearch(): void {
    if (this.filterDebounceTimer >= 0) {
      clearTimeout(this.filterDebounceTimer);
      this.filterDebounceTimer = -1;
    }
    this.searchKeyword = '';
    this.applyLocalFilter();
    this.tracks = this.activeSource().slice(0, CD_REVEAL_PAGE_SIZE);
    this.syncTrackSource();
  }

  /**
   * 点 🔍 进入搜索态（L2，设计方案 §3.4）：整行原位切换为独占输入行 + 取消按钮；
   * 若在多选先退出（常态 / 搜索 / 多选三态互斥）。
   * 关键词从空起步 —— 取消 / 返回键出口都会清词，不存在「带着旧词进搜索态」。
   */
  private enterSearchMode(): void {
    this.exitSelecting();
    this.searchMode = true;
  }

  /**
   * 搜索态统一出口（「取消」按钮 / 返回键，§3.4「退出」）：
   * 清空关键词 → 收起搜索态 → 列表恢复全量。
   */
  private cancelSearch(): void {
    this.clearSearch();
    this.searchMode = false;
  }

  // ===== 已下载徽标 =====

  /** 下载快照变化（@SyncMonitor 入口，V2；新增完成 / 删除任务）：即时重建已下载集合，徽标跟着出现 / 消失 */
  @SyncMonitor('downloadTasks')
  onDownloadTasks(m: IMonitor): void {
    this.rebuildDownloadedIds();
  }

  /** 下载快照到达：重建「已下载完成」分 P id 集合（COMPLETED 且文件还在才算数） */
  private rebuildDownloadedIds(): void {
    const ids: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (let i = 0; i < this.downloadTasks.length; i++) {
      const t: DownloadTask = this.downloadTasks[i];
      if (t.status === DownloadStatus.COMPLETED && t.localFilePath.length > 0
        && !seen.has(t.musicId)) {
        seen.add(t.musicId);
        ids.push(t.musicId);
      }
    }
    // 集合没变就不动数据源：下载快照每 500ms 推一次（进度推进也推），
    // LazyForEach 徽标靠整表重载刷新，无差别 reload 会让列表在下载中频繁重建
    //（PlaylistDetail.rebuildDownloadedIds 同款纪律）。
    // diff 走普通 Set O(n) 比较：@State 代理数组逐元素 indexOf 是 O(n²)，
    // 大合集批量下载时占满主线程会触发 THREAD_BLOCK_6S 冻屏。
    const oldSet: Set<string> = new Set<string>();
    for (let i = 0; i < this.downloadedIds.length; i++) {
      oldSet.add(this.downloadedIds[i]);
    }
    let changed: boolean = ids.length !== oldSet.size;
    if (!changed) {
      for (let i = 0; i < ids.length; i++) {
        if (!oldSet.has(ids[i])) {
          changed = true;
          break;
        }
      }
    }
    this.downloadedIds = ids;
    if (changed) {
      this.syncTrackSource();
    }
  }

  /** 这首分 P 是否已下载完成：musicId 精确匹配（P1 纯 bvid 与 `bvid#cid` 各自独立判定） */
  private isDownloaded(t: Track): boolean {
    return this.downloadedIds.indexOf(t.id) >= 0;
  }

  // ===== 播放 =====

  /** 播放全部：整份分 P 列表铺队列（playAll 内部对 P1 的 id 去重无副作用） */
  private playAllParts(): void {
    if (this.parts.length === 0) {
      this.toast('该合集还没有可播放的分 P', 1500);
      return;
    }
    this.player.setRepeatMode(RepeatMode.NONE);
    this.player.playAll(this.parts);
  }

  /** 随机播放：设内核随机模式 + 页内洗牌副本铺队列（播放页模式图标随之联动） */
  private shuffleAndPlay(): void {
    if (this.parts.length === 0) {
      this.toast('该合集还没有可播放的分 P', 1500);
      return;
    }
    this.player.setRepeatMode(RepeatMode.SHUFFLE);
    this.player.playAll(shuffledCopy(this.parts));
  }

  // ===== 曲目菜单（加入队列 / 下载 / 进 UP 主页） =====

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
        value: '下载',
        action: (): void => {
          this.requestDownload(track);
        }
      },
      {
        value: '进入 UP 主页',
        action: (): void => {
          this.openUpSpace();
        }
      }
    ];
  }

  private requestDownload(track: Track): void {
    DownloadManager.getInstance().requestDownload(track, false)
      .then((r: DownloadStartResult): void => {
        if (r.blockedReason.length > 0) {
          this.confirmDownloadOnCellular(track);
          return;
        }
        this.toast(this.downloadResultText(r), 2000);
      })
      .catch((e: Error): void => {
        console.error(`requestDownload failed: ${e.message}`);
        this.toast('下载启动失败', 1800);
      });
  }

  /** 下载请求结果文案：0 条 / 1 条 / N 条要分开说（分 P 在内核按 cid 单曲入队，不会整合集展开） */
  private downloadResultText(r: DownloadStartResult): string {
    if (r.queued === 0) {
      return r.skipped > 0 ? '该分 P 已在下载列表中' : '没有可下载的分 P';
    }
    const head: string = '已开始下载';
    const tail: string = r.skipped > 0 ? `（另有 ${r.skipped} 条已在列表中）` : '';
    return `${head}，可在「下载」页查看进度${tail}`;
  }

  /** 「仅 WiFi 下载」被触发：先问一句（开关的本意是防偷跑，不是绝对禁用） */
  private confirmDownloadOnCellular(track: Track): void {
    showConfirm(this.getUIContext(), {
      title: '仅 WiFi 下载',
      message: `${WIFI_ONLY_BLOCKED}\n当前网络：${currentNetworkLabel()}`,
      confirmText: '继续下载',
      onConfirm: (): void => {
        DownloadManager.getInstance().requestDownload(track, true)
          .then((r: DownloadStartResult): void => {
            this.toast(r.queued > 0 ? '已开始下载' : '没有可下载的分 P', 1800);
          })
          .catch((e: Error): void => {
            console.error(`requestDownload(ignoreWifiLimit) failed: ${e.message}`);
            this.toast('下载启动失败', 1800);
          });
      }
    });
  }

  // ===== UP 主页跳转 =====

  /**
   * 头部 UP 名 / 条目「进入 UP 主页」共用：用页级 ownerMid / ownerName
   * （expandVideoParts 不填分 P 的 upMid，分 P 级跳转只能靠页级资料）。
   * ownerMid 未知时用 bvid 走 getVideoDetail 换（viewCache 命中零开销）。
   */
  private async openUpSpace(): Promise<void> {
    let mid: string = this.ownerMid;
    if (mid.length === 0) {
      this.toast('正在获取投稿作者…', 1200);
      try {
        const detail: VideoDetail = await BilibiliApi.getVideoDetail(this.bvid);
        mid = detail.owner ? String(detail.owner.mid) : '';
        if (detail.owner) {
          this.ownerName = detail.owner.name;
          this.ownerMid = mid;
        }
      } catch (e) {
        console.error(`openUpSpace resolve mid failed: ${JSON.stringify(e)}`);
        mid = '';
      }
      if (mid.length === 0) {
        this.toast('获取 UP 主失败', 1500);
        return;
      }
    }
    NavStackHolder.stack.pushPathByName('UpSpace', new UpSpaceRouteParam(mid, this.ownerName, ''));
  }

  // ===== 多选核心（PlaylistDetail 同款口径） =====

  /**
   * 进入多选（面板「选择分 P」）：
   * · 先退搜索态并清孤儿关键词 —— 搜索框随 L2 卸载，若留着孤儿过滤词，
   *   常态行下列表被无指示地筛过（旧 UI 搜索框常驻可回看，新 UI 必须清）；
   * · 首次进入 toast 一次右侧图标语义（§3.6：图标化以「进多选时提示一次」补齐）。
   */
  private enterSelecting(): void {
    this.searchMode = false;
    if (this.searchKeyword.length > 0) {
      this.clearSearch();
    }
    this.selecting = true;
    this.selectedIds = [];
    const hinted: boolean = AppStorage.get<boolean>(STORE_SELECT_ICONS_HINT_SHOWN) ?? false;
    if (!hinted) {
      AppStorage.setOrCreate(STORE_SELECT_ICONS_HINT_SHOWN, true);
      this.toast('已进入多选 · 右下角可加入歌单 / 下载', 2200);
    }
  }

  private toggleSelected(track: Track): void {
    if (this.selectedIds.indexOf(track.id) >= 0) {
      this.selectedIds = this.selectedIds.filter((id: string): boolean => id !== track.id);
      return;
    }
    const next: string[] = this.selectedIds.slice(0);
    next.push(track.id);
    this.selectedIds = next;
  }

  /** 全选判定：与已揭示切片比对，全选的是「正在看的那份列表」 */
  private isAllSelected(): boolean {
    if (this.tracks.length === 0) {
      return false;
    }
    for (let i = 0; i < this.tracks.length; i++) {
      if (this.selectedIds.indexOf(this.tracks[i].id) < 0) {
        return false;
      }
    }
    return true;
  }

  private toggleSelectAll(): void {
    if (this.isAllSelected()) {
      this.selectedIds = [];
      return;
    }
    const ids: string[] = [];
    for (let i = 0; i < this.tracks.length; i++) {
      ids.push(this.tracks[i].id);
    }
    this.selectedIds = ids;
  }

  private exitSelecting(): void {
    this.selecting = false;
    this.selectedIds = [];
  }

  /** 选中的分 P（按已揭示切片收口：切片里已不存在的 id 自动略过，不盲信选区） */
  private selectedTracks(): Track[] {
    return this.tracks.filter((t: Track): boolean => this.selectedIds.indexOf(t.id) >= 0);
  }

  // ===== 加入歌单（PlaylistDetail 同款：无歌单自动建单兜底 + 选择弹层） =====

  /** 没有任何可加歌单时的兜底：新建歌单并直接加入（名字取自第一首） */
  private createPlaylistAndAdd(tracks: Track[], existing: Playlist[]): void {
    const name: string = LibraryStore.nextPlaylistNameForTrack(tracks[0], existing);
    const created: Playlist = LibraryStore.createPlaylist({ name: name });
    const updated: Playlist | null = LibraryStore.addTracksToPlaylist(created.id, tracks);
    this.toast(updated ? `已新建歌单「${name}」并加入` : '加入歌单失败', 1800);
  }

  /** 打开「加入歌单」选择弹层；可加歌单为空时跳过弹层直接自动建单 */
  private openPickerFor(tracks: Track[]): void {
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

  /** 弹层里的「新建歌单并加入」（快照沿用弹层打开时的列表，重名检查基于它即可） */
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

  /** 多选动作区「加入歌单」：选区分 P 开弹层；成功后保持多选态与选区（用户可连着加） */
  private addSelectedToPlaylist(): void {
    const tracks: Track[] = this.selectedTracks();
    if (tracks.length === 0) {
      this.toast('先选择分 P', 1500);
      return;
    }
    this.openPickerFor(tracks);
  }

  /**
   * 合集作为「单曲」的歌单条目：id = bvid、cid 留空 —— 即项目约定的
   * 「合集入口条目」形态（与 HomePage / SearchPage「⋯ → 加入歌单」落库的
   * bvid-only 条目同构）。歌单详情页点击时经 openCollectionOrPlay
   * 先查后分流跳回本页；歌单按 id 去重，与具体分 P（id 为 `bvid#cid`）互不冲突。
   * 时长取分 P 总和（秒），副行显示 UP 名，与页内 metaText 口径一致。
   */
  private buildCollectionEntry(): Track {
    let totalSec: number = 0;
    for (let i = 0; i < this.parts.length; i++) {
      totalSec += this.parts[i].duration;
    }
    return buildTrack({
      id: this.bvid,
      title: this.headerTitle,
      artist: this.ownerName,
      coverUrl: this.coverUrl,
      duration: totalSec,
      bvid: this.bvid,
      aid: this.parts.length > 0 ? this.parts[0].aid : '',
      cid: '',
      upMid: this.ownerMid
    });
  }

  /** 更多面板「加入歌单」：整个合集作为 1 条条目，复用既有选择弹层 / 自动建单兜底 */
  private addCollectionEntryToPlaylist(): void {
    if (this.parts.length === 0) {
      this.toast('该合集还没有分 P', 1500);
      return;
    }
    this.openPickerFor([this.buildCollectionEntry()]);
  }

  // ===== 多选批量下载（串行入队 + 节流；不标记 playlistId —— 任务按 bvid 归组成合集组卡） =====

  /** 多选动作区「下载」：先确认，再串行入队（间隔见 CD_ENQUEUE_GAP_MS） */
  private confirmDownloadSelected(): void {
    const tracks: Track[] = this.selectedTracks();
    if (tracks.length === 0) {
      this.toast('先选择分 P', 1500);
      return;
    }
    showConfirm(this.getUIContext(), {
      title: '下载选中分 P',
      message: `将把选中的 ${tracks.length} 个分 P 加入下载队列。\n已下载的会自动跳过。`,
      confirmText: '开始下载',
      onConfirm: (): void => {
        this.enqueueSelectedSerial(tracks);
      }
    });
  }

  /**
   * 串行入队 + 每首间隔节流（B 站匿名密集请求直接限流）。「仅 WiFi 下载」
   * 闸门在 requestDownload 入口，只会在**首条**返回 blockedReason —— 用它探测
   * 一次，被拦则询问，用户确认后整批以 ignoreWifiLimit 重跑（PlaylistDetail 同一套逻辑）。
   */
  private async enqueueSelectedSerial(tracks: Track[]): Promise<void> {
    if (this.downloadingSelected) {
      this.toast('正在加入下载队列，请稍候', 1500);
      return;
    }
    this.downloadingSelected = true;
    let queued: number = 0;
    let skipped: number = 0;
    for (let i = 0; i < tracks.length; i++) {
      const r: DownloadStartResult = await DownloadManager.getInstance().requestDownload(tracks[i], false);
      if (r.blockedReason.length > 0) {
        this.downloadingSelected = false;
        this.confirmCellularSelected(tracks);
        return;
      }
      queued += r.queued;
      skipped += r.skipped;
      if ((i + 1) % 5 === 0) {
        this.toast(`正在加入下载队列（${i + 1}/${tracks.length}）`, 800);
      }
      if (i < tracks.length - 1) {
        await delay(CD_ENQUEUE_GAP_MS);
      }
    }
    this.downloadingSelected = false;
    this.toast(this.selectedDownloadResultText(queued, skipped), 2500);
  }

  /** 「仅 WiFi 下载」拦下批量下载：问一次（措辞与单曲 confirmDownloadOnCellular 一致） */
  private confirmCellularSelected(tracks: Track[]): void {
    showConfirm(this.getUIContext(), {
      title: '仅 WiFi 下载',
      message: `${WIFI_ONLY_BLOCKED}\n当前网络：${currentNetworkLabel()}`,
      confirmText: '继续下载',
      onConfirm: (): void => {
        this.enqueueSelectedWithWifiOverride(tracks);
      }
    });
  }

  /** 用户确认用流量后：整批 ignoreWifiLimit=true 重跑（已入队/已下载的自动跳过） */
  private async enqueueSelectedWithWifiOverride(tracks: Track[]): Promise<void> {
    if (this.downloadingSelected) {
      return;
    }
    this.downloadingSelected = true;
    let queued: number = 0;
    let skipped: number = 0;
    for (let i = 0; i < tracks.length; i++) {
      const r: DownloadStartResult = await DownloadManager.getInstance().requestDownload(tracks[i], true);
      queued += r.queued;
      skipped += r.skipped;
      if (i < tracks.length - 1) {
        await delay(CD_ENQUEUE_GAP_MS);
      }
    }
    this.downloadingSelected = false;
    this.toast(this.selectedDownloadResultText(queued, skipped), 2500);
  }

  /** 批量入队结果文案：排上 / 跳过 分开说 */
  private selectedDownloadResultText(queued: number, skipped: number): string {
    if (queued === 0 && skipped === 0) {
      return '没有可下载的分 P';
    }
    if (queued === 0) {
      return `全部已在下载队列中（${skipped} 个）`;
    }
    const tail: string = skipped > 0 ? `，跳过 ${skipped} 个已在队列/已下载` : '';
    return `已加入下载队列 ${queued} 个${tail}`;
  }

  // ===== 保存为歌单 =====

  /** 打开「保存为歌单」对话框：把整份分 P 列表存成歌单（名称预填视频标题） */
  private openSaveDialog(): void {
    if (this.parts.length === 0) {
      this.toast('该合集还没有可保存的分 P', 1500);
      return;
    }
    this.collectionName = this.headerTitle;
    this.collectionSaverController?.open();
  }

  /** 对话框「保存」：按用户输入的名字建歌单（空名回退「UP 名 + 的合集」） */
  private confirmSave(): void {
    const list: Track[] = this.parts;
    if (list.length === 0) {
      return;
    }
    const input: string = this.collectionName.trim();
    const fallback: string = this.ownerName.length > 0 ? `${this.ownerName} 的合集` : '合集歌单';
    const name: string = input.length > 0 ? input : fallback;
    const created: Playlist = LibraryStore.createPlaylist({
      name: name,
      coverUrl: list[0].coverUrl
    });
    created.tracks = list;
    LibraryStore.updatePlaylist(created);
    this.toast(`已保存歌单「${name}」，共 ${list.length} 首`, 2000);
  }

  private cancelSave(): void {
    // collectionName 打开时会重写，无需清暂存
  }

  /** 「保存为歌单」对话框内容区：分 P 数说明 + 名称输入 */
  @Builder
  SaverBody(): void {
    Column() {
      Text(`共 ${this.parts.length} 个分 P`)
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
      TextInput({ placeholder: '输入歌单名称', text: this.collectionName })
        .width('100%')
        .height(44)
        // 字阶只用六档（24/20/18/16/13/11），15 属于禁用档
        .fontSize(16)
        .onChange((v: string): void => {
          this.collectionName = v;
        })
    }
    .width('100%')
  }

  private toast(message: string, duration: number): void {
    showAppToast(message, duration);
  }

  // ===== 转场与标题栏 =====

  /**
   * 子页转场：从右滑入 slow(400ms) EaseOut，pop 反向（PlaylistDetail /
   * SeasonSeriesDetailPage 同款）。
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
      return [enter];
    }
    if (op === NavigationOperation.POP && !isEnter) {
      const exit: NavDestinationTransition = {
        duration: NAV_TRANSITION_MS,
        curve: Curve.EaseOut,
        event: (): void => {
          this.navTransX = '100%';
        }
      };
      return [exit];
    }
    return undefined;
  }

  /** 标题行（titleBar 的 stackBuilder 承载）：空占位（合集名只在头部区大标题显示一次） */
  @Builder
  collectionBar(): void {
    NavTitleRow({ title: '' })
  }

  /** 标题行收窄容器（平板模式宽度适配，PlaylistDetail playlistBarNarrow 同款） */
  @Builder
  collectionBarNarrow(): void {
    Row() {
      Column() {
        this.collectionBar()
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
   * 更多菜单（⋯ bindMenu，PlaylistDetail moreMenuItems 同款下拉菜单形态）：
   * 随机播放 / 保存为歌单 / 加入歌单 / 选择分 P。
   * 随机播放已改为按钮行 shuffle 小按钮切换模式（主 CTA 文案随之变），
   * 菜单此项保留作为便捷直达入口。条件项按数据就绪态动态进出
   * （无分 P 时前两项不显示、列表为空时「选择分 P」不显示）；
   * 选中项菜单即收起，确认弹窗（保存为歌单）在菜单收起后叠加。
   */
  private moreMenuItems(): MenuElement[] {
    const items: MenuElement[] = [];
    if (this.parts.length > 0) {
      items.push({
        value: '随机播放',
        action: (): void => {
          this.shuffleAndPlay();
        }
      });
      items.push({
        value: '保存为歌单',
        action: (): void => {
          this.openSaveDialog();
        }
      });
      // 合集作为「单曲」加入已有歌单：与「保存为歌单」（展开全部分 P 建新歌单）
      // 互补 —— 这里只落 1 条 bvid-only 合集入口条目（cid 留空），
      // 歌单详情页点击时经 openCollectionOrPlay 先查后分流跳回本页。
      items.push({
        value: '加入歌单',
        action: (): void => {
          this.addCollectionEntryToPlaylist();
        }
      });
    }
    if (this.tracks.length > 0) {
      items.push({
        value: '选择分 P',
        action: (): void => {
          this.enterSelecting();
        }
      });
    }
    return items;
  }

  /**
   * 头部区（titleBar 的 bottomBuilder 承载）：
   *  · 封面行：96vp 圆角封面 + 28fp 大标题 + 元信息行（N 个分P · 总时长 · 播放量）
   *    + UP 名行（可点跳 UP 主页）；
   *  · 操作行：三层重构 §3（常态 CTA + 🔍 + ⋯ / 搜索态 / 多选态，Stack 换层）。
   *  ⚠️ 隐藏层必须用条件渲染（不挂载），不能双层叠放 + 透明层：
   *  HitTestMode.None 只豁免容器自身，子按钮仍响应点击（PlaylistDetail 真机踩过）。
   */
  @Builder
  CollectionHeader(): void {
    Column() {
      Row() {
        CoverImage({
          url: this.coverUrl,
          imgWidth: 96,
          imgHeight: 96,
          imgRadius: 12,
          altText: this.headerTitle
        })
        Column() {
          Text(this.headerTitle)
            .fontSize(28)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.metaText.length > 0) {
            Text(this.metaText)
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 6 })
          }
          if (this.ownerName.length > 0) {
            Text(`UP · ${this.ownerName}`)
              .fontSize(13)
              .fontColor(this.themePrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 6 })
              .onClick((): void => {
                this.openUpSpace();
              })
          }
        }
        .layoutWeight(1)
        .margin({ left: 16 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      // 操作行三层重构（设计方案 §3）：Stack 固定高 36 内三态条件渲染 +
      // OPACITY 交叉淡出（SEARCH_MODE_MS）—— 隐藏层真不挂载（HitTestMode.None
      // 透明层误触的坑见 §6②），退场节点脱离布局由固定高兜住（§6①）。
      // · 常态行 = 播放全部主 CTA（品牌色实底 + themeOn 深字，§2 规则 2）+ 🔍 + ⋯，
      //   随机播放 / 保存为歌单 / 选择分 P 全收进 ⋯ 面板（L3）；
      // · 搜索行 = SearchBox 独占 + 取消（搜索是「模式」不是控件，§2 规则 1）；
      // · 多选行 = 完成 / 全选 + 右侧图标化批量动作（§3.6）。
      Stack() {
        // ── 常态行（L1）──
        if (!this.selecting && !this.searchMode) {
          Row({ space: 8 }) {
            // 主 CTA：有分 P 才显示；layoutWeight(1) 吃掉全部剩余宽度。
            // 与右侧 shuffle 小按钮共用一个位置：小按钮切模式，本按钮文案/图标
            // 随之变（播放全部 ↔ 随机播放），点击按当前模式铺队列。
            if (this.tracks.length > 0) {
              Button() {
                Row({ space: 6 }) {
                  SymbolGlyph(this.shuffleMode
                    ? $r('sys.symbol.shuffle') : $r('sys.symbol.play_fill'))
                    .fontSize(15)
                    .fontColor([this.themeOn])
                  Text(this.shuffleMode ? '随机播放' : '播放全部')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.themeOn)
                }
              }
              .type(ButtonType.Normal)
              .height(ACTION_ROW_H)
              .borderRadius(10)
              .backgroundColor(this.themePrimary)
              .layoutWeight(1)
              .onClick((): void => {
                if (this.shuffleMode) {
                  this.shuffleAndPlay();
                } else {
                  this.playAllParts();
                }
              })
              // 随机播放模式开关（小按钮）：active=已开启 → 主题色实底高亮
              HeaderIconButton({
                icon: $r('sys.symbol.shuffle'),
                accessibilityLabel: '切换随机播放模式',
                active: this.shuffleMode,
                onClickAction: (): void => {
                  // @Computed 只读镜像不写回：经内核 setRepeatMode 切模式，
                  // 同步刷新本开关 + 播放页图标。
                  this.player.setRepeatMode(
                    this.shuffleMode ? RepeatMode.NONE : RepeatMode.SHUFFLE);
                }
              })
            }
            // 🔍 搜索入口（L2 的门）：没有分 P 时没有可搜内容，不显示
            if (this.tracks.length > 0) {
              HeaderIconButton({
                icon: $r('sys.symbol.magnifyingglass'),
                accessibilityLabel: '搜索分 P',
                onClickAction: (): void => {
                  this.enterSearchMode();
                }
              })
            }
            // ⋯ 更多入口（L3 菜单）：位置恒定在这一行最右（§2 规则 3），
            // 下拉菜单与歌单页「⋯」同一套弹窗形态（随机播放 / 保存为歌单 /
            // 加入歌单 / 选择分 P）。⚠️ 必须 isShow 态驱动重载（API 11，
            // PlaylistDetail 真机实测结论）：无 isShow 的重载靠「点击锚点」
            // 触发菜单，但本锚点是自定义组件、内部 Button 根节点自带 onClick
            // 手势，子节点赢得手势仲裁后菜单永远收不到点击；态驱动下点击经
            // onClickAction 显式置 moreMenuOpen，菜单锚定本组件弹出。
            HeaderIconButton({
              icon: $r('sys.symbol.more'),
              accessibilityLabel: '更多合集操作',
              onClickAction: (): void => {
                // 菜单可能为空（合集未加载）：空数组不弹空气泡
                if (this.moreMenuItems().length > 0) {
                  this.moreMenuOpen = true;
                }
              }
            })
            .bindMenu(this.moreMenuOpen, this.moreMenuItems(), {
              // placement 显式 BottomRight（全局统一更多菜单方向）：右缘锚点默认
              // BottomLeft 向右展开必超屏 → 走「自动调整」路径弹到左侧
              //（PlaylistDetail / PlaylistsTabBar 顶栏 ⋮ 同款结论）
              placement: Placement.BottomRight,
              onDisappear: (): void => {
                this.moreMenuOpen = false;
              }
            })
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY
            .animation({ duration: SEARCH_MODE_MS, curve: Curve.EaseInOut }))
        }
        // ── 搜索行（L2，§3.4）：SearchBox 独占 + 取消 ——
        // 本页纯本地过滤，键盘搜索键无远程动作（onSubmit 空实现仅收键盘）；
        // 输入即过滤（200ms 防抖，见 onKeywordChanged），框内 × 清除，
        // 「取消」与返回键统一走 cancelSearch（清词收起、列表恢复全量）。
        if (this.searchMode) {
          Row({ space: 8 }) {
            SearchBox({
              placeholder: '搜索分 P',
              keyword: this.searchKeyword,
              clearVisible: this.searchKeyword.trim().length > 0,
              onKeywordChange: (v: string): void => {
                this.searchKeyword = v;
                this.onKeywordChanged();
              },
              onSubmit: (): void => {
              },
              onClear: (): void => {
                this.clearSearch();
              }
            })
              .layoutWeight(1)
            Button('取消', { type: ButtonType.Normal })
              .fontSize(13)
              .height(ACTION_ROW_H)
              .padding({ left: 12, right: 4 })
              .backgroundColor(Color.Transparent)
              .fontColor(this.themePrimary)
              .onClick((): void => {
                this.cancelSearch();
              })
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY
            .animation({ duration: SEARCH_MODE_MS, curve: Curve.EaseInOut }))
        }
        // ── 多选行（§3.6）：完成 / 全选文字按钮 + 右侧图标化批量动作
        // （＋ 加入歌单 / ↓ 下载）—— 图标语义由进入多选时的 toast 补齐
        // （enterSelecting，会话级一次）；空选区由各动作方法 toast 兜底。
        if (this.selecting) {
          Row({ space: 8 }) {
            Button('完成', { type: ButtonType.Normal })
              .fontSize(13)
              .height(32)
              .borderRadius(BUTTON_RADIUS_VP)
              .backgroundColor(this.themeSurface)
              .fontColor(this.themePrimary)
              .attributeModifier(this.buttonMaterial)
              .onClick((): void => {
                this.exitSelecting();
              })
            Button(this.isAllSelected() ? '取消全选' : '全选', { type: ButtonType.Normal })
              .fontSize(13)
              .height(32)
              .borderRadius(BUTTON_RADIUS_VP)
              .padding({ left: 10, right: 10 })
              .backgroundColor(this.themeSurface)
              .fontColor(this.themePrimary)
              .attributeModifier(this.buttonMaterial)
              .onClick((): void => {
                this.toggleSelectAll();
              })
            Blank()
              .layoutWeight(1)
            HeaderIconButton({
              icon: $r('sys.symbol.plus'),
              accessibilityLabel: '加入歌单',
              onClickAction: (): void => {
                this.addSelectedToPlaylist();
              }
            })
            HeaderIconButton({
              icon: $r('sys.symbol.arrow_down_to_line'),
              accessibilityLabel: '下载',
              onClickAction: (): void => {
                this.confirmDownloadSelected();
              }
            })
          }
          .width('100%')
          .transition(TransitionEffect.OPACITY
            .animation({ duration: SEARCH_MODE_MS, curve: Curve.EaseInOut }))
        }
      }
      // ⚠️ 固定高度（faqs-arkui-384 同款结论，§6①）：换层期间退场节点脱离布局，
      // 容器无固定尺寸会塌缩、退场动画按塌缩位置渲染。固定 36 = ACTION_ROW_H。
      .width('100%')
      .height(ACTION_ROW_H)
      .margin({ top: 12 })

      // 搜索态匹配计数行（§3.4）：列表上方一行「匹配 N 首」—— 让用户知道是
      // 「被筛过了」而不是「合集变短了」；头部区高由 onAreaChange 实测机制自动跟随。
      if (this.searchMode && this.searchKeyword.trim().length > 0) {
        Text(`匹配 ${this.filteredTracks.length} 首`)
          .fontSize(11)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .margin({ top: 8 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 20, right: 20, top: 4, bottom: 8 })
  }

  /** 头部区实测载体（bottomBuilder 高度不自适应，onAreaChange 回写 headerAreaHeight） */
  @Builder
  collectionHeaderArea(): void {
    Column() {
      Column() {
        this.CollectionHeader()
      }
      .width('100%')
      .onAreaChange((_old: Area, cur: Area): void => {
        const h: number = cur.height as number;
        if (h > 0) {
          this.headerAreaHeight = h;
        }
      })
    }
    .width('100%')
  }

  /** 头部区收窄容器（collectionBarNarrow 同口径） */
  @Builder
  collectionHeaderAreaNarrow(): void {
    Row() {
      Column() {
        this.collectionHeaderArea()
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

  /** 「加入歌单」弹窗正文（PlaylistDetail 同款；多曲时曲名行带「等 N 首」） */
  @Builder
  PlaylistPickerBody(): void {
    Column() {
      Text(this.pickerTracks.length > 1
        ? `${this.pickerTracks[0].title} 等 ${this.pickerTracks.length} 首`
        : (this.pickerTracks.length > 0 ? this.pickerTracks[0].title : ''))
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
        .margin({ bottom: 12 })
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

  /** 单列行（ListItem 内容）：ForEach（多选）/ LazyForEach 双路径共用。
   * 已下载徽标：LazyForEach 路径靠 rebuildDownloadedIds 集合变化时
   * syncTrackSource 整表重载刷新（见其注释）。 */
  @Builder
  TrackRow(t: Track, index: number): void {
    TrackItem({
      track: t,
      entranceIndex: index,
      downloaded: this.isDownloaded(t),
      onPlay: (tr: Track): void => {
        this.player.playOrToggle(tr);
      },
      moreMenuItems: (tr: Track): MenuElement[] => this.trackMenuItems(tr),
      selecting: this.selecting,
      selected: this.selectedIds.indexOf(t.id) >= 0,
      onToggleSelect: (tr: Track): void => {
        this.toggleSelected(tr);
      }
    })
  }

  build() {
    HdsNavDestination() {
      Stack() {
        Column() {
          // 列表挂载门控（PlaylistDetail 同款）：等头部区首次实测完成再挂载，
          // 防止列表固化不含头部区的错误让位量（首项被封面压住）。
          if (this.parts.length > 0 && this.headerAreaHeight > 0) {
            List({ scroller: this.listScroller }) {
              // 顶部空白占位条目：列表视口铺满全屏，占位高度 = 标题栏总让位量，
              // 首个真实条目恰从栏底起排，滚动时条目从沉浸材质下穿过。
              ListItem() {
                Row()
                  .width('100%')
                  .height(this.barTotalHeight())
              }
              // 条目渲染（PlaylistDetail 同款双路径纪律）：多选态走 ForEach
              //（selected / selecting 每次点击都要整列刷新勾选样式），
              // 非多选走 LazyForEach（trackSource 增量通知，滚动中不整表重建）。
              if (this.selecting) {
                ForEach(
                  this.tracks,
                  (t: Track, index: number): void => {
                    ListItem() {
                      this.TrackRow(t, index)
                    }
                  },
                  (t: Track): string => t.id
                )
              } else {
                LazyForEach(
                  this.trackSource,
                  (t: Track, index: number): void => {
                    ListItem() {
                      this.TrackRow(t, index)
                    }
                  },
                  (t: Track): string => t.id
                )
              }
              // 搜索状态行（关键词激活时常驻，UpSpacePage footer 口径对齐）：
              // 命中 N 个给计数，0 命中给人话提示。
              //（底部状态行门控 tracks.length > 0，0 命中时不与「没有匹配」同现。）
              if (this.searchKeyword.trim().length > 0) {
                ListItem() {
                  Text(this.filteredTracks.length > 0
                    ? `命中 ${this.filteredTracks.length} 个分 P`
                    : '没有匹配的分 P')
                    .fontSize(13)
                    .fontColor($r('app.color.text_tertiary'))
                }
              }
              // 加载更多状态条：本地切片即时揭示，只区分「上拉」与「到底」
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
            .edgeEffect(EdgeEffect.Spring)
            .cachedCount(8)
            .contentEndOffset(CONTENT_END_OFFSET)
            .onReachEnd((): void => {
              this.onReachEnd();
            })
            .onDidScroll((scrollOffset: number, scrollState: ScrollState): void => {
              this.syncTopBlurProgress();
            })
            .onScrollStop((): void => {
              this.syncTopBlurProgress();
            })
          } else if (this.loading && this.parts.length === 0) {
            // 首屏骨架：同款条目占位，不用「转圈 + 加载中」
            Column() {
              ForEach([0, 1, 2, 3, 4], (_i: number): void => {
                SkeletonTrackItem({ index: _i })
              }, (_i: number): string => `cd_skel_${_i}`)
            }
            .width('100%')
            .layoutWeight(1)
            .padding({ top: this.barTotalHeight() })
          } else if (this.loadFailed && this.parts.length === 0) {
            Column() {
              Text('合集加载失败')
                .fontColor($r('app.color.text_secondary'))
                .fontSize(16)
              Text(this.failReason.length > 0 ? this.failReason : '检查网络后再试一次')
                .fontColor($r('app.color.text_tertiary'))
                .fontSize(13)
                .textAlign(TextAlign.Center)
                .padding({ left: 24, right: 24 })
                .margin({ top: 8 })
              Row() {
                Row() {
                  Button('重试', { type: ButtonType.Normal })
                    .fontSize(13)
                    .height(32)
                    .borderRadius(BUTTON_RADIUS_VP)
                    .padding({ left: 18, right: 18 })
                    .backgroundColor(this.themePrimary)
                    .fontColor(Color.White)
                    .enabled(!this.loading)
                    .onClick((): void => {
                      this.retry();
                    })
                }
                .height(44)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
              }
              .margin({ top: 12 })
            }
            .layoutWeight(1)
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .padding({ top: this.barTotalHeight() })
          } else if (this.parts.length === 0) {
            // 拉取成功但不是多 P（入口数据过期 / 单 P 视频误入）：给人话不进失败态
            Column() {
              Text('该视频没有多个分 P')
                .fontColor($r('app.color.text_secondary'))
                .fontSize(16)
              Text('可能视频已更新，返回后重新进入试试')
                .fontColor($r('app.color.text_tertiary'))
                .fontSize(13)
                .margin({ top: 8 })
            }
            .layoutWeight(1)
            .width('100%')
            .justifyContent(FlexAlign.Center)
            .padding({ top: this.barTotalHeight() })
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor($r('app.color.bg_page'))
        .constraintSize({ maxWidth: TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })

        // 顶栏渐变模糊层：盖内容列之上（z 序低于 HDS titleBar），进度由列表
        // onDidScroll/onScrollStop 经 topBlurUpdater 命令式驱动。
        TopGradientBlurOverlay({
          barHeightVp: this.barTotalHeight(),
          updater: this.topBlurUpdater
        })
      }
    }
    // HDS 沉浸光感标题栏：stackBuilder 空占位标题行 + bottomBuilder 头部区
    //（实测高度，未实测时估计值垫底防 0 高闪跳）。
    .titleBar({
      avoidLayoutSafeArea: true,
      style: HdsTitleBarStyle.styleOptions(undefined, undefined, false),
      content: {
        stackBuilder: (): void => {
          this.collectionBarNarrow();
        },
        bottomBuilder: {
          builder: (): void => {
            this.collectionHeaderAreaNarrow();
          },
          height: this.headerAreaHeight > 0 ? this.headerAreaHeight : COLLECTION_HEADER_ESTIMATE_HEIGHT,
          showType: BottomBuilderShowType.DIRECTLY_SHOW
        }
      }
    })
    .bindToScrollable([this.listScroller])
    .translate({ x: this.navTransX })
    .customTransition((op: NavigationOperation, isEnter: boolean): Array<NavDestinationTransition> | undefined => {
      return this.navTransitionDelegate(op, isEnter);
    })
    // 系统返回拦截（优先级从高到低）：搜索态先退搜索态（清词收起，§3.4），
    // 多选态再退多选（选区清空，留在本页）；否则播放页 overlay 打开时吞掉返回
    // 并发收起请求，再否则走默认 pop（utils/SubPageBackPress）。
    .onBackPressed((): boolean => {
      if (this.searchMode) {
        this.cancelSearch();
        return true;
      }
      if (this.selecting) {
        this.exitSelecting();
        return true;
      }
      return handleSubPageBackPress();
    })
    // 内容避让：目的地级声明布局扩展进系统安全区（PlaylistDetail 同口径）
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }
}

/**
 * 懒加载注册表入口（见 service/LazyPageRegistry.ets）：
 * Index 不静态 import 本页；动态 import 后经 wrapBuilder 调用本 Builder 渲染。
 */
@Builder
export function CollectionDetailPageBuilder(): void {
  CollectionDetailPage()
}

/** 懒加载注册表预包装：wrapBuilder 只接受本文件内的直接 @Builder 引用（编译期校验）。 */
export const CollectionDetailPageWrapped: WrappedBuilder<[]> = wrapBuilder(CollectionDetailPageBuilder);
