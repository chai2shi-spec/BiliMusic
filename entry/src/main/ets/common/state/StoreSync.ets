import {
  STORE_THEME_COLOR, STORE_THEME_PRIMARY, STORE_THEME_DEEP, STORE_THEME_SURFACE, STORE_THEME_ON,
  STORE_PLAYER_BG_DARK, STORE_PLAYER_IMAGE_COLOR, STORE_IMMERSIVE_MATERIAL_TIER, STORE_UPDATE_INFO,
  STORE_CURRENT_TRACK, STORE_IS_PLAYING, STORE_PROGRESS, STORE_DURATION, STORE_QUEUE,
  STORE_REPEAT_MODE, STORE_SHUFFLE, STORE_LOADING_AUDIO, STORE_APP_FOREGROUND, STORE_SLEEP_TIMER_END,
  STORE_CARD_OPEN_PLAYER_SEQ, STORE_PLAYER_TRANSITIONING, STORE_PLAYER_OPEN, STORE_PLAYER_OVERLAY_MOUNTED,
  STORE_SUB_PAGE_ACTIVE, STORE_PLAYER_CLOSE_REQUEST, STORE_PLAYER_CONTENT_EXIT, STORE_PLAYER_CLOSE_ANIM,
  STORE_PLAYER_COVER_STYLE, STORE_PLAYER_GT_OFF, STORE_PLAYER_SLIDE_OUT, STORE_PLAYER_SLIDE_OFFSET,
  STORE_PLAYER_SLIDE_ALPHA, STORE_PLAYER_SLIDE_CLOSE_REQUEST, STORE_PLAYER_DRAG_ACTIVE, STORE_PLAYER_SLIDE_IN,
  STORE_MINI_BAR_EXPANDED, STORE_MINI_BAR_ANIM_PHASE, STORE_MAIN_MINI_BAR_WIDTH, STORE_BAR_LAYOUT,
  STORE_PROGRESS_STYLE, STORE_MINI_BAR_PROGRESS, STORE_HOT_MATCHING_INDEX, STORE_MINI_BAR_AUTO_EXPAND,
  STORE_SHOW_HOME_TAB, STORE_SHOW_DIARY_TAB, STORE_SHOW_SETTINGS_TAB, STORE_SHOW_HOME_CARDS, STORE_LITE_MODE,
 STORE_PLAYBACK_SPEED_ENABLED,
  STORE_SLEEP_TIMER_ENTRY_ENABLED, STORE_SKIP_INTRO_ENTRY_ENABLED, STORE_UP_SPACE_ENTRY_ENABLED,
  STORE_TRACK_VOLUME_ENTRY_ENABLED, STORE_CHAPTERS_ENTRY_ENABLED, STORE_DESC_ENTRY_ENABLED,
  STORE_LYRIC_CENTERED, STORE_DRAG_LYRIC_SEEK, STORE_TRANSCRIBE_RUNNING, STORE_TRANSCRIBE_PHASE,
  STORE_TRANSCRIBE_PROGRESS, STORE_TRANSCRIBE_TRACK_ID, STORE_TRANSCRIBE_DONE_SEQ, STORE_ASR_ENGINE_ID,
  STORE_ASR_MODEL_PROGRESS, STORE_FONT_SCALE, STORE_OPEN_IN_BILI_ENABLED, STORE_OPEN_IN_PILINK_ENABLED, STORE_PLAYBACK_SPEED,
  STORE_FUNC_ITEM_ORDER, STORE_FLOAT_LYRIC_ENABLED, STORE_FLOAT_LYRIC_LOCKED, STORE_FLOAT_LYRIC_ENTRY_ENABLED,
  STORE_VIDEO_CHAPTERS, STORE_CURRENT_CHAPTER_INDEX, STORE_CHAPTERS_TRACK_ID, STORE_AUDIO_MIX_ENABLED,
  STORE_USB_DAC_ENABLED, STORE_USB_DAC_SUPPORTED, STORE_USB_DAC_INFO, STORE_USB_DAC_ROUTED,
  STORE_USB_DAC_ACTIVE, STORE_USB_DAC_REV, STORE_FOLD_EXPANDED, STORE_DEVICE_FOLDABLE,
  STORE_DOWNLOAD_TASKS, STORE_DOWNLOAD_PAUSED, STORE_DL_BAR_SELECTING, STORE_DL_BAR_HAS_TASKS,
  STORE_DL_BAR_ALL_SELECTED, STORE_DL_BAR_QUEUE_ACTIVE, STORE_DL_BAR_QUEUE_PAUSED,
  STORE_DL_BAR_SELECTED_COUNT, STORE_DL_BAR_CAN_RETRY, STORE_PL_BAR_SELECTING, STORE_PL_BAR_CAN_SELECT,
  STORE_PL_BAR_ALL_SELECTED, STORE_PL_BAR_SUBTITLE, STORE_PL_BAR_SHELF, STORE_PL_BAR_SELECTED_COUNT, STORE_PL_EXIT_SELECT_REQUEST,
  STORE_PL_BAR_SHELF_TAKEN, STORE_PL_SHELF_EXIT_REQUEST,
  STORE_SELECT_ICONS_HINT_SHOWN, STORE_SEARCH_KEYWORD, STORE_SEARCH_TAB, STORE_HOME_SEARCH_ENTRY_ACTIVE,
  STORE_HOME_CHIPS_ACTIVE, STORE_ACTIVE_TAB, STORE_SETTINGS_SUBTITLE, STORE_TAB_SWITCH_REQUEST,
  STORE_TAB_SWITCH_TARGET, STORE_PICK_PLAYLIST_ADD, STORE_NAV_BAR_BOTTOM, STORE_NAV_INDICATOR_BOTTOM,
  STORE_SAFE_LEFT, STORE_SAFE_RIGHT, STORE_WINDOW_WIDTH_VP, STORE_WINDOW_HEIGHT_VP,
  STORE_TOAST_MSG, STORE_TOAST_HOLD_MS, STORE_TOAST_SEQ, STORE_STARTUP_HINT_MSG, STORE_STARTUP_HINT_SEQ,
  STORE_BT_PERM_REQ_SEQ, STORE_LIBRARY_REV, STORE_LOGIN_REV, STORE_FAV_SYNC_REV, STORE_FEED_FILTER_REV,
  STORE_SESSION_REV, STORE_CLOUD_SYNC_REV, STORE_IMPORT_STATE, STORE_RESTORE_STATE, STORE_NET_RETRY_REV,
  STORE_SAFE_TOP, STORE_SAFE_BOTTOM, MINI_BAR_ANIM_IDLE,
  STORE_ITEM_DISPLAY_STYLE
} from '../Constants';
import { BreakpointConstants } from '../constants/BreakpointConstants';
import { TOAST_HOLD_MS } from '../constants/InteractionConstants';
import {
  Track, RepeatMode, VideoChapter, DownloadTask,
  BAR_LAYOUT_HORIZONTAL, PLAYER_COVER_STYLE_DISC, ITEM_DISPLAY_LIST,
  DEFAULT_FUNC_ITEM_ORDER, IMMERSIVE_TIER_EXQUISITE
} from '../../model/MusicModels';
import { RestoreState, emptyRestoreState } from '../../service/DownloadRestoreManager';
import { ImportState, emptyImportState } from '../../service/PlaylistImporter';
import { SearchStateHolder } from '../../service/SearchStateHolder';
import { UpdateInfo } from '../../service/AppUpdater';
import { ThemeState } from './ThemeState';
import { LayoutState } from './LayoutState';
import { PlayerState } from './PlayerState';
import { PlayerOverlayState } from './PlayerOverlayState';
import { UiSettingsState } from './UiSettingsState';
import { TranscribeState } from './TranscribeState';
import { DownloadsState } from './DownloadsState';
import { PlaylistsBarState } from './PlaylistsBarState';
import { SearchUiState } from './SearchUiState';
import { MainUiState } from './MainUiState';
import { ToastState } from './ToastState';
import { SignalsState } from './SignalsState';

