/**
 * Canvas 歌词渲染组件。
 *
 * 逐行绘制 + 400ms ease-in-out 补间滚动 + 上下渐隐遮罩，视觉效果远好于 List 方案。
 * 逐字特效（LetterGradient / LetterScaleGradient / LetterStar）需要 KRC 逐字
 * 时间轴；本项目 LyricsApi 只有行级时间轴，固定使用 LyricScrollEffect.Line。
 *
 * ── 时间轴同步（见 design/歌词同步问题诊断与方案.md）──
 * 入参 `lyricMilliSecondsTime` 来自 STORE_PROGRESS，而那条链路为了不拖垮进度条
 * 是按 **500ms 分桶**推送的（MusicPlayer.PROGRESS_PUSH_INTERVAL_MS）。
 * 直接把桶值当播放位置判行，换行平均滞后 171~235ms、最坏 500ms，
 * 且行间隔 < 500ms 的密集歌（说唱 / 日文短句）会**整行跳过**。
 *
 * 本组件的做法是「tick 校正 + 本机时钟外推 + 换行精准唤醒」：
 *   1. 每来一个 tick 就把它当作新的锚点（值 + 到达时刻），
 *      用 `锚点值 + (now - 锚点时刻) × 播放倍率` 算出「现在放到哪儿了」，
 *      精度从 500ms 提到 ~20ms（只受定时器精度限制），**不增加任何声明式重渲染**；
 *   2. 判行后算出「距下一行起点还有多久」，用一次 setTimeout 睡到那一刻再判，
 *      不做常驻 60fps 轮询（每行只唤醒 1~2 次，比每个 tick 全量重绘更省）；
 *   3. 外推上限 1.2s：tick 丢了（卡顿 / 后台冻结）就不再往前推，等下一个 tick 校正，
 *      避免「卡住时歌词越走越远，恢复后猛回头」。
 *
 * 行级判据用二分查「最后一个 lineStartTime <= 当前时刻」的行（左闭右开）。
 * 右边界不能取 `>=`：行时长 = 下一行起点 − 本行起点，`>=` 会让上一行
 * 在下一行起点那一刻仍然命中 → 换行永远再晚一个 tick。
 *
 * ── 浏览模式 ──
 * 纵向拖动跟手浏览歌词（钳位不出界），期间暂停自动跟随但**高亮照常走**
 * （judgeAndDraw 浏览分支只原地刷新、不滚动）；松手 3.5s 无操作或浏览中
 * 轻点，平滑滚回当前演唱行。纯滚动位置浏览，不触碰任何播放 API（不 seek）。
 * 与外部 LongPressGesture 共存：按住不动 = 开设置弹窗，拖动 = 浏览。
 *
 * ── 拖动跳转（dragSeekEnabled，默认关）──
 * 开关开启时拖动升级为「跳转预览」：目标行（拖动带到焦点位的那行）按当前行
 * 样式高亮，焦点横线 + 右缘时间胶囊指示落点；松手经 onDragSeek 回调宿主
 * （携带歌词时间轴 ms，宿主补偿整体偏移后 seek）。同行守卫：目标行与当前
 * 演唱行相同时松手不跳（微误触不重放本行）；onActionCancel（系统打断）不跳。
 * 关闭时行为与纯浏览模式完全一致。
 */

import { AnimatorOptions, AnimatorResult } from '@kit.ArkUI';
import { LrcEntry } from './LrcEntry';
import { angleToRadian, formatLrcTime } from './LrcUtils';
import { LyricTopPosition, LyricScrollEffect } from './LyricConst';
import { STORE_PLAYBACK_SPEED, STORE_PLAYBACK_SPEED_ENABLED } from '../common/Constants';
import { DECORATIVE_ANIM_FRAME_RATE } from '../common/constants/InteractionConstants';

const NONE_LINE: number = -1;
const STAR_ANGLE_NUMBER: number = 5;
const EMPTY_LYRIC: LrcEntry = {
  lineStartTime: 0,
  lineDuration: 0,
  lineWords: '此歌曲为纯音乐，请您欣赏',
  words: []
};
/** 逐字渐变的进度间隔（在极小的区间内从高亮色跳回常规色） */
const GRADIENT_PROGRESS_SPACE = 0.0000001;
const GRADIENT_PROGRESS_MAX = 1 - GRADIENT_PROGRESS_SPACE;

/**
 * 本机时钟外推的上限（ms）。
 * tick 正常 500ms 一次，超过这个值说明 tick 丢了（缓冲卡顿 / 后台冻结）——
 * 此时停止外推，等下一个 tick 把锚点拉回来，宁可歌词停在原地也不要越走越远。
 */
const EXTRAPOLATE_CAP_MS: number = 1200;
/** 换行唤醒的延后量（ms）：确保唤醒时已经跨过换行点，而不是差几毫秒判成上一行 */
const WAKE_LEAD_MS: number = 6;
/** 单次唤醒的最小延迟（ms）：避免 delay<=0 时退化成 0ms 忙等 */
const WAKE_MIN_MS: number = 10;
/**
 * 单次唤醒的最大延迟（ms）：只是兜底。
 * 正常情况下每个 tick（500ms）都会重排定时器，远到不了这个上限。
 */
const WAKE_MAX_MS: number = 1000;

/** 逐字扫描刷新间隔（ms）：≈30fps，与 DECORATIVE_ANIM_FRAME_RATE 的 LTPO 期望帧率同档 */
const WORD_SWEEP_INTERVAL_MS: number = 33;

/**
 * 浏览模式松手后自动返回当前行的延时（ms）。
 * 用户上下拖动歌词浏览时暂停自动跟随；松手这段时间内无操作就平滑滚回演唱行。
 */
const BROWSE_RETURN_DELAY_MS: number = 3500;
/** 浏览钳位的底部余量（vp）：最后一行底部离可视区下沿至少留这么多，不被渐隐遮罩吞掉 */
const BROWSE_BOTTOM_MARGIN: number = 48;

/** 拖动跳转预览：焦点横线颜色（半透明白，暗底歌词区可见）与粗细（vp） */
const SEEK_FOCUS_LINE_COLOR: string = 'rgba(255, 255, 255, 0.25)';
const SEEK_FOCUS_LINE_WIDTH: number = 1;
/** 拖动跳转预览：右缘时间胶囊底色 / 文字色 */
const SEEK_BUBBLE_BG: string = 'rgba(255, 255, 255, 0.18)';
const SEEK_BUBBLE_TEXT: string = '#FFFFFF';
/** 拖动跳转预览：时间胶囊高度 / 水平内边距 / 字号（vp）/ 右缘留白（vp） */
const SEEK_BUBBLE_HEIGHT: number = 28;
const SEEK_BUBBLE_PAD_H: number = 10;
const SEEK_BUBBLE_FONT: number = 13;
const SEEK_BUBBLE_RIGHT: number = 8;

/**
 * 副行（翻译 / 罗马音）字号比例：相对常规行字号。
 * 翻译行必须明显小于主歌词，否则「两句一样大」会让人分不清哪句在唱。
 */
const SUB_TEXT_SCALE: number = 0.68;
/** 副行与上一行文字之间的间距（vp） */
const SUB_TEXT_GAP: number = 3;

/**
 * 视口裁剪余量（vp）：shadowBlur(12) + 渐隐过渡带 + 安全余量。
 * 只放宽「跳过绘制」的判定边界，被裁剪行滚入该范围即恢复绘制。
 */
const CULL_MARGIN: number = 48;

/**
 * 单行布局缓存。
 *
 * 每帧对**全部**歌词行做 measureText（换行补间与浏览拖动都全量重绘，
 * 百行歌词 = 每帧上百次文本测量），浏览钳位再在每个拖动事件里跑 O(n)
 * 测量循环 —— 这是滑动掉帧的根因。把只依赖「歌词内容 + 宽度」的量
 * 一次性算好缓存，歌词 / 尺寸变化时整体失效（invalidateLayout），
 * 绘制时按视口裁剪（drawContent）。
 */
