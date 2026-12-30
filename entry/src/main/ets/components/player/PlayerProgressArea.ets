/**
 * 播放页进度区（独立子组件）：
 * 进度条四分支（经典 Slider / 流光 / 波点 / 频谱，设置 → 外观可切）+ 双侧时间行。
 *
 * 独立成组件的原因：STORE_PROGRESS 播放中每 500ms 推送一次，进度订阅
 * （@StorageLink + @Watch）必须圈死在本组件小子树内 ——
 *   · 500ms 快照驱动的重渲染被圈死在本组件内（进度条 + 两个时间标签）；
 *   · 控制区其余部分播放期间零重渲染；
 *   · 紧凑模式（阔折叠外屏）下本组件整体不挂载，订阅与插值随卸载注销。
 *
 * 进度插值：500ms 快照 + 520ms 线性插值（animateTo 反复重定目标，滑块匀速
 * 连续推进而非半秒一跳；属性差值插值走渲染管线，JS 侧每秒只跑两次状态写入）；
 * 大跳（seek / 切歌）duration 0 直接落位不扫动。
 *
 * 进度条交互仍为「拖动本地跟随、松手才 seek」：拖动期间 STORE_PROGRESS 照常
 * 更新，由 dragging + dragValue 隔离，插值动画在拖动中暂停。
 */

import {
  Track,
  VideoChapter,
  PROGRESS_STYLE_SHIMMER,
  PROGRESS_STYLE_PULSE,
  PROGRESS_STYLE_WAVE
} from '../../model/MusicModels';
import { MusicPlayer } from '../../player/MusicPlayer';
import { StyleConstants } from '../../common/constants/StyleConstants';
import { BreakpointConstants } from '../../common/constants/BreakpointConstants';
import { BreakpointType } from '../../common/utils/BreakpointSystem';
import { PlayerConstants } from '../../common/constants/PlayerConstants';
import { ShimmerProgressBar } from './ShimmerProgressBar';
import { PulseDotProgressBar } from './PulseDotProgressBar';
import { WaveBarsProgressBar } from './WaveBarsProgressBar';
import { ProgressMath, PROGRESS_MARK_WIDTH_VP, PROGRESS_MARK_HEIGHT_VP, PROGRESS_MARK_COLOR } from './ProgressMath';
import { LayoutState } from '../../common/state/LayoutState';
import { PlayerState } from '../../common/state/PlayerState';
import { PlayerOverlayState } from '../../common/state/PlayerOverlayState';
import { UiSettingsState } from '../../common/state/UiSettingsState';

function formatTime(totalSeconds: number): string {
  const s: number = Math.max(0, Math.floor(totalSeconds));
  const m: number = Math.floor(s / 60);
  const r: number = s % 60;
  return `${m}:${r < 10 ? '0' : ''}${r}`;
}

/** 进度插值时长（ms）：progress 按 500ms 分桶推送，插值略长避免步进感 */
const PROGRESS_TWEEN_MS: number = 520;
/** 判定「大跳」的阈值（秒）：超过视为 seek / 切歌，直接落位不做扫动 */
const PROGRESS_JUMP_SEC: number = 2;

@ComponentV2
export struct PlayerProgressArea {
  layout: LayoutState = LayoutState.instance();
  playerState: PlayerState = PlayerState.instance();
  overlayState: PlayerOverlayState = PlayerOverlayState.instance();
  settings: UiSettingsState = UiSettingsState.instance();
  @Computed
  get currentBreakpoint(): string {
    return this.layout.currentBreakpoint;
  }

  /** 播放进度（秒，500ms 分桶推送）：只读订阅，播放内核 MusicPlayer 唯一写入 */
  @Computed
  get progress(): number {
    return this.playerState.progress;
  }

  @Computed
  get duration(): number {
    return this.playerState.duration;
  }

  @Computed
  get currentTrack(): Track | null {
    return this.playerState.currentTrack;
  }

  /**
   * 播放页进度条样式（设置页镜像）：SHIMMER（流光）/ PULSE（波点）/ WAVE（频谱）
   * 走自绘分支，其余取值（含未知值）回落经典 Slider —— 交互契约四档一致。
   */
  @Computed
  get progressStyle(): string {
    return this.overlayState.progressStyle;
  }

  /**
   * 当前曲目章节分段（ChapterStore 按曲写入）：驱动四款进度条的刻度层；
   * 只在切歌/加载完成时变化，不影响本组件 500ms 进度重渲染节奏。
   */
  @Computed
  get chapters(): VideoChapter[] {
    return this.playerState.videoChapters;
  }

