/**
 * 设置页（一级入口页）—— 2026-11-09 重设计实施版。
 *
 * 四张卡（2026-11-19 各标题统一为四个字）：
 *   A「账户同步」：账户三态行（未登录 / 已登录 / 登录已失效）+ **云端同步
 *     直达**（无条件渲染，未登录也可见，→ 'HuaweiCloudSync'）+ 登录后才有的
 *     「更多功能」折叠（收藏同步 / 观看历史 / 我的关注 / 收听直播）；
 *   C「常用设置」：播放 / 下载 / 外观 / 首页筛选，行尾回显当前值；
 *   D「数据工具」：歌单备份 / 应用图标 / 报错记录，行尾回显当前值；
 *   E「关于帮助」：6 行常驻卡片（用户 2026-11-09 23:35 定稿：不做折叠）。
 *
 * ⚠️ 两个「同步」是不同功能、不同路由，别合并（design/设置页-重新设计-方案.md §0.1）：
 *   · 云端同步 → 'HuaweiCloudSync' → CloudSyncPage（华为云空间，与登录无关）
 *   · 收藏同步 → 'CloudSync' → FavSyncPage（收藏夹镜像，登录后才渲染）
 *
 * 动作用尾部符号区分：进页 › / 弹窗 ⓘ / 外链 ↗ / 复制 ⧉ / 折叠 ⌄。
 * 图标色不再用 9 个硬编码 iOS 色；全部 18 个入口行**统一**使用
 * STORE_THEME_SURFACE 底 + STORE_THEME_DEEP 字这一对主题色（用户 2026-11-09 23:40
 * 要求颜色一致），随 8 套主题色与深浅模式联动。
 *
 * 值回显：本页不持有 AppSettings 常驻订阅，只在 aboutToAppear / 切页签 / 二级页
 * 返回时一次性读 getter 填 @State 字符串（方案 A）。**动态值不进带参 @Builder 的
 * 参数** —— Builder 只收静态字面量，值在 Builder 体内经 this.entryValueOf(key) 现算。
 *
 * 登录态靠 STORE_LOGIN_REV 的 @Watch 刷新（本页是 Tabs 常驻页，aboutToAppear
 * 只触发一次）；顶栏副行文本经 AppStorage 交给 Index.tabTitleRow 订阅。
 */

import { bundleManager, common } from '@kit.AbilityKit';
import { BusinessError } from '@ohos.base';
import {
  CONTENT_END_OFFSET,
  STORE_SETTINGS_SUBTITLE,
  STORE_ASR_ENGINE_ID
} from '../common/Constants';
import { AppSettings, ThemeMode } from '../model/MusicModels';
import { AppPreferences } from '../preferences/AppPreferences';
import { themeColorLabel } from '../common/ThemeColors';
import { FeedFilterConfig } from '../model/FeedFilterModels';
import { getFeedFilterConfig } from '../service/HomeFeedFilterStore';
import { getPlaybackLogsNewestFirst } from '../service/PlaybackLogStore';
import { getLastReadAt } from '../service/CloudSyncStore';
import { isCloudDirAvailable } from '../service/CloudDirClient';
import { getLoginUser, isLoggedIn, isLoginStale, refreshLoginUser, logout, LoginUser } from '../service/LoginStore';
import { NavStackHolder } from '../service/NavStackHolder';
import { LoginRouteParam } from '../service/NavRouteParams';
import { TabScrollerHolder } from '../service/TabScrollerHolder';
import { showAppToast } from '../components/AppToast';
import { showAppAlertDialog, showAppInfoDialog, showConfirm } from '../components/AppAlertDialog';
import { copyText } from '../utils/ClipboardUtil';
import { TwoColumnLayout } from '../common/utils/TwoColumnList';
import { IS_PC_DEVICE, IS_TABLET_DEVICE } from '../common/utils/DevicePlatform';
import { BreakpointConstants } from '../common/constants/BreakpointConstants';
// 宽屏两栏（平板/阔折叠内屏横屏 + PC）右栏就地展开的二级页（embedded = true）
import { PlaybackSettingsPage } from './PlaybackSettingsPage';
import { DownloadSettingsPage } from './DownloadSettingsPage';
import { AppearanceSettingsPage } from './AppearanceSettingsPage';
import { HomeFeedFilterPage } from './HomeFeedFilterPage';
import { PlaylistBackupPage } from './PlaylistBackupPage';
import { AppIconSettingsPage } from './AppIconSettingsPage';
import { PlaybackLogPage } from './PlaybackLogPage';
import { AsrModelPage } from './AsrModelPage';
import { CloudSyncPage } from './CloudSyncPage';
import { FavSyncPage } from './FavSyncPage';
import { WatchHistoryPage } from './WatchHistoryPage';
import { FollowsPage } from './FollowsPage';
import { LivePage } from './LivePage';
import { RewardPage } from './RewardPage';
import { AboutPage } from './AboutPage';
import { NAV_TITLE_BAR_HEIGHT } from '../utils/NavTitleStyle';
import { InsetCard, CardDivider, SectionHeader } from '../components/InsetCardGroup';
import { showFullChangelog } from '../components/WhatsNewDialog';
import { TopGradientBlurOverlay, TopBlurProgressUpdater } from '../components/TopGradientBlurOverlay';
import { MaterialTokens } from '../common/style/MaterialTokens';
import { manualCheckUpdate } from '../service/AppUpdater';
import { LayoutState } from '../common/state/LayoutState';
import { ThemeState } from '../common/state/ThemeState';
import { SignalsState } from '../common/state/SignalsState';
import { MainUiState } from '../common/state/MainUiState';

/** 入口行图标容器边长与圆角（vp）：圆角 8 = 规范 sm 档 */
const ENTRY_ICON_SIZE: number = 28;
const ENTRY_ICON_RADIUS: number = 8;

/** 动作类型：决定尾部符号与无障碍播报，点击前即可预判结果 */
const ENTRY_ACTION_PAGE: number = 0;
const ENTRY_ACTION_DIALOG: number = 1;
const ENTRY_ACTION_LINK: number = 2;
const ENTRY_ACTION_COPY: number = 3;
const ENTRY_ACTION_FOLD_ACCOUNT: number = 4;
/** 检查更新：点按发起 GitHub Releases 手动检查（行尾回显版本号 / 正在检查…） */
const ENTRY_ACTION_CHECK: number = 5;

/**
 * 会籍徽标渐变色对（B 站风格、不随主题）：会籍是身份标识而非 UI 主题色，
 * 用 B 站官方会员色系最易辨识。
 */
const VIP_BADGE_PINK_FROM: string = '#FB7299';
const VIP_BADGE_PINK_TO: string = '#FF9EB8';
const VIP_BADGE_GOLD_FROM: string = '#F7C862';
const VIP_BADGE_GOLD_TO: string = '#E29B2D';

