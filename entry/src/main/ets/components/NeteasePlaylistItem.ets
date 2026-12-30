/**
 * 热门歌单列表项（首页「热门歌单」netease tab 专用，双模式）。
 *
 * 与「条目展示」设置（长条 / 大封面）联动，版式分别对齐工程既有单曲组件：
 *   · NeteasePlaylistRow（长条模式）—— TrackItem 同款行：64vp 圆角封面 +
 *     16sp 双行歌单名 + 13sp 副行「N播放 · N首」，整行点击，按压 0.9 缩放；
 *   · NeteasePlaylistCard（大封面模式）—— TrackCard 同款卡：整卡宽方形封面
 *     （radius 10）+ 13sp 两行名 + 12sp 副题，按压 0.96 收敛档缩放。
 *
 * 两模式点击都 push 'NeteasePlaylist' 预览页（网格行已有的 id / 名称 / 封面
 * 作首帧兜底传入，真值由预览页现拉覆盖）。组件为网易云专用，不做通用化：
 * 路由跳转直接内置，不向父页面回调。
 *
 * 与 TrackItem / TrackCard 的差异（有意）：无「⋯」菜单（歌单没有曲目级
 * 菜单动作）、无入场错峰（TrackCard 同样没有，滚动懒加载为主）、无正在
 * 播放高亮（歌单不是可播条目）。
 */

import { NeteasePlaylistSummary } from '../api/NeteaseApi';
import { toThumbUrl, toDynThumbUrl } from '../utils/TextUtil';
import { CoverImage } from './CoverImage';
import { NavStackHolder } from '../service/NavStackHolder';
import { NeteasePlaylistRouteParam } from '../service/NavRouteParams';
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
  ITEM_WIDE_INFO_LEFT,
  ITEM_WIDE_CARD_MIN_H
} from '../common/constants/ItemWideCardTokens';

/** 大封面卡按压缩放：比行内 0.9 收敛（大卡面缩 0.9 视觉过猛，TrackCard 同款） */
const CARD_PRESS_SCALE: number = 0.96;

/** 播放量 → 1.2万 口径（PlaylistImportPage / CollectionDetailPage 同款） */
function formatPlayCount(n: number): string {
  if (n >= 100000000) {
    return `${(n / 100000000).toFixed(1)}亿`;
  }
  if (n >= 10000) {
    return `${(n / 10000).toFixed(1)}万`;
  }
  return `${n}`;
}

/** 副行文本：「N播放 · N首」（两模式共用同一口径） */
function subtitleOf(p: NeteasePlaylistSummary): string {
  return `${formatPlayCount(p.playCount)}播放 · ${p.trackCount}首`;
}

/** 点击：进 NeteasePlaylist 预览页（首帧兜底参数 = 网格行已有数据） */
function openPlaylistPreview(p: NeteasePlaylistSummary): void {
  NavStackHolder.push('NeteasePlaylist',
    new NeteasePlaylistRouteParam(p.id, p.name, p.coverUrl));
}

/** @Param 缺省兜底（@Param 需本地初始化；调用方总会传 summary 覆盖） */
function emptySummary(): NeteasePlaylistSummary {
  return {
    id: '',
    name: '',
    coverUrl: '',
    trackCount: 0,
    playCount: 0,
    creatorName: ''
  };
}

/**
 * 长条模式行（TrackItem 同款版式）：
 * 封面 64（高度预算 = 名字两行 lineHeight(21)×2 + 间距 4 + 副行 lineHeight(17)
 * = 63 ≤ 64，短名单行时行高不变），名字双行省略，副行「N播放 · N首」。
 */
@ReusableV2
@ComponentV2
export struct NeteasePlaylistRow {
  @Param summary: NeteasePlaylistSummary = emptySummary();
  /** 按压缩放（独立动画状态，本行独占，TrackItem 同款） */
  @Local pressScale: number = 1;

  /**
   * 复用兜底（@ReusableV2）：按压中途被回收进复用池的节点 pressScale 停在
   * 0.9（Touch Up 未到点），不复位会渲染成缩小行；外部数据全走 @Param，
   * 复用时框架重赋值即刷新，无需额外处理。
   */
  aboutToReuse(): void {
    this.pressScale = 1;
  }

  build() {
    Row() {
      // 64vp 显示位按 2x 请求图床缩略图（网易云图床不在 hdslb 域，
      // toThumbUrl 原样返回）；加载中 / 失败由 CoverImage 兜浅粉占位
      CoverImage({
        url: toThumbUrl(this.summary.coverUrl, 128),
        imgWidth: 64,
        imgHeight: 64,
        imgRadius: 8,
        altText: this.summary.name
      })

      Column() {
        Text(this.summary.name)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .lineHeight(21)
          .width('100%')
        Text(subtitleOf(this.summary))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .lineHeight(17)
          .width('100%')
          .margin({ top: 4 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 12 })
    }
    .width('100%')
    .padding({ left: 16, right: 4, top: 10, bottom: 10 })
    // 按压反馈＝纯缩放形变（0.9 / 150ms EaseOut，TrackItem 同款）：
    // .scale() + 紧跟 .animation() 且位于链尾，只接管按压缩放。
    .scale({ x: this.pressScale, y: this.pressScale })
    .animation({ duration: PRESS_ANIM_MS, curve: Curve.EaseOut })
    .hoverEffect(HoverEffect.Highlight)
    // onTouch 只回写缩放状态、不消费事件：onClick 照常在抬起时触发
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.pressScale = PRESS_SCALE;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.pressScale = 1;
      }
    })
    .onClick((): void => {
      openPlaylistPreview(this.summary);
    })
  }
}