  /** 「分段列表」入口开关（设置页镜像，默认关）：关 = 进度条不画分段刻度 */
  @Computed
  get chaptersEntryEnabled(): boolean {
    return this.settings.chaptersEntryEnabled;
  }

  /** 拖动隔离：拖动中滑块显示 dragValue，松手恢复跟随插值进度 */
  @Local dragging: boolean = false;
  @Local dragValue: number = 0;
  /** 进度条平滑显示值（本动画独占）：播放中由 onProgressTick 插值驱动 */
  @Local sliderValue: number = 0;
  /** 进度条拖拽反馈缩放（本动画独占） */
  @Local trackScale: number = 1;
  /** 经典 Slider 分支叠加层实测宽度（vp）：刻度定位数据源 */
  @Local classicMarkWidth: number = 0;

  private player: MusicPlayer = MusicPlayer.getInstance();

  aboutToAppear(): void {
    this.sliderValue = this.progress;
  }

  /** Area 尺寸（Length）→ vp 数值；资源型（理论上不会出现）按 0 兜底 */
  private toVp(v: Length): number {
    return ProgressMath.toVp(v);
  }

  /**
   * 章节分段刻度集（秒）：各章节起点，跳过 0（与进度条左缘重合无意义），
   * 超出时长的丢弃（分 P 缩放等边界下防右缘堆叠）；入口开关关闭时恒空
   *（开关统一控制章节相关 UI：功能行入口 + 进度条刻度）。
   */
  private chapterMarks(): number[] {
    if (!this.chaptersEntryEnabled) {
      return [];
    }
    const marks: number[] = [];
    const dur: number = this.effectiveDuration();
    for (let i: number = 0; i < this.chapters.length; i++) {
      const from: number = this.chapters[i].from;
      if (from > 0 && from < dur) {
        marks.push(from);
      }
    }
    return marks;
  }

  /**
   * 进度写入（500ms 一次）→ 520ms 线性插值：animateTo 反复重定目标，
   * 滑块匀速连续推进而非半秒一跳；拖动中不插值（滑块跟手指）；
   * 大跳（seek / 切歌）duration 0 直接落位。
   */
  @Monitor('progress')
  private onProgressTick(mon: IMonitor): void {
    if (this.dragging) {
      return;
    }
    const target: number = this.progress;
    const jump: number = Math.abs(target - this.sliderValue);
    const duration: number = jump > PROGRESS_JUMP_SEC ? 0 : PROGRESS_TWEEN_MS;
    this.getUIContext().animateTo({ duration: duration, curve: Curve.Linear }, (): void => {
      this.sliderValue = target;
    });
  }