@Component
export struct StoreSync {
  @StorageProp(STORE_THEME_COLOR) @Watch('syncTheme') themeColor: string = '';
  @StorageProp(STORE_THEME_PRIMARY) @Watch('syncTheme') themePrimary: string = '#FB7299';
  @StorageProp(STORE_THEME_DEEP) @Watch('syncTheme') themeDeep: string = '#C2185B';
  @StorageProp(STORE_THEME_SURFACE) @Watch('syncTheme') themeSurface: string = '#FFF1F5';
  @StorageProp(STORE_THEME_ON) @Watch('syncTheme') themeOn: string = '#3D0018';
  @StorageProp(STORE_PLAYER_BG_DARK) @Watch('syncTheme') playerBgDark: boolean = true;
  @StorageProp(STORE_PLAYER_IMAGE_COLOR) @Watch('syncTheme') playerImageColor: string = 'rgba(0, 0, 2, 1)';
  @StorageProp(STORE_IMMERSIVE_MATERIAL_TIER) @Watch('syncTheme') immersiveMaterialTier: string = IMMERSIVE_TIER_EXQUISITE;

  @StorageProp(BreakpointConstants.CURRENT_BREAKPOINT) @Watch('syncLayout') currentBreakpoint: string = BreakpointConstants.BREAKPOINT_SM;
  @StorageProp(BreakpointConstants.IS_LANDSCAPE) @Watch('syncLayout') isLandscape: boolean = false;
  @StorageProp(STORE_SAFE_TOP) @Watch('syncLayout') safeTop: number = 0;
  @StorageProp(STORE_SAFE_BOTTOM) @Watch('syncLayout') safeBottom: number = 0;
  @StorageProp(STORE_SAFE_LEFT) @Watch('syncLayout') safeLeft: number = 0;
  @StorageProp(STORE_SAFE_RIGHT) @Watch('syncLayout') safeRight: number = 0;
  @StorageProp(STORE_NAV_BAR_BOTTOM) @Watch('syncLayout') navBarBottom: number = 0;
  @StorageProp(STORE_NAV_INDICATOR_BOTTOM) @Watch('syncLayout') navIndicatorBottom: number = 0;
  @StorageProp(STORE_WINDOW_WIDTH_VP) @Watch('syncLayout') windowWidthVp: number = 0;
  @StorageProp(STORE_WINDOW_HEIGHT_VP) @Watch('syncLayout') windowHeightVp: number = 0;
  @StorageProp(STORE_FONT_SCALE) @Watch('syncLayout') fontScale: number = 1.0;
  @StorageProp(STORE_FOLD_EXPANDED) @Watch('syncLayout') foldExpanded: boolean = false;
  @StorageProp(STORE_DEVICE_FOLDABLE) @Watch('syncLayout') deviceFoldable: boolean = false;

