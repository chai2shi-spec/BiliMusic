/**
 * 一级页 HdsTabs 壳（从 `pages/Index.phoneShell()` 抽出，2026-12-09）。
 *
 * ══════════ 为什么必须独立成一个组件 ══════════
 * HDS 的 `.barFloatingStyle(...)` 是**自定义属性 setter**，ArkUI 无法对它做值比较，
 * 宿主组件每 build 一次就会重跑一次 setter → HDS 重放整条悬浮胶囊（含 miniBar 槽位）
 * → `miniBarBuilder` 被重新调用 → 槽位里的 `PlayBar` **销毁重建**。
 *
 * 实测证据（Mate 80 Pro Max，起播 2 秒内）：
 *   `[Index] barStyle: HIT`（样式对象命中缓存，引用没变）× 7
 *   每一次紧跟一对 `[PlayBar] appear` / `[PlayBar] disappear` —— 即 7 次重建。
 * 样式对象缓存（内容键 HIT）挡不住这条路：**它挡的是「新对象」，挡不住「setter 重跑」**。
 *
 * 因此本组件承担的角色是**渲染隔离层**：Index 把算好的 `floatingStyle` 以 `@Param`
 * 传进来。Index 因播放器状态（队列 / 曲目 / 播放态 / 卡片加载 / 详情页加载…）重渲染时，
 * `@Param` 引用不变 → 本组件**不重渲染** → HdsTabs 的属性链不重跑 → miniBar 槽位不动
 * → PlayBar 全程存活，起播零闪烁。
 *
 * 只有「确实需要 HdsTabs 变」的输入才允许做成 @Param：
 *   · floatingStyle —— 内容键 MISS 时换新对象（队列空↔非空 / 展开态 / 避让区 / 主题色…）
 *   · activePhysical —— 页签切换（选中态配色）
 *   · playerOpen —— 播放页开合时页签图标淡出
 *   · showDiaryTab / showSettingsTab —— 页签显隐
 *   · themePrimary —— 主题换色
 * ⚠️ 新增 @Param 前先问一句：它会在起播 / 加载过程中抖动吗？会的话请走 @Event 回调
 * 或域类订阅，**绝不要**塞成 @Param —— 每抖一次就是一次迷你栏重建。
 *
 * 二级页的 `SubPagePlayBar` 不受此问题影响：它是普通子组件（非 HDS 托管），
 * ArkUI 按位置复用节点，父级重渲染不重建。
 */

import {
  HdsTabs,
  HdsTabsController,
  HdsTabsFloatingStyle
} from '@kit.UIDesignKit';
import { HomePage } from '../pages/HomePage';
import { PlaylistsPage } from '../pages/PlaylistsPage';
import { ListenDiaryPage } from '../pages/ListenDiaryPage';
import { SettingsPage } from '../pages/SettingsPage';

/** 切页动画时长基线（与 HdsTabs 默认一致） */
const TAB_SWITCH_BASE_MS: number = 300;
/** 每多跨一页的增量 */
const TAB_SWITCH_STEP_MS: number = 120;
/** 上限：再远也不再加长，避免长距离切页拖沓 */
const TAB_SWITCH_MAX_MS: number = 540;
/** 屏幕竖向滑动的意图判定阈值（vp） */
const SCREEN_PAN_TRIGGER_VP: number = 12;

@ComponentV2
export struct MainTabsShell {
  /** 由 Index 按「内容键」缓存烘焙的受控样式对象（引用稳定是防闪烁的前提） */
  @Require @Param floatingStyle: HdsTabsFloatingStyle;
  /** HdsTabs 控制器：Index 侧还要用它 applyMiniBarStyle / changeIndex，故由宿主持有 */
  @Require @Param controller: HdsTabsController;
  /**
   * 当前页签的**物理**下标（TabContent 实际顺序）。
   * 拾音 / 设置可隐藏，物理位会前移，所以不能拿逻辑 id 直接比。
   */
  @Param activePhysical: number = 0;
  /** 品牌主色（选中态页签着色） */
  @Param themePrimary: string = '#FB7299';
  /** 播放页展开态：页签图标随之淡出（与播放页放大动画同步） */
  @Param playerOpen: boolean = false;
  /** 首页页签是否可见 */
  @Param showHomeTab: boolean = true;
  /** 拾音页签是否可见 */
  @Param showDiaryTab: boolean = true;
  /** 设置页签是否可见 */
  @Param showSettingsTab: boolean = true;
  /** 精简模式：仅渲染歌单页唯一 TabContent，页签栏由 Index 样式隐藏 */
  @Param liteMode: boolean = false;

