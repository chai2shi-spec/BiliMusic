/**
 * 播放页顶栏。
 *
 * 左侧收起按钮：chevron_down，点击发
 * STORE_PLAYER_CLOSE_REQUEST（seq 递增）→ Index.closePlayer 逆向收起镜像
 * （容器缩回、封面回飞、页签图标恢复）。收起按钮在 overlay 深层组件树里，
 * 跨层信号走 AppStorage（与 toast 同款 seq 写法），不走回调穿透。
 *
 * 右侧投播按钮（AVCastPicker）：颜色随沉浸背景明暗切换 —— 暗背景白图标、
 * 亮背景黑图标（STORE_PLAYER_BG_DARK 由 PlayerInfoComponent 取色后写入）。
 */

import { AVCastPicker } from '@kit.AVSessionKit';
import { StyleConstants } from '../../common/constants/StyleConstants';
import { BreakpointType } from '../../common/utils/BreakpointSystem';
import { STORE_PLAYER_CLOSE_REQUEST } from '../../common/Constants';
import { LayoutState } from '../../common/state/LayoutState';
import { ThemeState } from '../../common/state/ThemeState';
import { PlayerState } from '../../common/state/PlayerState';
import { PlayerOverlayState } from '../../common/state/PlayerOverlayState';
import { NavStackHolder } from '../../service/NavStackHolder';
import {
  ENTRANCE_DURATION_MS,
  LAYER_DELAY_TOP,
  LAYER_EXIT_DURATION_MS,
  LAYER_EXIT_DELAY_TOP
} from '../../common/constants/InteractionConstants';