  @StorageProp(STORE_CURRENT_TRACK) @Watch('syncPlayer') currentTrack: Track | null = null;
  @StorageProp(STORE_IS_PLAYING) @Watch('syncPlayer') isPlaying: boolean = false;
  // ⚠️ 进度独立 watcher：STORE_PROGRESS 播放中 500ms 分桶推送（2Hz）。若挂在
  // syncPlayer 组里，每个进度 tick 都会全字段回写 PlayerState —— @Trace 对同值/
  // 同引用赋值仍通知依赖方（真机实测：迷你栏 2Hz 闪烁的根因链，见 syncPlayer
  // 脏检查注释），Index 会被 @Computed 链拖成 2Hz 整页重渲染，HDS 随之重放
  // miniBar 槽位、PlayBar 销毁重建（跑马灯归零、闪烁）。隔离后 2Hz 只写
  // progress 一个字段，消费方只有进度子组件（PlayBarRingProgress /
  // PlayBarLineProgress，圈死纪律）与播放页，Index 链路零感知。
  @StorageProp(STORE_PROGRESS) @Watch('syncProgress') progress: number = 0;
  @StorageProp(STORE_DURATION) @Watch('syncPlayer') duration: number = 0;
  @StorageProp(STORE_QUEUE) @Watch('syncPlayer') queue: Track[] = [];
  @StorageProp(STORE_REPEAT_MODE) @Watch('syncPlayer') repeatMode: RepeatMode = RepeatMode.NONE;
  @StorageProp(STORE_SHUFFLE) @Watch('syncPlayer') shuffle: boolean = false;
  @StorageProp(STORE_LOADING_AUDIO) @Watch('syncPlayer') loadingAudio: boolean = false;
  @StorageProp(STORE_PLAYBACK_SPEED) @Watch('syncPlayer') playbackSpeed: number = 1.0;
  @StorageProp(STORE_PLAYBACK_SPEED_ENABLED) @Watch('syncPlayer') playbackSpeedEnabled: boolean = false;
  @StorageProp(STORE_SLEEP_TIMER_END) @Watch('syncPlayer') sleepTimerEnd: number = 0;
  @StorageProp(STORE_VIDEO_CHAPTERS) @Watch('syncPlayer') videoChapters: VideoChapter[] = [];
  @StorageProp(STORE_CURRENT_CHAPTER_INDEX) @Watch('syncPlayer') currentChapterIndex: number = -1;
  @StorageProp(STORE_CHAPTERS_TRACK_ID) @Watch('syncPlayer') chaptersTrackId: string = '';
  @StorageProp(STORE_AUDIO_MIX_ENABLED) @Watch('syncPlayer') audioMixEnabled: boolean = false;
  @StorageProp(STORE_USB_DAC_ENABLED) @Watch('syncPlayer') usbDacEnabled: boolean = false;
  @StorageProp(STORE_USB_DAC_SUPPORTED) @Watch('syncPlayer') usbDacSupported: boolean = false;
  @StorageProp(STORE_USB_DAC_INFO) @Watch('syncPlayer') usbDacInfo: string = '';
  @StorageProp(STORE_USB_DAC_ROUTED) @Watch('syncPlayer') usbDacRouted: boolean = false;
  @StorageProp(STORE_USB_DAC_ACTIVE) @Watch('syncPlayer') usbDacActive: boolean = false;
  @StorageProp(STORE_USB_DAC_REV) @Watch('syncPlayer') usbDacRev: number = 0;

