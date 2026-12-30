/**
 * 应用图标页（2026-10-25 桌面图标切换）：
 * 利用 API 26 的 alternateIcons 备用图标机制（app.json5 声明 + bundleManager
 * 运行时切换），让用户在默认图标与 14 套预设设计（第一组 design/icon 粉底 4 套：
 * 声波柱 / 耳机 / 黑胶 / 音乐小电视；第二组 design/app-icon-v2 彩色底
 * 3 套：电蓝声波柱 / 石板灰音箱 / 靛蓝黑胶；第三组
 * design/app-icon-v3 拟物 5 套：复古 MP3 / 磁带随身听 / 黑胶唱机 / MD 随身听 /
 * 小电视；第四组 design/app-icon-v5 满幅 1 套：粉框 3D 耳机音符；第五组
 * design/app-icon-v6 满幅 1 套：粉底唱片机）之间切换
 * 桌面图标，立即生效、无需发版。
 *
 *   · 数据模型 AppIconOption：key 对应 app.json5 alternateIcons 的 name
 *     （'' = 恢复默认），bg / fg 为预览分层资源；
 *   · 真值源是系统侧（getAlternateIcons 的 enabled 项），不落偏好 —— 杀进程
 *     重进、覆盖升级后回显仍准确；
 *   · API 守卫：setAlternateIcon / getAlternateIcons 均 26.0.0 起步，
 *     deviceInfo.sdkApiVersion < 26 的设备整页降级为不支持提示；
 *   · 错误码：17700308（name 不匹配）/ 17700309（无启用项）/ 17700310（设置
 *     失败）/ 17700311（查询失败），失败路径 toast 带码，方便反馈定位。
 *
 * 顶栏为 HDS 沉浸光感标题栏（HdsNavDestination.titleBar，AppearanceSettingsPage
 * 同款骨架）；平台限制：分身应用不支持备用图标（设置页与桌面分身场景不生效）。
 */

import { bundleManager } from '@kit.AbilityKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import {
  CONTENT_END_OFFSET
} from '../common/Constants';
import { showAppToast } from '../components/AppToast';
import { TwoColumnLayout } from '../common/utils/TwoColumnList';
import { NAV_TITLE_BAR_HEIGHT } from '../utils/NavTitleStyle';
import { NAV_TRANSITION_MS } from '../common/constants/InteractionConstants';
import { InsetCard } from '../components/InsetCardGroup';
import { HdsNavDestination } from '@kit.UIDesignKit';
import { HdsTitleBarStyle } from '../utils/HdsTitleBarStyle';
import { NavTitleRow } from '../components/NavTitleRow';
import { handleSubPageBackPress } from '../utils/SubPageBackPress';
import { BarNarrowShell } from '../components/BarNarrowShell';
import { TopGradientBlurOverlay, TopBlurProgressUpdater } from '../components/TopGradientBlurOverlay';
import { MaterialTokens } from '../common/style/MaterialTokens';
import { LayoutState } from '../common/state/LayoutState';
import { ThemeState } from '../common/state/ThemeState';

/** 图标格预览尺寸（vp）：一行三列的紧凑口径，比列表行 48vp 略大保证辨识度 */
const ICON_CELL_SIZE: number = 56;
/** 图标格圆角（vp）：约 25% 口径，与系统桌面遮罩视觉接近 */
const ICON_CELL_RADIUS: number = 14;

/**
 * 备选图标数据模型：key 为 app.json5 alternateIcons 的 name 字段（'' = 默认，
 * setAlternateIcon 传空串恢复），bg / fg 组成预览分层（与 alt_icon_0X.json 同源）。
 */
class AppIconOption {
  readonly key: string;
  readonly label: string;
  readonly subtitle: string;
  readonly bg: Resource;
  readonly fg: Resource;

  constructor(key: string, label: string, subtitle: string, bg: Resource, fg: Resource) {
    this.key = key;
    this.label = label;
    this.subtitle = subtitle;
    this.bg = bg;
    this.fg = fg;
  }
}

