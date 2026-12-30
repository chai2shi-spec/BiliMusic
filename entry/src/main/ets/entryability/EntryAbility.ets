/**
 * 应用入口（Stage 模型）。负责初始化全局依赖、申请必要权限、加载首页。
 */

import {
  UIAbility,
  Configuration,
  ConfigurationConstant,
  Want,
  AbilityConstant,
  bundleManager
} from '@kit.AbilityKit';
import { rpc } from '@kit.IPCKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import window from '@ohos.window';
import display from '@ohos.display';
import hiAppEvent from '@ohos.hiviewdfx.hiAppEvent';
import { BusinessError } from '@ohos.base';
import { AppContainer } from '../service/AppContainer';
import { AppPreferences } from '../preferences/AppPreferences';
import { AppSettings, Track } from '../model/MusicModels';
import { publishThemeColors, isAppDark } from '../common/ThemeColors';
import { MusicPlayer } from '../player/MusicPlayer';
import { flushPendingLibraryPersist } from '../service/LibraryStore';
import { initLogStore, flushLogStoreNow } from '../service/PlaybackLogStore';
import { initPlaySessionStore, flushPlaySessionsNow } from '../service/PlaySessionStore';
import { onCloudSyncForeground, onCloudSyncBackground } from '../service/CloudSyncManager';
import { initVideoTagStore, flushVideoTagsNow } from '../service/VideoTagStore';
import { FormFactorHolder } from '../service/FormFactorHolder';
import { initHomeFeedCache } from '../service/HomeFeedCacheStore';
import { CallMethod, CollectAction, PlayActionType, RouterType } from '../widget/model/CardFormConstant';
import { isBiliLinkUri, playBiliLink } from '../service/BiliDeepLink';
import { STORE_CURRENT_TRACK, STORE_IS_PLAYING, STORE_SAFE_TOP, STORE_SAFE_BOTTOM, STORE_NAV_BAR_BOTTOM, STORE_NAV_INDICATOR_BOTTOM, STORE_SAFE_LEFT, STORE_SAFE_RIGHT, STORE_WINDOW_WIDTH_VP, STORE_WINDOW_HEIGHT_VP, STORE_BAR_LAYOUT, STORE_PROGRESS_STYLE, STORE_PLAYER_CLOSE_ANIM, STORE_PLAYER_COVER_STYLE, STORE_ITEM_DISPLAY_STYLE, STORE_MINI_BAR_PROGRESS, STORE_MINI_BAR_AUTO_EXPAND, STORE_SHOW_HOME_TAB, STORE_SHOW_DIARY_TAB, STORE_SHOW_SETTINGS_TAB, STORE_SHOW_HOME_CARDS, STORE_LITE_MODE, STORE_PLAYBACK_SPEED_ENABLED, STORE_PLAYBACK_SPEED, STORE_APP_FOREGROUND, STORE_AUDIO_MIX_ENABLED, STORE_OPEN_IN_BILI_ENABLED, STORE_OPEN_IN_PILINK_ENABLED, STORE_SLEEP_TIMER_ENTRY_ENABLED, STORE_SKIP_INTRO_ENTRY_ENABLED, STORE_UP_SPACE_ENTRY_ENABLED, STORE_TRACK_VOLUME_ENTRY_ENABLED, STORE_CHAPTERS_ENTRY_ENABLED, STORE_DESC_ENTRY_ENABLED, STORE_LYRIC_CENTERED, STORE_DRAG_LYRIC_SEEK, STORE_IMMERSIVE_MATERIAL_TIER, STORE_FONT_SCALE, STORE_CARD_OPEN_PLAYER_SEQ, STORE_FUNC_ITEM_ORDER, STORE_FLOAT_LYRIC_ENABLED, STORE_FLOAT_LYRIC_LOCKED, STORE_FLOAT_LYRIC_ENTRY_ENABLED } from '../common/Constants';

/**
 * 空 Parcelable：CalleeCallback 签名要求回调返回 rpc.Parcelable ——
 * 桌面卡片 call 通道无回传数据需求，返回空实现即可（官方 Call 样例同款做法）。
 */
class EmptyParcelable implements rpc.Parcelable {
  marshalling(dataOut: rpc.MessageSequence): boolean {
    return true;
  }

  unmarshalling(dataIn: rpc.MessageSequence): boolean {
    return true;
  }
}

/** 是否 PC / 2in1：deviceType 静态只读，进程生命周期内不变（TwoColumnList 同款写法） */
const IS_2IN1_DEVICE: boolean = deviceInfo.deviceType === '2in1';

