# KEY_MAP — AppStorage 键 → V2 域类字段映射（132 键）

AppStorage 仍是唯一事实源；`StoreSync`（V1 组件，挂载于 `pages/Index.ets` 根 Stack）
经 `@StorageProp @Watch` 把下列全部键镜像到 `@ObservedV2` 域类单例的 `@Trace` 字段，
供 V2 组件直接订阅。字段名 = 键名 camelCase（个别语义化重命名，见「字段」列）。
默认值与既有消费者的 `@StorageProp` 声明逐字一致（V1 `@StorageProp` 会用默认值
创建缺失键，默认值不一致会改变首帧行为，**禁止擅改**）。

## ThemeState（8）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_THEME_COLOR` | `themeColor` | `themeColor` | string | `''` |
| `STORE_THEME_PRIMARY` | `themePrimary` | `themePrimary` | string | `'#FB7299'` |
| `STORE_THEME_DEEP` | `themeDeep` | `themeDeep` | string | `'#C2185B'` |
| `STORE_THEME_SURFACE` | `themeSurface` | `themeSurface` | string | `'#FFF1F5'` |
| `STORE_THEME_ON` | `themeOn` | `themeOn` | string | `'#3D0018'` |
| `STORE_PLAYER_BG_DARK` | `playerBgDark` | `playerBgDark` | boolean | `true` |
| `STORE_PLAYER_IMAGE_COLOR` | `playerImageColor` | `playerImageColor` | string | `'rgba(0, 0, 2, 1)'` |
| `STORE_IMMERSIVE_MATERIAL_TIER` | `immersiveMaterialTier` | `immersiveMaterialTier` | string | `IMMERSIVE_TIER_EXQUISITE`（`'exquisite'`） |

## LayoutState（13）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `BreakpointConstants.CURRENT_BREAKPOINT` | `currentBreakpoint` | `currentBreakpoint` | string | `BREAKPOINT_SM`（`'sm'`） |
| `BreakpointConstants.IS_LANDSCAPE` | `isLandscape` | `isLandscape` | boolean | `false` |
| `STORE_SAFE_TOP` | `safeAreaTop` | `safeTop` | number | `0` |
| `STORE_SAFE_BOTTOM` | `safeAreaBottom` | `safeBottom` | number | `0` |
| `STORE_SAFE_LEFT` | `safeLeftVp` | `safeLeft` | number | `0` |
| `STORE_SAFE_RIGHT` | `safeRightVp` | `safeRight` | number | `0` |
| `STORE_NAV_BAR_BOTTOM` | `navBarBottomVp` | `navBarBottom` | number | `0` |
| `STORE_NAV_INDICATOR_BOTTOM` | `navIndicatorBottomVp` | `navIndicatorBottom` | number | `0` |
| `STORE_WINDOW_WIDTH_VP` | `windowWidthVp` | `windowWidthVp` | number | `0` |
| `STORE_WINDOW_HEIGHT_VP` | `windowHeightVp` | `windowHeightVp` | number | `0` |
| `STORE_FONT_SCALE` | `fontScale` | `fontScale` | number | `1.0` |
| `STORE_FOLD_EXPANDED` | `foldExpanded` | `foldExpanded` | boolean | `false` |
| `STORE_DEVICE_FOLDABLE` | `deviceFoldable` | `deviceFoldable` | boolean | `false` |

## PlayerState（21）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_CURRENT_TRACK` | `currentTrack` | `currentTrack` | Track \| null | `null` |
| `STORE_IS_PLAYING` | `isPlaying` | `isPlaying` | boolean | `false` |
| `STORE_PROGRESS` | `progress` | `progress` | number | `0` |
| `STORE_DURATION` | `duration` | `duration` | number | `0` |
| `STORE_QUEUE` | `queue` | `queue` | Track[] | `[]` |
| `STORE_REPEAT_MODE` | `repeatMode` | `repeatMode` | RepeatMode | `RepeatMode.NONE` |
| `STORE_SHUFFLE` | `isShuffled` | `shuffle` | boolean | `false` |
| `STORE_LOADING_AUDIO` | `loadingAudio` | `loadingAudio` | boolean | `false` |
| `STORE_PLAYBACK_SPEED` | `playbackSpeed` | `playbackSpeed` | number | `1.0` |
| `STORE_PLAYBACK_SPEED_ENABLED` | `playbackSpeedEnabled` | `playbackSpeedEnabled` | boolean | `false` |
| `STORE_SLEEP_TIMER_END` | `sleepTimerEnd` | `sleepTimerEnd` | number | `0` |
| `STORE_VIDEO_CHAPTERS` | `videoChapters` | `videoChapters` | VideoChapter[] | `[]` |
| `STORE_CURRENT_CHAPTER_INDEX` | `currentChapterIndex` | `currentChapterIndex` | number | `-1` |
| `STORE_CHAPTERS_TRACK_ID` | `chaptersTrackId` | `chaptersTrackId` | string | `''` |
| `STORE_AUDIO_MIX_ENABLED` | `audioMixEnabled` | `audioMixEnabled` | boolean | `false` |
| `STORE_USB_DAC_ENABLED` | `usbDacEnabled` | `usbDacEnabled` | boolean | `false` |
| `STORE_USB_DAC_SUPPORTED` | `usbDacSupported` | `usbDacSupported` | boolean | `false` |
| `STORE_USB_DAC_INFO` | `usbDacInfo` | `usbDacInfo` | string | `''` |
| `STORE_USB_DAC_ROUTED` | `usbDacRouted` | `usbDacRouted` | boolean | `false` |
| `STORE_USB_DAC_ACTIVE` | `usbDacActive` | `usbDacActive` | boolean | `false` |
| `STORE_USB_DAC_REV` | `usbDacRev` | `usbDacRev` | number | `0` |