@ComponentV2
export struct TopAreaComponent {
  layout: LayoutState = LayoutState.instance();
  theme: ThemeState = ThemeState.instance();
  player: PlayerState = PlayerState.instance();
  overlayState: PlayerOverlayState = PlayerOverlayState.instance();
  @Computed
  get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }

  @Computed
  get isDark(): boolean {
    return this.theme.playerBgDark;
  }

  /** USB DAC 输出状态（阶段 2）：已路由时显示状态图标，点击收起播放页跳播放设置页 */
  @Computed
  get usbDacRouted(): boolean {
    return this.player.usbDacRouted;
  }

  /** 系统当前是否正把音乐流输出到 USB（无增强路由的机型也可能为 true，真机实测如此） */
  @Computed
  get usbDacActive(): boolean {
    return this.player.usbDacActive;
  }

  @Computed
  get usbDacInfo(): string {
    return this.player.usbDacInfo;
  }

  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }

  /**
   * 播放页展开态：收起（→ false，落在 Index.closePlayer 的主动画闭包内）时
   * 把本层入场状态复位为隐藏 —— 与 onContentExit 复位幂等兜底（那时已是隐藏值，
   * 同值复位不产生属性变化，不会触发动画）。
   */
  @Computed
  get playerOpen(): boolean {
    return this.overlayState.playerOpen;
  }

  /**
   * 收起时内容层柔退信号（seq 递增，写在 Index.closePlayer 的主动画闭包**外**）：
   * 顶栏 120ms EaseIn 柔退淡出（首批退场 LAYER_EXIT_DELAY_TOP=0，与控制区/歌词错峰）。
   */
  @Computed
  get contentExitSeq(): number {
    return this.overlayState.playerContentExit;
  }

  /** 瞬隐闸门：onContentExit 置 true 后，在途的延迟入场闭包不得再把顶栏点亮 */
  private exitRequested: boolean = false;

  /**
   * 分层入场：顶栏在主动画落位后第一批淡入，**只淡入不位移** ——
   * 顶栏上下位移会像「从上面掉下来」，与「从下往上长出来」的整页方向相冲。
   * 必须是 `@Local`：普通成员只在创建时初始化一次，父组件重渲染不会重新赋值。
   */
  @Local enterOpacity: number = 0;

  /** 收起按钮点击 → 发收起请求（seq 递增，Index 消费） */
  private requestClose(): void {
    const seq: number | undefined = AppStorage.get<number>(STORE_PLAYER_CLOSE_REQUEST);
    AppStorage.setOrCreate(STORE_PLAYER_CLOSE_REQUEST, (seq ?? 0) + 1);
  }

  /** DAC 图标点击 → 收起播放页（overlay 须先收起）→ 跳播放设置页，同转写入口范式 */
  private openUsbDacSettings(): void {
    this.requestClose();
    NavStackHolder.push('PlaybackSettings', undefined);
  }

  /** 收起复位：入场状态回隐藏态（幂等兜底，见 playerOpen 注释） */
  @Monitor('playerOpen')
  onPlayerOpenChanged(mon: IMonitor): void {
    if (this.playerOpen) {
      return;
    }
    this.enterOpacity = 0;
  }

  /** 柔退复位：顶栏 120ms EaseIn 淡出（首批，无延迟） + 拦截在途延迟入场 */
  @Monitor('contentExitSeq')
  onContentExit(mon: IMonitor): void {
    this.exitRequested = true;
    this.getUIContext().animateTo(
      {
        duration: LAYER_EXIT_DURATION_MS,
        curve: Curve.EaseIn,
        delay: LAYER_EXIT_DELAY_TOP
      },
      (): void => {
        this.enterOpacity = 0;
      }
    );
  }

  aboutToAppear(): void {
    this.exitRequested = false;
    this.getUIContext().animateTo(
      { duration: ENTRANCE_DURATION_MS, curve: Curve.EaseOut, delay: LAYER_DELAY_TOP },
      (): void => {
        // 竞态闸门：打开后 530ms 内收起时，本延迟闭包仍在途——不拦会把已瞬隐的
        // 顶栏重新点亮（收起飞行途中闪现）。
        if (!this.exitRequested) {
          this.enterOpacity = 1;
        }
      }
    );
  }

  build() {
    Row() {
      // 收起按钮：整页唯一的收起入口（另一路是系统返回，Index.onBackPress 拦截）。
      // 颜色随背景明暗（与投播按钮同口径）；padding 8 扩大命中区。
      SymbolGlyph($r('sys.symbol.chevron_down'))
        .fontSize(24)
        .fontColor([this.isDark ? Color.White : Color.Black])
        .padding(8)
        .onClick((): void => {
          this.requestClose();
        })
      // 中间弹性占位：收起键贴左、投播键贴右
      Blank()
      // USB DAC 状态图标（阶段 2）：已强制路由，或系统正把音乐流输出到 USB 时出现，
      // 主题色高亮；点击收起播放页 → 播放设置页。命中区 ≥44vp，按压态必备（UI 五条铁律）。
      if (this.usbDacRouted || this.usbDacActive) {
        Column() {
          SymbolGlyph($r('sys.symbol.speaker_wave_3_fill'))
            .fontSize(20)
            .fontColor([this.themePrimary])
        }
          .width(44)
          .height(44)
          .justifyContent(FlexAlign.Center)
          .stateStyles({
            pressed: { .opacity(0.6) },
            normal: { .opacity(1) }
          })
          .accessibilityText(`USB DAC 输出中 ${this.usbDacInfo}`)
          .accessibilityLevel('yes')
          .onClick((): void => {
            this.openUsbDacSettings();
          })
      }
      AVCastPicker({
        normalColor: this.isDark ? Color.White : Color.Black,
        activeColor: this.isDark ? Color.White : Color.Black
      })
        .width(new BreakpointType<Resource>({
          sm: $r('app.float.common_image'),
          md: $r('app.float.common_image'),
          lg: $r('app.float.control_image_lg')
        }).getValue(this.currentBreakpoint))
        .height(new BreakpointType<Resource>({
          sm: $r('app.float.common_image'),
          md: $r('app.float.common_image'),
          lg: $r('app.float.control_image_lg')
        }).getValue(this.currentBreakpoint))
    }
    .height($r('app.float.info_margin_top_sm'))
    .width(StyleConstants.FULL_WIDTH)
    // 分层入场只挂 opacity；收起为柔退淡出（onContentExit 的 120ms EaseIn 退场）
    .opacity(this.enterOpacity)
  }
}