/** 反馈 Q 群号（两个群）：入口行点按弹选择框，复制所选群号 */
const FEEDBACK_QQ_GROUP: string = '1129926978';
const FEEDBACK_QQ_GROUP_2: string = '1129932872';

/** PiLink 邀测链接（应用市场邀测页）：确认后经 openLink 跳转，不推二级页 */
const PILINK_INVITE_URL: string =
  'https://appgallery.huawei.com/link/invite-test-wap?taskId=4dd2740007b86a1f86b622a10eb45477&invitationCode=8yxuteOmvA6';

function themeModeLabel(mode: ThemeMode): string {
  if (mode === ThemeMode.DARK) {
    return '深色';
  }
  if (mode === ThemeMode.LIGHT) {
    return '浅色';
  }
  return '跟随系统';
}

/** 首页筛选「规则数」口径：名单条数 + 生效的数值阈值 + 激活方案 */
function countFeedRules(cfg: FeedFilterConfig): number {
  let n: number = 0;
  n += cfg.blockUps.length;
  n += cfg.allowUps.length;
  n += cfg.blockTitleKeywords.length;
  n += cfg.allowTitleKeywords.length;
  n += cfg.blockCategories.length;
  n += cfg.allowCategories.length;
  if (cfg.viewMin > 0) {
    n++;
  }
  if (cfg.likeRateMin > 0) {
    n++;
  }
  if (cfg.durationMinSec > 0 || cfg.durationMaxSec > 0) {
    n++;
  }
  if (cfg.pubdateWithinDays > 0) {
    n++;
  }
  if (cfg.activeSchemeId.length > 0) {
    n++;
  }
  return n;
}

/** 相对时间：云同步「上次读取」用，避免显示绝对时间戳 */
function relativeTime(ts: number): string {
  const delta: number = Date.now() - ts;
  if (delta < 60 * 1000) {
    return '刚刚';
  }
  if (delta < 60 * 60 * 1000) {
    return `${Math.floor(delta / (60 * 1000))} 分钟前`;
  }
  if (delta < 24 * 60 * 60 * 1000) {
    return `${Math.floor(delta / (60 * 60 * 1000))} 小时前`;
  }
  return `${Math.floor(delta / (24 * 60 * 60 * 1000))} 天前`;
}

/** 宽屏两栏总宽上限 / 左栏宽度 / 分栏最小窗口宽（vp） */
const SETTINGS_TWOCOL_MAX_VP: number = 1280;
const SETTINGS_LEFT_PANE_W: number = 280;
const SETTINGS_LEFT_PANE_WIDE: number = 320;
const SETTINGS_TWO_PANE_MIN_VP: number = 600;

/** 右栏可承载的设置页元信息（左栏选中态 / 右栏页头共用同一份） */
class SettingsPaneMeta {
  id: string;
  title: string;
  desc: string;
  glyph: Resource;

  constructor(id: string, title: string, desc: string, glyph: Resource) {
    this.id = id;
    this.title = title;
    this.desc = desc;
    this.glyph = glyph;
  }
}

const SETTINGS_PANES: SettingsPaneMeta[] = [
  new SettingsPaneMeta('playback', '播放设置', '播放行为、音质与播放页入口', $r('sys.symbol.play_fill')),
  new SettingsPaneMeta('download', '下载与存储', '下载音质、目录与缓存管理', $r('sys.symbol.arrow_down_to_line')),
  new SettingsPaneMeta('appearance', '外观设置', '主题、主题色与条目样式', $r('sys.symbol.paintpalette_fill')),
  new SettingsPaneMeta('filter', '首页筛选', '推荐流的内容过滤规则', $r('sys.symbol.funnel')),
  new SettingsPaneMeta('playlists', '歌单导入', '本地备份、剪贴板与云同步', $r('sys.symbol.doc_filled_on_doc')),
  new SettingsPaneMeta('appicon', '应用图标', '桌面图标样式切换，立即生效', $r('sys.symbol.waveform')),
  new SettingsPaneMeta('logs', '报错记录', '使用过程中的错误日志与导出', $r('sys.symbol.doc_text_fill')),
  new SettingsPaneMeta('asr', '转写模型', '端侧转写模型下载与占用', $r('sys.symbol.waveform')),
  new SettingsPaneMeta('cloud', '云端同步', '华为云空间自动备份', $r('sys.symbol.icloud')),
  new SettingsPaneMeta('favsync', '收藏同步', '收藏夹镜像到本地歌单', $r('sys.symbol.arrow_clockwise')),
  new SettingsPaneMeta('history', '观看历史', '观看记录与稍后再看', $r('sys.symbol.clock_fill')),
  new SettingsPaneMeta('follows', '我的关注', '关注的 UP 主投稿动态', $r('sys.symbol.person_2_fill')),
  new SettingsPaneMeta('live', '收听直播', '关注主播开播与房间收听', $r('sys.symbol.dot_radiowaves_left_and_right')),
  new SettingsPaneMeta('reward', '打赏作者', '扫码支持作者继续开发', $r('sys.symbol.heart_fill')),
  new SettingsPaneMeta('about', '关于项目', '版本信息、来源与功能说明', $r('sys.symbol.info_circle_fill'))
];

function settingsPaneMetaOf(id: string): SettingsPaneMeta {
  for (let i: number = 0; i < SETTINGS_PANES.length; i++) {
    if (SETTINGS_PANES[i].id === id) {
      return SETTINGS_PANES[i];
    }
  }
  return SETTINGS_PANES[0];
}