interface LrcLineLayout {
  /** 常规字号主行高（含折行） */
  heightNormal: number;
  /** 当前行字号主行高（含折行） */
  heightCurrent: number;
  /** 副行总占用高度：getSubHeight 的记忆化结果 */
  subHeight: number;
  /** fitText 截断后的副行文本（与 subLines 索引对齐，空串原样保留） */
  fittedSubs: string[];
  /** 本行顶部累计偏移：Σ_{j<i}(heightNormal_j + subHeight_j + mDividerHeight) */
  topOffset: number;
  /** 整行在常规字号下的测量宽度（draw 路径直取，不再每帧 measureText） */
  widthNormal: number;
  /** 整行在当前行字号下的测量宽度 */
  widthCurrent: number;
  /** 常规字号单段行高（TextMetrics.height，折行绘制推进用） */
  fontHeightNormal: number;
  /** 当前行字号单段行高 */
  fontHeightCurrent: number;
  /** 常规字号折行断点（首段结束下标；-1 = 该字号下无需折行） */
  breakEndNormal: number;
  /** 当前行字号折行断点 */
  breakEndCurrent: number;
}

/** Area.width/height 是 Length（number|string|Resource），归一化成 number（vp） */
function parseAreaLength(len: Length): number {
  if (typeof len === 'number') {
    return len;
  }
  if (typeof len === 'string') {
    return Number.parseFloat(len);
  }
  return 0;
}

@ComponentV2
export struct LrcView {
  @Param lyricMilliSecondsTime: number = 0;
  /** 引用共享（@Param 传引用，免深拷贝）：本组件对歌词数组只读，绝不 mutate */
  @Param mLrcEntryList: Array<LrcEntry> = [];
  @Param lyricScrollEffect: LyricScrollEffect = LyricScrollEffect.Line;
  /** 播放状态：暂停时挂起滚动补间，同时冻结本机时钟外推 */
  @Param isPlay: boolean = false;
  /** 歌词水平居中：true = 每行以歌词区水平中心绘制（Apple Music 风格），false = 左对齐（默认） */
  @Param lyricCentered: boolean = false;
  /**
   * 歌词页可见性门控（SM/阔折叠由外层 Swiper 下标 === 1 派生；md/lg 分栏恒 true）。
   * inactive 期间跳过一切绘制 / 换行唤醒 / 滚动补间（锚点等数据记账照常）——
   * 滑切动画全程主线程零突发，settle 后 onActiveChanged 单次对齐落位。
   */
  @Param pageActive: boolean = true;
  /**
   * 常规行字号（vp，默认 20）：封面舞台按窗口高度分档透传（22/19）。
   * 字号影响折行 / 行高 / 副行截断 —— 变化时布局缓存必须失效（@SyncMonitor
   * onTextSizeChanged），与 onAlignmentChanged 的「只重绘」不同。
   */
  @Param normalTextSize: number = 20;
  /** 当前行字号（vp，默认 24）：封面舞台分档透传（30/26），同上失效重建 */
  @Param currentTextSize: number = 24;
  @Param lyricTopPosition: LyricTopPosition = LyricTopPosition.Top;
  /** 拖动歌词跳进度开关（设置镜像透传，默认关）：开启后拖动松手经 onDragSeek 跳转；关闭时拖动仅浏览（现状行为） */
  @Param dragSeekEnabled: boolean = false;
  /** 拖动跳转回调：松手时携带目标行起始时间（ms，歌词时间轴——宿主收到后自行补偿整体偏移再 seek） */
  @Param onDragSeek: (lineStartMs: number) => void = (): void => {
  };
  /** 拖动跳转预览行（NONE_LINE = 未激活预览）：拖动中指向「松手将跳到的行」 */
  private seekPreviewLine: number = NONE_LINE;

  private readonly mNormalTextColor: string = '#99ffffff';
  /** 0 = 尚未布局：alignImmediately / ensureLayout 据此跳过，杜绝按默认尺寸做错误的全量布局 */
  private viewWidth: number = 0;
  private viewHeight: number = 0;
  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private context: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private mCurrentLine: number = NONE_LINE;
  private readonly TEXT_ADD_SIZE: number = 2;
  /** 首行歌词的初始 Y（Middle 时取内容区上部约 1/2.8 处） */
  private initFirstLineY: number = 0;
  /** 滚动补间（aboutToAppear 里经 UIContext 创建） */
  private animator: AnimatorResult | null = null;
  private mDividerHeight: number = 24;
  private fontFamily: string = 'HarmonyHeiTi';
  private mCurrentTextColor: string = '#FFFFFF';
  private fontWeight: string = 'bold';
  private paddingLeft: number = 0;
  private paddingRight: number = 0;
  private paddingTop: number = 0;
  private paddingBottom: number = 0;
  private lrcWidth: number = 0;
  private lrcHeight: number = 0;
  private lrcX: number = 0;
  private lrcY: number = 0;
  private curCanvasOffsetY: number = 0;
  private starAverageAngle: number = 0;
  private starOutCircleAngle: number = 0;
  private starInCircleAngle: number = 0;
  private starsPath2D: Path2D = new Path2D();
  private starsColor: string = '#18BBFC';
  /** 上一次处理过的 tick 值（ms）：用来区分「新 tick」与「其它原因触发的重绘」 */
  private lastTickMs: number = -1;
  /** 当前锚点值（lyricMilliSecondsTime）到达时的本机时刻，外推的基准 */
  private baseLocalMs: number = 0;
  /** 换行精准唤醒的定时器 id；-1 = 未排 */
  private wakeTimer: number = -1;
  /** 逐字扫描刷新循环定时器 id；-1 = 未跑（见 syncWordSweep） */
  private sweepTimer: number = -1;
  /** 本帧绘制用的外推播放头（ms）：drawContent 入口经 audioNow() 捕获一次，逐字分支消费 */
  private playheadMs: number = 0;
  /** 浏览模式：用户手指拖动歌词中，暂停自动跟随（高亮照常走，只是不滚动） */
  private browsing: boolean = false;
  /** 浏览自动返回定时器 id；-1 = 未排 */
  private browseReturnTimer: number = -1;
  /** 手势开始时的画布偏移：PanGesture 的 offsetY 是累计位移，以此为基准叠加 */
  private panStartOffsetY: number = 0;
  /** 行布局缓存（惰性构建，见 LrcLineLayout；所有绘制路径经 ensureLayout 取用） */
  private lineLayouts: LrcLineLayout[] = [];
  /** 缓存失效标记：true = 下次 ensureLayout 重建 */
  private layoutDirty: boolean = true;

  aboutToAppear(): void {
    this.baseLocalMs = Date.now();
    const options: AnimatorOptions = {
      duration: 400,
      easing: 'linear',
      delay: 0,
      fill: 'forwards',
      direction: 'normal',
      iterations: 1,
      begin: 0,
      end: 1
    };
    this.animator = this.getUIContext().createAnimator(options);
    // LTPO 期望帧率 30fps（见 DECORATIVE_ANIM_FRAME_RATE 说明）：
    // 歌词是小区域文本动效，400ms 换行补间 @30fps 平滑度足够
    this.animator.setExpectedFrameRateRange(DECORATIVE_ANIM_FRAME_RATE);
  }

  aboutToDisappear(): void {
    this.cancelWake();
    this.cancelSweep();
    this.cancelBrowseReturn();
    if (this.animator !== null) {
      this.animator.finish();
      this.animator = null;
    }
  }

  /**
   * 滚动到目标偏移：从当前偏移补间到 -desOffsetY（ease-in-out 起收都缓，换行不突兀）。
   *
   * 暂停态**瞬时对齐**：补间动画是自走的 400ms，暂停时若仍播放，
   * 拖动进度条会出现「歌词自己滚一段」的错觉。
   */
  startAnimator(desOffsetY: number): void {
    if (this.animator !== null) {
      this.animator.finish();
    }
    if (!this.isPlay) {
      this.drawContent(-desOffsetY);
      return;
    }
    if (this.animator === null) {
      return;
    }
    const options: AnimatorOptions = {
      duration: 400,
      easing: 'ease-in-out',
      delay: 0,
      fill: 'forwards',
      direction: 'normal',
      iterations: 1,
      begin: this.curCanvasOffsetY,
      end: -desOffsetY
    };
    // 复用 aboutToAppear 创建的单一动画器：reset 改参（官方建议在动画
    // 未开始或已结束后调用，上面已 finish）再重新 play。每次滚动都
    // createAnimator 一个新实例且不释放，快速换行 / 频繁进出浏览态时
    // 累积大量待回收对象，加剧 GC 卡顿。reset 可能抛错（参数 / 状态异常），
    // 失败时退回新建实例，滚动不受影响。
    try {
      this.animator.reset(options);
    } catch (error) {
      this.animator = this.getUIContext().createAnimator(options);
      // 新建实例需重新声明 LTPO 期望帧率（reset 复用主实例时声明天然保留）
      this.animator.setExpectedFrameRateRange(DECORATIVE_ANIM_FRAME_RATE);
    }
    this.animator.onFrame = (value: number): void => {
      this.drawContent(value);
    };
    this.animator.onCancel = (): void => {
    };
    this.animator.onFinish = (): void => {
    };
    this.animator.play();
  }