  /** 各 TabContent 的物理下标：随首页 / 拾音隐藏按渲染顺序前移 */
  @Computed get physicalPlaylists(): number {
    if (this.liteMode) {
      return 0;
    }
    return this.showHomeTab ? 1 : 0;
  }
  @Computed get physicalDiary(): number {
    return (this.showHomeTab ? 1 : 0) + 1;
  }
  @Computed get physicalSettings(): number {
    return (this.showHomeTab ? 1 : 0) + 1 + (this.showDiaryTab ? 1 : 0);
  }
  /**
   * 页签切换回调（物理下标）：由 Index 换算成逻辑 id 后回写 AppStorage，
   * 再驱动顶栏标题 / 拾音页门控。用 @Event 而不是 @Param 回灌 —— 回灌会让
   * 本组件重渲染，白白重建一次迷你栏。
   */
  @Event onTabChanged: (physical: number) => void = (physical: number): void => {};
  /**
   * 屏幕竖向滑动方向的判定结果：true = 上滑（展开迷你栏），false = 下滑（收起）。
   * 收放门控（自动展开开关 / 队列空否 / 断点）都在 Index 侧判，本组件只报方向。
   */
  @Event onPan: (up: boolean) => void = (up: boolean): void => {};

  /** 切页动画时长（按下即预置，见 presetTabSwitchDuration 注释） */
  @Local tabSwitchDuration: number = TAB_SWITCH_BASE_MS;
  /** 一次手势至多上报一次方向，避免 parallelGesture 连续回调重复触发 */
  @Local screenPanConsumed: boolean = false;

  aboutToAppear(): void {
    // 诊断日志（迷你栏重建排查）：本组件 build 一次 = HdsTabs 属性链重跑一次
    // = miniBar 槽位内容重建一次。起播期间这里**应该只出现一次**（队列空→非空）。
    console.info(`[MainTabs] appear: activePhysical=${this.activePhysical}, playerOpen=${this.playerOpen}`);
  }

  /**
   * 按点击目标预置切页动画时长：跨度 ≤1 → BASE（与默认一致）；
   * 跨度 n → BASE + (n-1)*STEP，封顶 MAX。点当前页签（跨度 0）不切页，
   * 预置 BASE 只是保持基线。快速连点时 activePhysical 尚未回写（onChange 在
   * 动画完成后才触发），距离按旧起点算，误差最多一档时长，可接受。
   * 距离按**物理下标**算：隐藏拾音后 歌单→设置 物理相邻，不放大到 420ms。
   */
  private presetTabSwitchDuration(target: number): void {
    const distance: number = Math.abs(target - this.activePhysical);
    if (distance <= 1) {
      this.tabSwitchDuration = TAB_SWITCH_BASE_MS;
      return;
    }
    this.tabSwitchDuration = Math.min(
      TAB_SWITCH_BASE_MS + (distance - 1) * TAB_SWITCH_STEP_MS,
      TAB_SWITCH_MAX_MS);
  }