  @StorageProp(STORE_PLAYER_OPEN) @Watch('syncPlayerOverlay') playerOpen: boolean = false;
  @StorageProp(STORE_PLAYER_TRANSITIONING) @Watch('syncPlayerOverlay') playerTransitioning: boolean = false;
  @StorageProp(STORE_PLAYER_OVERLAY_MOUNTED) @Watch('syncPlayerOverlay') playerOverlayMounted: boolean = false;
  @StorageProp(STORE_PLAYER_CONTENT_EXIT) @Watch('syncPlayerOverlay') playerContentExit: number = 0;
  @StorageProp(STORE_PLAYER_CLOSE_REQUEST) @Watch('syncPlayerOverlay') playerCloseRequest: number = 0;
  @StorageProp(STORE_PLAYER_CLOSE_ANIM) @Watch('syncPlayerOverlay') playerCloseAnim: string = '';
  @StorageProp(STORE_PLAYER_COVER_STYLE) @Watch('syncPlayerOverlay') playerCoverStyle: string = PLAYER_COVER_STYLE_DISC;
  @StorageProp(STORE_PLAYER_GT_OFF) @Watch('syncPlayerOverlay') playerGeometryOff: boolean = false;
  @StorageProp(STORE_PLAYER_SLIDE_OUT) @Watch('syncPlayerOverlay') playerSlideOutActive: boolean = false;
  @StorageProp(STORE_PLAYER_SLIDE_OFFSET) @Watch('syncPlayerOverlay') playerSlideOffsetY: number = 0;
  @StorageProp(STORE_PLAYER_SLIDE_ALPHA) @Watch('syncPlayerOverlay') playerSlideAlpha: number = 1;
  @StorageProp(STORE_PLAYER_SLIDE_CLOSE_REQUEST) @Watch('syncPlayerOverlay') playerSlideCloseRequest: number = 0;
  @StorageProp(STORE_PLAYER_DRAG_ACTIVE) @Watch('syncPlayerOverlay') playerDragActive: boolean = false;
  @StorageProp(STORE_PLAYER_SLIDE_IN) @Watch('syncPlayerOverlay') playerSlideIn: boolean = false;
  @StorageProp(STORE_CARD_OPEN_PLAYER_SEQ) @Watch('syncPlayerOverlay') cardOpenPlayerSeq: number = 0;
  @StorageProp(STORE_MINI_BAR_EXPANDED) @Watch('syncPlayerOverlay') miniBarExpanded: boolean = false;
  @StorageProp(STORE_MINI_BAR_ANIM_PHASE) @Watch('syncPlayerOverlay') miniBarAnimPhase: number = MINI_BAR_ANIM_IDLE;
  @StorageProp(STORE_MAIN_MINI_BAR_WIDTH) @Watch('syncPlayerOverlay') mainMiniBarWidth: number = 0;
  @StorageProp(STORE_BAR_LAYOUT) @Watch('syncPlayerOverlay') barLayoutMode: string = BAR_LAYOUT_HORIZONTAL;
  @StorageProp(STORE_PROGRESS_STYLE) @Watch('syncPlayerOverlay') progressStyle: string = '';
  @StorageProp(STORE_MINI_BAR_PROGRESS) @Watch('syncPlayerOverlay') miniBarProgressShown: boolean = true;
  @StorageProp(STORE_MINI_BAR_AUTO_EXPAND) @Watch('syncPlayerOverlay') miniBarAutoExpandOn: boolean = true;

  @StorageProp(STORE_SHOW_HOME_TAB) @Watch('syncUiSettings') showHomeTabOn: boolean = true;
  @StorageProp(STORE_SHOW_DIARY_TAB) @Watch('syncUiSettings') showDiaryTabOn: boolean = true;
  @StorageProp(STORE_SHOW_SETTINGS_TAB) @Watch('syncUiSettings') showSettingsTabOn: boolean = true;
  @StorageProp(STORE_SHOW_HOME_CARDS) @Watch('syncUiSettings') showHomeCardsOn: boolean = true;
  @StorageProp(STORE_LITE_MODE) @Watch('syncUiSettings') liteModeOn: boolean = false;
  @StorageProp(STORE_ITEM_DISPLAY_STYLE) @Watch('syncUiSettings') itemDisplayStyle: string = ITEM_DISPLAY_LIST;
  @StorageProp(STORE_OPEN_IN_BILI_ENABLED) @Watch('syncUiSettings') openInBilibiliEnabled: boolean = true;
  @StorageProp(STORE_OPEN_IN_PILINK_ENABLED) @Watch('syncUiSettings') openInPilinkEnabled: boolean = true;
  @StorageProp(STORE_SLEEP_TIMER_ENTRY_ENABLED) @Watch('syncUiSettings') sleepTimerEntryEnabled: boolean = false;
  @StorageProp(STORE_SKIP_INTRO_ENTRY_ENABLED) @Watch('syncUiSettings') skipIntroEntryEnabled: boolean = false;
  @StorageProp(STORE_UP_SPACE_ENTRY_ENABLED) @Watch('syncUiSettings') upSpaceEntryEnabled: boolean = false;
  @StorageProp(STORE_TRACK_VOLUME_ENTRY_ENABLED) @Watch('syncUiSettings') trackVolumeEntryEnabled: boolean = false;
  @StorageProp(STORE_CHAPTERS_ENTRY_ENABLED) @Watch('syncUiSettings') chaptersEntryEnabled: boolean = false;
  @StorageProp(STORE_DESC_ENTRY_ENABLED) @Watch('syncUiSettings') descEntryEnabled: boolean = false;
  @StorageProp(STORE_LYRIC_CENTERED) @Watch('syncUiSettings') lyricCenteredShown: boolean = false;
  @StorageProp(STORE_DRAG_LYRIC_SEEK) @Watch('syncUiSettings') dragLyricSeekOn: boolean = false;
  @StorageProp(STORE_FLOAT_LYRIC_ENABLED) @Watch('syncUiSettings') floatLyricEnabled: boolean = false;
  @StorageProp(STORE_FLOAT_LYRIC_LOCKED) @Watch('syncUiSettings') floatLyricLocked: boolean = false;
  @StorageProp(STORE_FLOAT_LYRIC_ENTRY_ENABLED) @Watch('syncUiSettings') floatLyricEntryEnabled: boolean = true;
  @StorageProp(STORE_FUNC_ITEM_ORDER) @Watch('syncUiSettings') playerFuncItemOrder: string[] = DEFAULT_FUNC_ITEM_ORDER;