  /**
   * 播放状态变化。
   *
   * 恢复播放：把外推基准重置到「此刻」，否则暂停期间累积的 elapsed 会被一次性
   * 外推出去（暂停 10 分钟 = 歌词瞬间跑到结尾）。
   * 暂停：冻结外推（audioNow 直接返回锚点值）并停掉换行唤醒，
   * 但**不重绘** —— 锚点值比真实暂停位置最多早 500ms，此时重绘会让歌词倒退一行。
   */
  @SyncMonitor('isPlay')
  playLyrics(m: IMonitor): void {
    if (this.isPlay) {
      this.baseLocalMs = Date.now();
      if (this.animator !== null) {
        this.animator.play();
      }
      if (this.pageActive) {
        this.judgeAndDraw(this.audioNow());
        this.scheduleWake();
      }
    } else {
      this.cancelWake();
      if (this.animator !== null) {
        this.animator.pause();
      }
    }
    // 播放启动 → 逐字扫描循环随条件开跑；暂停 → 一帧内自停
    this.syncWordSweep();
  }

  /** 当前播放倍率：开关关闭或读取异常时按 1.0（与 MusicPlayer.applySpeedOnPrepared 同口径） */
  private playRate(): number {
    const enabled: boolean = (AppStorage.get(STORE_PLAYBACK_SPEED_ENABLED) as boolean) ?? false;
    if (!enabled) {
      return 1;
    }
    const rate: number = (AppStorage.get(STORE_PLAYBACK_SPEED) as number) ?? 1.0;
    return rate > 0 ? rate : 1;
  }

  /**
   * 「现在实际放到哪儿了」（ms）。
   *
   * 锚点 = 最近一个 tick 的值 + 它到达的本机时刻；播放中用两者的时间差外推。
   * 外推有上限（EXTRAPOLATE_CAP_MS）：tick 丢了就停住等校正，不越走越远。
   */
  private audioNow(): number {
    const anchorMs: number = this.lyricMilliSecondsTime;
    if (!this.isPlay || this.baseLocalMs <= 0) {
      return anchorMs;
    }
    const elapsed: number = Date.now() - this.baseLocalMs;
    if (elapsed <= 0) {
      return anchorMs;
    }
    return anchorMs + Math.min(elapsed, EXTRAPOLATE_CAP_MS) * this.playRate();
  }

  private cancelWake(): void {
    if (this.wakeTimer !== -1) {
      clearTimeout(this.wakeTimer);
      this.wakeTimer = -1;
    }
  }

  /** 无条件停掉逐字扫描循环（组件销毁时用；条件化启停见 syncWordSweep） */
  private cancelSweep(): void {
    if (this.sweepTimer !== -1) {
      clearTimeout(this.sweepTimer);
      this.sweepTimer = -1;
    }
  }

  /**
   * 逐字扫描刷新循环开关：条件满足且未跑 → 排下一帧；条件不满足且在跑 → 停。
   * 条件 = 逐字效果（非 Line）+ 播放中 + 页面可见 + 有歌词。
   * 每帧按当前偏移重画（drawContent 幂等），播放头由 drawContent 内 audioNow() 外推，
   * 逐字渐变随之连续推进；循环每帧自检条件，暂停 / 失活 / 切效果后一帧内自停。
   */
  private syncWordSweep(): void {
    const need: boolean = this.lyricScrollEffect !== LyricScrollEffect.Line
      && this.isPlay && this.pageActive && this.hasLrc();
    if (need) {
      if (this.sweepTimer === -1) {
        this.sweepTimer = setTimeout((): void => {
          this.sweepTimer = -1;
          this.drawContent(this.curCanvasOffsetY);
          this.syncWordSweep();
        }, WORD_SWEEP_INTERVAL_MS);
      }
    } else {
      this.cancelSweep();
    }
  }

  /** 进入浏览模式：停掉在跑的滚动补间与自动返回定时器，暂停自动跟随 */
  private enterBrowse(): void {
    this.browsing = true;
    this.cancelBrowseReturn();
    if (this.animator !== null) {
      this.animator.finish();
    }
  }

  /** 退出浏览模式：平滑滚回当前演唱行（暂停态由 startAnimator 瞬时对齐） */
  private exitBrowse(): void {
    this.browsing = false;
    this.seekPreviewLine = NONE_LINE;
    this.cancelBrowseReturn();
    if (!this.hasLrc()) {
      return;
    }
    if (this.mCurrentLine < 0) {
      this.startAnimator(0);
    } else {
      this.smoothScrollTo(this.mCurrentLine);
    }
  }

  /** 排一次「浏览自动返回」：松手 BROWSE_RETURN_DELAY_MS 无操作滚回当前行 */
  private scheduleBrowseReturn(): void {
    this.cancelBrowseReturn();
    this.browseReturnTimer = setTimeout((): void => {
      this.browseReturnTimer = -1;
      if (this.browsing) {
        this.exitBrowse();
      }
    }, BROWSE_RETURN_DELAY_MS);
  }

  private cancelBrowseReturn(): void {
    if (this.browseReturnTimer !== -1) {
      clearTimeout(this.browseReturnTimer);
      this.browseReturnTimer = -1;
    }
  }

  /**
   * 浏览拖动的偏移钳位：夹在 [minOffset, 0]。
   * 上限 0 = 第一行不滚出顶部渐隐区（前奏态初始偏移就是 0）；
   * 下限 = 最后一行底部至少距可视区下沿 BROWSE_BOTTOM_MARGIN（歌词比视口短时下限收敛到 0）。
   */
  private clampBrowseOffset(offset: number): number {
    // 拖动事件的触控采样可达 120Hz：这里必须 O(1) 查布局缓存，
    // 每个事件都跑 O(n) 的 getOffset/getLineHeight 测量循环是拖动掉帧主因。
    const layouts: LrcLineLayout[] = this.ensureLayout();
    if (layouts.length === 0) {
      return 0;
    }
    const last: number = layouts.length - 1;
    const lastLayout: LrcLineLayout = layouts[last];
    const minOffset: number = this.viewHeight - BROWSE_BOTTOM_MARGIN - this.initFirstLineY
      - this.getOffset(last)
      - lastLayout.heightNormal
      - lastLayout.subHeight;
    return Math.max(Math.min(minOffset, 0), Math.min(offset, 0));
  }

  /**
   * 拖动跳转预览：按当前画布偏移计算「松手将跳到的行」。
   * 目标行 = 对齐偏移（getOffset(i) 取负）距当前偏移最近的行 —— 拖动把哪行
   * 带到焦点位（initFirstLineY），松手就跳到哪行。线性扫描取布局缓存前缀和，
   * 行数 ≤ 数百、120Hz 触控采样下开销可忽略。
   * 开关关闭 / 非拖动中 / 无歌词时置 NONE_LINE（不激活预览）。
   */
  private updateSeekPreview(offsetY: number): void {
    if (!this.dragSeekEnabled || !this.browsing || !this.hasLrc()) {
      this.seekPreviewLine = NONE_LINE;
      return;
    }
    const layouts: LrcLineLayout[] = this.ensureLayout();
    let best: number = NONE_LINE;
    let bestDist: number = Number.MAX_VALUE;
    for (let i = 0; i < layouts.length; i++) {
      const dist: number = Math.abs(this.getOffset(i) + offsetY);
      if (dist < bestDist) {
        bestDist = dist;
        best = i;
      }
    }
    this.seekPreviewLine = best;
  }

  /** 下一行的起点（ms）；已经是最后一行 / 没有歌词时返回 -1 */
  private nextLineStart(nowMs: number): number {
    const list: Array<LrcEntry> = this.mLrcEntryList;
    if (!list || list.length === 0) {
      return -1;
    }
    const next: number = this.findShowLine(nowMs) + 1;
    if (next < 0 || next >= list.length) {
      return -1;
    }
    return list[next].lineStartTime;
  }