## PlayerOverlayState（22）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_PLAYER_OPEN` | `playerOpen` | `playerOpen` | boolean | `false` |
| `STORE_PLAYER_TRANSITIONING` | `playerTransitioning` | `playerTransitioning` | boolean | `false` |
| `STORE_PLAYER_OVERLAY_MOUNTED` | `playerOverlayMounted` | `playerOverlayMounted` | boolean | `false` |
| `STORE_PLAYER_CONTENT_EXIT` | `playerContentExit` | `playerContentExit` | number | `0` |
| `STORE_PLAYER_CLOSE_REQUEST` | `playerCloseRequest` | `playerCloseRequest` | number | `0` |
| `STORE_PLAYER_CLOSE_ANIM` | `playerCloseAnimStyle` | `playerCloseAnim` | string | `''` |
| `STORE_PLAYER_COVER_STYLE` | `playerCoverStyle` | `playerCoverStyle` | string | `PLAYER_COVER_STYLE_DISC`（`'disc'`） |
| `STORE_PLAYER_GT_OFF` | `playerGeometryOff` | `playerGeometryOff` | boolean | `false` |
| `STORE_PLAYER_SLIDE_OUT` | `playerSlideOutActive` | `playerSlideOutActive` | boolean | `false` |
| `STORE_PLAYER_SLIDE_OFFSET` | `playerSlideOffsetY` | `playerSlideOffsetY` | number | `0` |
| `STORE_PLAYER_SLIDE_ALPHA` | `playerSlideAlpha` | `playerSlideAlpha` | number | `1` |
| `STORE_PLAYER_SLIDE_CLOSE_REQUEST` | `playerSlideCloseRequest` | `playerSlideCloseRequest` | number | `0` |
| `STORE_PLAYER_DRAG_ACTIVE` | `playerDragActive` | `playerDragActive` | boolean | `false` |
| `STORE_PLAYER_SLIDE_IN` | `playerSlideIn` | `playerSlideIn` | boolean | `false` |
| `STORE_CARD_OPEN_PLAYER_SEQ` | `cardOpenPlayerSeq` | `cardOpenPlayerSeq` | number | `0` |
| `STORE_MINI_BAR_EXPANDED` | `miniBarExpanded` | `miniBarExpanded` | boolean | `false` |
| `STORE_MINI_BAR_ANIM_PHASE` | `miniBarAnimPhase` | `miniBarAnimPhase` | number | `MINI_BAR_ANIM_IDLE`（`0`） |
| `STORE_MAIN_MINI_BAR_WIDTH` | `mainMiniBarWidth` | `mainMiniBarWidth` | number | `0` |
| `STORE_BAR_LAYOUT` | `barLayoutMode` | `barLayoutMode` | string | `BAR_LAYOUT_HORIZONTAL`（`'horizontal'`） |
| `STORE_PROGRESS_STYLE` | `playerProgressStyle` | `progressStyle` | string | `''` |
| `STORE_MINI_BAR_PROGRESS` | `miniBarProgressShown` | `miniBarProgressShown` | boolean | `true` |
| `STORE_MINI_BAR_AUTO_EXPAND` | `miniBarAutoExpandOn` | `miniBarAutoExpandOn` | boolean | `true` |