  @StorageProp(STORE_TRANSCRIBE_RUNNING) @Watch('syncTranscribe') lyricTranscribeRunning: boolean = false;
  @StorageProp(STORE_TRANSCRIBE_PHASE) @Watch('syncTranscribe') lyricTranscribePhase: string = '';
  @StorageProp(STORE_TRANSCRIBE_PROGRESS) @Watch('syncTranscribe') lyricTranscribeProgress: number = 0;
  @StorageProp(STORE_TRANSCRIBE_TRACK_ID) @Watch('syncTranscribe') lyricTranscribeTrackId: string = '';
  @StorageProp(STORE_TRANSCRIBE_DONE_SEQ) @Watch('syncTranscribe') lyricTranscribeDoneSeq: number = 0;
  @StorageProp(STORE_ASR_ENGINE_ID) @Watch('syncTranscribe') asrEngineId: string = '';
  @StorageProp(STORE_ASR_MODEL_PROGRESS) @Watch('syncTranscribe') asrModelProgress: string = '';

  @StorageProp(STORE_DOWNLOAD_TASKS) @Watch('syncDownloads') downloadTasks: DownloadTask[] = [];
  @StorageProp(STORE_DOWNLOAD_PAUSED) @Watch('syncDownloads') downloadPaused: boolean = false;
  @StorageProp(STORE_DL_BAR_SELECTING) @Watch('syncDownloads') dlBarSelecting: boolean = false;
  @StorageProp(STORE_DL_BAR_HAS_TASKS) @Watch('syncDownloads') dlBarHasTasks: boolean = false;
  @StorageProp(STORE_DL_BAR_ALL_SELECTED) @Watch('syncDownloads') dlBarAllSelected: boolean = false;
  @StorageProp(STORE_DL_BAR_QUEUE_ACTIVE) @Watch('syncDownloads') dlBarQueueActive: boolean = false;
  @StorageProp(STORE_DL_BAR_QUEUE_PAUSED) @Watch('syncDownloads') dlBarQueuePaused: boolean = false;
  @StorageProp(STORE_DL_BAR_SELECTED_COUNT) @Watch('syncDownloads') dlBarSelectedCount: number = 0;
  @StorageProp(STORE_DL_BAR_CAN_RETRY) @Watch('syncDownloads') dlBarCanRetry: boolean = false;
  @StorageProp(STORE_RESTORE_STATE) @Watch('syncDownloads') downloadRestoreState: RestoreState = emptyRestoreState();

  @StorageProp(STORE_PL_BAR_SELECTING) @Watch('syncPlaylistsBar') plBarSelecting: boolean = false;
  @StorageProp(STORE_PL_BAR_CAN_SELECT) @Watch('syncPlaylistsBar') plBarCanSelect: boolean = false;
  @StorageProp(STORE_PL_BAR_ALL_SELECTED) @Watch('syncPlaylistsBar') plBarAllSelected: boolean = false;
  @StorageProp(STORE_PL_BAR_SUBTITLE) @Watch('syncPlaylistsBar') plBarSubtitle: string = '';
  @StorageProp(STORE_PL_BAR_SHELF) @Watch('syncPlaylistsBar') plBarShelf: boolean = true;
  @StorageProp(STORE_PL_BAR_SELECTED_COUNT) @Watch('syncPlaylistsBar') plBarSelectedCount: number = 0;
  @StorageProp(STORE_PL_EXIT_SELECT_REQUEST) @Watch('syncPlaylistsBar') plExitSelectRequest: number = 0;
  @StorageProp(STORE_PL_BAR_SHELF_TAKEN) @Watch('syncPlaylistsBar') plBarShelfTaken: boolean = false;
  @StorageProp(STORE_PL_SHELF_EXIT_REQUEST) @Watch('syncPlaylistsBar') plShelfExitRequest: number = 0;
  @StorageProp(STORE_SELECT_ICONS_HINT_SHOWN) @Watch('syncPlaylistsBar') selectIconsHintShown: boolean = false;
  @StorageProp(STORE_IMPORT_STATE) @Watch('syncPlaylistsBar') playlistImportState: ImportState = emptyImportState();

  @StorageProp(STORE_SEARCH_KEYWORD) @Watch('syncSearch') searchKeyword: string = SearchStateHolder.keyword;
  @StorageProp(STORE_SEARCH_TAB) @Watch('syncSearch') searchTab: string = 'recommend';
  @StorageProp(STORE_HOME_SEARCH_ENTRY_ACTIVE) @Watch('syncSearch') homeSearchEntryActive: boolean = true;
  @StorageProp(STORE_HOME_CHIPS_ACTIVE) @Watch('syncSearch') homeChipsActive: boolean = true;