  /**
   * 排一次「换行唤醒」。
   *
   * 不做常驻轮询：算出下一行起点对应的本机时刻，一次 setTimeout 睡到那里。
   * 每个 tick 到达都会重排（见 onTimeUpdated），所以这条定时器的延迟天然
   * 被 tick 不断修正 —— 每行实际只唤醒 1~2 次。
   */
  private scheduleWake(): void {
    this.cancelWake();
    if (!this.isPlay || !this.hasLrc()) {
      return;
    }
    if (!this.pageActive) {
      // 歌词页不在前台：不排换行唤醒，换行对齐留给激活时的 alignImmediately
      return;
    }
    const nowAudio: number = this.audioNow();
    const nextStart: number = this.nextLineStart(nowAudio);
    if (nextStart < 0 || nextStart <= nowAudio) {
      // 已经在最后一行，或算出来的是个过去时刻（tick 刚落、还没重绘）
      return;
    }
    const rate: number = this.playRate();
    const localAtSwitch: number = this.baseLocalMs
      + (nextStart - this.lyricMilliSecondsTime) / rate;
    const delay: number = localAtSwitch - Date.now() + WAKE_LEAD_MS;
    if (delay < WAKE_MIN_MS) {
      // 算出来已经过了换行点却没换行 → 外推与真实进度有偏差（倍率读错 / 系统时间跳变）。
      // 此时**不再 10ms 空转**，把校正交给下一个 tick（≤500ms 必到），
      // 最坏换行晚一个 tick，但不会出现忙等把 CPU 打满。
      return;
    }
    this.wakeTimer = setTimeout((): void => {
      this.wakeTimer = -1;
      this.judgeAndDraw(this.audioNow());
      this.scheduleWake();
    }, Math.min(delay, WAKE_MAX_MS));
  }

  /**
   * 判行 + 重绘：只有换行才滚动/重绘。
   *
   * 行级歌词（本项目固定 Line 效果）在同一行内不需要重绘 ——
   * 每个 tick 都全量重绘一遍（60 行 × measureText）纯属浪费；逐字特效才需要按时间重绘。
   */
  private judgeAndDraw(nowMs: number): void {
    if (!this.hasLrc()) {
      this.drawContent(0);
      return;
    }
    const line: number = this.findShowLine(nowMs);
    if (line !== this.mCurrentLine) {
      this.mCurrentLine = line;
      // 浏览模式：换行只原地刷新高亮（唱到哪行哪行亮），不滚动不补间 ——
      // 用户的手指位置优先于自动跟随，浏览期间视线不被拉走。
      if (this.browsing) {
        this.drawContent(this.curCanvasOffsetY);
        return;
      }
      if (line < 0) {
        // 时间在第一行之前（前奏）：回到顶部，不高亮任何行
        this.startAnimator(0);
      } else {
        this.smoothScrollTo(line);
      }
      return;
    }
    if (this.lyricScrollEffect !== LyricScrollEffect.Line) {
      this.drawContent(this.curCanvasOffsetY);
    }
  }

  /**
   * 立即对齐到当前时间所在行（不补间）。
   *
   * 切歌 / 歌词换了一批时必须瞬时对齐：否则会从上一首的滚动位置补间过来，
   * 观感是「从第 3 行一路滑到第 50 行」。
   */
  private alignImmediately(): void {
    if (this.viewWidth <= 0 || this.viewHeight <= 0) {
      return;
    }
    this.calculate();
    if (!this.hasLrc()) {
      this.mCurrentLine = NONE_LINE;
      this.drawContent(0);
      return;
    }
    const line: number = this.findShowLine(this.lyricMilliSecondsTime);
    this.mCurrentLine = line;
    if (this.animator !== null) {
      this.animator.finish();
    }
    this.drawContent(-this.getOffset(line));
  }

  /** 滚动效果切换：保持当前偏移重绘（不同效果绘制分支不同）；未激活跳过，激活时对齐重绘 */
  @SyncMonitor('lyricScrollEffect')
  onEffectChanged(m: IMonitor): void {
    if (!this.pageActive) {
      return;
    }
    this.drawContent(this.curCanvasOffsetY);
    // 效果切换（切歌常见：逐字 ↔ 整行）：循环按新条件启停
    this.syncWordSweep();
  }

  /**
   * 对齐方式切换：保持当前偏移原地重绘。
   * 居中只改「x 起点 + textAlign」，不影响高度 / 折行 / 副行截断
   * （全是纯宽度测量）—— 布局缓存无需失效，浏览态也按浏览偏移照常重绘。
   */
  @SyncMonitor('lyricCentered')
  onAlignmentChanged(m: IMonitor): void {
    if (!this.pageActive) {
      return;
    }
    this.drawContent(this.curCanvasOffsetY);
  }

  /**
   * 歌词字号切换（封面舞台按窗口高度分档透传，normalTextSize /
   * currentTextSize 双写同触发，第二个 @SyncMonitor 到达时缓存已失效为幂等）：
   * 字号影响折行 / 行高 / 副行截断 —— 与 onAlignmentChanged 的「保持偏移
   * 重绘」不同，布局缓存必须失效，且行高变化后旧偏移口径作废 → 瞬时
   * 对齐到当前行（不做跨行补间）。未激活只失效，激活时一次做完。
   */
  @SyncMonitor('normalTextSize', 'currentTextSize')
  onTextSizeChanged(m: IMonitor): void {
    this.invalidateLayout();
    if (!this.pageActive) {
      return;
    }
    this.alignImmediately();
    this.scheduleWake();
    this.syncWordSweep();
  }

  /** 文本对齐：居中开关开 = center（歌词区水平中心），否则 start（左边界） */
  private applyTextAlign(): void {
    this.context.textAlign = this.lyricCentered ? 'center' : 'start';
  }

  /** fillText 的 x：居中 = 歌词区水平中心，左对齐 = 左边界 lrcX（含 paddingLeft 口径） */
  private textDrawX(): number {
    return this.lyricCentered ? this.paddingLeft + this.lrcWidth / 2 : this.lrcX;
  }

  /** 画一颗五角星（LetterStar 特效用，行级歌词不会走到） */
  private drawStars(x: number, y: number, outRadius: number, inRadius: number, rotateAngle: number): void {
    this.starsPath2D = new Path2D();
    this.context.fillStyle = this.starsColor;
    for (let i = 0; i < STAR_ANGLE_NUMBER; i++) {
      let outX = (Math.cos(angleToRadian(rotateAngle + this.starOutCircleAngle + i * this.starAverageAngle)) * outRadius) + x;
      let outY = -(Math.sin(angleToRadian(rotateAngle + this.starOutCircleAngle + i * this.starAverageAngle)) * outRadius) + y;
      let inX = (Math.cos(angleToRadian(rotateAngle + this.starInCircleAngle + i * this.starAverageAngle)) * inRadius) + x;
      let inY = -(Math.sin(angleToRadian(rotateAngle + this.starInCircleAngle + i * this.starAverageAngle)) * inRadius) + y;
      if (i === 0) {
        this.starsPath2D.moveTo(outX, outY);
      }
      this.starsPath2D.lineTo(outX, outY);
      this.starsPath2D.lineTo(inX, inY);
    }
    this.starsPath2D.closePath();
    this.context.fill(this.starsPath2D);
  }

  private calculate(): void {
    this.lrcWidth = this.viewWidth - this.paddingLeft - this.paddingRight;
    this.lrcHeight = this.viewHeight - this.paddingTop - this.paddingBottom;
    // 每次尺寸变化都重算：不能只在 initFirstLineY === 0 时算一次，
    // 横竖屏 / 分屏 / 折叠屏展开导致的高度变化后，首行基准会停在旧值上
    switch (this.lyricTopPosition) {
      case LyricTopPosition.Middle:
        this.initFirstLineY = this.paddingTop + this.lrcHeight / 2.8;
        break;
      case LyricTopPosition.Top:
        this.initFirstLineY = this.paddingTop;
        break;
      default:
        break;
    }
    this.lrcX = 0;
    this.lrcY = this.initFirstLineY;

    this.starAverageAngle = 360 / STAR_ANGLE_NUMBER;
    this.starOutCircleAngle = 90 - this.starAverageAngle;
    let halfAverageAngle = this.starAverageAngle / 2;
    this.starInCircleAngle = halfAverageAngle + this.starOutCircleAngle;
  }

  private reset(): void {
    this.lrcY = this.initFirstLineY;
  }

  /** 布局缓存失效：歌词列表 / 视口尺寸变化时调用（重建是惰性的） */
  private invalidateLayout(): void {
    this.layoutDirty = true;
  }