## UiSettingsState（17）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_SHOW_DIARY_TAB` | `showDiaryTabOn` | `showDiaryTabOn` | boolean | `true` |
| `STORE_SHOW_SETTINGS_TAB` | `showSettingsTabOn` | `showSettingsTabOn` | boolean | `true` |
| `STORE_SHOW_HOME_CARDS` | `showHomeCardsOn` | `showHomeCardsOn` | boolean | `true` |
| `STORE_ITEM_DISPLAY_STYLE` | `itemDisplayStyle` | `itemDisplayStyle` | string | `ITEM_DISPLAY_LIST`（`'list'`） |
| `STORE_OPEN_IN_BILI_ENABLED` | `openInBilibiliEnabled` | `openInBilibiliEnabled` | boolean | `true` |
| `STORE_SLEEP_TIMER_ENTRY_ENABLED` | `sleepTimerEntryEnabled` | `sleepTimerEntryEnabled` | boolean | `false` |
| `STORE_SKIP_INTRO_ENTRY_ENABLED` | `skipIntroEntryEnabled` | `skipIntroEntryEnabled` | boolean | `false` |
| `STORE_UP_SPACE_ENTRY_ENABLED` | `upSpaceEntryEnabled` | `upSpaceEntryEnabled` | boolean | `false` |
| `STORE_TRACK_VOLUME_ENTRY_ENABLED` | `trackVolumeEntryEnabled` | `trackVolumeEntryEnabled` | boolean | `false` |
| `STORE_CHAPTERS_ENTRY_ENABLED` | `chaptersEntryEnabled` | `chaptersEntryEnabled` | boolean | `false` |
| `STORE_DESC_ENTRY_ENABLED` | `descEntryEnabled` | `descEntryEnabled` | boolean | `false` |
| `STORE_LYRIC_CENTERED` | `lyricCenteredShown` | `lyricCenteredShown` | boolean | `false` |
| `STORE_DRAG_LYRIC_SEEK` | `dragLyricSeekOn` | `dragLyricSeekOn` | boolean | `false` |
| `STORE_FLOAT_LYRIC_ENABLED` | `floatLyricEnabled` | `floatLyricEnabled` | boolean | `false` |
| `STORE_FLOAT_LYRIC_LOCKED` | `floatLyricLocked` | `floatLyricLocked` | boolean | `false` |
| `STORE_FLOAT_LYRIC_ENTRY_ENABLED` | `floatLyricEntryEnabled` | `floatLyricEntryEnabled` | boolean | `true` |
| `STORE_FUNC_ITEM_ORDER` | `playerFuncItemOrder` | `playerFuncItemOrder` | string[] | `DEFAULT_FUNC_ITEM_ORDER` |

## TranscribeState（7）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_TRANSCRIBE_RUNNING` | `lyricTranscribeRunning` | `lyricTranscribeRunning` | boolean | `false` |
| `STORE_TRANSCRIBE_PHASE` | `lyricTranscribePhase` | `lyricTranscribePhase` | string | `''` |
| `STORE_TRANSCRIBE_PROGRESS` | `lyricTranscribeProgress` | `lyricTranscribeProgress` | number | `0` |
| `STORE_TRANSCRIBE_TRACK_ID` | `lyricTranscribeTrackId` | `lyricTranscribeTrackId` | string | `''` |
| `STORE_TRANSCRIBE_DONE_SEQ` | `lyricTranscribeDoneSeq` | `lyricTranscribeDoneSeq` | number | `0` |
| `STORE_ASR_ENGINE_ID` | `asrEngineId` | `asrEngineId` | string | `''` |
| `STORE_ASR_MODEL_PROGRESS` | `asrModelProgress` | `asrModelProgress` | string | `''` |

## DownloadsState（10）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_DOWNLOAD_TASKS` | `downloadTasks` | `downloadTasks` | DownloadTask[] | `[]` |
| `STORE_DOWNLOAD_PAUSED` | `downloadPaused` | `downloadPaused` | boolean | `false` |
| `STORE_DL_BAR_SELECTING` | `dlBarSelecting` | `dlBarSelecting` | boolean | `false` |
| `STORE_DL_BAR_HAS_TASKS` | `dlBarHasTasks` | `dlBarHasTasks` | boolean | `false` |
| `STORE_DL_BAR_ALL_SELECTED` | `dlBarAllSelected` | `dlBarAllSelected` | boolean | `false` |
| `STORE_DL_BAR_QUEUE_ACTIVE` | `dlBarQueueHasActive` | `dlBarQueueActive` | boolean | `false` |
| `STORE_DL_BAR_QUEUE_PAUSED` | `dlBarQueueHasPaused` | `dlBarQueuePaused` | boolean | `false` |
| `STORE_DL_BAR_SELECTED_COUNT` | `dlBarSelectedCount` | `dlBarSelectedCount` | number | `0` |
| `STORE_DL_BAR_CAN_RETRY` | `dlBarCanRetry` | `dlBarCanRetry` | boolean | `false` |
| `STORE_RESTORE_STATE` | `downloadRestoreState` | `downloadRestoreState` | RestoreState | `emptyRestoreState()` |

