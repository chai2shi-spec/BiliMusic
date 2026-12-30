/**
 * 16:9 长条卡片规格（条目展示 → 16:9长条，照搬 PiLink ItemCardTokens 长条部分）。
 *
 * TrackItem（16:9 宽卡片分支）/ SkeletonTrackItem（16:9 骨架）/ 各页双列适配
 * 共用，一处改口径全局生效。
 *
 *   · 卡根圆角 12；封面 188×106 左侧全出血（16:9 近似，圆角由卡根 clip 裁出）；
 *   · 卡内边距 左右 10、上下 0（由封面撑出卡高）；
 *   · 外壳页边距 12、卡片行距 4（上下各 2）；
 *   · 1vp 边框 bg_divider + 轻阴影 radius 4 / offsetY 2。
 */

/** 卡根圆角 */
export const ITEM_WIDE_CARD_RADIUS: number = 12;

/** 长条封面宽（左侧全出血，188 = 106×16/9 取整） */
export const ITEM_WIDE_COVER_W: number = 188;

/** 长条封面高（撑满卡内容高 106） */
export const ITEM_WIDE_COVER_H: number = 106;

/** 长条封面缩略图请求宽（px）：显示 188 的 2x */
export const ITEM_WIDE_COVER_REQ_W: number = 376;

/** 长条封面缩略图请求高（px）：与 16:9 显示区同比 */
export const ITEM_WIDE_COVER_REQ_H: number = 212;

/** 卡内左右内边距 */
export const ITEM_WIDE_CARD_PAD_H: number = 10;

/** 卡外页边距（单列/行外缘左右留白） */
export const ITEM_WIDE_CARD_EDGE: number = 12;

/** 卡片行间距（外壳上下 padding 各 2 相加 = 4） */
export const ITEM_WIDE_CARD_GAP: number = 4;

/** 卡片边框宽 */
export const ITEM_WIDE_CARD_BORDER_WIDTH: number = 1;

/** 卡片阴影模糊半径 */
export const ITEM_WIDE_CARD_SHADOW_RADIUS: number = 4;

/** 卡片阴影纵向偏移 */
export const ITEM_WIDE_CARD_SHADOW_OFFSET_Y: number = 2;

/** 封面角标边距 */
export const ITEM_WIDE_BADGE_MARGIN: number = 4;

/** 封面与信息列间距 */
export const ITEM_WIDE_INFO_LEFT: number = 12;

/** 卡片最小高度（封面高；showCover=false 时兜底） */
export const ITEM_WIDE_CARD_MIN_H: number = 106;