export default class EntryAbility extends UIAbility {
  /**
   * 桌面卡片播控指令（call 拉起，后台可执行不弹界面）。
   * 冷启动时初始化链可能尚未跑完 —— await initRest（幂等 Promise）兜底，
   * 与 onWindowStageCreate 的 fire-and-forget 调用共享同一条链不双跑。
   */
  private playByActionCall = (data: rpc.MessageSequence): rpc.Parcelable => {
    try {
      const params: Record<string, string> = JSON.parse(data.readString()) as Record<string, string>;
      const action: string = `${params.playActionType ?? ''}`;
      console.info(`[EntryAbility] playByActionCall action=${action}`);
      AppContainer.initRest(this.context)
        .then((): void => {
          const player: MusicPlayer = MusicPlayer.getInstance();
          if (action === PlayActionType.PLAY) {
            player.play();
          } else if (action === PlayActionType.PAUSE) {
            player.pause();
          } else if (action === PlayActionType.PREVIOUS) {
            player.prev();
          } else if (action === PlayActionType.NEXT) {
            player.next();
          }
        })
        .catch((e: Error): void => {
          console.error(`[EntryAbility] playByActionCall initRest failed: ${e.message}`);
        });
    } catch (e) {
      console.error(`[EntryAbility] playByActionCall failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    }
    return new EmptyParcelable();
  };

  /**
   * 桌面卡片收藏指令（call 拉起）。
   * 防倒挂：卡片快照可能滞后（切歌瞬间点击）—— 请求值与当前曲目 isLiked
   * 现值不一致才 toggleLike；songId 对不上当前曲目（卡片已过期）直接忽略。
   */
  private collectActionCall = (data: rpc.MessageSequence): rpc.Parcelable => {
    try {
      const params: Record<string, string> = JSON.parse(data.readString()) as Record<string, string>;
      const action: string = `${params.collectActionType ?? ''}`;
      const songId: string = `${params.songId ?? ''}`;
      console.info(`[EntryAbility] collectActionCall action=${action} songId=${songId}`);
      AppContainer.initRest(this.context)
        .then((): void => {
          const track: Track | undefined = AppStorage.get<Track>(STORE_CURRENT_TRACK);
          if (track === undefined || track.id !== songId) {
            console.info('[EntryAbility] collectActionCall ignored: stale card snapshot');
            return;
          }
          const wantCollected: boolean = action === CollectAction.COLLECTED;
          if (wantCollected !== track.isLiked) {
            MusicPlayer.getInstance().toggleLike(track);
          }
        })
        .catch((e: Error): void => {
          console.error(`[EntryAbility] collectActionCall initRest failed: ${e.message}`);
        });
    } catch (e) {
      console.error(`[EntryAbility] collectActionCall failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    }
    return new EmptyParcelable();
  };

  /**
   * 锁屏卡片定时停止开关指令（call 拉起）：定时活跃 → 取消；未开启 → 按固定
   * 默认档位（30 分钟）开启。toggleSleepTimer 内部读
   * AppStorage 快照判态，冷启动时初始化链可能尚未跑完 —— await initRest
   * （幂等 Promise）兜底，与 playByActionCall 同款。
   */
  private toggleSleepTimerCall = (data: rpc.MessageSequence): rpc.Parcelable => {
    try {
      const params: Record<string, string> = JSON.parse(data.readString()) as Record<string, string>;
      console.info(`[EntryAbility] toggleSleepTimerCall formId=${params.formId ?? ''}`);
      AppContainer.initRest(this.context)
        .then((): void => {
          MusicPlayer.getInstance().toggleSleepTimer();
        })
        .catch((e: Error): void => {
          console.error(`[EntryAbility] toggleSleepTimerCall initRest failed: ${e.message}`);
        });
    } catch (e) {
      console.error(`[EntryAbility] toggleSleepTimerCall failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    }
    return new EmptyParcelable();
  };

  /**
   * 卡片路由 want 解析（onCreate / onNewWant 共用）：
   * 卡片根节点 / FormLink 的 router 请求 → seq++ 发布，
   * Index 侧 @StorageProp + @Watch + aboutToAppear 补刀消费后展开播放页。
   */
  private handleCardRouter(want: Want): void {
    try {
      const raw: Object | undefined = want.parameters !== undefined ? want.parameters['params'] : undefined;
      if (typeof raw !== 'string' || raw.length === 0) {
        return;
      }
      const params: Record<string, string> = JSON.parse(raw) as Record<string, string>;
      const type: string = `${params.type ?? ''}`;
      console.info(`[EntryAbility] handleCardRouter type=${type}`);
      if (type === RouterType.PLAYER || type === RouterType.LYRICS) {
        const seq: number = (AppStorage.get<number>(STORE_CARD_OPEN_PLAYER_SEQ) ?? 0) + 1;
        AppStorage.setOrCreate(STORE_CARD_OPEN_PLAYER_SEQ, seq);
      }
    } catch (e) {
      console.error(`[EntryAbility] handleCardRouter failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    }
  }

  /**
   * B 站链接深链处理（onCreate / onNewWant 共用）：
   * 浏览器 / 分享面板打开 bilibili.com / b23.tv 链接（module.json5 的
   * browsable skills 匹配）→ 解析 want.uri → 音频区 / 视频稿件直接播放。
   * 播放前必须 await initRest（幂等 Promise）—— 冷启动深链到达 onCreate 时
   * MusicPlayer 尚未 init（与 playByActionCall 同款时序兜底）。
   */
  private handleDeepLink(want: Want): void {
    try {
      const uri: string = want.uri ?? '';
      if (!isBiliLinkUri(uri)) {
        return;
      }
      console.info(`[EntryAbility] deep link: ${uri}`);
      AppContainer.initRest(this.context)
        .then((): Promise<void> => playBiliLink(uri))
        .catch((e: Error): void => {
          console.error(`[EntryAbility] deep link failed: ${e.message}`);
        });
    } catch (e) {
      console.error(`[EntryAbility] handleDeepLink failed: ${e instanceof Error ? e.message : JSON.stringify(e)}`);
    }
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 应用日志存储初始化：读回上次运行的历史日志 + 安装 console.error 全局
    // 收割（所有模块的 catch 错误自动入档，跨重启保留）。必须最先执行 ——
    // 之后任何初始化链的错误才进入收割口径。
    initLogStore(this.context);
    // 播放会话日志（听歌日记数据底座）：建目录 + 清理保留期外旧分片。
    // 必须在 MusicPlayer 首次播放前完成（未 init 时 appendSession 静默丢弃）。
    initPlaySessionStore(this.context);
    // 视频标签缓存（听歌日记「周期标签」数据底座）：只记录缓存文件路径，
    // 懒加载（首次取标签才读盘），未 init 时 getTags 退化为只拉不存。
    initVideoTagStore(this.context);
    // 卡片路由：冷启动直达播放页（Index aboutToAppear 补刀消费 seq）
    this.handleCardRouter(want);
    // B 站链接深链（冷启动）：音频区 / 视频稿件链接直接播放
    this.handleDeepLink(want);
    // 卡片播控 / 收藏 / 锁屏卡片定时开关 call 通道（postCardAction CALL → callee）
    try {
      this.callee.on(CallMethod.PLAY_BY_ACTION, this.playByActionCall);
      this.callee.on(CallMethod.COLLECT_ACTION, this.collectActionCall);
      this.callee.on(CallMethod.TOGGLE_SLEEP_TIMER, this.toggleSleepTimerCall);
    } catch (e) {
      console.error(`[EntryAbility] callee register failed: ${JSON.stringify(e)}`);
    }
    // 应用跟随系统颜色模式：页面用色全部走 $r('app.color.*') 语义 token，
    // 深色值在 resources/dark/element/color.json 中覆盖（未覆盖的品牌色 /
    // 播放页白色系自动回落 base）；$r('sys.color.*') 系统资源本身随系统深浅
    // 切换，无需代码干预。
    this.registerAppFreezeWatcher();
    // 折叠态适配层：App 生命周期常驻的折叠开合唯一真源，
    // 必须在首帧前 init —— Index 的壳选择（折叠屏展开一律手机壳）与播放页
    // 分栏都读 STORE_FOLD_EXPANDED，晚了会先渲染错壳再跳变。display API
    // 不依赖窗口，onCreate 即可调用。失败内部兜底为「非折叠」。
    FormFactorHolder.init();
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 应用已在运行时卡片 router 再入（热启动直达播放页）
    this.handleCardRouter(want);
    // B 站链接深链（热启动）：音频区 / 视频稿件链接直接播放
    this.handleDeepLink(want);
  }

  /**
   * 订阅系统 APP_FREEZE 事件。
   *
   * 送审真机上冻结事件可能没有可拉取的 faultlog，只能靠应用侧 watcher 兜底 ——
   * 冻结真正发生时把事件参数打进 error 日志，复测 / 回归时用 hdc 日志即可
   * 反推卡顿点（主线程当时卡在哪个调用栈）。注册失败不影响应用运行。
   */
  private registerAppFreezeWatcher(): void {
    try {
      const filter: hiAppEvent.AppEventFilter = {
        domain: hiAppEvent.domain.OS,
        names: [hiAppEvent.event.APP_FREEZE]
      };
      const watcher: hiAppEvent.Watcher = {
        name: 'appFreezeWatcher',
        appEventFilters: [filter],
        onReceive: (domain: string, appEventGroups: Array<hiAppEvent.AppEventGroup>): void => {
          console.error(`[AppFreeze] domain=${domain} events=${JSON.stringify(appEventGroups)}`);
        }
      };
      hiAppEvent.addWatcher(watcher);
    } catch (e) {
      console.error(`register appFreezeWatcher failed: ${JSON.stringify(e)}`);
    }
  }

  onDestroy(): void {
    try {
      this.callee.off(CallMethod.PLAY_BY_ACTION);
      this.callee.off(CallMethod.COLLECT_ACTION);
      this.callee.off(CallMethod.TOGGLE_SLEEP_TIMER);
    } catch (e) {
      console.error(`[EntryAbility] callee unregister failed: ${JSON.stringify(e)}`);
    }
    MusicPlayer.getInstance().release();
    // 会话日志同款冲刷：接管写链尾，进程退出前事件循环把在途追加跑完
    flushPlaySessionsNow();
  }

  /**
   * 前后台标志发布：PlayBar/CoverDisc/PlayButton 动画门控与 MusicPlayer 落盘节流
   * （5s/30s）的依据。启动时系统也会回调本钩子，
   * 组件 @StorageProp 默认 true 与之双保险；标志缺失一律按前台处理。
   */
  onForeground(): void {
    AppStorage.setOrCreate(STORE_APP_FOREGROUND, true);
    // 云空间同步：距上轮 >5min 补一轮（内部自判间隔，未初始化时 no-op）
    onCloudSyncForeground();
    // 「与其他应用同时播放」前台重对账（对账点 B）：后台期间系统可能已把音频
    // 会话停用（暂停时长时任务已停，超时必停）。正在播且开关开时 fire-and-forget
    // 补一次 —— setAudioMixEnabled 内部有 catch，不会抛，也不阻塞回前台。
    const playing: boolean = (AppStorage.get(STORE_IS_PLAYING) as boolean) ?? false;
    const mix: boolean = AppStorage.get<boolean>(STORE_AUDIO_MIX_ENABLED) ?? false;
    if (playing && mix) {
      MusicPlayer.getInstance().setAudioMixEnabled(true);
    }
    // 桌面歌词（AVSession 系统歌词组件）无需在这里恢复：组件随 AVSession
    // 存活，会话在 MusicPlayer.init 创建后由 restoreDesktopLyric 按落盘值
    // enable + visible；本方法不再承担悬浮窗重建职责。
  }

  /**
   * 应用退后台时立即把播放快照 + 最近播放进度强制落盘。
   *
   * 为什么必须有这个钩子：播放中的进度落盘走 timeUpdate 的 5s 粗节流，
   * 「正在播放 → 直接划卡杀进程」会丢最后一拍；且 onDestroy 在划卡时
   * **不保证被调**（进程可能直接被杀），onBackground 是最后一个可靠时机。
   * persistPlaybackSnapshotNow 内部 fire-and-forget，偶发失败只记日志不阻塞退后台；
   * 最近播放进度（条目的「上次听到」位置）不走 savePlayerStateNow 里的 10s 节流，
   * 而是 force 立写 —— 否则距上次节流写不足 10s 划走，最后一拍照样丢。
   */
  onBackground(): void {
    // 退后台：动画门控关闭（animator/呼吸链冻结，回前台续转）
    AppStorage.setOrCreate(STORE_APP_FOREGROUND, false);
    // 云空间同步：有未写回的本地变更时补一轮写回（划卡杀进程前最后一个可靠时机）
    onCloudSyncBackground();
    try {
      // 歌单落盘走去抖异步（见 LibraryStore 的 PERSIST_DEBOUNCE_MS），
      // 去抖窗口内划卡杀进程会丢最后一次写，退后台立刻冲掉待写队列
      // （正在跑的落盘不受影响）。
      flushPendingLibraryPersist();
      // 应用日志同款冲刷：去抖窗口内的错误记录立即落盘。
      flushLogStoreNow();
      // 会话日志同款冲刷（写入本身即时追加，这里只接管链尾防未观察拒绝）。
      flushPlaySessionsNow();
      // 视频标签缓存同款冲刷：去抖窗口内的缓存增量立即落盘。
      flushVideoTagsNow();
      MusicPlayer.getInstance().persistPlaybackSnapshotNow();
    } catch (e) {
      console.error(`save player state on background failed: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 系统配置变化（最常见：系统深浅模式切换）。主题色的衍生色变体
   * （deep / surface 各配浅深两套值）要按新深浅重发布 —— 跟随系统模式下
   * 系统切深色而 App 不重发布的话，封面占位 / 深色徽标会滞留浅色变体；
   * 强制浅 / 深模式下解析结果与系统深浅无关，重发布无害。
   */
  onConfigurationUpdate(newConfig: Configuration): void {
    try {
      const settings: AppSettings = AppPreferences.getSettings();
      const sysDark: boolean =
        newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
      publishThemeColors(settings.themeColor, isAppDark(settings.themeMode, sysDark));
    } catch (e) {
      console.error(`re-publish theme colors on config change failed: ${JSON.stringify(e)}`);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // ① 窗口级全屏布局：把页面的布局范围从「安全区」扩展为「整个窗口」（含状态栏 / 导航栏），
    //    这是「内容能绘制到底部手势条下方」的前提。开启后系统不再帮忙避让，
    //    避让改由 Index 的根容器 / 页签层按避让区高度手动补 padding。
    //    PC / 2in1 跳过：自由窗口内容区本就不含系统栏（标题栏由系统装饰裁掉），
    //    避让区恒为 0；再开全屏布局若被上报装饰高度会造成双重避让（顶部多出空条）。
    if (!IS_2IN1_DEVICE) {
      this.enableFullScreenLayout(windowStage);
    } else {
      console.info('[EntryAbility] 2in1 device: skip fullScreen layout');
      // PC / 2in1 自由窗口：显式声明支持悬浮窗 / 全屏 / 分屏，并尝试从可能的
      // 全屏启动态还原为悬浮窗，保证 PC 端默认以可拖拽缩放的窗口形态运行。
      this.configurePcWindow(windowStage);
    }
    // ② 必须在 loadContent 之前把避让区尺寸写进 AppStorage：首页 build 的首帧就要用它
    //    算「根容器底部让位 / 页签层顶部让位」，晚一拍会看到内容先贴边再弹回来。
    this.publishSafeArea(windowStage);
    // ②.5 首页三源缓存目录：HomePage.aboutToAppear 读缓存前必须就绪。
    //     同步建目录（已存在跳过）；不依赖 Preferences，放在 initPreferences 链之前，
    //     成功 / 失败两条路径都先于 loadIndexPage 执行（消除 initRest 并行竞态）。
    initHomeFeedCache(this.context);
    // ③ 只等 Preferences（首帧必须就位的主题模式 / 主题色 / 底栏布局都只依赖它），
    //    RDB / 下载表 / AVSession 等重初始化与页面加载并行。
    AppPreferences.initPreferences(this.context)
      .then((): void => {
        // 偏好就绪后、首帧加载前恢复持久化的主题模式（浅色 / 深色 / 跟随系统）。
        // setColorMode 是运行时设置不落盘，每次启动都要重放，否则会退回跟随系统；
        // 放在 loadContent 之前是为了首页首帧就用对的颜色模式渲染，避免先深后浅跳变。
        const settings: AppSettings = AppPreferences.getSettings();
        AppPreferences.applyThemeMode(this.context, settings.themeMode);
        // 主题色同批发布（loadContent 前）：组件 @StorageProp 初始值只是占位，
        // 真值必须在首帧 build 前就位，否则先渲染粉再跳变到所选主题色。
        // deep / surface 按当前生效深浅取变体，判定与主题模式三态一致。
        const sysDark: boolean =
          this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
        publishThemeColors(settings.themeColor, isAppDark(settings.themeMode, sysDark));
        // 底部导航布局（设置页可切）：首帧前首发 AppStorage 镜像，
        // Index 的 @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_BAR_LAYOUT, settings.barLayout);
        // 播放页进度条样式（设置页可切）同批首发：ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_PROGRESS_STYLE, settings.progressStyle);
        // 播放页收起动画风格（设置页可切，三档：柔退 / 柔退+手势 / 下滑）同批首发：
        // Index.closePlayer 据此分流收起实现，PlayerPage 据此决定挂不挂下拉手势。
        AppStorage.setOrCreate(STORE_PLAYER_CLOSE_ANIM, settings.closeAnimStyle);
        // 播放页封面风格（设置页可切，两档：唱片/方卡）同批首发：
        // CoverDiscComponent 的封面形态与 SurfaceLayers 的背景分层据此分流，
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_PLAYER_COVER_STYLE, settings.playerCoverStyle);
        // 条目展示（外观设置页可切，两档：长条 / 大封面双列）同批首发：
        // 各列表页的 @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_ITEM_DISPLAY_STYLE, settings.itemDisplayStyle);
        // 迷你栏进度指示开关（设置页可切）同批首发：PlayBar 的 @StorageProp
        // 初值只是占位，真值必须首帧 build 前就位，否则关开关的用户启动时
        // 会先看到进度条再消失。
        AppStorage.setOrCreate(STORE_MINI_BAR_PROGRESS, settings.miniBarProgress);
        // 迷你栏自动展开收起开关同批首发：Index 的 @StorageProp 初值只是占位，
        // 真值必须首帧 build 前就位，否则关掉开关的用户启动后第一下滑动仍会触发收放。
        AppStorage.setOrCreate(STORE_MINI_BAR_AUTO_EXPAND, settings.miniBarAutoExpand);
        // 拾音 / 设置页签显隐开关（外观设置可切）同批首发：Index 的 @StorageProp
        // 初值只是占位，真值必须首帧 build 前就位 —— 否则冷启动会先按 4 个页签
        // 渲染 HdsTabs、镜像到位后再闪变到隐藏后的页签数。
        AppStorage.setOrCreate(STORE_SHOW_HOME_TAB, settings.showHomeTab);
        AppStorage.setOrCreate(STORE_SHOW_DIARY_TAB, settings.showDiaryTab);
        AppStorage.setOrCreate(STORE_SHOW_SETTINGS_TAB, settings.showSettingsTab);
        // 首页快捷卡显隐开关（外观设置可切）同批首发：HomePage 的 @StorageProp
        // 初值只是占位，真值必须首帧 build 前就位 —— 否则关掉开关的用户冷启动
        // 会先看到快捷卡行再闪变消失。
        AppStorage.setOrCreate(STORE_SHOW_HOME_CARDS, settings.showHomeCards);
        // 精简模式开关（外观设置 / 歌单页菜单可切）同批首发：Index 首帧即按
        // 精简布局渲染（隐藏页签、常驻展开迷你栏），避免冷启动闪四页签。
        AppStorage.setOrCreate(STORE_LITE_MODE, settings.liteMode);
        // 倍速播放开关 + 倍速值（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位；倍速值同时是
        // MusicPlayer.init 恢复 playbackSpeed 字段的数据源。
        AppStorage.setOrCreate(STORE_PLAYBACK_SPEED_ENABLED, settings.speedEnabled);
        AppStorage.setOrCreate(STORE_PLAYBACK_SPEED, settings.playbackSpeed);
        // 定时停止入口开关（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_SLEEP_TIMER_ENTRY_ENABLED, settings.sleepTimerEntryEnabled);
        // 跳过开头入口开关（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_SKIP_INTRO_ENTRY_ENABLED, settings.skipIntroEntryEnabled);
        // 「进入 UP 主页」入口开关（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_UP_SPACE_ENTRY_ENABLED, settings.upSpaceEntryEnabled);
        // 「单曲音量」入口开关（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_TRACK_VOLUME_ENTRY_ENABLED, settings.trackVolumeEntryEnabled);
        // 「分段列表」入口开关（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_CHAPTERS_ENTRY_ENABLED, settings.chaptersEntryEnabled);
        // 「视频简介」入口开关（设置页可改）：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_DESC_ENTRY_ENABLED, settings.descEntryEnabled);
        // 桌面歌词（AVSession 系统歌词组件）3 设置项同批首发（总开关 / 锁定 /
        // 播放页入口显隐）：设置页分组与播放页功能行入口的 @StorageProp 初值
        // 只是占位，真值必须首帧 build 前就位。系统组件的实际 enable/visible 由
        // MusicPlayer.init 末尾 restoreDesktopLyric 按落盘值恢复。
        AppStorage.setOrCreate(STORE_FLOAT_LYRIC_ENABLED, settings.floatLyricEnabled);
        AppStorage.setOrCreate(STORE_FLOAT_LYRIC_LOCKED, settings.floatLyricLocked);
        AppStorage.setOrCreate(STORE_FLOAT_LYRIC_ENTRY_ENABLED, settings.floatLyricEntryEnabled);
        // 「与其他应用同时播放」开关同批首发：MusicPlayer 每次 loadAndPlay 前
        // 读它对账 AudioSession（MIX_WITH_OTHERS 激活/停用），首播前必须就位。
        AppStorage.setOrCreate(STORE_AUDIO_MIX_ENABLED, settings.audioMixEnabled);
        // 「在 B 站打开原视频」开关同批首发：播放页 ControlAreaComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位，否则关掉开关的
        // 用户启动时会先看到跳转图标再消失。
        AppStorage.setOrCreate(STORE_OPEN_IN_BILI_ENABLED, settings.openInBilibiliEnabled);
        // 「在 PiLink 打开原视频」开关同批首发（同上）。
        AppStorage.setOrCreate(STORE_OPEN_IN_PILINK_ENABLED, settings.openInPilinkEnabled);
        // 功能行功能项顺序（「自定义功能栏」排序页可改）同批首发：slice 新数组
        // 防止 AppStorage 镜像与 Preferences 内存缓存共享引用（任一侧原地改写
        // 会污染另一侧）；播放页 ControlAreaComponent 的 @StorageProp 初值只是占位，
        // 真值必须首帧 build 前就位。
        AppStorage.setOrCreate(STORE_FUNC_ITEM_ORDER, settings.funcItemOrder.slice());
        // 歌词居中显示开关（长按歌词面板可切）同批首发：LyricsComponent 的
        // @StorageProp 初值只是占位，真值必须首帧 build 前就位，否则开居中的
        // 用户启动时会先看到左对齐再跳成居中。
        AppStorage.setOrCreate(STORE_LYRIC_CENTERED, settings.lyricCentered);
        // 拖动歌词跳进度开关（设置 → 播放 / 长按歌词面板可切）同批首发：
        // LrcViewHost 的 @StorageProp 初值只是占位（默认关），真值必须首帧
        // build 前就位，否则已开启的用户首次拖动会先走「仅浏览」旧分支。
        AppStorage.setOrCreate(STORE_DRAG_LYRIC_SEEK, settings.dragLyricSeek);
        // 沉浸光感材质档位（外观页菜单三档选择）同批首发：MaterialTokens 档位感知
        // 解析 + Index / SubPagePlayBar 的 @StorageProp 订阅同据此键取值。
        AppStorage.setOrCreate(STORE_IMMERSIVE_MATERIAL_TIER, settings.immersiveMaterialTier);
        // 字体大小档位（外观页菜单四档选择）同批首发：镜像供 LyricsComponent
        // 订阅（Canvas 自绘歌词按它手动乘系数）；全局 fp 文字缩放经
        // setFontSizeScale 生效 —— 两者都必须在 loadContent 首帧前就位，
        // 否则放大档用户启动时会先看到标准字号再跳变。
        AppStorage.setOrCreate(STORE_FONT_SCALE, settings.fontScale);
        AppPreferences.applyFontSizeScale(this.context, settings.fontScale);
        // ④ 全量初始化与页面加载并行（fire-and-forget，不阻塞 loadContent）。
        //    时序保障：initRest 只依赖上面已就位的 Preferences，且权限请求已并入其链首。
        AppContainer.initRest(this.context)
          .then((): void => {
            // 启动时自动播放（设置页开关，默认关）：播放器恢复完成后才触发，
            // 无播放快照时 play() 内部静默 no-op，
            // 初始化失败的 catch 分支不经过这里，天然不触发。
            if (settings.autoPlayOnStart) {
              MusicPlayer.getInstance().play();
            }
          })
          .catch((e: Error): void => {
            console.error(`AppContainer initRest failed: ${JSON.stringify(e)}`);
          });
        // ⑤ 立即加载首页（与 initRest 并行）
        this.loadIndexPage(windowStage);
      })
      .catch((e: Error): void => {
        console.error(`initPreferences failed: ${JSON.stringify(e)}`);
        // Preferences 初始化失败也要让应用可进入（页面内读偏好有各自兜底）
        this.loadIndexPage(windowStage);
      });
  }

  /**
   * PC / 2in1 窗口配置：声明主窗支持的窗口模式并还原为自由悬浮窗。
   * 失败只记日志，不影响后续页面加载（沿用系统默认窗口形态）。
   */
  private configurePcWindow(windowStage: window.WindowStage): void {
    try {
      if (canIUse('SystemCapability.Window.SessionManager')) {
        windowStage.setSupportedWindowModes([
          bundleManager.SupportWindowMode.FLOATING,
          bundleManager.SupportWindowMode.FULL_SCREEN,
          bundleManager.SupportWindowMode.SPLIT
        ])
          .then((): void => {
            console.info('[EntryAbility] PC supported window modes set');
          })
          .catch((err: BusinessError): void => {
            console.error(`setSupportedWindowModes failed: ${err.code} ${err.message}`);
          });
      }
    } catch (e) {
      const msg: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`configurePcWindow modes failed: ${msg}`);
    }
    try {
      windowStage.getMainWindow()
        .then((win: window.Window): Promise<void> => {
          return win.recover();
        })
        .then((): void => {
          console.info('[EntryAbility] PC recover floating window done');
        })
        .catch((err: BusinessError): void => {
          console.info(`recover floating window skipped: ${err.code} ${err.message}`);
        });
    } catch (e) {
      const msg: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`configurePcWindow recover failed: ${msg}`);
    }
  }

  /** 加载首页（成功 / Preferences 失败两路共用） */
  private loadIndexPage(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError): void => {
      if (err.code) {
        console.error(`Failed to load content. code: ${err.code}, message: ${err.message}`);
      }
    });
  }

  /**
   * 开启窗口级全屏（沉浸式）布局。
   *
   * setWindowLayoutFullScreen(true) 之后，窗口内容区 = 整块屏幕，
   * **页面的所有组件布局范围从「安全区」扩展为「整个窗口」**（含状态栏与导航栏区域），
   * 随之而来的代价是：系统不再替应用避让系统栏 —— 状态栏会压住顶部内容、
   * 底部手势条 / 三键导航栏会压住底部控件，必须由页面自己按避让区高度补 padding
   * （本项目统一在 pages/Index.ets 的根容器与页签层上补）。
   *
   * 与 expandSafeArea 的区别（官方「沉浸式页面开发实践」方案一 vs 方案二）：
   *   expandSafeArea —— 只把**当前组件**延伸到系统栏，其它组件仍在安全区布局，无需避让；
   *   本方法        —— 把**整个窗口**的布局范围铺满全屏，所有页面都要自己避让。
   * 两者不要混用：本项目走窗口全屏方案，页面里**不再出现 expandSafeArea**。
   */
  private enableFullScreenLayout(windowStage: window.WindowStage): void {
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      win.setWindowLayoutFullScreen(true)
        .then((): void => {
          // 全屏生效后避让区数值才最终稳定，补读一次覆盖掉可能读早了的旧值
          this.writeSafeArea(win);
          console.info('setWindowLayoutFullScreen(true) done');
        })
        .catch((err: BusinessError): void => {
          console.error(`setWindowLayoutFullScreen failed: ${err.code} ${err.message}`);
        });
    } catch (e) {
      const msg: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`enableFullScreenLayout failed: ${msg}`);
    }
  }

  /**
    * 读取系统避让区尺寸并发布到 AppStorage（单位 vp）。
    *
    * 为什么必须自己读：窗口开了全屏布局之后内容不再自动避让，根容器与页签层的留白尺寸
    * 只能从窗口避让区取。
    *   bottom = max(TYPE_SYSTEM.bottomRect,               （三键导航时 = 导航栏高度）
    *                TYPE_NAVIGATION_INDICATOR.bottomRect) （手势导航时 = 指示条区域高度）
    * 取两者较大值，三键 / 手势两种导航模式都能拿到正确高度。
    *
   * 同时**分开**发布两个来源：
   *   STORE_NAV_BAR_BOTTOM       = TYPE_SYSTEM 底部矩形（>0 即三键导航）
   *   STORE_NAV_INDICATOR_BOTTOM = TYPE_NAVIGATION_INDICATOR 底部矩形（手势指示条）
   * 悬浮胶囊按「避让区来源」判导航模式选避让策略，不能按固定高度阈值猜 ——
    * 阔折叠 / 阔直板大屏展开态的高度与手机不同，按阈值猜必错。
    *
    * top（状态栏高度）由页签层消费，用来把 Tabs 内容顶到状态栏下方。
    *
    * 换算用 densityPixels 手算而不用 px2vp()：本文件在 Ability（非 UI 上下文）里执行，
    * px2vp 依赖 UIContext，这里拿不到（页面侧用 UIContext.px2vp，见 Index.ets）。
    *
    * 注意：这里只做**一次同步首发**，avoidAreaChange 监听的注册在 pages/Index.ets
    * （页面侧能拿到 UIContext，且首页是常驻根页面），避免两处重复监听、重复写同一个 key。
    */
  private publishSafeArea(windowStage: window.WindowStage): void {
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      this.writeSafeArea(win);
    } catch (e) {
      const msg: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`publishSafeArea failed: ${msg}`);
    }
  }

  private writeSafeArea(win: window.Window): void {
    try {
      const density: number = display.getDefaultDisplaySync().densityPixels;
      const sys: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      // 挖孔避让区：全屏布局下横屏状态栏不上报侧边条带（TYPE_SYSTEM leftRect=0），
      // 挖孔只在 TYPE_CUTOUT 上报 —— 不合并的话横屏左列文字压进挖孔区
      //（实测见紧凑横屏播放页文字重叠）。取 max：无挖孔设备返回零矩形零影响，
      // 竖屏状态栏恒 ≥ 挖孔也不变。
      const cutout: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      const indicator: window.AvoidArea =
        win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const topVp: number = Math.max(sys.topRect.height, cutout.topRect.height) / density;
      // 水平安全区：横屏下状态栏若以侧边条带上报，避让值在 leftRect / rightRect；
      // 竖屏两值通常为 0，纯增量发布。挖孔条带同侧合并（max）。
      const leftVp: number = Math.max(sys.leftRect.width, cutout.leftRect.width) / density;
      const rightVp: number = Math.max(sys.rightRect.width, cutout.rightRect.width) / density;
      const navBarBottomVp: number = sys.bottomRect.height / density;
      const indicatorBottomVp: number = indicator.bottomRect.height / density;
      const bottomVp: number = Math.max(navBarBottomVp, indicatorBottomVp);
      AppStorage.setOrCreate(STORE_SAFE_TOP, topVp);
      AppStorage.setOrCreate(STORE_SAFE_BOTTOM, bottomVp);
      AppStorage.setOrCreate(STORE_SAFE_LEFT, leftVp);
      AppStorage.setOrCreate(STORE_SAFE_RIGHT, rightVp);
      AppStorage.setOrCreate(STORE_NAV_BAR_BOTTOM, navBarBottomVp);
      AppStorage.setOrCreate(STORE_NAV_INDICATOR_BOTTOM, indicatorBottomVp);
      // 窗口内容区宽度（vp）：悬浮胶囊「居中 sideMargin」公式的输入（见 Constants
      // 的 STORE_WINDOW_WIDTH_VP 注释）。窗口全屏布局 → windowRect 宽 = HdsTabs 宽。
      // 后续折叠开合 / 分屏 / 转屏由 Index 的 HdsTabs.onAreaChange 持续回写。
      const windowWidthVp: number = win.getWindowProperties().windowRect.width / density;
      AppStorage.setOrCreate(STORE_WINDOW_WIDTH_VP, windowWidthVp);
      // 窗口内容区高度（vp）：下滑收起动画的终点距离与手势压暗进度分母，
      // 与宽度同源同批写入（见 Constants 的 STORE_WINDOW_HEIGHT_VP 注释）。
      const windowHeightVp: number = win.getWindowProperties().windowRect.height / density;
      AppStorage.setOrCreate(STORE_WINDOW_HEIGHT_VP, windowHeightVp);
    } catch (e) {
      const msg: string = e instanceof Error ? `${e.name}: ${e.message}` : JSON.stringify(e);
      console.error(`writeSafeArea failed: ${msg}`);
    }
  }
}