## PlaylistsBarState（8）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_PL_BAR_SELECTING` | `plBarSelecting` | `plBarSelecting` | boolean | `false` |
| `STORE_PL_BAR_CAN_SELECT` | `plBarCanSelect` | `plBarCanSelect` | boolean | `false` |
| `STORE_PL_BAR_ALL_SELECTED` | `plBarAllSelected` | `plBarAllSelected` | boolean | `false` |
| `STORE_PL_BAR_SUBTITLE` | `plBarSubtitle` | `plBarSubtitle` | string | `''` |
| `STORE_PL_BAR_SELECTED_COUNT` | `plBarSelectedCount` | `plBarSelectedCount` | number | `0` |
| `STORE_PL_EXIT_SELECT_REQUEST` | `plExitSelectRequest` | `plExitSelectRequest` | number | `0` |
| `STORE_SELECT_ICONS_HINT_SHOWN` | `selectIconsHintShown` | `selectIconsHintShown` | boolean | `false` |
| `STORE_IMPORT_STATE` | `playlistImportState` | `playlistImportState` | ImportState | `emptyImportState()` |

## SearchUiState（4）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_SEARCH_KEYWORD` | `searchKeyword` | `searchKeyword` | string | `SearchStateHolder.keyword` |
| `STORE_SEARCH_TAB` | `searchTab` | `searchTab` | string | `'recommend'` |
| `STORE_HOME_SEARCH_ENTRY_ACTIVE` | `homeSearchEntryActive` | `homeSearchEntryActive` | boolean | `true` |
| `STORE_HOME_CHIPS_ACTIVE` | `homeChipsActive` | `homeChipsActive` | boolean | `true` |

## MainUiState（8）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_ACTIVE_TAB` | `activeTab` | `activeTab` | number | `0` |
| `STORE_SETTINGS_SUBTITLE` | `settingsSubtitle` | `settingsSubtitle` | string | `''` |
| `STORE_TAB_SWITCH_REQUEST` | `tabSwitchRequest` | `tabSwitchRequest` | number | `0` |
| `STORE_TAB_SWITCH_TARGET` | `tabSwitchTarget` | `tabSwitchTarget` | number | `-1` |
| `STORE_SUB_PAGE_ACTIVE` | `subPageActive` | `subPageActive` | boolean | `false` |
| `STORE_APP_FOREGROUND` | `appForeground` | `appForeground` | boolean | `true`（缺失按前台处理） |
| `STORE_PICK_PLAYLIST_ADD` | `pickPlaylistAdd` | `pickPlaylistAdd` | number | `0` |
| `STORE_HOT_MATCHING_INDEX` | `hotChartMatchingIndex` | `hotChartMatchingIndex` | number | `-1` |

## ToastState（7）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_TOAST_MSG` | `toastMsg` | `toastMsg` | string | `''` |
| `STORE_TOAST_HOLD_MS` | `toastHoldMs` | `toastHoldMs` | number | `TOAST_HOLD_MS`（`1200`） |
| `STORE_TOAST_SEQ` | `toastSeq` | `toastSeq` | number | `-1` |
| `STORE_STARTUP_HINT_MSG` | `startupHintMsg` | `startupHintMsg` | string | `''` |
| `STORE_STARTUP_HINT_SEQ` | `startupHintSeq` | `startupHintSeq` | number | `0` |
| `STORE_BT_PERM_REQ_SEQ` | `btPermReqSeq` | `btPermReqSeq` | number | `0` |
| `STORE_UPDATE_INFO` | `updateDialogInfo` | `updateDialogInfo` | UpdateInfo \| null | `null` |

## SignalsState（7）

| 常量 | AppStorage 键 | 字段 | 类型 | 默认值 |
|---|---|---|---|---|
| `STORE_LIBRARY_REV` | `libraryRev` | `libraryRev` | number | `0` |
| `STORE_LOGIN_REV` | `loginRev` | `loginRev` | number | `0` |
| `STORE_FAV_SYNC_REV` | `favSyncRev` | `favSyncRev` | number | `0` |
| `STORE_FEED_FILTER_REV` | `feedFilterRev` | `feedFilterRev` | number | `0` |
| `STORE_SESSION_REV` | `sessionRev` | `sessionRev` | number | `0` |
| `STORE_CLOUD_SYNC_REV` | `cloudSyncRev` | `cloudSyncRev` | number | `0` |
| `STORE_NET_RETRY_REV` | `netRetryRev` | `netRetryRev` | number | `0` |

## V2 组件订阅方式

```
import { ThemeState } from '../common/state/ThemeState';

@ComponentV2
struct Xxx {
  theme: ThemeState = ThemeState.instance();   // 单例引用，@Trace 字段自动生效
}
```

写入方不变：继续 `AppStorage.setOrCreate(KEY, value)`，`StoreSync` 自动镜像到域类。
V2 → 域类直写（绕过 AppStorage）仅限 Phase 5 收尾统一改造，当前阶段禁止。