  /**
   * 页签内容：SymbolGlyph 图标 + 文字，选中态品牌粉、未选中次要色。
   *
   * ⚠️ 参数**只传静态字面量**（物理下标 / 文案 / 图标资源），选中的判断在 Builder
   * 内部现算。带参 @Builder 是**值传递**，把状态变量当参数传进来时状态变化不会刷新
   * 其内部 UI（典型症状：同一行里一半控件正常、一半失灵）。
   */
  @Builder
  tabItem(physical: number, label: string, icon: Resource) {
    Column({ space: 2 }) {
      SymbolGlyph(icon)
        .fontSize(22)
        .fontColor([this.activePhysical === physical ? this.themePrimary : $r('sys.color.font_secondary')])
      Text(label)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.activePhysical === physical ? this.themePrimary : $r('sys.color.font_secondary'))
    }
    .alignItems(HorizontalAlign.Center)
    .justifyContent(FlexAlign.Center)
    .height('100%')
    // 播放页展开时页签图标淡出：与容器向四周扩大同一条 700ms animateTo
    //（playerOpen 在打开/收起主动画闭包内翻转）—— HdsTabs 底座不销毁，只是图标逐步衰减。
    .opacity(this.playerOpen ? 0 : 1)
    // 按下即预置切页动画时长（修「远距切页过快」）：DOWN 发生在点击识别前一帧以上，
    // 重渲染先把缩放后的 animationDuration 落到 HdsTabs，HDS 处理点击起播时读到的
    // 就是新值。physical 是字面量参数，闭包捕获安全。
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.presetTabSwitchDuration(physical);
      }
    })
  }

  build() {
    HdsTabs({ controller: this.controller }) {
      // 精简模式：只保留歌单页唯一 TabContent（页签胶囊由 Index 样式透明隐藏，
      // 底部迷你栏由 SubPagePlayBar 常驻展开接管）。
      if (this.liteMode) {
        TabContent() {
          PlaylistsPage()
        }.tabBar(this.tabItem(0, '歌单', $r('sys.symbol.list_bullet')))
      } else {
        // 首页 / 拾音 / 设置页签可隐藏（外观设置开关）：条件渲染 TabContent，
        // 物理下标由 Index 的映射层（physicalIndexOf / logicalIndexOf）与下方
        // physical* 计算属性同步换算，activeTab 恒存逻辑 id，页内逻辑零改动。
        if (this.showHomeTab) {
          TabContent() {
            HomePage()
          }.tabBar(this.tabItem(0, '首页', $r('sys.symbol.house')))
        }

        TabContent() {
          PlaylistsPage()
        }.tabBar(this.tabItem(this.physicalPlaylists, '歌单', $r('sys.symbol.list_bullet')))

        if (this.showDiaryTab) {
          TabContent() {
            ListenDiaryPage()
          }.tabBar(this.tabItem(this.physicalDiary, '拾音', $r('sys.symbol.waveform_path_ecg_heart')))
        }

        if (this.showSettingsTab) {
          TabContent() {
            SettingsPage()
          }.tabBar(this.tabItem(this.physicalSettings, '设置', $r('sys.symbol.gearshape')))
        }
      }
    }
    .vertical(false)
    .barPosition(BarPosition.End)
    .barMode(BarMode.Fixed)
    // 切页动画时长按跨度缩放（修「远距切页过快」）：值由 tabItem onTouch(DOWN) 预置
    .animationDuration(this.tabSwitchDuration)
    // 内容延伸到页签栏下方：列表滚动时从悬浮胶囊的材质下透出
    .barOverlap(true)
    // 非受控 index（受控 index 会致「切页签迷你栏闪烁/唱片重置」）：
    // 受控 index（index: this.activeTab）→ 每次切页签 onChange 回写 activeTab →
    // 宿主重渲染 → HdsTabs 收到新 index 属性 → HDS 重排整条悬浮栏（含 miniBar 槽位）
    // → PlayBar 销毁重建。切页完全交给 HDS 内部状态，onChange 只把物理下标报给
    // 宿主回写逻辑 id（驱动页签着色已在 activePhysical 里体现）。
    .onChange((index: number): void => {
      this.onTabChanged(index);
    })
    .barFloatingStyle(this.floatingStyle)
    .width('100%')
    .height('100%')
    // 屏幕滑动收/放（全屏手势）：上滑展开、下滑收起，超过阈值判定一次意图
    // （screenPanConsumed 防连发）。parallelGesture = 与子组件手势**并行响应**：
    // 四个页签页 List 的竖向滚动照常进行，滑动同时触发收放（用户明确选定的取舍 ——
    // 正常浏览列表也会收放，太灵敏调大阈值）。
    // 挂 HdsTabs 而非外层根 Stack：push 出的 NavDestination 不在本子树内，
    // 其滑动手势不会误触迷你栏收放。
    .parallelGesture(PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: SCREEN_PAN_TRIGGER_VP })
      .onActionStart((): void => {
        this.screenPanConsumed = false;
      })
      .onActionUpdate((event: GestureEvent): void => {
        if (this.screenPanConsumed) {
          return;
        }
        if (event.offsetY <= -SCREEN_PAN_TRIGGER_VP) {
          this.screenPanConsumed = true;
          this.onPan(true);
        } else if (event.offsetY >= SCREEN_PAN_TRIGGER_VP) {
          this.screenPanConsumed = true;
          this.onPan(false);
        }
      }))
  }
}