/**
 * 16:9 长条卡片模式（外观设置「条目展示」= 16:9长条，TrackItem.wideBody 同构）：
 * 左侧 188×106 全出血 16:9 封面（圆角由卡根 clip 裁出，imgRadius 0），右侧
 * 歌单名两行 + 副行「N播放 · N首」。卡片 bg_card 底 + 1vp 边框 + 12 圆角 +
 * 轻阴影；外壳 padding 提供 12 页边距与 4 行距（inlineCard 时左右归零，由
 * 双列/多列父 Row 提供页边距）。
 */
@ReusableV2
@ComponentV2
export struct NeteasePlaylistWideCard {
  @Param summary: NeteasePlaylistSummary = emptySummary();
  /** 双列/多列槽位内联：true 时左右页边距归零，由所在行统一提供 */
  @Param inlineCard: boolean = false;
  @Local pressScale: number = 1;

  aboutToReuse(): void {
    this.pressScale = 1;
  }

  build() {
    Column() {
      Row() {
        Stack() {
          CoverImage({
            url: toDynThumbUrl(this.summary.coverUrl, ITEM_WIDE_COVER_REQ_W, ITEM_WIDE_COVER_REQ_H),
            imgRadius: 0,
            fillParent: true,
            altText: this.summary.name
          })
        }
        .width(ITEM_WIDE_COVER_W)
        .height(ITEM_WIDE_COVER_H)

        Column() {
          Text(this.summary.name)
            .fontSize(14)
            .fontColor($r('app.color.text_primary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .lineHeight(18)
            .width('100%')
          Text(subtitleOf(this.summary))
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(2)
            .lineHeight(17)
            .width('100%')
            .margin({ top: 4 })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .margin({ left: ITEM_WIDE_INFO_LEFT })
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
        openPlaylistPreview(this.summary);
      })
    }
    .width('100%')
    .padding({
      left: this.inlineCard ? 0 : ITEM_WIDE_CARD_EDGE,
      right: this.inlineCard ? 0 : ITEM_WIDE_CARD_EDGE,
      top: ITEM_WIDE_CARD_GAP / 2,
      bottom: ITEM_WIDE_CARD_GAP / 2
    })
  }
}

/**
 * 大封面模式卡（TrackCard 同款版式）：整卡宽方形封面（Stack aspectRatio 1，
 * radius 10）+ 两行名区（外层定高 34 锁两行、内层锁 lineHeight）+ 副题。
 */
@ReusableV2
@ComponentV2
export struct NeteasePlaylistCard {
  @Param summary: NeteasePlaylistSummary = emptySummary();
  /** 按压缩放（TrackCard 同款收敛档 0.96） */
  @Local pressScale: number = 1;

  /**
   * 复用兜底（@ReusableV2，NeteasePlaylistRow 同款）：按压中途回收的节点
   * pressScale 停在 0.96，不复位会渲染成缩小卡。
   */
  aboutToReuse(): void {
    this.pressScale = 1;
  }

  build() {
    Column() {
      Stack() {
        CoverImage({
          // 360 按高清缩略图请求（网易云图床不在 hdslb 域，toThumbUrl 原样返回）
          url: toThumbUrl(this.summary.coverUrl, 360),
          imgRadius: 10,
          fillParent: true,
          altText: this.summary.name
        })
      }
      .width('100%')
      .aspectRatio(1)

      // 两行名区（TrackCard 同款：外层定高 34 锁两行、内层锁 lineHeight 17）
      Column() {
        Text(this.summary.name)
          .fontSize(13)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .lineHeight(17)
          .width('100%')
      }
      .height(34)
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .margin({ top: 6 })

      Text(subtitleOf(this.summary))
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'))
        .maxLines(1)
        .width('100%')
        .margin({ top: 2 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    // 网格行距：卡底统一 12vp（TrackCard 同款）
    .margin({ bottom: 12 })
    // 按压反馈＝纯缩放形变（0.96 / 150ms EaseOut，TrackCard 同款）
    .scale({ x: this.pressScale, y: this.pressScale })
    .animation({ duration: PRESS_ANIM_MS, curve: Curve.EaseOut })
    .hoverEffect(HoverEffect.Highlight)
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down) {
        this.pressScale = CARD_PRESS_SCALE;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.pressScale = 1;
      }
    })
    .onClick((): void => {
      openPlaylistPreview(this.summary);
    })
  }
}