  /** 拖拽开始：进度条轻微放大（独立 animateTo，不与插值共用通道） */
  private scaleUpTrack(): void {
    this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, (): void => {
      this.trackScale = 1.04;
    });
  }

  /** 松手：先落位显示值，再关键帧回弹（轻微下探 → 回 1） */
  private bounceBackTrack(value: number): void {
    this.getUIContext().animateTo({ duration: 0 }, (): void => {
      this.sliderValue = value;
    });
    this.getUIContext().keyframeAnimateTo({ iterations: 1 }, [
      {
        duration: 0,
        event: (): void => {
          this.trackScale = 1.04;
        }
      },
      {
        duration: 150,
        curve: Curve.EaseOut,
        event: (): void => {
          this.trackScale = 0.99;
        }
      },
      {
        duration: 130,
        curve: Curve.EaseOut,
        event: (): void => {
          this.trackScale = 1;
        }
      }
    ]);
  }

  /**
   * 生效总时长：AVPlayer 的 durationUpdate 在部分流上拿不到值，
   * 回退曲目自带时长，否则 max=0 时拖动手势按 0 换算、seek 永远是 0 秒。
   */
  private effectiveDuration(): number {
    if (this.duration > 0) {
      return this.duration;
    }
    // ?. 同时兜住 null / undefined（@StorageLink 运行时可能送 undefined）
    return this.currentTrack?.duration ?? 0;
  }

  /**
   * 直播条目（isLive）：实时流没有总时长，进度条 / 拖拽 / 剩余时间全部无
   * 意义（seek 对直播会被服务端拉回或拒绝）——进度区降级为
   * 「直播中」徽标 + 已收听时长（STORE_PROGRESS 对直播从起播累计推进）。
   */
  private isLivePlaying(): boolean {
    return this.currentTrack !== null && this.currentTrack.isLive === true;
  }

  // ===== 自绘进度条（流光 / 波点 / 频谱）的拖拽回调 =====
  // 交互契约与经典 Slider 完全一致：按下/拖动只写本地隔离值，松手才 seek。

  /** 自绘条按下：进入拖拽隔离（视觉反馈由子组件自理，父只置位） */
  private onBarDragStart(): void {
    this.dragging = true;
  }

  /** 自绘条拖动：本地跟随，不写播放进度 */
  private onBarDragMove(sec: number): void {
    this.dragValue = sec;
  }

  /** 自绘条松手 / 点按定位：交给播放内核；显示值直接落位（trackScale 无视觉、等效空跑） */
  private onBarDragEnd(sec: number): void {
    this.dragging = false;
    if (this.effectiveDuration() > 0) {
      this.player.seek(sec);
    }
    this.bounceBackTrack(sec);
  }

  build() {
    Column() {
      // 直播条目：实时流无总时长，进度条 / 拖拽 / 剩余时间无意义 → 直播徽标 + 已收听时长
      if (this.isLivePlaying()) {
        Row({ space: 6 }) {
          Circle({ width: 8, height: 8 })
            .fill('#FF4D4F')
          Text('直播中')
            .fontColor($r('app.color.play_text_color'))
            .fontSize($r('app.float.singer_title_sm'))
            .fontFamily(PlayerConstants.FONT_FAMILY_BLACK)
            .lineHeight('14vp')
          Text(`已收听 ${formatTime(this.progress)}`)
            .fontColor($r('app.color.play_text_color'))
            .fontSize($r('app.float.singer_title_sm'))
            .fontFamily(PlayerConstants.FONT_FAMILY_BLACK)
            .lineHeight('14vp')
        }
        .width(StyleConstants.FULL_WIDTH)
        .justifyContent(FlexAlign.Center)
      } else {
      // 进度条四分支（设置 → 外观「播放页进度条样式」）：三种自绘样式共用
      // value/max/拖拽回调契约，经典 Slider 保持原样（含未知值兜底）。
      if (this.progressStyle === PROGRESS_STYLE_SHIMMER) {
        ShimmerProgressBar({
          value: this.dragging ? this.dragValue : this.sliderValue,
          max: this.effectiveDuration(),
          marks: this.chapterMarks(),
          onSeekStart: (): void => {
            this.onBarDragStart();
          },
          onSeekMove: (sec: number): void => {
            this.onBarDragMove(sec);
          },
          onSeekEnd: (sec: number): void => {
            this.onBarDragEnd(sec);
          }
        })
          .margin({
            left: new BreakpointType<Resource>({
              sm: $r('app.float.slider_margin_sm'),
              md: $r('app.float.slider_margin_md'),
              lg: $r('app.float.slider_margin_lg')
            }).getValue(this.currentBreakpoint),
            right: new BreakpointType<Resource>({
              sm: $r('app.float.slider_margin_sm'),
              md: $r('app.float.slider_margin_md'),
              lg: $r('app.float.slider_margin_lg')
            }).getValue(this.currentBreakpoint)
          })
      } else if (this.progressStyle === PROGRESS_STYLE_PULSE) {
        PulseDotProgressBar({
          value: this.dragging ? this.dragValue : this.sliderValue,
          max: this.effectiveDuration(),
          marks: this.chapterMarks(),
          onSeekStart: (): void => {
            this.onBarDragStart();
          },
          onSeekMove: (sec: number): void => {
            this.onBarDragMove(sec);
          },
          onSeekEnd: (sec: number): void => {
            this.onBarDragEnd(sec);
          }
        })
          .margin({
            left: new BreakpointType<Resource>({
              sm: $r('app.float.slider_margin_sm'),
              md: $r('app.float.slider_margin_md'),
              lg: $r('app.float.slider_margin_lg')
            }).getValue(this.currentBreakpoint),
            right: new BreakpointType<Resource>({
              sm: $r('app.float.slider_margin_sm'),
              md: $r('app.float.slider_margin_md'),
              lg: $r('app.float.slider_margin_lg')
            }).getValue(this.currentBreakpoint)
          })
      } else if (this.progressStyle === PROGRESS_STYLE_WAVE) {
        WaveBarsProgressBar({
          value: this.dragging ? this.dragValue : this.sliderValue,
          max: this.effectiveDuration(),
          marks: this.chapterMarks(),
          onSeekStart: (): void => {
            this.onBarDragStart();
          },
          onSeekMove: (sec: number): void => {
            this.onBarDragMove(sec);
          },
          onSeekEnd: (sec: number): void => {
            this.onBarDragEnd(sec);
          }
        })
          .margin({
            left: new BreakpointType<Resource>({
              sm: $r('app.float.slider_margin_sm'),
              md: $r('app.float.slider_margin_md'),
              lg: $r('app.float.slider_margin_lg')
            }).getValue(this.currentBreakpoint),
            right: new BreakpointType<Resource>({
              sm: $r('app.float.slider_margin_sm'),
              md: $r('app.float.slider_margin_md'),
              lg: $r('app.float.slider_margin_lg')
            }).getValue(this.currentBreakpoint)
          })
      } else {
        // 经典 Slider + 章节分段刻度叠加层：Slider 无自绘入口，用同尺寸 Stack
        // 叠一层细白竖条（中线对齐各分段起点）；叠加层 hitTestBehavior
        // Transparent 不吃触摸，拖拽/点按仍全部归 Slider。
        Stack() {
          Slider({
            min: 0,
            max: Math.max(1, this.effectiveDuration()),
            step: 1,
            style: SliderStyle.OutSet,
            value: this.dragging ? this.dragValue : this.sliderValue
          })
            .selectedColor($r('app.color.slider_select'))
            .trackColor($r('app.color.slider_track'))
            .scale({ x: this.trackScale, y: this.trackScale })
            .onChange((value: number, mode: SliderChangeMode): void => {
              if (mode === SliderChangeMode.Begin) {
                // 按下：只动本地滑块并轻微放大，不写播放进度
                this.dragging = true;
                this.dragValue = value;
                this.scaleUpTrack();
                return;
              }
              if (mode === SliderChangeMode.Moving) {
                this.dragValue = value;
                return;
              }
              // 松手 / 点击定位：交给播放内核，进度条回弹
              this.dragging = false;
              if (this.effectiveDuration() > 0) {
                this.player.seek(value);
              }
              this.bounceBackTrack(value);
            })
            .height($r('app.float.slider_height'))

          // 章节分段刻度叠加层（时长未知/无分段不渲染）
          if (this.effectiveDuration() > 0 && this.chapterMarks().length > 0) {
            Stack() {
              ForEach(this.chapterMarks(), (m: number, _i: number) => {
                Column() {}
                  .width(PROGRESS_MARK_WIDTH_VP)
                  .height(PROGRESS_MARK_HEIGHT_VP)
                  .borderRadius(PROGRESS_MARK_WIDTH_VP / 2)
                  .backgroundColor(PROGRESS_MARK_COLOR)
                  .position({
                    x: ProgressMath.markX(this.classicMarkWidth, m, this.effectiveDuration()),
                    y: 0
                  })
              }, (m: number, i: number) => `${i}_${m}`)
            }
            .width(StyleConstants.FULL_WIDTH)
            .height(PROGRESS_MARK_HEIGHT_VP)
            .hitTestBehavior(HitTestMode.Transparent)
            .onAreaChange((_old: Area, n: Area): void => {
              const w: number = this.toVp(n.width);
              if (w > 0) {
                this.classicMarkWidth = w;
              }
            })
          }
        }
        .width(StyleConstants.FULL_WIDTH)
        .height($r('app.float.slider_height'))
        .margin({
          left: new BreakpointType<Resource>({
            sm: $r('app.float.slider_margin_sm'),
            md: $r('app.float.slider_margin_md'),
            lg: $r('app.float.slider_margin_lg')
          }).getValue(this.currentBreakpoint),
          right: new BreakpointType<Resource>({
            sm: $r('app.float.slider_margin_sm'),
            md: $r('app.float.slider_margin_md'),
            lg: $r('app.float.slider_margin_lg')
          }).getValue(this.currentBreakpoint)
        })
      }
      Row() {
        Text(formatTime(this.dragging ? this.dragValue : this.sliderValue))
          .fontColor($r('app.color.play_text_color'))
          .fontSize($r('app.float.singer_title_sm'))
          .fontFamily(PlayerConstants.FONT_FAMILY_BLACK)
          .lineHeight('14vp')
        Text(formatTime(this.effectiveDuration()))
          .fontColor($r('app.color.play_text_color'))
          .fontSize($r('app.float.singer_title_sm'))
          .fontFamily(PlayerConstants.FONT_FAMILY_BLACK)
          .lineHeight('14vp')
      }
      .width(StyleConstants.FULL_WIDTH)
      .justifyContent(FlexAlign.SpaceBetween)
      }
    }
    .margin({
      top: $r('app.float.slider_margin_top'),
      bottom: this.currentBreakpoint === BreakpointConstants.BREAKPOINT_LG ?
      $r('app.float.slider_margin_bottom_lg') : $r('app.float.slider_margin_bottom')
    })
  }
}