  /**
   * 取行布局缓存；失效（或首次）时重建。
   *
   * 重建对每行按 normal/current 两种字号各做一次整行 measureText，
   * 超宽行再各做一次贪心断行（findWrapEnd）；宽高与断点全部入缓存，
   * draw 路径（drawLyricLine / drawMultipleLine）零 measureText 直取。
   * viewWidth 未就绪或无歌词时返回空数组 —— 调用方把空数组当「无缓存」处理。
   */
  private ensureLayout(): LrcLineLayout[] {
    const list: Array<LrcEntry> = this.mLrcEntryList;
    if (this.viewWidth <= 0 || !list || list.length === 0) {
      this.lineLayouts = [];
      this.layoutDirty = true;
      return this.lineLayouts;
    }
    if (!this.layoutDirty && this.lineLayouts.length === list.length) {
      return this.lineLayouts;
    }
    const layouts: LrcLineLayout[] = [];
    let topOffset: number = 0;
    const subSize: number = this.normalTextSize * SUB_TEXT_SCALE;
    for (let i = 0; i < list.length; i++) {
      const lyric: LrcEntry = list[i];
      // 常规字号：整行宽高 + 折行断点各算一次
      this.context.font = this.fontWeight + ' ' + this.normalTextSize + 'vp ' + this.fontFamily;
      const mNormal: TextMetrics = this.context.measureText(lyric.lineWords);
      const wrapsNormal: boolean = mNormal.width > this.lrcWidth;
      const breakEndNormal: number = wrapsNormal ? this.findWrapEnd(lyric.lineWords) : -1;
      const heightNormal: number = wrapsNormal
        ? mNormal.height + (breakEndNormal < lyric.lineWords.length - 1 ? mNormal.height : 0)
        : mNormal.height;
      // 当前行字号：同上（当前行绘制用更大字号，宽度与断点口径不同）
      this.context.font = this.fontWeight + ' ' + this.currentTextSize + 'vp ' + this.fontFamily;
      const mCurrent: TextMetrics = this.context.measureText(lyric.lineWords);
      const wrapsCurrent: boolean = mCurrent.width > this.lrcWidth;
      const breakEndCurrent: number = wrapsCurrent ? this.findWrapEnd(lyric.lineWords) : -1;
      const heightCurrent: number = wrapsCurrent
        ? mCurrent.height + (breakEndCurrent < lyric.lineWords.length - 1 ? mCurrent.height : 0)
        : mCurrent.height;
      const subHeight: number = this.getSubHeight(lyric);
      const subs: string[] | undefined = lyric.subLines;
      const fittedSubs: string[] = [];
      if (subs !== undefined) {
        // fitText 按当前 font 测量：必须先切到副行字号，否则截断宽度口径错
        this.context.font = this.fontWeight + ' ' + subSize + 'vp ' + this.fontFamily;
        for (let k = 0; k < subs.length; k++) {
          fittedSubs.push(this.fitText(subs[k]));
        }
      }
      const layout: LrcLineLayout = {
        heightNormal: heightNormal,
        heightCurrent: heightCurrent,
        subHeight: subHeight,
        fittedSubs: fittedSubs,
        topOffset: topOffset,
        widthNormal: mNormal.width,
        widthCurrent: mCurrent.width,
        fontHeightNormal: mNormal.height,
        fontHeightCurrent: mCurrent.height,
        breakEndNormal: breakEndNormal,
        breakEndCurrent: breakEndCurrent
      };
      layouts.push(layout);
      topOffset += heightNormal + subHeight + this.mDividerHeight;
    }
    this.lineLayouts = layouts;
    this.layoutDirty = false;
    return this.lineLayouts;
  }

  /**
   * 贪心折行断点：先按剩余文本的最后一个空格回退，无空格则逐字符递减，
   * 直到首段前缀宽度 ≤ lrcWidth。依赖调用方已把 context.font 设为目标字号。
   * 只在布局重建（ensureLayout）与缓存未就绪的边角态调用；
   * draw 主路径全部走 LrcLineLayout.breakEnd* 缓存，不再逐帧逐字符测量。
   */
  private findWrapEnd(text: string): number {
    let end: number = text.length - 1;
    let textTemp: string = text;
    while (this.context.measureText(text.substring(0, end)).width > this.lrcWidth) {
      if (textTemp.lastIndexOf(' ') !== -1) {
        end = textTemp.lastIndexOf(' ');
        textTemp = textTemp.substring(0, end);
      } else {
        end--;
      }
    }
    return end;
  }

  private progressGrad(startX: number, startY: number, endX: number, endY: number, progress: number): CanvasGradient {
    let grad = this.context.createLinearGradient(startX, startY, endX, endY);
    grad.addColorStop(progress, this.mCurrentTextColor);
    grad.addColorStop(progress + GRADIENT_PROGRESS_SPACE, this.mNormalTextColor);
    return grad;
  }

  /**
   * 折行绘制（文本超宽时按空格断行）；居中模式下每段折行各自以中心对齐。
   * 断点（breakEnd）与行高全部来自布局缓存：findWrapEnd 的出口条件保证
   * substring(0, breakEnd) ≤ lrcWidth，原来逐帧的宽度复核测量不再需要。
   */
  private drawMultipleLine(lyric: LrcEntry, textHeight: number, breakEnd: number): number {
    let lineHeight = 0;
    let start = 0;
    this.applyTextAlign();
    let text = lyric.lineWords;

    this.lrcY = this.lrcY + textHeight + this.mDividerHeight;
    lineHeight += textHeight;
    this.context.fillText(text.substring(start, breakEnd), this.textDrawX(), this.lrcY, this.lrcWidth);
    start = breakEnd;

    if (start !== 0 && text.charAt(start) === ' ') {
      start += 1;
    }

    if (start < text.length - 1) {
      this.lrcY = this.lrcY + textHeight;
      lineHeight += textHeight;
      this.context.fillText(text.substring(start), this.textDrawX(), this.lrcY, this.lrcWidth);
    }
    return lineHeight;
  }

