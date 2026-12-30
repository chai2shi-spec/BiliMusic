/**
 * 热歌榜单曲行（HomePage 热歌榜页签，@ReusableV2 独立组件）：
 * 序号列（前三高亮）+ 96px 方图 + 标题/歌手·时长双行，整行点按回调父级
 * 实时搜 B 站匹配播放（playHotSongAt，无连播链）。匹配中的行行尾转圈反馈。
 *
 * @ReusableV2（TrackItem 同款纪律）：列表 LazyForEach 启用节点复用 ——
 * 滚动时滑出的行进复用池、滑入侧出池复用，热歌榜百级条目滚动不反复建销节点。
 * 复用安全性：所有外部数据经 @Param 进来（复用时框架重赋值即刷新）。
 *
 * 「匹配中」指示刻意不走 @Param（LazyForEach 不会因父组件 @Local 变化重跑
 * itemGenerator，@Param matching 不会重新下推）而走 V2 域类订阅：
 * HomePage 写 STORE_HOT_MATCHING_INDEX（StoreSync 镜像进 MainUiState），
 * 本组件订阅域类 hotChartMatchingIndex —— 子组件内自成重渲染，
 * 复用节点也即时跟随（切行、清除均为全局单飞互斥）。
 */

import { NeteaseHotSong } from '../api/NeteaseApi';
import { toThumbUrl, toDynThumbUrl, formatDurationText } from '../utils/TextUtil';
import { CoverImage } from './CoverImage';
import { NAV_H_PADDING } from '../utils/NavTitleStyle';
import { ThemeState } from '../common/state/ThemeState';
import { MainUiState } from '../common/state/MainUiState';
import { UiSettingsState } from '../common/state/UiSettingsState';
import { ITEM_DISPLAY_WIDE } from '../model/MusicModels';
import { PRESS_SCALE, PRESS_ANIM_MS } from '../common/constants/InteractionConstants';
import {
  ITEM_WIDE_CARD_RADIUS,
  ITEM_WIDE_COVER_W,
  ITEM_WIDE_COVER_H,
  ITEM_WIDE_COVER_REQ_W,
  ITEM_WIDE_COVER_REQ_H,
  ITEM_WIDE_CARD_PAD_H,
  ITEM_WIDE_CARD_EDGE,
  ITEM_WIDE_CARD_GAP,
  ITEM_WIDE_CARD_BORDER_WIDTH,
  ITEM_WIDE_CARD_SHADOW_RADIUS,
  ITEM_WIDE_CARD_SHADOW_OFFSET_Y,
  ITEM_WIDE_BADGE_MARGIN,
  ITEM_WIDE_INFO_LEFT,
  ITEM_WIDE_CARD_MIN_H
} from '../common/constants/ItemWideCardTokens';
@ReusableV2
@ComponentV2
export struct HotSongRow {
  /** 榜单曲（@Param：复用时框架重赋值即刷新） */
  @Param song: NeteaseHotSong = { title: '', artist: '', durationSec: 0, coverUrl: '' };
  /** 榜位（0 起）：序号列展示 + 前三序号高亮 */
  @Param index: number = 0;
  /** 匹配中的榜位（-1 = 无）：本组件内域类订阅，见文件头注释 */
  ui: MainUiState = MainUiState.instance();
  /** 主题色深色（hex 字符串，ThemeColors 发布）：前三序号 / 转圈颜色，切主题即时跟随 */
  theme: ThemeState = ThemeState.instance();
  /** UI 设置（V2 域类订阅）：条目展示 = 16:9长条时切 16:9 卡片 */
  uiSettings: UiSettingsState = UiSettingsState.instance();
  /** 整行点按：参数回传当刻 @Param song（而非捕获下标），复用节点回调取值恒新 */
  @Param onPlay: (song: NeteaseHotSong) => void = (_song: NeteaseHotSong): void => {};
  /** 16:9 卡片按压缩放（TrackItem 同款 0.9） */
  @Local pressScale: number = 1;

  /** 是否 16:9 长条卡片模式（外观设置「条目展示」= 16:9长条） */
  @Computed
  get isWideCard(): boolean {
    return this.uiSettings.itemDisplayStyle === ITEM_DISPLAY_WIDE;
  }

  aboutToReuse(): void {
    this.pressScale = 1;
  }

  build() {
    if (this.isWideCard) {
      this.wideBody()
    } else {
      this.listBody()
    }
  }