@ComponentV2
export struct SettingsPage {
  layout: LayoutState = LayoutState.instance();
  theme: ThemeState = ThemeState.instance();
  signals: SignalsState = SignalsState.instance();
  mainUi: MainUiState = MainUiState.instance();
  /** 底部安全区高度（vp）：列表末尾让位要自己叠上这一份 */
  @Computed
  get safeBottom(): number {
    return this.layout.safeBottom;
  }
  /** 状态栏高度（vp）：自绘顶栏材质从 y=0 铺起 */
  @Computed
  get safeTop(): number {
    return this.layout.safeTop;
  }
  /** 当前断点 / 横竖屏：大屏上内容列收窄居中 */
  @Computed
  get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }
  @Computed
  get isLandscape(): boolean {
    return this.layout.isLandscape;
  }
  /** 主题色运行时值：图标成对 token 随 8 套主题色 + 深浅模式刷新 */
  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }
  @Computed
  get themeDeep(): string {
    return this.theme.themeDeep;
  }
  @Computed
  get themeSurface(): string {
    return this.theme.themeSurface;
  }
  @Computed
  get themeOn(): string {
    return this.theme.themeOn;
  }
  /** 登录态版本号：扫码登录 / 退出 / 失效广播后刷新账户区 */
  @Computed
  get loginRev(): number {
    return this.signals.loginRev;
  }
  /** 远屏两栏：窗口宽 / 折叠展开态（LayoutState 已注册回写） */
  @Computed
  get windowWidthVp(): number {
    return this.layout.windowWidthVp;
  }
  @Computed
  get foldExpanded(): boolean {
    return this.layout.foldExpanded;
  }
  @Computed
  get deviceFoldable(): boolean {
    return this.layout.deviceFoldable;
  }
  /** 宽屏两栏右栏当前展开的设置页 id */
  @Local selectedPane: string = 'playback';
  /** 两栏左栏导航列表滚动控制器 */
  private leftScroller: Scroller = new Scroller();

  /** 页签切换：切回设置页时补刷一次值回显（二级页改动可能发生在别的页签） */
  @Computed
  get activeTab(): number {
    return this.mainUi.activeTab;
  }
  /**
   * 二级页出栈信号（NavStackHolder.setInterception 发布，Index 同款订阅）。
   * ⚠️ 值回显「实时刷新」的主通道：pushPathByName 的 onPop 只覆盖自己 push 的页，
   * 系统返回键 / NavStackHolder.pop() / replace 路径都靠这个信号兜住。
   */
  @Computed
  get subPageActive(): boolean {
    return this.mainUi.subPageActive;
  }

  @Local loginUser: LoginUser | null = null;
  /** 本地有 Cookie 但被服务端拒过一次：与「从未登录」必须分开 */
  @Local loginStale: boolean = false;
  /**
   * 退出登录在途（logout 先 revokeLogin，15s 超时上限）。乐观 UI 标记：
   * 点「退出登录」立即翻未登录，不等网络往返；期间登录页 onPop 等补刷
   * 不得把旧账户翻回来。rev 真正 bump（clearLoginState 落地 / 窗口内
   * 重新登录）时清除标记并回读真值。
   */
  @Local loggingOut: boolean = false;
  @Local appVersion: string = '';
  @Local accountExpanded: boolean = false;
  /**
   * 手动检查更新进行中。manualCheckUpdate 走镜像轮询最长可到 30s+，
   * 期间再点直接忽略（行尾回显「正在检查…」）。
   */
  @Local checkingUpdate: boolean = false;

  /** 值回显快照（只在 refreshValues 里写，Builder 体内直读） */
  @Local valueCloudSync: string = '';
  @Local valuePlayback: string = '';
  @Local valueDownload: string = '';
  @Local valueAppearance: string = '';
  @Local valueFilter: string = '';
  @Local valuePlaylists: string = '';
  @Local valueLogs: string = '';
  /** 值版本号：每轮 refreshValues 递增，供带参 @Builder 体内的方法建立状态依赖 */
  @Local valuesRev: number = 0;

  private topBlurUpdater: TopBlurProgressUpdater = new TopBlurProgressUpdater();

  private syncTopBlurProgress(): void {
    const scroller: Scroller = this.twoPaneMode() ? this.leftScroller : TabScrollerHolder.settings;
    this.topBlurUpdater.setProgress(
      (scroller.currentOffset()?.yOffset ?? 0) / MaterialTokens.TITLE_BLUR_END_VP);
  }

  /**
   * 宽屏两栏判定：PC 端恒分栏（窗口过窄时回落单列）；
   * 平板 / 阔折叠内屏展开态仅在横屏且宽度非 sm 时分栏。
   */
  private twoPaneMode(): boolean {
    if (IS_PC_DEVICE) {
      return this.windowWidthVp <= 0 || this.windowWidthVp >= SETTINGS_TWO_PANE_MIN_VP;
    }
    if (!this.isLandscape || this.currentBreakpoint === BreakpointConstants.BREAKPOINT_SM) {
      return false;
    }
    if (IS_TABLET_DEVICE) {
      return true;
    }
    return this.deviceFoldable && this.foldExpanded;
  }

  /** 两栏总宽：min(窗口宽, 1280)；窗口未首发回落 840 */
  private twoPaneMaxWidth(): number {
    if (this.windowWidthVp > 0) {
      return this.windowWidthVp > SETTINGS_TWOCOL_MAX_VP ? SETTINGS_TWOCOL_MAX_VP : this.windowWidthVp;
    }
    return BreakpointConstants.CONTENT_MAX_WIDTH_TWOCOL;
  }

  /** 左栏宽度：宽窗口（≥1100vp）取 320，其余 280 */
  private leftPaneWidth(): number {
    return this.windowWidthVp >= 1100 ? SETTINGS_LEFT_PANE_WIDE : SETTINGS_LEFT_PANE_W;
  }

  /** 两栏切换右栏页 */
  private selectPane(id: string): void {
    this.selectedPane = id;
    this.refreshValues();
  }

  /** 两栏下的账户动作：未登录 / 失效→登录页；已登录→确认退出 */
  private onNavAccountTap(): void {
    if (this.loginUser === null || this.loginStale) {
      this.pushLoginWithRefresh();
      return;
    }
    this.confirmLogout();
  }

  aboutToAppear(): void {
    this.refreshLoginUi();
    this.refreshValues();
    this.syncTopBlurProgress();
    setTimeout((): void => {
      if (isLoggedIn()) {
        refreshLoginUser();
      }
    }, 0);
    this.loadAppVersion();
  }

  @SyncMonitor('loginRev')
  onLoginRevChanged(m: IMonitor): void {
    // 退出在途时的 rev 变化 = clearLoginState 落地（或窗口内重新登录），一律回读真值
    this.loggingOut = false;
    this.refreshLoginUi();
  }

  /** 切页签一律补刷：全是内存态 getter，无 IO，多刷几次无副作用 */
  @SyncMonitor('activeTab')
  onActiveTabChanged(m: IMonitor): void {
    this.refreshValues();
  }

  /** 二级页关闭（true → false）时重读全部 getter —— 值回显实时刷新的主通道 */
  @SyncMonitor('subPageActive')
  onSubPageActiveChanged(m: IMonitor): void {
    if (!this.subPageActive) {
      this.refreshValues();
    }
  }

  private refreshLoginUi(): void {
    if (this.loggingOut) {
      // 退出在途：强制未登录渲染，防止登录页 onPop 等补刷把旧账户翻回来
      this.loginUser = null;
      this.loginStale = false;
    } else {
      this.loginUser = getLoginUser();
      this.loginStale = isLoginStale();
    }
    this.updateSettingsSubtitle();
  }

  /** 顶栏副行：版本号 + 登录三态，交给 Index.tabTitleRow 订阅显示 */
  private updateSettingsSubtitle(): void {
    const version: string = this.appVersion.length > 0 ? this.appVersion : 'BiliMusic';
    let state: string = '未登录';
    if (this.loginUser !== null) {
      state = this.loginStale ? '登录已失效' : '已登录';
    }
    AppStorage.setOrCreate<string>(STORE_SETTINGS_SUBTITLE, `${version} · ${state}`);
  }

  private loadAppVersion(): void {
    bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT)
      .then((info: bundleManager.BundleInfo): void => {
        this.appVersion = info.versionName.length > 0 ? `v${info.versionName}` : '';
        this.updateSettingsSubtitle();
      })
      .catch((e: BusinessError): void => {
        console.error(`getBundleInfoForSelf failed: ${e.code} ${e.message}`);
      });
  }

  /** 一次性刷新全部值回显（方案 A：不常驻订阅 AppSettings，跨页零同步负担） */
  private refreshValues(): void {
    const s: AppSettings = AppPreferences.getSettings();
    this.valuePlayback = `${s.playQuality} · ${s.autoPlay ? '自动连播' : '手动切歌'}`;
    this.valueDownload = `${s.downloadQuality} · ${s.wifiOnlyDownload ? '仅 WiFi' : '任意网络'}`;
    this.valueAppearance = `${themeModeLabel(s.themeMode)} · ${themeColorLabel(s.themeColor)}`;
    const cfg: FeedFilterConfig = getFeedFilterConfig();
    this.valueFilter = cfg.enabled ? `${countFeedRules(cfg)} 条规则` : '未开启';
    const playlists: object[] = AppPreferences.getPlaylists<object>();
    this.valuePlaylists = `${playlists.length} 个歌单`;
    this.valueLogs = `${getPlaybackLogsNewestFirst().length} 条`;
    const lastRead: number = getLastReadAt();
    if (!isCloudDirAvailable()) {
      this.valueCloudSync = '未开启 · 三步开启';
    } else if (lastRead > 0) {
      this.valueCloudSync = `上次同步 ${relativeTime(lastRead)}`;
    } else {
      this.valueCloudSync = '等待首次同步';
    }
    // 递增版本号：带参 @Builder 体内只调用 entryValueOf()，靠它读 @State
    // 建立依赖，避免「值写进去了但行 UI 不重渲染」。
    this.valuesRev++;
  }

  /** Builder 体内现算当前值：key 是静态字面量，状态依赖落在 this 上 */
  private entryValueOf(key: string): string {
    // 读一次 valuesRev，确保本方法在 Builder 渲染链上订阅状态变化
    const rev: number = this.valuesRev;
    if (rev < 0) {
      return '';
    }
    if (key === 'cloud') {
      return this.valueCloudSync;
    }
    if (key === 'playback') {
      return this.valuePlayback;
    }
    if (key === 'download') {
      return this.valueDownload;
    }
    if (key === 'appearance') {
      return this.valueAppearance;
    }
    if (key === 'filter') {
      return this.valueFilter;
    }
    if (key === 'playlists') {
      return this.valuePlaylists;
    }
    if (key === 'logs') {
      return this.valueLogs;
    }
    if (key === 'asr') {
      // 当前引擎随 STORE_ASR_ENGINE_ID 变化；这里现算短标签，不进带参 Builder
      const id: string = AppStorage.get<string>(STORE_ASR_ENGINE_ID) ?? '';
      return id.length === 0 ? '未选择' : '第三方模型';
    }
    if (key === 'version') {
      return this.appVersion;
    }
    if (key === 'checkUpdate') {
      return this.checkingUpdate ? '正在检查…' : this.appVersion;
    }
    if (key === 'qq') {
      return '1群 / 2群';
    }
    return '';
  }

  /** 消歧副标题：两个「同步」靠它区分，其余行为空 */
  private subtitleOf(title: string): string {
    if (title === '云端同步') {
      return '华为云空间 · 自动备份';
    }
    if (title === '收藏同步') {
      return '收藏夹 → 本地歌单';
    }
    return '';
  }

  private actionText(action: number): string {
    if (action === ENTRY_ACTION_PAGE) {
      return '进入下一页';
    }
    if (action === ENTRY_ACTION_DIALOG) {
      return '弹窗';
    }
    if (action === ENTRY_ACTION_LINK) {
      return '将在浏览器打开';
    }
    if (action === ENTRY_ACTION_COPY) {
      return '复制到剪贴板';
    }
    if (action === ENTRY_ACTION_CHECK) {
      return '检查更新';
    }
    return '展开或收起';
  }

  /** 全部入口图标统一：主题 surface 底 + 主题 deep 字（成对 token，深浅两套值已在 ThemeColors.ts 配好） */
  private iconBackground(): ResourceColor {
    return this.themeSurface;
  }

  private iconForeground(): ResourceColor {
    return this.themeDeep;
  }

  /** 统一推二级页，并在返回时补刷一次值回显 */
  private pushPage(name: string): void {
    NavStackHolder.stack.pushPathByName(name, undefined, (info: PopInfo): void => {
      this.refreshValues();
    });
  }

  private confirmLogout(): void {
    showConfirm(this.getUIContext(), {
      title: '退出登录',
      message: '将清除本机保存的登录凭据，并撤销 B 站服务端会话。',
      confirmText: '退出登录',
      onConfirm: (): void => {
        this.doLogout();
      }
    });
  }

  private doLogout(): void {
    showAppToast('已退出登录', 1500);
    // 乐观 UI：不等 revokeLogin（网络往返，15s 超时上限）返回，立即翻未登录；
    // 真值对齐靠 clearLoginState → bumpLoginRev → @SyncMonitor('loginRev')。
    this.loggingOut = true;
    this.refreshLoginUi();
    logout();
  }

  /** 推登录页并挂 onPop 兜底刷新（正常路径由 STORE_LOGIN_REV 的 @Watch 刷新） */
  private pushLoginWithRefresh(): void {
    NavStackHolder.stack.pushPathByName('Login', new LoginRouteParam(),
      (info: PopInfo): void => {
        this.refreshLoginUi();
      });
  }

  private confirmPiLinkJump(): void {
    showConfirm(this.getUIContext(), {
      title: '前往 PiLink 邀测',
      message: 'PiLink 是原生鸿蒙精简版 B 站。是否跳转应用市场参与邀测？',
      confirmText: '前往',
      onConfirm: (): void => {
        this.openPiLinkInvite();
      }
    });
  }

  private async openPiLinkInvite(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await ctx.openLink(PILINK_INVITE_URL);
    } catch (e) {
      console.error(`open PiLink invite failed: ${JSON.stringify(e)}`);
      showAppToast('无法打开链接', 1800);
    }
  }

  /** 复制单个反馈群号并 toast 回执 */
  private copyFeedbackGroupNumber(group: string): void {
    copyText(group).then((ok: boolean): void => {
      showAppToast(ok ? `群号已复制：${group}` : '复制失败，请重试', 1800);
    });
  }

  /** 反馈Q群（两个群）：点按弹选择框，按所选群复制群号 */
  private copyFeedbackGroup(): void {
    showAppAlertDialog(this.getUIContext(), {
      title: '反馈Q群',
      message: `1群：${FEEDBACK_QQ_GROUP}\n2群：${FEEDBACK_QQ_GROUP_2}`,
      primaryButton: {
        value: '复制 1 群',
        action: (): void => {
          this.copyFeedbackGroupNumber(FEEDBACK_QQ_GROUP);
        }
      },
      secondaryButton: {
        value: '复制 2 群',
        action: (): void => {
          this.copyFeedbackGroupNumber(FEEDBACK_QQ_GROUP_2);
        }
      }
    });
  }

  /** PC 快捷键说明弹窗（仅 PC / 2in1 展示入口） */
  private showPcShortcuts(): void {
    showAppInfoDialog(this.getUIContext(), {
      title: 'PC 快捷键',
      message: '空格：播放 / 暂停\n← / →：快退 / 快进 5 秒（Shift 为 30 秒）\nCtrl + ← / →：上一首 / 下一首\nCtrl + F：搜索\nCtrl + L：收藏 / 取消收藏当前曲\nCtrl + 1~4：切换页签\nEsc：收起播放页 / 返回\n多媒体键：播放暂停 / 上一首 / 下一首\n鼠标右键：打开条目菜单',
      confirmText: '知道了'
    });
  }

  /**
   * 「关于帮助」卡片「检查更新」行：手动检查 GitHub Releases ——
   * 有新版本：manualCheckUpdate 已写 STORE_UPDATE_INFO，弹窗由 Index 根部的
   * UpdateDialogHost 展示（不 toast，弹窗本身就是回执）；
   * 已是最新 / 检查失败：toast 回执。防重入（checkingUpdate）。
   */
  private checkUpdateFromSettings(): void {
    if (this.checkingUpdate) {
      return;
    }
    this.checkingUpdate = true;
    manualCheckUpdate()
      .then((found: boolean): void => {
        if (!found) {
          showAppToast('已是最新版本', 1800);
        }
      })
      .catch((e: BusinessError): void => {
        showAppToast(`检查失败：${e.message}`, 2500);
      })
      .finally((): void => {
        this.checkingUpdate = false;
      });
  }

  private memberLabel(): string {
    const u: LoginUser | null = this.loginUser;
    if (u === null || u.vipStatus !== 1) {
      return '';
    }
    return u.vipType >= 2 ? '年度大会员' : '大会员';
  }

  private isAnnualVip(): boolean {
    const u: LoginUser | null = this.loginUser;
    return u !== null && u.vipType >= 2;
  }

  private vipBadgeColors(): Array<[ResourceColor, number]> {
    const from: string = this.isAnnualVip() ? VIP_BADGE_GOLD_FROM : VIP_BADGE_PINK_FROM;
    const to: string = this.isAnnualVip() ? VIP_BADGE_GOLD_TO : VIP_BADGE_PINK_TO;
    const stops: Array<[ResourceColor, number]> = [[from, 0], [to, 1]];
    return stops;
  }

  private accountHint(): string {
    return this.loginUser === null ? '扫码登录，可解锁更高音质档位' : '';
  }

  /** 账户行头像：已登录用真实头像，未登录用品牌色圆形 + 音符占位 */
  @Builder
  accountAvatar(): void {
    if (this.loginUser !== null) {
      Image(this.loginUser.face)
        .width(44)
        .height(44)
        .borderRadius(22)
        .objectFit(ImageFit.Cover)
        .backgroundColor($r('app.color.bg_page'))
        .alt($r('app.media.app_icon'))
    } else {
      Row() {
        SymbolGlyph($r('sys.symbol.waveform'))
          .fontSize(20)
          .fontColor([this.themeOn])
      }
        .width(44)
        .height(44)
        .borderRadius(22)
        .backgroundColor(this.themePrimary)
        .justifyContent(FlexAlign.Center)
    }
  }

  /**
   * 统一入口行。⚠️ 参数全部是静态字面量（title / glyph / valueKey /
   * action / 点击回调），动态值一律在 Builder 体内经 this.entryValueOf / this.xxx 现算 ——
   * 带参 @Builder 按值传递，把状态当参数传进来不会刷新。
   */
  @Builder
  SettingEntryRow(title: string, glyph: Resource, valueKey: string,
    action: number, onTap: () => void) {
    Row() {
      Row() {
        SymbolGlyph(glyph)
          .fontSize(17)
          .fontColor([this.iconForeground()])
      }
        .width(ENTRY_ICON_SIZE)
        .height(ENTRY_ICON_SIZE)
        .borderRadius(ENTRY_ICON_RADIUS)
        .backgroundColor(this.iconBackground())
        .justifyContent(FlexAlign.Center)

      Column() {
        Text(title)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.subtitleOf(title).length > 0) {
          Text(this.subtitleOf(title))
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ top: 3 })
        }
      }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .margin({ left: 12 })

      if (this.entryValueOf(valueKey).length > 0) {
        Text(this.entryValueOf(valueKey))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 160 })
          .margin({ right: 4 })
      }

      if (action === ENTRY_ACTION_PAGE) {
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
      } else if (action === ENTRY_ACTION_DIALOG) {
        SymbolGlyph($r('sys.symbol.info_circle'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
      } else if (action === ENTRY_ACTION_LINK) {
        SymbolGlyph($r('sys.symbol.arrow_up_right'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
      } else if (action === ENTRY_ACTION_COPY) {
        SymbolGlyph($r('sys.symbol.doc_filled_on_doc'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
      } else if (action === ENTRY_ACTION_CHECK) {
        SymbolGlyph($r('sys.symbol.arrow_clockwise'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
      } else if (action === ENTRY_ACTION_FOLD_ACCOUNT) {
        // 折叠态是状态变量 → 必须在 Builder 体内现算，不能当参数传
        SymbolGlyph(this.accountExpanded ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
          .fontSize(16)
          .fontColor([$r('app.color.text_secondary')])
      }
    }
      .width('100%')
      // 52vp：真机首屏实测 56vp 会把「关于帮助」折叠卡压到悬浮胶囊下方，
      // 收到 52vp（图标 28 + 上下 12）仍 ≥44vp 命中区，静止态第 4 张卡完整可见。
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)
      .stateStyles({
        pressed: { .backgroundColor($r('app.color.press_overlay')) },
        normal: { .backgroundColor(Color.Transparent) }
      })
      .hoverEffect(HoverEffect.Highlight)
      .accessibilityText(`${title} ${this.entryValueOf(valueKey)} ${this.actionText(action)}`)
      .accessibilityLevel('yes')
      .onClick((): void => {
        onTap();
      })
  }

  /** 两栏左栏导航行：图标 + 标题，选中态主题色浅底 + 图标实底反白 */
  @Builder
  SettingsNavRow(paneId: string, title: string, glyph: Resource, onTap: () => void) {
    Row() {
      Row() {
        Row() {
          SymbolGlyph(glyph)
            .fontSize(15)
            .fontColor([this.selectedPane === paneId && paneId.length > 0
              ? Color.White : this.iconForeground()])
        }
        .width(24)
        .height(24)
        .borderRadius(6)
        .backgroundColor(this.selectedPane === paneId && paneId.length > 0
          ? this.themePrimary : this.iconBackground())
        .justifyContent(FlexAlign.Center)

        Text(title)
          .fontSize(14)
          .fontWeight(this.selectedPane === paneId && paneId.length > 0
            ? FontWeight.Medium : FontWeight.Normal)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 10 })

        if (paneId.length === 0) {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(14)
            .fontColor([$r('app.color.text_tertiary')])
        }
      }
      .width('100%')
      .height(46)
      .padding({ left: 10, right: 10 })
      .alignItems(VerticalAlign.Center)
      .borderRadius(10)
      .stateStyles({
        pressed: { .backgroundColor($r('app.color.press_overlay')) },
        normal: { .backgroundColor(Color.Transparent) }
      })
      .onClick((): void => {
        onTap();
      })
    }
    .width('100%')
    .borderRadius(10)
    .backgroundColor(this.selectedPane === paneId && paneId.length > 0
      ? this.themeSurface : Color.Transparent)
  }

  /** 两栏左栏：全部分组入口的导航列 */
  @Builder
  LeftNavPane() {
    List({ scroller: this.leftScroller }) {
      ListItem() {
        Row().width('100%').height(8)
      }

      ListItem() {
        SectionHeader({ headerText: '账户同步' })
      }
      ListItem() {
        InsetCard() {
          this.SettingsNavRow('', this.loginUser !== null
            ? (this.loginStale ? '重新登录' : this.loginUser.uname) : '登录 B 站账号',
            $r('sys.symbol.person_2_fill'), (): void => {
              this.onNavAccountTap();
            })
          CardDivider()
          this.SettingsNavRow('cloud', '云端同步', $r('sys.symbol.icloud'), (): void => {
            this.selectPane('cloud');
          })
          if (this.loginUser !== null) {
            CardDivider()
            this.SettingsNavRow('favsync', '收藏同步', $r('sys.symbol.arrow_clockwise'), (): void => {
              this.selectPane('favsync');
            })
            CardDivider()
            this.SettingsNavRow('history', '观看历史', $r('sys.symbol.clock_fill'), (): void => {
              this.selectPane('history');
            })
            CardDivider()
            this.SettingsNavRow('follows', '我的关注', $r('sys.symbol.person_2_fill'), (): void => {
              this.selectPane('follows');
            })
            CardDivider()
            this.SettingsNavRow('live', '收听直播', $r('sys.symbol.dot_radiowaves_left_and_right'), (): void => {
              this.selectPane('live');
            })
          }
        }
      }

      ListItem() {
        SectionHeader({ headerText: '常用设置' })
      }
      ListItem() {
        InsetCard() {
          this.SettingsNavRow('playback', '播放设置', $r('sys.symbol.play_fill'), (): void => {
            this.selectPane('playback');
          })
          CardDivider()
          this.SettingsNavRow('download', '下载存储', $r('sys.symbol.arrow_down_to_line'), (): void => {
            this.selectPane('download');
          })
          CardDivider()
          this.SettingsNavRow('appearance', '外观设置', $r('sys.symbol.paintpalette_fill'), (): void => {
            this.selectPane('appearance');
          })
          CardDivider()
          this.SettingsNavRow('filter', '首页筛选', $r('sys.symbol.funnel'), (): void => {
            this.selectPane('filter');
          })
        }
      }

      ListItem() {
        SectionHeader({ headerText: '数据工具' })
      }
      ListItem() {
        InsetCard() {
          this.SettingsNavRow('playlists', '歌单备份', $r('sys.symbol.doc_filled_on_doc'), (): void => {
            this.selectPane('playlists');
          })
          CardDivider()
          this.SettingsNavRow('appicon', '应用图标', $r('sys.symbol.waveform'), (): void => {
            this.selectPane('appicon');
          })
          CardDivider()
          this.SettingsNavRow('logs', '报错记录', $r('sys.symbol.doc_text_fill'), (): void => {
            this.selectPane('logs');
          })
          CardDivider()
          this.SettingsNavRow('asr', '转写模型', $r('sys.symbol.waveform'), (): void => {
            this.selectPane('asr');
          })
        }
      }

      ListItem() {
        SectionHeader({ headerText: '关于帮助' })
      }
      ListItem() {
        InsetCard() {
          if (IS_PC_DEVICE) {
            this.SettingsNavRow('', 'PC 快捷键', $r('sys.symbol.list_bullet'), (): void => {
              this.showPcShortcuts();
            })
            CardDivider()
          }
          this.SettingsNavRow('', '更新日志', $r('sys.symbol.list_bullet'), (): void => {
            showFullChangelog();
          })
          CardDivider()
          this.SettingsNavRow('', '检查更新', $r('sys.symbol.arrow_down_to_line'), (): void => {
            this.checkUpdateFromSettings();
          })
          CardDivider()
          this.SettingsNavRow('reward', '打赏作者', $r('sys.symbol.heart_fill'), (): void => {
            this.selectPane('reward');
          })
          CardDivider()
          this.SettingsNavRow('', '应用邀测', $r('sys.symbol.TV_tv'), (): void => {
            this.confirmPiLinkJump();
          })
          CardDivider()
          this.SettingsNavRow('about', '关于项目', $r('sys.symbol.info_circle_fill'), (): void => {
            this.selectPane('about');
          })
          CardDivider()
          this.SettingsNavRow('', '反馈Q群', $r('sys.symbol.person_2_fill'), (): void => {
            this.copyFeedbackGroup();
          })
        }
      }
      ListItem() {
        Row().width('100%').height(24)
      }
    }
    .width('100%')
    .height('100%')
    .edgeEffect(EdgeEffect.Spring)
    .cachedCount(10)
    .scrollBar(BarState.Off)
    .onDidScroll((_x: number, _y: number): void => {
      this.syncTopBlurProgress();
    })
    .onScrollStop((): void => {
      this.syncTopBlurProgress();
    })
  }

  /** 两栏右栏页头：标题 + 一句话说明 */
  @Builder
  PaneHeader() {
    Column() {
      Text(settingsPaneMetaOf(this.selectedPane).title)
        .fontSize(22)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
      Text(settingsPaneMetaOf(this.selectedPane).desc)
        .fontSize(13)
        .fontColor($r('app.color.text_tertiary'))
        .margin({ top: 4 })
    }
    .width('100%')
    .height(72)
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 24, right: 24 })
  }

  /** 两栏右栏正文：按 selectedPane 就地展开对应二级页（embedded = true） */
  @Builder
  PaneBody() {
    if (this.selectedPane === 'download') {
      DownloadSettingsPage({ embedded: true })
    } else if (this.selectedPane === 'appearance') {
      AppearanceSettingsPage({ embedded: true })
    } else if (this.selectedPane === 'filter') {
      HomeFeedFilterPage({ embedded: true })
    } else if (this.selectedPane === 'playlists') {
      PlaylistBackupPage({ embedded: true })
    } else if (this.selectedPane === 'appicon') {
      AppIconSettingsPage({ embedded: true })
    } else if (this.selectedPane === 'logs') {
      PlaybackLogPage({ embedded: true })
    } else if (this.selectedPane === 'asr') {
      AsrModelPage({ embedded: true })
    } else if (this.selectedPane === 'cloud') {
      CloudSyncPage({ embedded: true })
    } else if (this.selectedPane === 'favsync') {
      FavSyncPage({ embedded: true })
    } else if (this.selectedPane === 'history') {
      WatchHistoryPage({ embedded: true })
    } else if (this.selectedPane === 'follows') {
      FollowsPage({ embedded: true })
    } else if (this.selectedPane === 'live') {
      LivePage({ embedded: true })
    } else if (this.selectedPane === 'reward') {
      RewardPage({ embedded: true })
    } else if (this.selectedPane === 'about') {
      AboutPage({ embedded: true })
    } else {
      PlaybackSettingsPage({ embedded: true })
    }
  }

  /** 宽屏两栏正文：左导航列 + 右详情 */
  @Builder
  TwoPaneBody() {
    Row() {
      Column() {
        this.LeftNavPane()
      }
      .width(this.leftPaneWidth())
      .height('100%')

      Divider()
        .vertical(true)
        .height('100%')
        .strokeWidth(0.5)
        .color($r('app.color.bg_divider'))

      Column() {
        this.PaneHeader()
        Column() {
          this.PaneBody()
        }
        .width('100%')
        .layoutWeight(1)
      }
      .layoutWeight(1)
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .alignItems(VerticalAlign.Top)
  }

  build() {
    Stack() {
      if (this.twoPaneMode()) {
        Column() {
          this.TwoPaneBody()
        }
        .width('100%')
        .height('100%')
        .padding({ top: this.safeTop + NAV_TITLE_BAR_HEIGHT })
        .constraintSize({ maxWidth: this.twoPaneMaxWidth() })
        .backgroundColor($r('app.color.bg_page'))
      } else {
      Column() {
        List({ scroller: TabScrollerHolder.settings }) {
          // 顶部空白占位：列表视口铺满全屏，首个真实条目恰从根标题栏底起排
          ListItem() {
            Row()
              .width('100%')
              .height(this.safeTop + NAV_TITLE_BAR_HEIGHT)
          }

          // ── A 账户同步 ──
          ListItem() {
            SectionHeader({ headerText: '账户同步' })
          }
          ListItem() {
            InsetCard() {
              Row() {
                this.accountAvatar()

                Column() {
                  Row() {
                    Text(this.loginUser !== null ? this.loginUser.uname : '登录 B 站账号')
                      .fontSize(16)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('app.color.text_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (this.memberLabel().length > 0) {
                      Text(this.memberLabel())
                        .fontSize(11)
                        .fontWeight(FontWeight.Medium)
                        .fontColor(Color.White)
                        .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                        .borderRadius(9)
                        .linearGradient({ angle: 90, colors: this.vipBadgeColors() })
                        .margin({ left: 6 })
                        .maxLines(1)
                        .hitTestBehavior(HitTestMode.None)
                    }
                    // 登录已失效：凭据还在，只标 stale，不清空（SETTINGS.md）
                    if (this.loginStale) {
                      Text('登录已失效')
                        .fontSize(11)
                        .fontColor($r('app.color.text_secondary'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(8)
                        .backgroundColor($r('app.color.bg_page'))
                        .margin({ left: 6 })
                        .maxLines(1)
                        .hitTestBehavior(HitTestMode.None)
                    }
                  }
                    .alignItems(VerticalAlign.Center)

                  if (this.accountHint().length > 0) {
                    Text(this.accountHint())
                      .fontSize(11)
                      .fontColor($r('app.color.text_secondary'))
                      .margin({ top: 3 })
                  }
                }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  .margin({ left: 12 })

                // 已登录 / 待重验的显式动作：视觉胶囊不变，外层 Row 撑 44vp 高命中区。
                // ⚠️ 宽度**不能固定 44vp**：4 个汉字 13fp + 左右 padding 各 10 ≈ 72vp，
                // 塞进 44vp 会被挤成竖排（用户 2026-11-09 23:51 反馈）。改成 80vp 定宽，
                // 既容得下「退出登录 / 重新登录」横向一行，又 ≥44vp 命中区。
                // 整行右侧 padding 收到 8 让两个热区之间留出缓冲。
                if (this.loginUser !== null) {
                  Row() {
                    Text(this.loginStale ? '重新登录' : '退出登录')
                      .fontSize(13)
                      .fontColor($r('app.color.text_secondary'))
                      .maxLines(1)
                      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                      .borderRadius(14)
                      .backgroundColor($r('app.color.bg_page'))
                      .stateStyles({
                        pressed: { .opacity(0.5) },
                        normal: { .opacity(1) }
                      })
                      .accessibilityText(this.loginStale ? '重新登录' : '退出登录')
                      .accessibilityLevel('yes')
                  }
                    .width(80)
                    .height(44)
                    .justifyContent(FlexAlign.Center)
                    .onClick((): void => {
                      if (this.loginStale) {
                        this.pushLoginWithRefresh();
                        return;
                      }
                      this.confirmLogout();
                    })
                }
              }
                .width('100%')
                .padding({ left: 16, right: 8, top: 13, bottom: 13 })
                .stateStyles({
                  pressed: { .backgroundColor($r('app.color.press_overlay')) },
                  normal: { .backgroundColor(Color.Transparent) }
                })
                .accessibilityText(this.loginUser === null
                  ? '登录 B 站账号'
                  : (this.loginStale
                    ? `登录已失效，点击重新登录 ${this.loginUser.uname}`
                    : `已登录 ${this.loginUser.uname}`))
                .accessibilityLevel('yes')
                .onClick((): void => {
                  if (this.loginUser === null || this.loginStale) {
                    this.pushLoginWithRefresh();
                    return;
                  }
                  this.confirmLogout();
                })

              CardDivider()

              // 决策 1：无条件渲染，未登录也可见可进。与折叠内的收藏同步
              // 是两个独立功能/路由（§0.1 勘误），副标题负责消歧。
              this.SettingEntryRow('云端同步', $r('sys.symbol.icloud'),
                'cloud', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('HuaweiCloudSync');
                })

              // 登录后能力收进折叠，避免首屏随登录态跳变（原 4 行等权重铺开）
              if (this.loginUser !== null) {
                CardDivider()
                this.SettingEntryRow('更多功能', $r('sys.symbol.ellipsis_circle'),
                  '', ENTRY_ACTION_FOLD_ACCOUNT, (): void => {
                    this.accountExpanded = !this.accountExpanded;
                  })
                if (this.accountExpanded) {
                  CardDivider()
                  this.SettingEntryRow('收藏同步', $r('sys.symbol.arrow_clockwise'),
                    '', ENTRY_ACTION_PAGE, (): void => {
                      this.pushPage('CloudSync');
                    })
                  CardDivider()
                  this.SettingEntryRow('观看历史', $r('sys.symbol.clock_fill'),
                    '', ENTRY_ACTION_PAGE, (): void => {
                      this.pushPage('WatchHistory');
                    })
                  CardDivider()
                  this.SettingEntryRow('我的关注', $r('sys.symbol.person_2_fill'),
                    '', ENTRY_ACTION_PAGE, (): void => {
                      this.pushPage('Follows');
                    })
                  CardDivider()
                  this.SettingEntryRow('收听直播', $r('sys.symbol.dot_radiowaves_left_and_right'),
                    '', ENTRY_ACTION_PAGE, (): void => {
                      this.pushPage('Live');
                    })
                }
              }
            }
          }

          // ── C 常用设置（4 行值回显）──
          ListItem() {
            SectionHeader({ headerText: '常用设置' })
          }
          ListItem() {
            InsetCard() {
              this.SettingEntryRow('播放设置', $r('sys.symbol.play_fill'),
                'playback', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('PlaybackSettings');
                })
              CardDivider()
              this.SettingEntryRow('下载存储', $r('sys.symbol.arrow_down_to_line'),
                'download', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('DownloadSettings');
                })
              CardDivider()
              this.SettingEntryRow('外观设置', $r('sys.symbol.paintpalette_fill'),
                'appearance', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('AppearanceSettings');
                })
              CardDivider()
              this.SettingEntryRow('首页筛选', $r('sys.symbol.funnel'),
                'filter', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('HomeFeedFilter');
                })
            }
          }

          // ── D 数据工具 ──
          ListItem() {
            SectionHeader({ headerText: '数据工具' })
          }
          ListItem() {
            InsetCard() {
              this.SettingEntryRow('歌单备份', $r('sys.symbol.doc_filled_on_doc'),
                'playlists', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('PlaylistBackup');
                })
              CardDivider()
              this.SettingEntryRow('应用图标', $r('sys.symbol.waveform'),
                '', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('AppIconSettings');
                })
              CardDivider()
              this.SettingEntryRow('报错记录', $r('sys.symbol.doc_text_fill'),
                'logs', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('PlaybackLog');
                })
              CardDivider()
              this.SettingEntryRow('转写模型', $r('sys.symbol.waveform'),
                'asr', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('AsrModels');
                })
            }
          }

          // ── E 关于帮助（用户 2026-11-09 23:35 定稿：不做折叠，6 行常驻）──
          // 分组标题 + 常驻卡片，与其它三区同构；没有展开/收起状态。
          // 代价：首屏放不下 6 行，靠列表滚动（contentEndOffset 已为胶囊让位）。
          ListItem() {
            SectionHeader({ headerText: '关于帮助' })
          }
          ListItem() {
            InsetCard() {
              if (IS_PC_DEVICE) {
                this.SettingEntryRow('PC 快捷键', $r('sys.symbol.list_bullet'),
                  '', ENTRY_ACTION_DIALOG, (): void => {
                    this.showPcShortcuts();
                  })
                CardDivider()
              }
              this.SettingEntryRow('更新日志', $r('sys.symbol.list_bullet'),
                '', ENTRY_ACTION_DIALOG, (): void => {
                  showFullChangelog();
                })
              CardDivider()
              // 「检查更新」：GitHub Releases 手动检查（启动自动检查在 Index，
              // 24h 节流 + 同版本自动弹窗至多一次；此处手动不受限）。
              this.SettingEntryRow('检查更新', $r('sys.symbol.arrow_down_to_line'),
                'checkUpdate', ENTRY_ACTION_CHECK, (): void => {
                  this.checkUpdateFromSettings();
                })
              CardDivider()
              this.SettingEntryRow('打赏作者', $r('sys.symbol.heart_fill'),
                '', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('Reward');
                })
              CardDivider()
              this.SettingEntryRow('应用邀测', $r('sys.symbol.TV_tv'),
                '', ENTRY_ACTION_LINK, (): void => {
                  this.confirmPiLinkJump();
                })
              CardDivider()
              this.SettingEntryRow('关于项目', $r('sys.symbol.info_circle_fill'),
                'version', ENTRY_ACTION_PAGE, (): void => {
                  this.pushPage('About');
                })
              CardDivider()
              this.SettingEntryRow('反馈Q群', $r('sys.symbol.person_2_fill'),
                'qq', ENTRY_ACTION_COPY, (): void => {
                  this.copyFeedbackGroup();
                })
            }
          }
          // 末尾留白：滚到底时最后一行完整露在悬浮胶囊上方
          ListItem() {
            Row()
              .width('100%')
              .height(12)
          }
        }
          .width('100%')
          .layoutWeight(1)
          .edgeEffect(EdgeEffect.Spring)
          .cachedCount(10)
          .contentEndOffset(CONTENT_END_OFFSET + this.safeBottom)
          .onDidScroll((scrollOffset: number, scrollState: ScrollState): void => {
            this.syncTopBlurProgress();
          })
          .onScrollStop((): void => {
            this.syncTopBlurProgress();
          })
      }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })
      }

      TopGradientBlurOverlay({
        barHeightVp: this.safeTop + NAV_TITLE_BAR_HEIGHT,
        updater: this.topBlurUpdater
      })
    }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.bg_page'))
  }
}