@ComponentV2
export struct AppIconSettingsPage {
  /** 嵌入设置页右栏：不渲染页面壳（标题栏 / 转场 / 安全区） */
  @Param embedded: boolean = false;
  layout: LayoutState = LayoutState.instance();
  theme: ThemeState = ThemeState.instance();
  /** 状态栏高度（vp）：HDS 标题栏 avoidLayoutSafeArea 后栏顶 = safeTop，内容让位量要含它 */
  @Computed
  get safeTop(): number {
    return this.layout.safeTop;
  }
  /** 底部安全区高度（vp）：内容末尾让开手势区 */
  @Computed
  get safeBottom(): number {
    return this.layout.safeBottom;
  }
  /** 当前断点（Index 常驻注册写入）：大屏上内容列收窄居中 */
  @Computed
  get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }
  /** 当前横竖屏（Index 常驻注册写入）：内容列 840 口径取值用 */
  @Computed
  get isLandscape(): boolean {
    return this.layout.isLandscape;
  }
  /** 品牌色（选中态对勾颜色）：EntryAbility 发布、外观页选色重发布 */
  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }
  /** 当前启用的备用图标名（'' = 默认）。先按默认占位，aboutToAppear 查询系统真值回显 */
  @Local selectedName: string = '';
  /** 切换请求进行中（防连点） */
  @Local switching: boolean = false;
  /**
   * API 守卫（非状态、只判定一次）：setAlternateIcon / getAlternateIcons 均
   * 26.0.0 起步，compatibleSdkVersion 6.1.0(23) 设备上两接口不存在 → 整页降级。
   */
  private supported: boolean = deviceInfo.sdkApiVersion >= 26;
  /** 滚动控制器：bindToScrollable 绑给 HDS 标题栏，滚动模糊效果依赖此绑定 */
  private pageScroller: Scroller = new Scroller();

  /** 自绘顶栏渐变模糊层进度更新器（AboutPage 同款命令式驱动，高频回调零重建） */
  private topBlurUpdater: TopBlurProgressUpdater = new TopBlurProgressUpdater();

  private syncTopBlurProgress(): void {
    this.topBlurUpdater.setProgress(
      (this.pageScroller.currentOffset()?.yOffset ?? 0) / MaterialTokens.TITLE_BLUR_END_VP);
  }

  /** 子页转场的横移量（相对页面自身宽度）：转场代理里按 push/pop 方向临时改写 */
  @Local navTransX: string = '0%';

  /**
   * 16 个选项：默认（'' 恢复）+ 15 套预设设计。key 与 AppScope/app.json5
   * alternateIcons 的 name 一一对应；01/02/04 副标题沿用 design/app-icon/README.md
   * 的小尺寸可读性结论（04 黑胶 32px 纹理退化需提示），05/07/08 沿用
   * design/app-icon-v2/README.md 的对比度 / 32px 结论，09–13 沿用
   * design/app-icon-v3/README.md 的使用建议（11 唱臂小尺寸会糊需提示），
   * 15 沿用 design/app-icon-v5/README.md（满幅粉底、四角与背景连续不露白），
   * 16 沿用 design/app-icon-v6/README.md（图案 0 改动只重做四周，满幅粉底
   * 连续不露白，图案外接圆 42% 在 24px 下仍居中完整），
   * 17 沿用 design/app-icon-v7/README.md（用户设计稿只处理边缘，满幅粉底
   * 连续不露白）。
   *（03 音频环 / 06 播放环 2026-10-31 移除，资源文件一并清理。）
   */
  private readonly options: AppIconOption[] = [
    new AppIconOption('', '默认', '原始粉环图标',
      $r('app.media.app_icon_bg'), $r('app.media.app_icon_fg')),
    new AppIconOption('wave_bars', '声波柱', '推荐 · 全尺寸清晰',
      $r('app.media.alt_icon_bg_pink'), $r('app.media.alt_icon_fg_01')),
    new AppIconOption('headphones', '耳机', '识别最快',
      $r('app.media.alt_icon_bg_pink'), $r('app.media.alt_icon_fg_02')),
    new AppIconOption('vinyl', '黑胶', '小尺寸下纹理会简化',
      $r('app.media.alt_icon_bg_deep'), $r('app.media.alt_icon_fg_04')),
    // 2026-10-29 新增（design/app-icon-v4）：满幅不透明整图（bg 层仅占位），
    // 预览与真机圆角均由遮罩裁切；32px 下音符与闪光线条消失属正常降级
    new AppIconOption('music_tv', '音乐小电视', '小电视戴耳机 · 趣味',
      $r('app.media.alt_icon_bg_pink'), $r('app.media.alt_icon_fg_14')),
    new AppIconOption('wave_bars_v2', '声波柱 · 电蓝', '第二组 · 32px 最稳',
      $r('app.media.alt_icon_bg_blue'), $r('app.media.alt_icon_fg_05')),
    new AppIconOption('speaker', '音箱 · 石板灰', '第二组 · 对比度最高',
      $r('app.media.alt_icon_bg_slate'), $r('app.media.alt_icon_fg_07')),
    new AppIconOption('vinyl_v2', '黑胶 · 靛蓝', '第二组 · 小尺寸纹理会简化',
      $r('app.media.alt_icon_bg_indigo'), $r('app.media.alt_icon_fg_08')),
    new AppIconOption('retro_mp3', '复古 MP3', '第三组 · 复古感最强',
      $r('app.media.alt_icon_bg_mint'), $r('app.media.alt_icon_fg_09')),
    new AppIconOption('cassette', '磁带随身听', '第三组 · 磁带怀旧',
      $r('app.media.alt_icon_bg_teal'), $r('app.media.alt_icon_fg_10')),
    new AppIconOption('vinyl_v3', '黑胶唱机', '第三组 · 小尺寸唱臂会简化',
      $r('app.media.alt_icon_bg_cream'), $r('app.media.alt_icon_fg_11')),
    new AppIconOption('md_walkman', 'MD 随身听', '第三组 · 差异化高级感',
      $r('app.media.alt_icon_bg_cocoa'), $r('app.media.alt_icon_fg_12')),
    new AppIconOption('mini_tv', '小电视', '第三组 · B 站识别推荐',
      $r('app.media.alt_icon_bg_ink'), $r('app.media.alt_icon_fg_13')),
    // 2026-10-30 新增（design/app-icon-v5）：满幅不透明整图（bg 层仅占位），
    // 粉色圆角方框 + 3D 耳机音符，四角填粉与背景连续，系统裁形不露白
    new AppIconOption('pink_headphones', '粉框耳机', '第四组 · 3D 质感',
      $r('app.media.alt_icon_bg_pink'), $r('app.media.alt_icon_fg_15')),
    // 2026-10-31 新增（design/app-icon-v6）：满幅不透明整图（bg 层仅占位），
    // 唱片机图案 0 改动只重做四周 —— 圆角外白底与方框光晕填成连续粉底，
    // 系统裁形不露白；24px 下图案仍居中完整
    new AppIconOption('pink_turntable', '粉底唱片机', '第五组 · 满幅粉底',
      $r('app.media.alt_icon_bg_pink'), $r('app.media.alt_icon_fg_16')),
    // 2026-11-17 新增（design/app-icon-v7）：满幅不透明整图（bg 层仅占位），
    // 用户提供的设计稿只处理边缘 —— 黑边距 / 灰描边 / 边界混合带填成连续
    // 粉底，图案内容 0 改动；系统裁形不露白
    new AppIconOption('pink_tv_logo', '粉底电视字标', '第六组 · 满幅粉底',
      $r('app.media.alt_icon_bg_pink'), $r('app.media.alt_icon_fg_17'))
  ];

  /**
   * 网格行下标（2026-10-30 一行三列改版）：16 项按 3 个一行切片，末行 1 项。
   */
  private readonly gridRows: number[][] = [
    [0, 1, 2],
    [3, 4, 5],
    [6, 7, 8],
    [9, 10, 11],
    [12, 13, 14],
    [15]
  ];

  aboutToAppear(): void {
    // 挂载前先存当前偏移对应的进度（updater 未挂载只存值，挂载时 initializeModifier 补上）
    this.syncTopBlurProgress();
    this.refreshEnabledState();
  }

  private toast(message: string, duration: number): void {
    showAppToast(message, duration);
  }

  /**
   * 查询系统侧当前启用态回显选中（真值源）：enabled=true 的项即当前桌面图标；
   * 全否 / 查询失败保持「默认」占位。切换成功后本地直接赋值，不重复查询。
   */
  private refreshEnabledState(): void {
    if (!this.supported) {
      return;
    }
    bundleManager.getAlternateIcons()
      .then((icons: Array<bundleManager.AlternateIconInfo>) => {
        let enabledName: string = '';
        for (let i = 0; i < icons.length; i++) {
          if (icons[i].enabled) {
            enabledName = icons[i].iconName;
            break;
          }
        }
        this.selectedName = enabledName;
      })
      .catch((e: BusinessError) => {
        console.error(`[AppIcon] getAlternateIcons failed: ${e.code} ${e.message}`);
      });
  }

  /**
   * 选择图标：默认走恢复（setAlternateIcon('')），其余传 alternateIcons 的
   * name。同值不重复切换；inflight 守卫防连点；同步 throw 与 Promise reject
   * 双层兜底（17700308/09/10 见文件头注释）。
   */
  private choose(option: AppIconOption): void {
    if (!this.supported || this.switching || option.key === this.selectedName) {
      return;
    }
    this.switching = true;
    try {
      bundleManager.setAlternateIcon(option.key)
        .then(() => {
          this.switching = false;
          this.selectedName = option.key;
          this.toast(`桌面图标已切换：${option.label}`, 1500);
        })
        .catch((e: BusinessError) => {
          this.switching = false;
          this.toast(`切换失败（${e.code}）：${e.message}`, 2000);
        });
    } catch (e) {
      this.switching = false;
      const msg: string = e instanceof Error ? e.message : JSON.stringify(e);
      this.toast(`切换失败：${msg}`, 2000);
    }
  }

  /**
   * 图标格（一行三列网格的单元格）：56vp 分层预览（bg + fg 叠放、圆角遮罩）
   * + 名称；点击整格调 choose（同值 / unsupported / 切换中被拦）。
   * 选中态三重反馈：主题色外扩描边环（环体不遮图标本体）+ 右下角对勾角标
   * （position/markAnchor 钉角）+ 名称着主题色（原列表行的 Radio 随改版移除）。
   */
  @Builder
  iconCell(option: AppIconOption) {
    Column({ space: 6 }) {
      Stack() {
        Stack() {
          Image(option.bg)
            .width(ICON_CELL_SIZE)
            .height(ICON_CELL_SIZE)
          Image(option.fg)
            .width(ICON_CELL_SIZE)
            .height(ICON_CELL_SIZE)
        }
        .width(ICON_CELL_SIZE)
        .height(ICON_CELL_SIZE)
        .borderRadius(ICON_CELL_RADIUS)
        .clip(true)

        // 选中：主题色描边环（外扩 2vp，中心对齐不遮图标）
        if (this.selectedName === option.key) {
          Column()
            .width(ICON_CELL_SIZE + 4)
            .height(ICON_CELL_SIZE + 4)
            .borderRadius(ICON_CELL_RADIUS + 2)
            .border({ width: 2, color: this.themePrimary })
        }

        // 选中：右下角对勾角标（钉在格子右下角，压图标角上一圈）
        if (this.selectedName === option.key) {
          Column() {
            Text('✓')
              .fontSize(11)
              .fontWeight(FontWeight.Bold)
              .fontColor(Color.White)
          }
          .width(18)
          .height(18)
          .borderRadius(9)
          .backgroundColor(this.themePrimary)
          .justifyContent(FlexAlign.Center)
          .position({ x: '100%', y: '100%' })
          .markAnchor({ x: '100%', y: '100%' })
        }
      }
      .width(ICON_CELL_SIZE + 4)
      .height(ICON_CELL_SIZE + 4)

      Text(option.label)
        .fontSize(12)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .fontColor(this.selectedName === option.key ? this.themePrimary : $r('app.color.text_secondary'))
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
    .padding({ top: 10, bottom: 4 })
    .onClick(() => {
      this.choose(option);
    })
  }

  /** 不支持态整页内容（API < 26）：居中两行文案，不渲染选项。 */
  @Builder
  unsupportedBody() {
    Column({ space: 8 }) {
      Text('当前系统版本不支持更换桌面图标')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
      Text('需 HarmonyOS 26 及以上版本')
        .fontSize(13)
        .fontColor($r('app.color.text_secondary'))
    }
    .width('100%')
    .padding({ top: 96, left: 24, right: 24 })
    .alignItems(HorizontalAlign.Center)
  }

  /**
   * 子页转场（customTransition 代理）：从右滑入 slow(400ms) EaseOut
   * （AppearanceSettingsPage 同款）。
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

  /** 标题栏内容（titleBar 的 stackBuilder 承载）：「应用图标」标题（返回键为 HDS 默认键） */
  @Builder
  appIconBar() {
    NavTitleRow({ title: '应用图标' })
  }

  /** 标题行收窄容器（BarNarrowShell 共用件，平板模式宽度适配） */
  @Builder
  appIconBarNarrow() {
    BarNarrowShell({ bar: (): void => {
      this.appIconBar()
    } })
  }

  build() {
    if (this.embedded) {
      this.contentRoot()
    } else {
      this.pageBody()
    }
  }

  @Builder
  contentRoot() {
      Stack() {
      List({ scroller: this.pageScroller }) {
        // 顶部空白占位条目（官方沉浸口径）：高度 = safeTop + 56（MINI 标题栏），
        // 静止位首个真实条目恰从栏底起排，滚动时从材质下方穿过。
        if (!this.embedded) {
          ListItem() {
            Row()
              .width('100%')
              .height(this.safeTop + NAV_TITLE_BAR_HEIGHT)
          }
        }

        if (!this.supported) {
          ListItem() {
            this.unsupportedBody()
          }
        } else {
          // 说明文案：切换语义 + 分身限制（平台约束，提前告知）
          ListItem() {
            Text('选择桌面图标，切换后立即生效。分身应用不支持更换。')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .padding({ left: 16, right: 16, top: 4, bottom: 8 })
          }

          ListItem() {
            InsetCard() {
              // 一行三列图标网格：行下标切片渲染，格宽 layoutWeight 三等分，
              // 整格点击选择（紧凑改版：不再逐行罗列副标题与单选指示器）
              Column({ space: 12 }) {
                ForEach(this.gridRows, (row: number[]) => {
                  Row() {
                    ForEach(row, (idx: number) => {
                      this.iconCell(this.options[idx])
                    }, (idx: number) => `icon-cell-${idx}`)
                  }
                  .width('100%')
                }, (row: number[]) => `icon-row-${row[0]}`)
              }
              .width('100%')
              .padding({ left: 8, right: 8, top: 6, bottom: 6 })
            }
          }
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.bg_page'))
      // 边界回弹：到顶/到底的反馈动效
      .edgeEffect(EdgeEffect.Spring)
      .cachedCount(10)
      // 底部让位：列表末尾可滚动至手势区上方，不被遮挡
      .contentEndOffset(CONTENT_END_OFFSET + this.safeBottom)
      // 大屏适配：内容列收窄居中（走 TwoColumnLayout.contentMaxWidth）
      .constraintSize({ maxWidth: this.embedded ? 10000 : TwoColumnLayout.contentMaxWidth(this.currentBreakpoint, this.isLandscape) })
      // 自绘渐变模糊层驱动：逐帧更新 + 停止校准终态（渐变软边由 overlay 承担）
      .onDidScroll((xOffset: number, yOffset: number): void => {
        this.syncTopBlurProgress();
      })
      .onScrollStop((): void => {
        this.syncTopBlurProgress();
      })

      // 顶栏渐变模糊层：盖 List 内容之上（z 序低于 HDS titleBar），进度命令式驱动
      if (!this.embedded) {
        TopGradientBlurOverlay({
          barHeightVp: this.safeTop + NAV_TITLE_BAR_HEIGHT,
          updater: this.topBlurUpdater
        })
      }
      }
      .width('100%')
      .height('100%')
  }

  @Builder
  pageBody() {
    HdsNavDestination() {
      this.contentRoot()
    }
    // HDS 沉浸光感标题栏：材质 / 滚动模糊 / 温控统一由 HdsTitleBarStyle 决策
    //（HDS 内置滚动效果关闭：渐变模糊由自绘 TopGradientBlurOverlay 承担，防双重模糊）
    .titleBar({
      avoidLayoutSafeArea: true,
      style: HdsTitleBarStyle.styleOptions(undefined, undefined, false),
      content: {
        // 箭头包裹保证 builder 内 this 指向本组件（裸引用会丢失 this）
        stackBuilder: (): void => {
          this.appIconBarNarrow();
        }
      }
    })
    // 滚动模糊（scrollEffectOpts）依赖 scroller 绑定：把本页滚动容器交给 HDS 联动
    .bindToScrollable([this.pageScroller])
    // 子页转场：横移量由转场代理驱动（translate 是视觉变换，不改布局）
    .translate({ x: this.navTransX })
    .customTransition((op: NavigationOperation, isEnter: boolean): Array<NavDestinationTransition> | undefined => {
      return this.navTransitionDelegate(op, isEnter);
    })
    // 系统返回拦截（与 AppearanceSettingsPage 同款，无 overlay 时走默认 pop）
    .onBackPressed((): boolean => handleSubPageBackPress())
    // 内容避让（官方组件级沉浸口径，AboutPage 同款）；内容层避让由 plain padding 自理
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }
}

/**
 * 懒加载注册表入口（见 service/LazyPageRegistry.ets）：
 * Index 经动态 import 后用 wrapBuilder 调用本 Builder 渲染。
 */
@Builder
export function AppIconSettingsPageBuilder(): void {
  AppIconSettingsPage()
}

/** 懒加载注册表预包装：wrapBuilder 只接受本文件内的直接 @Builder 引用（编译期校验）。 */
export const AppIconSettingsPageWrapped: WrappedBuilder<[]> = wrapBuilder(AppIconSettingsPageBuilder);