  @StorageProp(STORE_ACTIVE_TAB) @Watch('syncMain') activeTab: number = 0;
  @StorageProp(STORE_SETTINGS_SUBTITLE) @Watch('syncMain') settingsSubtitle: string = '';
  @StorageProp(STORE_TAB_SWITCH_REQUEST) @Watch('syncMain') tabSwitchRequest: number = 0;
  @StorageProp(STORE_TAB_SWITCH_TARGET) @Watch('syncMain') tabSwitchTarget: number = -1;
  @StorageProp(STORE_SUB_PAGE_ACTIVE) @Watch('syncMain') subPageActive: boolean = false;
  @StorageProp(STORE_APP_FOREGROUND) @Watch('syncMain') appForeground: boolean = true;
  @StorageProp(STORE_PICK_PLAYLIST_ADD) @Watch('syncMain') pickPlaylistAdd: number = 0;
  @StorageProp(STORE_HOT_MATCHING_INDEX) @Watch('syncMain') hotChartMatchingIndex: number = -1;

  @StorageProp(STORE_TOAST_MSG) @Watch('syncToast') toastMsg: string = '';
  @StorageProp(STORE_TOAST_HOLD_MS) @Watch('syncToast') toastHoldMs: number = TOAST_HOLD_MS;
  @StorageProp(STORE_TOAST_SEQ) @Watch('syncToast') toastSeq: number = -1;
  @StorageProp(STORE_STARTUP_HINT_MSG) @Watch('syncToast') startupHintMsg: string = '';
  @StorageProp(STORE_STARTUP_HINT_SEQ) @Watch('syncToast') startupHintSeq: number = 0;
  @StorageProp(STORE_BT_PERM_REQ_SEQ) @Watch('syncToast') btPermReqSeq: number = 0;
  @StorageProp(STORE_UPDATE_INFO) @Watch('syncToast') updateDialogInfo: UpdateInfo | null = null;

  @StorageProp(STORE_LIBRARY_REV) @Watch('syncSignals') libraryRev: number = 0;
  @StorageProp(STORE_LOGIN_REV) @Watch('syncSignals') loginRev: number = 0;
  @StorageProp(STORE_FAV_SYNC_REV) @Watch('syncSignals') favSyncRev: number = 0;
  @StorageProp(STORE_FEED_FILTER_REV) @Watch('syncSignals') feedFilterRev: number = 0;
  @StorageProp(STORE_SESSION_REV) @Watch('syncSignals') sessionRev: number = 0;
  @StorageProp(STORE_CLOUD_SYNC_REV) @Watch('syncSignals') cloudSyncRev: number = 0;
  @StorageProp(STORE_NET_RETRY_REV) @Watch('syncSignals') netRetryRev: number = 0;

  aboutToAppear(): void {
    this.syncTheme();
    this.syncLayout();
    this.syncPlayer();
    // 启动兜底：恢复播放位置可能早于本组件挂载写入 AppStorage（@Watch 不在
    // 初始化时触发），这里补一次进度同步，避免进度条起点显示 0。
    this.syncProgress();
    this.syncPlayerOverlay();
    this.syncUiSettings();
    this.syncTranscribe();
    this.syncDownloads();
    this.syncPlaylistsBar();
    this.syncSearch();
    this.syncMain();
    this.syncToast();
    this.syncSignals();
  }

  syncTheme(): void {
    const s = ThemeState.instance();
    s.themeColor = this.themeColor;
    s.themePrimary = this.themePrimary;
    s.themeDeep = this.themeDeep;
    s.themeSurface = this.themeSurface;
    s.themeOn = this.themeOn;
    s.playerBgDark = this.playerBgDark;
    s.playerImageColor = this.playerImageColor;
    s.immersiveMaterialTier = this.immersiveMaterialTier;
  }

  syncLayout(): void {
    const s = LayoutState.instance();
    s.currentBreakpoint = this.currentBreakpoint;
    s.isLandscape = this.isLandscape;
    s.safeTop = this.safeTop;
    s.safeBottom = this.safeBottom;
    s.safeLeft = this.safeLeft;
    s.safeRight = this.safeRight;
    s.navBarBottom = this.navBarBottom;
    s.navIndicatorBottom = this.navIndicatorBottom;
    s.windowWidthVp = this.windowWidthVp;
    s.windowHeightVp = this.windowHeightVp;
    s.fontScale = this.fontScale;
    s.foldExpanded = this.foldExpanded;
    s.deviceFoldable = this.deviceFoldable;
  }