  /** 单行绘制（当前行按滚动效果分支；行级歌词 words 为空，走 default 左对齐）；
   * 整行宽高走布局缓存（textWidth / textHeight），draw 路径不做整行 measureText */
  private drawSingleLine(lyric: LrcEntry, textWidth: number, textHeight: number, isCurrent: boolean): number {
    this.lrcY = this.lrcY + this.mDividerHeight + textHeight;
    let text = lyric.lineWords;
    if (isCurrent) {
      switch (this.lyricScrollEffect) {
        case LyricScrollEffect.LetterScaleGradient:
          if (lyric.words && lyric.words.length > 0) {
            let startX = this.lrcX - textWidth / 2;
            let endX = startX + textWidth;
            let gradY = this.lrcY - textHeight / 2;

            let wordX = startX;
            this.context.textAlign = 'start';
            for (let i = 0; i < lyric.words.length; i++) {
              let wordStartTime = lyric.lineStartTime + lyric.words[i].wordStartTime;
              let wordEndTime = lyric.lineStartTime + lyric.words[i].wordStartTime + lyric.words[i].duration;
              if (wordStartTime <= this.playheadMs && wordEndTime >= this.playheadMs) {
                let wordProgress =
                  (this.playheadMs - wordStartTime) / lyric.words[i].duration / lyric.words.length;
                let wordPassedProgress = i / lyric.words.length;
                let progress = wordPassedProgress + wordProgress;
                this.context.fillStyle = this.progressGrad(startX, gradY, endX, gradY, progress);
                this.context.font =
                  this.fontWeight + ' ' + (this.currentTextSize + this.TEXT_ADD_SIZE) + 'vp ' + this.fontFamily;
                this.context.fillText(lyric.words[i].text, wordX, this.lrcY + this.TEXT_ADD_SIZE / 2, this.lrcWidth);
              } else {
                this.context.font = this.fontWeight + ' ' + this.currentTextSize + 'vp ' + this.fontFamily;
                this.context.fillText(lyric.words[i].text, wordX, this.lrcY, this.lrcWidth);
              }
              wordX += this.context.measureText(lyric.words[i].text).width;
            }
          } else {
            this.context.textAlign = 'center';
            this.context.fillText(text, this.lrcX, this.lrcY, this.lrcWidth);
          }
          break;
        case LyricScrollEffect.LetterGradient:
          if (lyric.words && lyric.words.length > 0) {
            // ⚠️ `this.lrcX` 是**左边界**（非当前行分支用 textAlign='start' 以它为起点），
            // 这里切成 center 后必须自己换算中心点，否则整行会右移半个行宽。
            // 渐变区间随之对齐模式切换：左对齐 = [lrcX, lrcX+行宽]；
            // 居中 = 以歌词区水平中心对称展开（textDrawX 即中心点）。
            this.context.textAlign = 'center';
            const lineLeftX: number = this.lyricCentered
              ? this.textDrawX() - textWidth / 2
              : this.lrcX;
            let startX_g = lineLeftX;
            let endX_g = lineLeftX + textWidth;
            let gradY_g = this.lrcY - textHeight / 2;

            let progress = 0;
            let findPlayingWord = false;
            let passedWordCount = 0;
            for (let i = 0; i < lyric.words.length; i++) {
              let wordStartTime = lyric.lineStartTime + lyric.words[i].wordStartTime;
              let wordEndTime = lyric.lineStartTime + lyric.words[i].wordStartTime + lyric.words[i].duration;
              if (wordStartTime <= this.playheadMs && wordEndTime >= this.playheadMs) {
                let wordProgress =
                  (this.playheadMs - wordStartTime) / lyric.words[i].duration / lyric.words.length;
                let wordPassedProgress = i / lyric.words.length;
                progress = wordPassedProgress + wordProgress;
                findPlayingWord = true;
                break;
              } else if (wordEndTime < this.playheadMs) {
                passedWordCount++;
              }
            }
            if (!findPlayingWord) {
              if (this.playheadMs < lyric.lineStartTime) {
                progress = 0;
              } else if (this.playheadMs >= lyric.lineStartTime + lyric.lineDuration) {
                progress = GRADIENT_PROGRESS_MAX;
              } else {
                // 行内字间空隙（字级时间轴不连续：行首前奏/换气停顿/行尾余量）。
                // 渐变边界停在已唱完整字的占比上，与播放中公式在字收尾瞬间连续；
                // 全部唱完但未到 lineDuration 时按行尾封顶，避免 addColorStop 越界。
                progress = Math.min(passedWordCount / lyric.words.length, GRADIENT_PROGRESS_MAX);
              }
            }

            this.context.fillStyle = this.progressGrad(startX_g, gradY_g, endX_g, gradY_g, progress);
            // center 模式下 x 要给中心点：lineLeftX + 行宽/2（左对齐 = lrcX+行宽/2，居中 = textDrawX）
            this.context.fillText(text, lineLeftX + textWidth / 2, this.lrcY, this.lrcWidth);
          } else {
            this.applyTextAlign();
            this.context.fillText(text, this.textDrawX(), this.lrcY, this.lrcWidth);
          }
          break;
        case LyricScrollEffect.LetterStar:
          if (lyric.words && lyric.words.length > 0) {
            let textStartX = this.lrcX - textWidth / 2;
            let textEndX = textStartX + textWidth;
            let gradY_Star = this.lrcY - textHeight / 2;

            let wordXX = textStartX;
            let starX = textStartX;
            let starRotate = 0;
            this.context.textAlign = 'start';
            let findPlayingWordStar = false;
            // 行内空隙时星标预定落点：第一个未唱字的中心（-1 = 尚未遇到）
            let gapStarX = -1;
            for (let i = 0; i < lyric.words.length; i++) {
              let wordStartTime = lyric.lineStartTime + lyric.words[i].wordStartTime;
              let wordEndTime = lyric.lineStartTime + lyric.words[i].wordStartTime + lyric.words[i].duration;
              if (wordStartTime <= this.playheadMs && wordEndTime >= this.playheadMs) {
                let wordProgress =
                  (this.playheadMs - wordStartTime) / lyric.words[i].duration / lyric.words.length;
                let wordPassedProgress = i / lyric.words.length;
                let progress = wordPassedProgress + wordProgress;
                this.context.fillStyle = this.progressGrad(textStartX, gradY_Star, textEndX, gradY_Star, progress);
                this.context.font = this.fontWeight + ' ' + this.currentTextSize + 'vp ' + this.fontFamily;
                this.context.fillText(lyric.words[i].text, wordXX, this.lrcY, this.lrcWidth);
                findPlayingWordStar = true;
                starX = wordXX + this.context.measureText(lyric.words[i].text).width / 2;
              } else {
                this.context.font = this.fontWeight + ' ' + this.currentTextSize + 'vp ' + this.fontFamily;
                this.context.fillText(lyric.words[i].text, wordXX, this.lrcY, this.lrcWidth);
                if (gapStarX < 0 && wordStartTime > this.playheadMs) {
                  gapStarX = wordXX + this.context.measureText(lyric.words[i].text).width / 2;
                }
              }
              wordXX += this.context.measureText(lyric.words[i].text).width;
            }

            if (!findPlayingWordStar) {
              if (this.playheadMs < lyric.lineStartTime) {
                starX = textStartX;
              } else if (this.playheadMs > lyric.lineStartTime + lyric.lineDuration) {
                starX = this.lrcX + textWidth / 2 -
                  this.context.measureText(lyric.words[lyric.words.length - 1].text).width / 2;
              } else if (gapStarX >= 0) {
                // 行内字间空隙：星标提前候在下一个未唱字的中心
                starX = gapStarX;
              } else {
                // 行尾余量（所有字已唱完、未到 lineDuration）：星标落末字中心
                starX = this.lrcX + textWidth / 2 -
                  this.context.measureText(lyric.words[lyric.words.length - 1].text).width / 2;
              }
            }
            let starY = this.lrcY - textHeight;
            this.drawStars(starX, starY, this.mDividerHeight / 2, this.mDividerHeight / 4, starRotate);
          } else {
            this.context.textAlign = 'center';
            this.context.fillText(text, this.lrcX, this.lrcY, this.lrcWidth);
          }
          break;
        default:
          this.applyTextAlign();
          this.context.fillText(text, this.textDrawX(), this.lrcY, this.lrcWidth);
          break;
      }
    } else {
      this.applyTextAlign();
      this.context.fillText(text, this.textDrawX(), this.lrcY, this.lrcWidth);
    }
    return textHeight;
  }

  /**
   * 副行（翻译 / 罗马音）占用的总高度。
   * 必须与 `drawSubLines` 实际绘制的高度严格一致 —— 滚动定位（getOffset）
   * 依赖它，两边不一致会表现为「每次换行都差半行」。
   */
  private getSubHeight(lyric: LrcEntry): number {
    const subs: string[] | undefined = lyric.subLines;
    if (subs === undefined || subs.length === 0) {
      return 0;
    }
    const size: number = this.normalTextSize * SUB_TEXT_SCALE;
    let count: number = 0;
    for (let i = 0; i < subs.length; i++) {
      if (subs[i].length > 0) {
        count++;
      }
    }
    return count * (size + SUB_TEXT_GAP);
  }