  /** 长条模式：序号列 + 48 方图 + 标题/副行（原形态） */
  @Builder
  listBody() {
    Row({ space: 12 }) {
      Text(`${this.index + 1}`)
        .fontSize(13)
        .fontColor(this.index < 3 ? this.theme.themeDeep : $r('app.color.text_tertiary'))
        .width(24)
        .textAlign(TextAlign.Center)
      CoverImage({
        url: toThumbUrl(this.song.coverUrl, 96),
        imgWidth: 48,
        imgHeight: 48,
        imgRadius: 8,
        altText: this.song.title
      })
      Column() {
        Text(this.song.title)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(`${this.song.artist} · ${formatDurationText(this.song.durationSec)}`)
          .fontSize(11)
          .fontColor($r('app.color.text_tertiary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 3 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      // 行尾不放常驻播放键（整行点按即播）：仅匹配中的行在行尾给转圈反馈
      if (this.ui.hotChartMatchingIndex === this.index) {
        LoadingProgress()
          .width(18)
          .height(18)
          .color(this.theme.themeDeep)
      }
    }
    .width('100%')
    // 左右让位 NAV_H_PADDING 基线：与搜索框行 / chip 条 / 播放全部 CTA 同一条
    // 水平缘（TrackItem / SkeletonTrackItem 同款 16vp），序号不贴屏幕左缘。
    .padding({ left: NAV_H_PADDING, right: NAV_H_PADDING, top: 10, bottom: 10 })
    .alignItems(VerticalAlign.Center)
    .stateStyles({
      pressed: { .backgroundColor($r('app.color.press_overlay')) },
      normal: { .backgroundColor(Color.Transparent) }
    })
    .hoverEffect(HoverEffect.Highlight)
    .onClick((): void => {
      this.onPlay(this.song);
    })
  }

  /**
   * 16:9 长条卡片模式（TrackItem.wideBody 同构）：左侧 188×106 全出血 16:9
   * 封面 + 左上角榜位角标（前三主题色实底），右侧标题两行 + 副行 + 匹配中转圈。
   * 卡片 bg_card 底 + 1vp 边框 + 12 圆角 + 轻阴影；外壳 padding 提供 12 页边距
   * 与 4 行距。
   */
  @Builder
  wideBody() {
    Column() {
      Row() {
        Stack({ alignContent: Alignment.TopStart }) {
          CoverImage({
            url: toDynThumbUrl(this.song.coverUrl, ITEM_WIDE_COVER_REQ_W, ITEM_WIDE_COVER_REQ_H),
            imgRadius: 0,
            fillParent: true,
            altText: this.song.title
          })
          Text(`${this.index + 1}`)
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor(this.index < 3 ? this.theme.themeDeep : '#99000000')
            .borderRadius(4)
            .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            .margin(ITEM_WIDE_BADGE_MARGIN)
            .maxLines(1)
        }
        .width(ITEM_WIDE_COVER_W)
        .height(ITEM_WIDE_COVER_H)

        Column() {
          Text(this.song.title)
            .fontSize(14)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(18)
            .width('100%')
          Text(`${this.song.artist} · ${formatDurationText(this.song.durationSec)}`)
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(17)
            .width('100%')
            .margin({ top: 4 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .margin({ left: ITEM_WIDE_INFO_LEFT })

        if (this.ui.hotChartMatchingIndex === this.index) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color(this.theme.themeDeep)
            .margin({ left: 4 })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: ITEM_WIDE_CARD_MIN_H })
      .padding({ left: 0, right: ITEM_WIDE_CARD_PAD_H, top: 0, bottom: 0 })
      .backgroundColor($r('app.color.bg_card'))
      .borderRadius(ITEM_WIDE_CARD_RADIUS)
      .clip(true)
      .border({ width: ITEM_WIDE_CARD_BORDER_WIDTH, color: $r('app.color.bg_divider') })
      .shadow({
        radius: ITEM_WIDE_CARD_SHADOW_RADIUS,
        color: $r('app.color.shadow_color'),
        offsetX: 0,
        offsetY: ITEM_WIDE_CARD_SHADOW_OFFSET_Y
      })
      .scale({ x: this.pressScale, y: this.pressScale })
      .animation({ duration: PRESS_ANIM_MS, curve: Curve.EaseOut })
      .hoverEffect(HoverEffect.Highlight)
      .onTouch((event: TouchEvent): void => {
        if (event.type === TouchType.Down) {
          this.pressScale = PRESS_SCALE;
        } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
          this.pressScale = 1;
        }
      })
      .onClick((): void => {
        this.onPlay(this.song);
      })
    }
    .width('100%')
    .padding({
      left: ITEM_WIDE_CARD_EDGE,
      right: ITEM_WIDE_CARD_EDGE,
      top: ITEM_WIDE_CARD_GAP / 2,
      bottom: ITEM_WIDE_CARD_GAP / 2
    })
  }
}