  syncPlayer(): void {
    const s = PlayerState.instance();
    // ⚠️ 全字段脏检查：@Trace 对**同值/同引用赋值仍会通知**依赖方（真机实锤：
    // 迷你栏 2Hz 闪烁排查 —— progress 2Hz tick 曾驱动本方法无条件回写全部字段，
    // queue/currentTrack 等同引用回写产生无效 notify → Index @Computed 链失效 →
    // 整页 2Hz 重渲染 → HDS 重放 miniBar 槽位 → PlayBar 每 500ms 销毁重建）。
    // 因此只写真正变化的字段；同值跳过，切断无效通知链。
    // 对象字段按引用比较是安全的：所有写入方（MusicPlayer）的更新一律产生新引用
    // （queue 重构均为 slice/spread/filter，track 更新走 mergeTrack 新对象字面量），
    // 不存在原地变异后同引用重发的场景。
    if (s.currentTrack !== this.currentTrack) {
      s.currentTrack = this.currentTrack;
    }
    if (s.isPlaying !== this.isPlaying) {
      s.isPlaying = this.isPlaying;
    }
    if (s.duration !== this.duration) {
      s.duration = this.duration;
    }
    if (s.queue !== this.queue) {
      s.queue = this.queue;
    }
    if (s.repeatMode !== this.repeatMode) {
      s.repeatMode = this.repeatMode;
    }
    if (s.shuffle !== this.shuffle) {
      s.shuffle = this.shuffle;
    }
    if (s.loadingAudio !== this.loadingAudio) {
      s.loadingAudio = this.loadingAudio;
    }
    if (s.playbackSpeed !== this.playbackSpeed) {
      s.playbackSpeed = this.playbackSpeed;
    }
    if (s.playbackSpeedEnabled !== this.playbackSpeedEnabled) {
      s.playbackSpeedEnabled = this.playbackSpeedEnabled;
    }
    if (s.sleepTimerEnd !== this.sleepTimerEnd) {
      s.sleepTimerEnd = this.sleepTimerEnd;
    }
    if (s.videoChapters !== this.videoChapters) {
      s.videoChapters = this.videoChapters;
    }
    if (s.currentChapterIndex !== this.currentChapterIndex) {
      s.currentChapterIndex = this.currentChapterIndex;
    }
    if (s.chaptersTrackId !== this.chaptersTrackId) {
      s.chaptersTrackId = this.chaptersTrackId;
    }
    if (s.audioMixEnabled !== this.audioMixEnabled) {
      s.audioMixEnabled = this.audioMixEnabled;
    }
    if (s.usbDacEnabled !== this.usbDacEnabled) {
      s.usbDacEnabled = this.usbDacEnabled;
    }
    if (s.usbDacSupported !== this.usbDacSupported) {
      s.usbDacSupported = this.usbDacSupported;
    }
    if (s.usbDacInfo !== this.usbDacInfo) {
      s.usbDacInfo = this.usbDacInfo;
    }
    if (s.usbDacRouted !== this.usbDacRouted) {
      s.usbDacRouted = this.usbDacRouted;
    }
    if (s.usbDacActive !== this.usbDacActive) {
      s.usbDacActive = this.usbDacActive;
    }
    if (s.usbDacRev !== this.usbDacRev) {
      s.usbDacRev = this.usbDacRev;
    }
  }

  /**
   * 进度（秒，500ms 分桶）独立同步：播放期唯一的高频（2Hz）写路径。
   * 只写 progress 一个 @Trace 字段；脏检查兜底同桶重复推送（分桶游标已挡，
   * 双保险）。见 STORE_PROGRESS @Watch 处的隔离注释。
   */
  syncProgress(): void {
    const s = PlayerState.instance();
    if (s.progress !== this.progress) {
      s.progress = this.progress;
    }
  }

  syncPlayerOverlay(): void {
    const s = PlayerOverlayState.instance();
    s.playerOpen = this.playerOpen;
    s.playerTransitioning = this.playerTransitioning;
    s.playerOverlayMounted = this.playerOverlayMounted;
    s.playerContentExit = this.playerContentExit;
    s.playerCloseRequest = this.playerCloseRequest;
    s.playerCloseAnim = this.playerCloseAnim;
    s.playerCoverStyle = this.playerCoverStyle;
    s.playerGeometryOff = this.playerGeometryOff;
    s.playerSlideOutActive = this.playerSlideOutActive;
    s.playerSlideOffsetY = this.playerSlideOffsetY;
    s.playerSlideAlpha = this.playerSlideAlpha;
    s.playerSlideCloseRequest = this.playerSlideCloseRequest;
    s.playerDragActive = this.playerDragActive;
    s.playerSlideIn = this.playerSlideIn;
    s.cardOpenPlayerSeq = this.cardOpenPlayerSeq;
    s.miniBarExpanded = this.miniBarExpanded;
    s.miniBarAnimPhase = this.miniBarAnimPhase;
    s.mainMiniBarWidth = this.mainMiniBarWidth;
    s.barLayoutMode = this.barLayoutMode;
    s.progressStyle = this.progressStyle;
    s.miniBarProgressShown = this.miniBarProgressShown;
    s.miniBarAutoExpandOn = this.miniBarAutoExpandOn;
  }