  /** 超宽文本按需截断（副行不折行，否则行高算式与滚动定位会脱钩） */
  private fitText(text: string): string {
    if (this.context.measureText(text).width <= this.lrcWidth) {
      return text;
    }
    let lo: number = 0;
    let hi: number = text.length;
    while (lo < hi) {
      const mid: number = (lo + hi) >> 1;
      if (this.context.measureText(`${text.substring(0, mid)}…`).width <= this.lrcWidth) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    const keep: number = Math.max(0, lo - 1);
    return `${text.substring(0, keep)}…`;
  }

  /**
   * 绘制副行（翻译在前，罗马音在后），返回占用高度。
   * 副行比主行更暗、更小：它是辅助信息，视觉权重必须低于主歌词。
   */
  private drawSubLines(lyric: LrcEntry, isCurrent: boolean, index: number): number {
    const subs: string[] | undefined = lyric.subLines;
    if (subs === undefined || subs.length === 0) {
      return 0;
    }
    // 截断文本走布局缓存：fitText 的二分测量每行只做一次，不再每帧重复
    const layouts: LrcLineLayout[] = this.ensureLayout();
    const fittedSubs: string[] = index >= 0 && index < layouts.length
      ? layouts[index].fittedSubs
      : subs;
    const size: number = this.normalTextSize * SUB_TEXT_SCALE;
    this.context.font = this.fontWeight + ' ' + size + 'vp ' + this.fontFamily;
    this.context.fillStyle = isCurrent ? this.mCurrentTextColor : this.mNormalTextColor;
    this.context.globalAlpha = isCurrent ? 0.82 : 0.64;
    this.applyTextAlign();
    this.context.textBaseline = 'bottom';
    let used: number = 0;
    for (let i = 0; i < subs.length; i++) {
      const text: string = subs[i];
      if (text.length === 0) {
        continue;
      }
      this.lrcY = this.lrcY + size + SUB_TEXT_GAP;
      this.context.fillText(fittedSubs[i], this.textDrawX(), this.lrcY);
      used += size + SUB_TEXT_GAP;
    }
    this.context.globalAlpha = 1;
    return used;
  }

  private drawLyricLine(lyric: LrcEntry, isCurrent: boolean, index: number): number {
    let lineHeight = 0;
    if (isCurrent) {
      this.context.font = this.fontWeight + ' ' + this.currentTextSize + 'vp ' + this.fontFamily;
      this.context.fillStyle = this.mCurrentTextColor;
      // 当前行柔和文字发光：低强度白影，只烘托高亮、不做闪烁
      this.context.shadowBlur = 12;
      this.context.shadowColor = 'rgba(255, 255, 255, 0.35)';
    } else {
      this.context.font = this.fontWeight + ' ' + this.normalTextSize + 'vp ' + this.fontFamily;
      this.context.fillStyle = this.mNormalTextColor;
    }
    this.context.textBaseline = 'bottom';
    // 整行宽高与折行断点全部走布局缓存（ensureLayout 已按 normal/current 字号各测一次），
    // 播放/滚动期间零整行 measureText；缓存未就绪的边角态（index 无效等）才退回现场测量
    const layouts: LrcLineLayout[] = this.ensureLayout();
    const layout: LrcLineLayout | undefined = index >= 0 && index < layouts.length ? layouts[index] : undefined;
    let textWidth: number;
    let textHeight: number;
    let breakEnd: number;
    if (layout !== undefined) {
      textWidth = isCurrent ? layout.widthCurrent : layout.widthNormal;
      textHeight = isCurrent ? layout.fontHeightCurrent : layout.fontHeightNormal;
      breakEnd = isCurrent ? layout.breakEndCurrent : layout.breakEndNormal;
    } else {
      const metrics: TextMetrics = this.context.measureText(lyric.lineWords);
      textWidth = metrics.width;
      textHeight = metrics.height;
      breakEnd = this.findWrapEnd(lyric.lineWords);
    }

    if (textWidth > this.lrcWidth) {
      lineHeight = this.drawMultipleLine(lyric, textHeight, breakEnd);
    } else {
      lineHeight = this.drawSingleLine(lyric, textWidth, textHeight, isCurrent);
    }
    // 发影用完即关：渐隐遮罩 fillRect 不能带 shadow，否则整屏泛光
    this.context.shadowBlur = 0;
    // 副行（翻译 / 罗马音）画在主行下方，占用高度一并返回
    const subHeight: number = this.drawSubLines(lyric, isCurrent, index);
    return lineHeight + subHeight;
  }

  private drawContent(desOffsetY: number): void {
    // 本帧播放头：判行早已用外推（audioNow），逐字渐变也用它 ——
    // tick 是 500ms 分桶值，直接拿来画渐变会每半秒跳一格（卡顿感）
    this.playheadMs = this.audioNow();
    // 按画布尺寸清屏即可：清除区域若用「上一次绘制残留的 lrcY + viewHeight」
    // （lrcY 可达数千 px），会每帧过度清除
    this.context.clearRect(0, 0, this.viewWidth, this.viewHeight);
    this.reset();

    this.context.globalCompositeOperation = 'source-over';
    this.lrcY = this.initFirstLineY + desOffsetY;
    this.curCanvasOffsetY = desOffsetY;

    if (this.mLrcEntryList && this.mLrcEntryList.length > 0) {
      // 视口裁剪：只绘制落在可视区（±CULL_MARGIN）内的行 —— 每帧的
      // measureText/fillText 从 O(总行数) 降到 O(可见行数)。被跳过的行
      // 用布局缓存推进 lrcY（纯算术，不触画布）；推进量与 drawLyricLine
      // 的实际绘制推进同口径（divider + 行高 + 副行高）。
      const list: Array<LrcEntry> = this.mLrcEntryList;
      const layouts: LrcLineLayout[] = this.ensureLayout();
      for (let index = 0; index < list.length; index++) {
        const lyric: LrcEntry = list[index];
        // 拖动跳转预览态：目标行按当前行样式高亮（预览覆盖播放高亮，落点即时可见）；
        // 非预览态照旧按播放行判定
        const isCurrentLine: boolean = this.seekPreviewLine !== NONE_LINE
          ? this.seekPreviewLine === index
          : this.mCurrentLine === index;
        const layout: LrcLineLayout | undefined = index < layouts.length ? layouts[index] : undefined;
        if (layout === undefined) {
          // 缓存未就绪（宽度为 0 等边角态）：退回全量绘制
          this.drawLyricLine(lyric, isCurrentLine, index);
          continue;
        }
        const mainHeight: number = isCurrentLine ? layout.heightCurrent : layout.heightNormal;
        const lineTop: number = this.lrcY;
        const visible: boolean = lineTop + mainHeight + layout.subHeight + CULL_MARGIN >= 0
          && lineTop - this.mDividerHeight - CULL_MARGIN <= this.viewHeight;
        if (visible) {
          this.drawLyricLine(lyric, isCurrentLine, index);
        } else {
          this.lrcY = this.lrcY + this.mDividerHeight + mainHeight + layout.subHeight;
        }
      }
    } else {
      this.drawLyricLine(EMPTY_LYRIC, true, -1);
    }

    if (this.mLrcEntryList && this.mLrcEntryList.length > 0) {
      // 上下渐隐遮罩：先按歌词形状填充，再用透明渐变以 source-in 方式裁剪
      this.context.globalCompositeOperation = 'source-in';
      let grad = this.context.createLinearGradient(0, 0, 0, this.viewHeight);
      grad.addColorStop(0.0, '#00ffffff');
      grad.addColorStop(0.15, '#ffffffff');
      grad.addColorStop(0.3, '#ffffffff');
      grad.addColorStop(0.7, '#4dffffff');
      grad.addColorStop(1.0, '#00ffffff');
      this.context.fillStyle = grad;
      this.context.fillRect(0, 0, this.viewWidth, this.viewHeight);
    }

    // 拖动跳转预览指示（在渐隐遮罩之后绘制：恢复 source-over，指示不被遮罩淡化）：
    // 焦点横线标示「当前对齐位」，右缘时间胶囊标示「松手将跳到的时刻」。
    if (this.seekPreviewLine !== NONE_LINE) {
      const target: LrcEntry = this.mLrcEntryList[this.seekPreviewLine];
      const focusY: number = this.initFirstLineY;
      this.context.globalCompositeOperation = 'source-over';
      this.context.fillStyle = SEEK_FOCUS_LINE_COLOR;
      this.context.fillRect(0, focusY - SEEK_FOCUS_LINE_WIDTH / 2, this.viewWidth, SEEK_FOCUS_LINE_WIDTH);
      // 时间胶囊：本 SDK 的 Canvas 2D 无 roundRect，胶囊 = 两段半圆 arc
      // + 自动连线路径（FAQ「如何使用canvas绘制圆角矩形」同款方案）
      const label: string = formatLrcTime(target.lineStartTime / 1000);
      this.context.font = 'bold ' + SEEK_BUBBLE_FONT + 'vp ' + this.fontFamily;
      const textW: number = this.context.measureText(label).width;
      const radius: number = SEEK_BUBBLE_HEIGHT / 2;
      const bubbleRight: number = this.viewWidth - SEEK_BUBBLE_RIGHT;
      const bubbleLeft: number = bubbleRight - textW - SEEK_BUBBLE_PAD_H * 2;
      this.context.beginPath();
      this.context.arc(bubbleLeft + radius, focusY, radius, Math.PI / 2, Math.PI * 1.5);
      this.context.arc(bubbleRight - radius, focusY, radius, -Math.PI / 2, Math.PI / 2);
      this.context.closePath();
      this.context.fillStyle = SEEK_BUBBLE_BG;
      this.context.fill();
      this.context.fillStyle = SEEK_BUBBLE_TEXT;
      this.context.textAlign = 'left';
      this.context.textBaseline = 'middle';
      this.context.fillText(label, bubbleLeft + SEEK_BUBBLE_PAD_H, focusY);
      // 画布状态复位：textBaseline 回 bottom（drawLyricLine 的入口约定值）
      this.context.textBaseline = 'bottom';
    }
  }

  hasLrc(): boolean {
    return this.mLrcEntryList && this.mLrcEntryList.length > 0;
  }

  getOffset(line: number): number {
    // O(1) 查表（把 Σ 换成前缀和 topOffset）：
    //   Top:    Σ_{i<line}(normH+sub+divider) + (curH-normH)/2
    //   Middle: Σ_{i<line}(normH+sub+divider) + curH/2 + sub/2 + divider
    const layouts: LrcLineLayout[] = this.ensureLayout();
    if (line < 0 || line >= layouts.length) {
      return 0;
    }
    const layout: LrcLineLayout = layouts[line];
    switch (this.lyricTopPosition) {
      case LyricTopPosition.Top:
        return layout.topOffset + (layout.heightCurrent - layout.heightNormal) / 2;
      case LyricTopPosition.Middle:
        return layout.topOffset + layout.heightCurrent / 2 + layout.subHeight / 2 + this.mDividerHeight;
      default:
        return 0;
    }
  }

  smoothScrollTo(line: number): void {
    this.startAnimator(this.getOffset(line));
  }

  /** 歌词内容变化：停掉在跑的动画与唤醒，瞬时对齐到当前行（切歌不滑行） */
  @SyncMonitor('mLrcEntryList')
  onLyricUpdated(m: IMonitor): void {
    this.cancelWake();
    // 歌词换批：行高 / 折行 / 副行截断全变了，布局缓存必须失效
    this.invalidateLayout();
    // 切歌 / 换词：彻底退出浏览态（随后的 alignImmediately 瞬时对齐，无浏览残留）
    this.cancelBrowseReturn();
    this.browsing = false;
    this.seekPreviewLine = NONE_LINE;
    this.lastTickMs = this.lyricMilliSecondsTime;
    this.baseLocalMs = Date.now();
    if (!this.pageActive) {
      // 歌词在后台到达（滑切窗口内常见）：只记账；全量布局重建 + 绘制留到激活时一次做完
      return;
    }
    this.alignImmediately();
    this.scheduleWake();
    // 新歌词可能是逐字轨：循环按新条件启停
    this.syncWordSweep();
  }

  /**
   * 可见性翻转（pageActive @SyncMonitor）。
   * 激活：单次瞬时对齐 + 排换行唤醒（Swiper settle 后落位，一次 ~5-20ms）。
   * 失活：停唤醒、退浏览态、冻结在途补间 —— 滑切动画期间零绘制零定时器。
   */
  @SyncMonitor('pageActive')
  onActiveChanged(m: IMonitor): void {
    if (this.pageActive) {
      this.alignImmediately();
      this.scheduleWake();
    } else {
      this.cancelWake();
      this.cancelBrowseReturn();
      this.browsing = false;
      this.seekPreviewLine = NONE_LINE;
      if (this.animator !== null) {
        this.animator.pause();
      }
    }
    // 可见性翻转：激活时循环随条件开跑，失活一帧内自停（滑切动画期间零定时器）
    this.syncWordSweep();
  }

  /**
   * 收到新的进度 tick（500ms 一次）。
   *
   * 只把 tick 当锚点用：记下「值 + 到达时刻」，然后用外推值判行。
   * 换行是否发生由外推决定，所以歌词不必等这 500ms。
   */
  @SyncMonitor('lyricMilliSecondsTime')
  onTimeUpdated(m: IMonitor): void {
    const tickMs: number = this.lyricMilliSecondsTime;
    if (tickMs !== this.lastTickMs) {
      this.lastTickMs = tickMs;
      this.baseLocalMs = Date.now();
    }
    if (!this.pageActive) {
      // 歌词页不在前台：锚点已更新，判行 / 重绘 / 唤醒全部跳过（离屏画布零成本）
      return;
    }
    this.judgeAndDraw(this.audioNow());
    this.scheduleWake();
    // 兜底：循环因瞬时条件消失而停掉时，随 tick 复活（O(1) 幂等）
    this.syncWordSweep();
  }

  /**
   * 当前时间所在行。
   *
   * 二分查「最后一个 lineStartTime <= milliSeconds」的行 —— 天然左闭右开：
   * 在下一行起点那一刻就已经切到下一行（右边界取 `>=` 会把上一行
   * 多留一个 tick）。不依赖 lineDuration，重复时间标签（duration=0）的行
   * 也能被正确命中；复杂度 O(log n)（每次判行都调）。
   *
   * 返回 NONE_LINE 表示「时间在第一行之前」（前奏），调用方据此不高亮任何行。
   */
  findShowLine(milliSeconds: number): number {
    const list: Array<LrcEntry> = this.mLrcEntryList;
    if (!list || list.length === 0) {
      return NONE_LINE;
    }
    let lo: number = 0;
    let hi: number = list.length - 1;
    let found: number = NONE_LINE;
    while (lo <= hi) {
      const mid: number = (lo + hi) >> 1;
      if (list[mid].lineStartTime <= milliSeconds) {
        found = mid;
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return found;
  }

  build() {
    Canvas(this.context)
      // 浏览模式：纵向拖动跟手浏览，钳位不出界；
      // 松手 3.5s 自动滚回当前演唱行。与外部 LongPressGesture（开设置弹窗）
      // 天然互斥：按住不动走长按，位移超阈值走 Pan。
      .gesture(PanGesture({ fingers: 1, direction: PanDirection.Vertical, distance: 5 })
        .onActionStart((): void => {
          if (!this.hasLrc()) {
            return;
          }
          this.enterBrowse();
          this.panStartOffsetY = this.curCanvasOffsetY;
        })
        .onActionUpdate((event: GestureEvent): void => {
          if (!this.browsing) {
            return;
          }
          // offsetY 是从手势开始的累计位移：直接叠加在起始偏移上（跟手）
          const nextOffset: number = this.clampBrowseOffset(this.panStartOffsetY + event.offsetY);
          // 拖动跳转开启：先按新偏移更新目标行（预览高亮 / 时间胶囊与拖动同步不滞后）
          this.updateSeekPreview(nextOffset);
          this.drawContent(nextOffset);
        })
        .onActionEnd((): void => {
          if (!this.browsing) {
            return;
          }
          // 拖动跳转：目标行已激活、非当前演唱行（同行守卫——微误触不重放本行）
          // 且仍在歌词范围内时，松手回调宿主跳转（宿主 seek 后进度回流，经
          // judgeAndDraw 更新 mCurrentLine）；随后 exitBrowse 平滑滚到新行
          if (this.dragSeekEnabled && this.seekPreviewLine !== NONE_LINE
            && this.seekPreviewLine !== this.mCurrentLine
            && this.seekPreviewLine < this.mLrcEntryList.length) {
            const targetMs: number = this.mLrcEntryList[this.seekPreviewLine].lineStartTime;
            this.seekPreviewLine = NONE_LINE;
            this.onDragSeek(targetMs);
            this.exitBrowse();
            return;
          }
          this.seekPreviewLine = NONE_LINE;
          this.scheduleBrowseReturn();
        })
        .onActionCancel((): void => {
          if (this.browsing) {
            this.scheduleBrowseReturn();
          }
        }))
      // 浏览中轻点 = 立即滚回当前行（非浏览态轻点无效果，不影响外部长按）
      .gesture(TapGesture({ count: 1 })
        .onAction((): void => {
          if (this.browsing) {
            this.exitBrowse();
          }
        }))
      .onAreaChange((oldArea: Area, newArea: Area) => {
        this.viewWidth = parseAreaLength(newArea.width);
        this.viewHeight = parseAreaLength(newArea.height);
        if (parseAreaLength(oldArea.width) !== parseAreaLength(newArea.width)
          || parseAreaLength(oldArea.height) !== parseAreaLength(newArea.height)) {
          // 首次布局（oldArea 0×0）：即使未激活也画一次 —— 缓存命中场景首滑即有内容，
          // 不出现空白页；非首次尺寸变化（旋转/折叠）在未激活时只记账不画，
          // 待 onActiveChanged 激活时按新尺寸重建对齐（invalidateLayout 已置脏）。
          const firstLayout: boolean =
            parseAreaLength(oldArea.width) === 0 && parseAreaLength(oldArea.height) === 0;
          this.cancelBrowseReturn();
          this.browsing = false;
          this.seekPreviewLine = NONE_LINE;
          // 宽度变了：折行与副行截断要按新 lrcWidth 重算
          this.invalidateLayout();
          this.calculate();
          if (!this.pageActive && !firstLayout) {
            return;
          }
          // 用外推后的「当前播放位置」对齐，而不是滞后的 tick 值：
          // 尺寸变化往往伴随旋转/折叠，此刻对齐偏了一行会很显眼
          const line: number = this.findShowLine(this.audioNow());
          this.mCurrentLine = line;
          this.drawContent(-this.getOffset(line));
          this.scheduleWake();
        }
      })
  }
}
