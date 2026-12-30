/**
 * 网络封面图（带加载占位与失败兜底）。
 *
 * 三态：
 *   · 加载中 —— Image 直接挂 brand_surface 底色，像素到达前透出浅粉，不留白；
 *   · 加载失败 —— onError 置 loadFailed，切换为浅粉占位块 + 弱化音符图标；
 *   · url 为空 —— 直接显示占位块（裸 Image('') 是完全透明的空洞）。
 *
 * ⚠️ 可靠性红线（「封面 = 粉色遮罩」教训）：
 *   1. 图片本体永远渲染、可见性绝不依赖 onComplete —— 本工程运行环境实测
 *      onComplete 不可靠（回调不触发 → 图片永久隐形）；
 *   2. **不在图片上叠任何「需要退出条件」的覆盖层** —— 覆盖层退出绑 onComplete
 *      时回调不触发，会永久盖在**已加载**的封面上脉动（全列表「粉色遮罩」）。
 *      加载中的提示就是 Image 自带的 brand_surface 底色 —— 零回调、零定时器，
 *      任何路径下都留不下遮罩。
 *
 * 失败标记归 @Local、url 变化经 @Monitor 复位：本组件用于 ForEach / LazyForEach 的
 * 行内封面，行 builder 里放不了状态，必须由组件自持；切歌 / 换行复用时
 * 新 url 会重新走一次加载，不会把上一行的失败态带过来。
 *
 * 特殊位点（播放页唱片 / 背景大图）有各自的转场 / 模糊链，不走本组件，
 * 在各自组件里用自身 @Local 就地兜底。
 */

import { ThemeState } from '../common/state/ThemeState';

/**
 * 填充模式（fillParent）的解码上限（px，约 240vp@3x）：实际显示尺寸由父容器
 * 决定、拿不到可靠 vp 值，按大封面卡档取保守上限 —— sourceSize 仅在目标
 * 小于图源时生效，小图原图解码不受影响。
 */
const DECODE_CAP_PX: number = 720;

/**
 * @ReusableV2：行内封面随宿主列表（LazyForEach）复用 ——
 * 复用时 url 经 @Param 重赋值，@Monitor onUrlChanged 复位失败标记，
 * 数据链自洽；未传参回落本地默认值（V2 语义，无 V1 undefined 覆盖问题）。
 */
@ReusableV2
@ComponentV2
export struct CoverImage {
  /** 图片地址；空串直接渲染占位块 */
  @Param url: string = '';
  /** 显示宽（vp） */
  @Param imgWidth: number = 48;
  /** 显示高（vp） */
  @Param imgHeight: number = 48;
  /** 圆角（vp）；圆形传宽高的一半 */
  @Param imgRadius: number = 8;
  /**
   * 无障碍描述（歌名 / 歌单名），由调用方传入。
   * 空串 = 纯装饰图（行内文字已表意），读屏跳过；非空 = 可聚焦并朗读该名称。
   */
  @Param altText: string = '';
  /**
   * 填充模式（「条目展示 = 大封面」网格卡）：true 时忽略
   * imgWidth / imgHeight，宽高各 100% 填满父容器（父容器负责控制形状，
   * 如 Stack 的 aspectRatio(1)）。默认 false —— 既有调用方行为零变化。
   */
  @Param fillParent: boolean = false;
  /** 加载失败标记：url 变化时复位，同曲不反复重试 */
  @Local loadFailed: boolean = false;
  /** 主题色运行时值（V2 域类订阅，StoreSync 镜像 AppStorage）：占位块底色与音符图标跟随切色刷新 */
  theme: ThemeState = ThemeState.instance();

  /** url 重赋值（复用换曲目 / 父刷新）时复位失败标记，允许新地址重新尝试加载 */
  @Monitor('url')
  onUrlChanged(mon: IMonitor): void {
    this.loadFailed = false;
  }

  /** 显示宽：填充模式交给父容器（100%），否则按传入宽（vp） */
  private sizeW(): Length {
    return this.fillParent ? '100%' : this.imgWidth;
  }

  /** 显示高：填充模式交给父容器（100%），否则按传入高（vp） */
  private sizeH(): Length {
    return this.fillParent ? '100%' : this.imgHeight;
  }

  /** 占位音符字号（vp）：大卡固定 40（填充模式下 imgWidth/imgHeight 不代表实际尺寸），行内按短边 0.4 */
  private glyphSize(): number {
    return this.fillParent ? 40 : Math.min(this.imgWidth, this.imgHeight) * 0.4;
  }

  /**
   * 解码尺寸（px）：限制图片解码分辨率 —— 网易云等外链原图动辄千像素 MB 级，
   * 全尺寸解码的内存占用是列表滚动卡顿大户；sourceSize 仅在目标小于图源时
   * 生效（小图原图解码，零影响），SVG / PixelMap 图源不支持（本组件只显网络
   * 位图，不涉及）。行内按显示 vp × 3（3x 屏密度）取整；填充模式见
   * DECODE_CAP_PX 注释。
   */
  private decodeSizePx(): ImageSourceSize {
    if (this.fillParent) {
      return { width: DECODE_CAP_PX, height: DECODE_CAP_PX };
    }
    const w: number = this.imgWidth;
    const h: number = this.imgHeight;
    if (w <= 0 || h <= 0) {
      return { width: DECODE_CAP_PX, height: DECODE_CAP_PX };
    }
    return { width: Math.ceil(w * 3), height: Math.ceil(h * 3) };
  }

  build() {
    if (this.url.length === 0 || this.loadFailed) {
      Stack() {
        SymbolGlyph($r('sys.symbol.waveform'))
          .fontSize(this.glyphSize())
          .fontColor([this.theme.themePrimary])
          .opacity(0.45)
          // 占位音符是纯装饰图形：读屏聚焦它只会念「波形」，无信息量
          .accessibilityLevel('no')
      }
      .width(this.sizeW())
      .height(this.sizeH())
      .borderRadius(this.imgRadius)
      .backgroundColor(this.theme.themeSurface)
      // 占位态仍念歌名：失败/无图不代表这行内容变没了
        .accessibilityText(this.altText)
      .accessibilityLevel(this.altText.length > 0 ? 'yes' : 'no')
    } else {
      // 网络图：**永远渲染**（可见性不依赖任何回调）。加载中的提示就是它
      // 自带的 brand_surface 底色 —— 像素到达前透出浅粉，不留白也不叠覆盖层。
      Image(this.url)
        .width(this.sizeW())
        .height(this.sizeH())
        .borderRadius(this.imgRadius)
        .objectFit(ImageFit.Cover)
        // 解码尺寸上限（见 decodeSizePx）：限制外链原图全尺寸解码的内存占用
        .sourceSize(this.decodeSizePx())
        .backgroundColor(this.theme.themeSurface)
        // Image 默认启用长按拖拽，会抢占宿主 bindContextMenu 的长按菜单手势
        //（首页歌单卡长按「移出首页 / 更换歌单」弹不出来即此因，官方 FAQ
        // faqs-arkui-61）。全工程无图片拖拽需求，统一禁用（CoverDiscComponent 先例）。
        .draggable(false)
        .onError((): void => {
          this.loadFailed = true;
        })
      .accessibilityText(this.altText)
        .accessibilityLevel(this.altText.length > 0 ? 'yes' : 'no')
    }
  }
}