  syncUiSettings(): void {
    const s = UiSettingsState.instance();
    s.showHomeTabOn = this.showHomeTabOn;
    s.showDiaryTabOn = this.showDiaryTabOn;
    s.showSettingsTabOn = this.showSettingsTabOn;
    s.showHomeCardsOn = this.showHomeCardsOn;
    s.liteModeOn = this.liteModeOn;
    s.itemDisplayStyle = this.itemDisplayStyle;
    s.openInBilibiliEnabled = this.openInBilibiliEnabled;
    s.openInPilinkEnabled = this.openInPilinkEnabled;
    s.sleepTimerEntryEnabled = this.sleepTimerEntryEnabled;
    s.skipIntroEntryEnabled = this.skipIntroEntryEnabled;
    s.upSpaceEntryEnabled = this.upSpaceEntryEnabled;
    s.trackVolumeEntryEnabled = this.trackVolumeEntryEnabled;
    s.chaptersEntryEnabled = this.chaptersEntryEnabled;
    s.descEntryEnabled = this.descEntryEnabled;
    s.lyricCenteredShown = this.lyricCenteredShown;
    s.dragLyricSeekOn = this.dragLyricSeekOn;
    s.floatLyricEnabled = this.floatLyricEnabled;
    s.floatLyricLocked = this.floatLyricLocked;
    s.floatLyricEntryEnabled = this.floatLyricEntryEnabled;
    s.playerFuncItemOrder = this.playerFuncItemOrder;
  }

  syncTranscribe(): void {
    const s = TranscribeState.instance();
    s.lyricTranscribeRunning = this.lyricTranscribeRunning;
    s.lyricTranscribePhase = this.lyricTranscribePhase;
    s.lyricTranscribeProgress = this.lyricTranscribeProgress;
    s.lyricTranscribeTrackId = this.lyricTranscribeTrackId;
    s.lyricTranscribeDoneSeq = this.lyricTranscribeDoneSeq;
    s.asrEngineId = this.asrEngineId;
    s.asrModelProgress = this.asrModelProgress;
  }

  syncDownloads(): void {
    const s = DownloadsState.instance();
    s.downloadTasks = this.downloadTasks;
    s.downloadPaused = this.downloadPaused;
    s.dlBarSelecting = this.dlBarSelecting;
    s.dlBarHasTasks = this.dlBarHasTasks;
    s.dlBarAllSelected = this.dlBarAllSelected;
    s.dlBarQueueActive = this.dlBarQueueActive;
    s.dlBarQueuePaused = this.dlBarQueuePaused;
    s.dlBarSelectedCount = this.dlBarSelectedCount;
    s.dlBarCanRetry = this.dlBarCanRetry;
    s.downloadRestoreState = this.downloadRestoreState;
  }

  syncPlaylistsBar(): void {
    const s = PlaylistsBarState.instance();
    s.plBarSelecting = this.plBarSelecting;
    s.plBarCanSelect = this.plBarCanSelect;
    s.plBarAllSelected = this.plBarAllSelected;
    s.plBarSubtitle = this.plBarSubtitle;
    s.plBarShelf = this.plBarShelf;
    s.plBarSelectedCount = this.plBarSelectedCount;
    s.plExitSelectRequest = this.plExitSelectRequest;
    s.plShelfTaken = this.plBarShelfTaken;
    s.plShelfExitRequest = this.plShelfExitRequest;
    s.selectIconsHintShown = this.selectIconsHintShown;
    s.playlistImportState = this.playlistImportState;
  }

  syncSearch(): void {
    const s = SearchUiState.instance();
    s.searchKeyword = this.searchKeyword;
    s.searchTab = this.searchTab;
    s.homeSearchEntryActive = this.homeSearchEntryActive;
    s.homeChipsActive = this.homeChipsActive;
  }

  syncMain(): void {
    const s = MainUiState.instance();
    s.activeTab = this.activeTab;
    s.settingsSubtitle = this.settingsSubtitle;
    s.tabSwitchRequest = this.tabSwitchRequest;
    s.tabSwitchTarget = this.tabSwitchTarget;
    s.subPageActive = this.subPageActive;
    s.appForeground = this.appForeground;
    s.pickPlaylistAdd = this.pickPlaylistAdd;
    s.hotChartMatchingIndex = this.hotChartMatchingIndex;
  }

  syncToast(): void {
    const s = ToastState.instance();
    s.toastMsg = this.toastMsg;
    s.toastHoldMs = this.toastHoldMs;
    s.toastSeq = this.toastSeq;
    s.startupHintMsg = this.startupHintMsg;
    s.startupHintSeq = this.startupHintSeq;
    s.btPermReqSeq = this.btPermReqSeq;
    s.updateDialogInfo = this.updateDialogInfo;
  }

  syncSignals(): void {
    const s = SignalsState.instance();
    s.libraryRev = this.libraryRev;
    s.loginRev = this.loginRev;
    s.favSyncRev = this.favSyncRev;
    s.feedFilterRev = this.feedFilterRev;
    s.sessionRev = this.sessionRev;
    s.cloudSyncRev = this.cloudSyncRev;
    s.netRetryRev = this.netRetryRev;
  }

  build() {
    Column() {
    }
    .width(0)
    .height(0)
  }
}
