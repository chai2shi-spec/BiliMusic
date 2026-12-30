/**
 * BiliMusic 数据模型。
 */

import util from '@ohos.util';

/**
 * 播放模式。
 *
 * 「随机播放」在华为音乐 / 网易云等主流播放器里是播放模式的一种（与顺序/循环同级，
 * 而不是一个独立开关），因此并入本枚举，UI 上统一由同一个按钮轮换。
 * 语义：
 *   NONE     顺序播放 —— 放到列表末尾即停
 *   ALL      列表循环 —— 放到末尾回到第一首
 *   ONE      单曲循环 —— 单曲播完从头重放
 *   ONE_STOP 单曲停止 —— 单曲播完即停，不自动续播
 *   SHUFFLE  随机播放 —— 走洗牌后的队列，永不「放到末尾」
 */
export enum RepeatMode {
  NONE = 'none',
  ALL = 'all',
  ONE = 'one',
  ONE_STOP = 'one_stop',
  SHUFFLE = 'shuffle'
}

export enum DownloadStatus {
  PENDING = 'pending',
  DOWNLOADING = 'downloading',
  PAUSED = 'paused',
  COMPLETED = 'completed',
  ERROR = 'error'
}

/** 设置页「仅 WiFi 下载」开关未开启时的默认值（默认不限制） */
const DEFAULT_WIFI_ONLY_DOWNLOAD: boolean = false;

export enum ThemeMode {
  SYSTEM = 'system',
  LIGHT = 'light',
  DARK = 'dark'
}

/**
 * 下载音质档位（设置页「下载音质」的可选值，同时是 AppSettings.downloadQuality 的取值）。
 *
 * 语义是「优先要哪一档」而不是「必须是哪一档」：目标档位在服务端不存在时会按
 * 预定义顺序降级（见 BilibiliApi.audioQualityCandidates），绝不会因为「没有 132K」
 * 就拒绝下载。
 */
export enum AudioQuality {
  STANDARD = '标准',
  HIGH = '高品质',
  LOSSLESS = '无损'
}

/**
 * 下载音质档位 → B 站音频流 quality id（用户选择的「首选档」）。
 *
 * 「高品质」映射到 30280(192K) 而不是 30232(132K)：默认按 bandwidth 取最大时
 * 实际拿到的就是 30280，映射到 132K 会让默认音质反而变差。
 * 未知取值一律按 192K 处理（与 DEFAULT_APP_SETTINGS.downloadQuality 保持一致）。
 */
export function downloadQualityId(quality: string): number {
  if (quality === AudioQuality.STANDARD) {
    return 30216;
  }
  if (quality === AudioQuality.LOSSLESS) {
    return 30251;
  }
  return 30280;
}

/**
 * 可播放曲目。B 站音频需要从 bvid(+cid) 实时解析出 audioUrl。
 * 为兼容音乐中心伪 id，aid/cid 作为 view 接口 -404 时的回退。
 */
export interface Track {
  id: string;
  title: string;
  artist: string;
  coverUrl: string;
  duration: number;
  videoUrl: string;
  bvid: string;
  aid: string;
  cid: string;
  /**
   * 投稿者 mid（B 站 UP 主 id），空串 = 未知。
   *
   * 「进 UP 主主页」「订阅该 UP 的投稿」都靠它。来源与覆盖率：
   * 搜索结果自带 mid、ranking/v2 与推荐流走 `owner.mid` —— 三处都能直接落；
   * 音乐中心结构里没有 mid、已下载曲目 slimTrack 后只剩 bvid → 这两类走
   * `getVideoDetail(bvid)` 换（有 viewCache，不重复发请求）。
   */
  upMid: string;
  playCount: number;
  /**
   * B 站视频发布时间（unix 秒）。0 = 未知（音乐中心、升级前的存量数据），UI 不显示。
   * 来源：搜索 pubdate / 热门·排行·空间投稿 created；slimTrack 必须保留，
   * 否则最近播放/歌单条目重启后丢失。
   */
  pubdate: number;
  /**
   * 最近一次在本机播放的时间（ms 时间戳）。0 = 未知（旧版本落盘 / 从未播过）。
   * 由 LibraryStore.addRecentTrack 在播放时盖章；最近播放页按它做
   * 「最近 7 天」时间窗过滤（LibraryStore.RECENT_KEEP_MS）。
   * slimTrack 必须保留：丢了它，重启后记录会被整体判成旧数据。
   */
  playedAt: number;
  /**
   * 上次听到的播放位置（秒）。0 / undefined = 无记录（旧版本落盘 / 从未播过 /
   * 已听完由播放内核重置为 0）。由 MusicPlayer.recordRecentProgress 节流写入
   * （LibraryStore.updateRecentProgress）；最近播放页按续播阈值
   * （InteractionConstants.RESUME_MIN_SEC / RESUME_TAIL_SEC）决定
   * 是否从该位置续播、是否显示「上次听到 x:xx」。
   * slimTrack 必须保留：丢了它，重启后续播位置与显示全部归零。
   */
  lastPosSec?: number;
  isLiked: boolean;
  likedAt: string;
  /**
   * 加入歌单时间（ISO 8601 串）。仅「歌单内曲目实例」有意义：由 LibraryStore
   * 四条加歌路径盖章（addTrackToPlaylist / mergeUpTracks / subscribeUpPlaylist /
   * importPlaylists），队列 / 最近播放 / 收藏中的曲目该字段为空。
   * 歌单详情「排序→按加入时间」按它降序（新在前）；无戳存量条目首排时由
   * sortPlaylistTracks 物化补合成戳。slimTrack 必须保留，否则重启后丢失。
   */
  addedAt?: string;
  audioUrl: string;
  audioQuality: number;
  /**
   * 音源实测带宽（bps，来自 playurl 的 `dash.audio[].bandwidth`）。
   *
   * ⚠️ `audioQuality` 只是「档位 id」（30216/30280/30250…），
   * B 站经常**给低码率内容挂高档位标签**（内容侧本身上传的就是 66k，
   * 却按 192k 的档位下发给客户端）—— 只回显档位标签就是骗用户。
   * 所以 `Constants.ts` 里「界面上必须回显实际拿到的码率」这条要求需要**两个字段**：
   * 档位标签给 `audioQuality`，真实码率给本字段，显示时优先用本字段。
   */
  audioBandwidth: number;
  audioMimeType: string;
  /**
   * B 站下发的备用音频直链（playurl 的 backupUrl，最多 3 条）。
   * 主直链挂死 / 被拒时的快速回退：直接换源重挂，不发 playurl 请求。
   * 仅在线播放链路内存中使用：slimTrack / 落盘**不带**（带签名 token 的
   * 长直链会撑爆 Preferences 字节预算，且过期后无用）。
   * 空数组 = 无备用链（本地文件 / 旧缓存命中的曲目）。
   */
  audioBackupUrls?: string[];
  /**
   * 所选音轨的综合响度（LUFS，B 站 playurl 响应 dash 音轨的 loudness 字段）。
   * 「音量均衡」按它计算归一增益（目标 LOUDNESS_TARGET_LUFS）；缺失 =
   * 服务端未下发（老视频 durl 兜底 / 直播流 / 官方未公开该字段）→ 该曲不归一。
   * 与 audioBackupUrls 同款存活范围：仅在线播放链路内存中使用，slimTrack / 落盘
   * 不带 —— 队列 / 最近播放重播必经 playurl 重解析重建 Track，本值自然刷新。
   */
  audioLoudness?: number;
  /**
   * 已下载到沙箱的本地文件路径（可选）。
   *
   * 非空即代表「这一首不用联网解析音源，直接播本地文件」—— 播放内核据此走
   * `switchSourceLocal`，不再发 view/playurl 请求（离线也能放）。
   * 只在「从下载管理页播放」这条链路上写入；线上下发的曲目永远为空。
   */
  localFilePath?: string;
  /**
   * 分区名（B 站 tname，如「音乐」「鬼畜」）。仅首页三源（热门/推荐/排行榜）映射时
   * 落值，「首页筛选」的分区屏蔽/仅看按它匹配。可缺 = 数据源没给 → 筛选按
   * 「字段缺失放行」跳过该维度。只在内存与首页缓存（home_feed_cache 文件）里
   * 存活，slimTrack 不带（歌单/最近播放等落盘场景用不上）。
   */
  category?: string;
  /**
   * 推荐理由（rcmd_reason.content，如「热门」「百万播放」）。首页筛选的关键词
   * 匹配把它并入文本域。存活范围同 category。
   */
  rcmdReason?: string;
  /**
   * 点赞数。0 = 数据源没给（feed/rcmd 通道 stat 往往只有 view）—— 首页筛选的
   * 赞率维度按「0 = 未知」放行，不误滤。存活范围同 category。
   */
  likeCount?: number;
  /**
   * 直播标记：true = 这是一条「B 站直播间」条目（听直播），duration 恒为 0，
   * bvid/aid/cid 为空，播放走 audioUrl 里的直播流（HLS m3u8 / FLV，地址几分钟
   * 过期 → 每次播放按 roomId 实时解析，不进 sourceCache、不落盘缓存）。
   * 播放内核据此：跳过点播解析链（extractAudioFromVideo）、忽略续播位置、
   * completed 不自动切歌、卡顿恢复改为按房间号重新取流。
   * slimTrack 必须保留：队列快照 / 最近播放恢复后，直播条目仍靠
   * roomId + isLive 走直播重取流链路（否则会被当 bvid='' 的坏点播条目）。
   */
  isLive?: boolean;
  /** 直播间房间号（isLive=true 时有效），恢复 / 重取流按它重新解析 */
  roomId?: number;
  /**
   * B 站「音频区」作品标记：true = 条目来自 `m.bilibili.com/audio/au{id}` 这类
   * 独立音频投稿（非视频稿件），bvid/aid/cid 恒为空，播放走音频区
   * `music-service-c/web/url` 下发的 m4a/flac 直链（约 3 小时时效，
   * 重播 / 中断恢复按 auId 重新取链，绝不缓存进 sourceCache）。
   * slimTrack 必须保留：队列快照 / 最近播放恢复后，音频区条目仍靠
   * auId + isAudioArea 走重取流链路（否则会被当 bvid='' 的坏点播条目）。
   */
  isAudioArea?: boolean;
  /** 音频区作品 id（isAudioArea=true 时有效，纯数字串，不含 au 前缀） */
  auId?: string;
}

export function buildTrack(partial: Partial<Track>): Track {
  return {
    id: partial.id ?? '',
    title: partial.title ?? '',
    artist: partial.artist ?? '',
    coverUrl: partial.coverUrl ?? '',
    duration: partial.duration ?? 0,
    videoUrl: partial.videoUrl ?? '',
    bvid: partial.bvid ?? '',
    aid: partial.aid ?? '',
    cid: partial.cid ?? '',
    upMid: partial.upMid ?? '',
    playCount: partial.playCount ?? 0,
    pubdate: partial.pubdate ?? 0,
    playedAt: partial.playedAt ?? 0,
    lastPosSec: partial.lastPosSec ?? 0,
    isLiked: partial.isLiked ?? false,
    likedAt: partial.likedAt ?? '',
    audioUrl: partial.audioUrl ?? '',
    audioQuality: partial.audioQuality ?? 0,
    audioBandwidth: partial.audioBandwidth ?? 0,
    audioMimeType: partial.audioMimeType ?? '',
    // 空串表示「这条曲目没有本地文件」（播放在线源）；非空即播放内核直接读本地文件
    localFilePath: partial.localFilePath ?? '',
    // 首页筛选元数据（可缺）：undefined 不参与 JSON.stringify，对落盘预算零影响
    category: partial.category,
    rcmdReason: partial.rcmdReason,
    likeCount: partial.likeCount,
    // 音量均衡元数据（可缺）：undefined 不参与 JSON.stringify；重播重解析时刷新
    audioLoudness: partial.audioLoudness,
    // 直播条目标记与房间号（可缺）：undefined 不参与 JSON.stringify；
    // slimTrack / 播放内核据此走直播专用链路
    isLive: partial.isLive,
    roomId: partial.roomId,
    // 音频区标记与作品 id（可缺）：undefined 不参与 JSON.stringify；
    // 播放内核据此走音频区（music-service-c）专用取流链路
    isAudioArea: partial.isAudioArea,
    auId: partial.auId
  };
}

/**
 * 持久化反序列化边界消毒。
 *
 * 为什么需要：PlayerStateStore 的 `JSON.parse(raw) as T` 没有运行时类型校验，
 * 旧版本落盘 / 损坏快照 / 旧 Preferences 迁移产出的 Track 可能缺必填字段
 * （`coverUrl: undefined` 之类）。这类坏数据流进 `STORE_CURRENT_TRACK` 后，
 * 播放页组件的 `track.coverUrl.length`（PlayerInfoComponent.onTrackChanged）
 * 会抛未捕获 TypeError —— 点迷你条进播放页瞬间 jscrash 闪退的直接根因之一。
 *
 * 快路径（五个核心字段类型完好）原对象返回：万首队列冷启动只有每条 ~5 次
 * typeof 判断，近零开销；坏条目才走 buildTrack 全字段兜底重建，并回填
 * buildTrack 不覆盖的两个可选字段（addedAt / audioBackupUrls）。
 */
export function sanitizePersistedTrack(track: Track): Track {
  if (typeof track.id === 'string' && typeof track.title === 'string'
    && typeof track.artist === 'string' && typeof track.coverUrl === 'string'
    && typeof track.duration === 'number') {
    return track;
  }
  const fixed: Track = buildTrack(track);
  fixed.addedAt = track.addedAt;
  fixed.audioBackupUrls = track.audioBackupUrls;
  // 直播标记与房间号（可选字段，buildTrack 不覆盖）：队列快照恢复后
  // 直播条目仍需按它们走直播重取流链路
  fixed.isLive = track.isLive;
  fixed.roomId = track.roomId;
  // 音频区标记与作品 id（可选字段，buildTrack 不覆盖）：队列快照恢复后
  // 音频区条目仍需按它们走重取流链路
  fixed.isAudioArea = track.isAudioArea;
  fixed.auId = track.auId;
  return fixed;
}

// ⚠️ `@ohos.data.preferences` 对 **string 类型的 value 有 8192 字节硬上限**，
// 超限时 `put()` 直接抛错。Track 里最大的字段 audioUrl 是带签名 token 的 B 站
// 音频直链（动辄 400~600 字符），曲目列表整体 JSON.stringify 很容易超限 →
// 写入失败，且调用侧 fire-and-forget 没有 catch → 整块数据静默丢失。
//
// 因此凡是要落到 Preferences 的曲目列表，都先 slimTrack 去掉当次播放才用的字段。
// 列表层面：最近播放、歌单、收藏走**分片存储**（每片 8 条独立 key，总量不受
// 单值上限约束）；播放器状态（含队列）走**文件存储**（PlayerStateStore），
// 同样不受单值上限约束。

/** Preferences 单值上限为 8192 字节，留出余量按 6000 收口 */
export const PREF_VALUE_BUDGET_BYTES: number = 6000;

/** 共享的 UTF-8 编码器（无状态，模块级单例避免每次分配） */
const utf8Encoder: util.TextEncoder = new util.TextEncoder();

/**
 * 精确 UTF-8 字节数。
 * 不能直接用 `str.length`：上限按字节算，中文一字占 3 字节，
 * 用字符数估算会高估剩余容量，写入照样会超限失败。
 * 用 @ohos.util TextEncoder 精确编码：增补平面字符（emoji 等 >0xFFFF）
 * 实际占 4 字节，不是按 2 个 3 字节字符估算的 6 字节。
 */
export function utf8Length(s: string): number {
  return utf8Encoder.encodeInto(s).length;
}

/**
 * 构造「可持久化」的精简曲目：丢弃只在当次播放过程中有用的字段。
 *
 * 关键点：`audioUrl` 不需要落盘——它在播放链路上并没有被复用
 * （`MusicPlayer.loadAndPlay` 每次都会重新走 playurl 解析出带新签名的直链），
 * 而且直链带时效性 token，存下来过一会儿也是失效的。
 */
export function slimTrack(track: Track): Track {
  return {
    id: track.id,
    title: track.title,
    artist: track.artist,
    coverUrl: track.coverUrl,
    duration: track.duration,
    videoUrl: track.videoUrl,
    bvid: track.bvid,
    aid: track.aid,
    cid: track.cid,
    upMid: track.upMid,
    playCount: track.playCount,
    // 发布时间要落盘（约 +22 字节/条）：最近播放/歌单条目重启后仍能显示
    pubdate: track.pubdate,
    // 最近播放时间同样要落盘（约 +15 字节/条）：最近播放页的 7 天时间窗靠它
    playedAt: track.playedAt ?? 0,
    // 上次听到的位置同样要落盘（约 +14 字节/条）：最近播放页的续播与
    // 「上次听到 x:xx」显示靠它
    lastPosSec: track.lastPosSec ?? 0,
    isLiked: track.isLiked,
    likedAt: track.likedAt,
    // 加入歌单时间要落盘（约 +25 字节/条，歌单分片存储无预算压力）：歌单详情
    // 「按加入时间」排序靠它。最近播放条目无此字段（undefined 不参与 JSON
    // 序列化，零字节成本）。
    addedAt: track.addedAt,
    audioUrl: '',
    audioQuality: track.audioQuality,
    // 要落盘：重启后进播放页还能显示上次那首的真实码率（约 6~9 字节/条，
    // 519→~527，对 6000 字节预算的影响可忽略）。
    audioBandwidth: track.audioBandwidth,
    audioMimeType: track.audioMimeType,
    // 本地路径要保留：否则「播着下载好的歌 → 关 App → 重开」之后，
    // 恢复出来的队列会退回线上解析（离线时直接播不出来）。
    // 它只有几十字节，对 8192 字节的 Preferences 上限没有实质影响。
    localFilePath: track.localFilePath,
    // 直播标记与房间号要保留（合计约 20 字节/条，仅直播条目携带）：
    // 队列快照 / 最近播放恢复后，直播条目仍按 roomId 重新取流，
    // 丢字段会被当 bvid='' 的坏点播条目、播放直接失败。
    isLive: track.isLive,
    roomId: track.roomId,
    // 音频区标记与作品 id 同理要保留（合计约 25 字节/条，仅音频区条目携带）：
    // 队列快照 / 最近播放恢复后，音频区条目仍按 auId 重新取流，
    // 丢字段同样会被当 bvid='' 的坏点播条目、播放直接失败。
    isAudioArea: track.isAudioArea,
    auId: track.auId
    // 刻意不带 category / rcmdReason / likeCount：首页筛选元数据只在内存与
    // 首页缓存文件（HomeFeedCacheStore，走整表 JSON 无 8192 预算）里存活，
    // 歌单 / 最近播放 / 队列快照等落盘场景用不上，带了白涨字节预算。
  };
}

export interface Playlist {
  id: string;
  name: string;
  description: string;
  coverUrl: string;
  createdAt: string;
  updatedAt: string;
  tracks: Track[];
  /**
   * 订阅来源 UP 主 mid，空串 = 普通歌单（用户手动建的）。
   *
   * 非空的歌单是「UP 订阅」：详情页会出现「拉取新投稿」，
   * 走 BilibiliApi.getUserVideos(mid) 按 id 去重追加（不覆盖用户删掉的条目）。
   */
  upMid: string;
  /** 订阅来源 UP 主昵称（纯展示，避免每次进页面都再发一次资料请求） */
  upName: string;
  /**
   * 来源种类：`'up'` = 订阅 UP 投稿 / `'fav'` = B 站收藏夹镜像 / `''` = 普通歌单。
   *
   * ⚠️ 为什么要单独一个字段，而不是只看 `upMid` 是否非空：
   * `upMid`/`upName` 现在承担「通用来源 id / 来源名」两个角色 —— 订阅 UP 时是真实 mid，
   * 收藏夹镜像时是 `fav_{mediaId}`。但多处 UI 用 `upMid.length > 0` 判定「这是订阅歌单」，
   * 若收藏夹也填 `upMid`，歌单详情会错显「订阅自 XXX」、还会冒出「拉取新投稿」入口
   * （点了会用收藏夹 id 去调 UP 投稿接口）。所以必须有独立标记来区分两种来源。
   *
   * 可选字段（老数据读出来是 undefined）：由 `LibraryStore.toPlaylist` 兜底为
   * 「`upMid` 非空 ? 'up' : ''」—— 因为该字段引入前，唯一来源就是 UP 订阅。
   */
  sourceKind?: string;
  /**
   * 这个歌单是否启用了「按名称排序」规则。
   *
   * 可选字段（老数据读出来是 undefined = false），语义不是「当前看起来有序」而是
   * **「今后新增的条目也按名称插入」**。区分这两者必须有持久化标记：
   * 只看 `tracks` 现状无法判断它是排过的还是碰巧看着整齐，
   * 而用户的要求是「存量数据不管，只对以后排序过的歌单生效」。
   *
    * 由歌单一级页 ⋮ 菜单「按名称排序全部曲目」置起
    *（LibraryStore.sortAllPlaylistsByTitle），用户可经同一菜单「取消按名称排序」
    * 或对单个歌单取消（见 LibraryStore）。
   */
  titleSorted?: boolean;
}

/** 底部导航布局取值（AppSettings.barLayout）：水平融合 —— 播放栏与页签同一行（HdsBarLayoutMode.HORIZONTAL，6.1.1(24)+ 设备生效） */
export const BAR_LAYOUT_HORIZONTAL: string = 'horizontal';
/** 底部导航布局取值（AppSettings.barLayout）：垂直两层 —— 播放栏在上、页签在下（HdsBarLayoutMode.VERTICAL；API 23 设备的默认布局） */
export const BAR_LAYOUT_VERTICAL: string = 'vertical';

/** 播放页进度条样式（AppSettings.progressStyle）：经典 —— 现有系统 Slider（默认，交互零回归） */
export const PROGRESS_STYLE_CLASSIC: string = 'classic';
/** 播放页进度条样式（AppSettings.progressStyle）：流光渐变条 —— 已播段渐变流光扫动 + 拖拽增厚 + 呼吸光晕 */
export const PROGRESS_STYLE_SHIMMER: string = 'shimmer';
/** 播放页进度条样式（AppSettings.progressStyle）：脉冲波点 —— 进度头圆点双层脉冲波纹 + 落位涟漪 + 待机呼吸 */
export const PROGRESS_STYLE_PULSE: string = 'pulse';
/** 播放页进度条样式（AppSettings.progressStyle）：律动频谱条 —— 曲目 id 播种的伪随机竖条 + 头部律动 + 落位亮波 */
export const PROGRESS_STYLE_WAVE: string = 'wave';

/** 播放页收起动画风格（AppSettings.closeAnimStyle）：柔退 —— 内容层反向错峰淡出 + 背景末端渐隐 + 封面 geometryTransition 回飞（打开侧 morph 不变） */
export const PLAYER_CLOSE_STYLE_MORPH: string = 'morph';
/** 播放页收起动画风格（AppSettings.closeAnimStyle）：柔退+手势 —— 柔退基础上，手机 SM 形态非竖滚区域支持竖向下拉跟手收起（松手过阈值下滑淡出，不足回弹） */
export const PLAYER_CLOSE_STYLE_MORPH_SWIPE: string = 'morph_swipe';
/** 播放页收起动画风格（AppSettings.closeAnimStyle）：下滑收起 —— 所有收起入口整页加速下滑淡出（松手/按键同款），放弃封面 morph 飞行 */
export const PLAYER_CLOSE_STYLE_SLIDE: string = 'slide';

/** 播放页封面风格（AppSettings.playerCoverStyle）：唱片 —— 圆形封面 + 20s/圈旋转（现状默认） */
export const PLAYER_COVER_STYLE_DISC: string = 'disc';
/** 播放页封面风格（AppSettings.playerCoverStyle）：方卡极简 —— 方形圆角大封面不旋转 + 主色净底渐变背景（无模糊图无噪点） */
export const PLAYER_COVER_STYLE_SQUARE: string = 'square';

/** 条目展示（AppSettings.itemDisplayStyle）：长条 —— 小封面 + 长标题行（默认，现状） */
export const ITEM_DISPLAY_LIST: string = 'list';
/** 条目展示（AppSettings.itemDisplayStyle）：16:9长条 —— PiLink 同款长条卡片（左 16:9 全出血封面 + 卡片底） */
export const ITEM_DISPLAY_WIDE: string = 'wide';
/** 条目展示（AppSettings.itemDisplayStyle）：大封面 —— 双列网格、大封面 + 小字标题 */
export const ITEM_DISPLAY_GRID: string = 'grid';

/** 沉浸光感材质档位（AppSettings.immersiveMaterialTier）：精美 —— MaterialLevel.EXQUISITE 最高规格玻璃光感（默认档；设备能力门控，不支持时外观页拦截不可选、解析层回落自适应兜底） */
export const IMMERSIVE_TIER_EXQUISITE: string = 'exquisite';
/** 沉浸光感材质档位（AppSettings.immersiveMaterialTier）：轻柔 —— MaterialLevel.GENTLE 中档固定玻璃（比精美更省算力） */
export const IMMERSIVE_TIER_GENTLE: string = 'gentle';
/** 沉浸光感材质档位（AppSettings.immersiveMaterialTier）：流畅 —— MaterialLevel.SMOOTH 低算力档 */
export const IMMERSIVE_TIER_SMOOTH: string = 'smooth';
/**
 * 沉浸光感材质档位全集（亦即设置页菜单顺序）：精美 / 轻柔 / 流畅。
 * 单一出处：外观页菜单遍历、偏好归一化白名单、令牌解析兜底共用本数组。
 * 历史「自适应」（adaptive）/「关闭」（off）两档已取消，存量值经
 * normalizeImmersiveTier 迁移（off → 轻质流畅档、其余 → 默认精美档）。
 */
export const IMMERSIVE_TIER_OPTIONS: string[] = [
  IMMERSIVE_TIER_EXQUISITE,
  IMMERSIVE_TIER_GENTLE,
  IMMERSIVE_TIER_SMOOTH
];

// ===== 播放页功能行功能项 id（AppSettings.funcItemOrder 的取值域）=====
// 功能行共 11 个功能项：核心 4 项恒显示，7 个开关入口项受各自入口开关控制
//（关 = 不渲染该槽位）。funcItemOrder 存整体顺序，前 4 位 = 播放页默认页。
/** 播放模式（核心，恒显示） */
export const PLAYER_FUNC_REPEAT: string = 'repeat';
/** 下载当前曲（核心，恒显示） */
export const PLAYER_FUNC_DOWNLOAD: string = 'download';
/** 加入歌单（核心，恒显示；bindMenu 弹歌单选择菜单） */
export const PLAYER_FUNC_ADD_PLAYLIST: string = 'addPlaylist';
/** 播放列表 / 队列（核心，恒显示；bindSheet 弹队列弹层） */
export const PLAYER_FUNC_QUEUE: string = 'queue';
/** 倍速（开关入口：AppSettings.speedEnabled） */
export const PLAYER_FUNC_SPEED: string = 'speed';
/** 限定播放进度（开关入口：AppSettings.skipIntroEntryEnabled；需有当前曲） */
export const PLAYER_FUNC_SKIP: string = 'skipIntro';
/** 定时停止（开关入口：AppSettings.sleepTimerEntryEnabled） */
export const PLAYER_FUNC_SLEEP: string = 'sleepTimer';
/** 在 B 站打开原视频（开关入口：AppSettings.openInBilibiliEnabled） */
export const PLAYER_FUNC_BILI: string = 'openInBili';
/** 在 PiLink 打开原视频（开关入口：AppSettings.openInPilinkEnabled，包名 com.chai.Pilink） */
export const PLAYER_FUNC_PILINK: string = 'openInPilink';
/** 进入 UP 主页（开关入口：AppSettings.upSpaceEntryEnabled） */
export const PLAYER_FUNC_UP_SPACE: string = 'upSpace';
/** 单曲音量（开关入口：AppSettings.trackVolumeEntryEnabled；需有当前曲） */
export const PLAYER_FUNC_VOLUME: string = 'trackVolume';
/**
 * 分段列表（数据驱动入口，无开关）：当前曲章节分段 ≥ 2 时才渲染该槽位
 * （单章节覆盖全片无意义）；数据经 ChapterStore 从 view_points 解析，
 * 无分段视频不占槽位。图标 text_alignleft（与播放列表 list_bullet 区分）。
 */
export const PLAYER_FUNC_CHAPTERS: string = 'videoChapters';
/**
 * 视频简介（开关入口：AppSettings.descEntryEnabled；需有当前曲）：
 * 点击弹半模态弹层 —— 上半视频简介（getVideoDetail 的 desc）、下半置顶评论
 * （无置顶回落热门首评，/x/v2/reply/wbi/main）。图标 doc_text。
 */
export const PLAYER_FUNC_DESC: string = 'videoDesc';
/**
 * 桌面歌词（总开关入口，无二级显隐开关）：点击切换系统「歌词组件」开/关 ——
 * 未开 → avSession.enableDesktopLyric(true) + setDesktopLyricVisible(true)；
 * 已开 → setDesktopLyricVisible(false)。歌词内容来自已上报的
 * AVMetadata.lyric（标准 LRC，MusicPlayer.publishSessionLyric），
 * 开关编排见 service/DesktopLyricController.ts。图标 lyrics_square。
 */
export const PLAYER_FUNC_FLOAT_LYRIC: string = 'floatLyric';
/**
 * 功能行默认顺序（AppSettings.funcItemOrder 缺省值）：
 * 前 4 位（核心键）= 默认页，开关入口项顺延其后 —— 与历史版本布局逐位
 * 一致，老版本升级（无该字段）归一化回落到本序，零迁移零感知。
 */
export const DEFAULT_FUNC_ITEM_ORDER: string[] = [
  PLAYER_FUNC_REPEAT,
  PLAYER_FUNC_DOWNLOAD,
  PLAYER_FUNC_ADD_PLAYLIST,
  PLAYER_FUNC_QUEUE,
  PLAYER_FUNC_SPEED,
  PLAYER_FUNC_SKIP,
  PLAYER_FUNC_SLEEP,
  PLAYER_FUNC_BILI,
  PLAYER_FUNC_PILINK,
  PLAYER_FUNC_UP_SPACE,
  PLAYER_FUNC_VOLUME,
  PLAYER_FUNC_CHAPTERS,
  PLAYER_FUNC_DESC,
  PLAYER_FUNC_FLOAT_LYRIC
];

export interface AppSettings {
  sidebarState: string; // 手机端固定为 'auto'
  playQuality: string;
  downloadQuality: string;
  downloadDir: string;
  autoPlay: boolean;
  /** 启动时自动播放：开启后应用冷启动时从上次播放的曲目/进度继续播放（默认关 —— 无交互不出声） */
  autoPlayOnStart: boolean;
  /** 连接蓝牙自动播放（默认关）：蓝牙耳机/音箱成为音乐流首选输出且未在播放时，
   *  自动从上次位置续播（手表手环不触发；仅应用进程存活期间生效，与
   *  「蓝牙断开自动暂停」对称：断开即停、重连即续） */
  autoPlayOnBluetooth: boolean;
  /** 续播（设置 → 播放；默认开）：开启后切歌/新播放从「上次听到」记忆位置起播；
   *  关闭后一律从头起播（「限定播放进度·跳过片头」仍生效）。位置记录不受影响 */
  resumeFromProgress: boolean;
  wifiOnlyDownload: boolean;
  /** 仅 WiFi 播放：开启后移动网络下不播放在线歌曲（本地已下载曲目不受限） */
  wifiOnlyPlay: boolean;
  themeMode: ThemeMode;
  /** 主题色 id（'pink'|'red'|'orange'|'yellow'|'green'|'cyan'|'blue'|'purple'，见 common/ThemeColors.ts） */
  themeColor: string;
  /** 底部导航布局：BAR_LAYOUT_HORIZONTAL（水平融合）/ BAR_LAYOUT_VERTICAL（垂直两层） */
  barLayout: string;
  /** 播放页进度条样式：PROGRESS_STYLE_CLASSIC（经典）/ SHIMMER（流光）/ PULSE（波点）/ WAVE（频谱） */
  progressStyle: string;
  /** 播放页收起动画风格：PLAYER_CLOSE_STYLE_MORPH（柔退）/ MORPH_SWIPE（柔退+手势）/ SLIDE（下滑） */
  closeAnimStyle: string;
  /** 播放页封面风格：PLAYER_COVER_STYLE_DISC（唱片）/ SQUARE（方卡）/ FULL（满幅，横屏大窗走封面舞台） */
  playerCoverStyle: string;
  /** 条目展示：ITEM_DISPLAY_LIST（长条，默认）/ ITEM_DISPLAY_GRID（大封面双列） */
  itemDisplayStyle: string;
  /** 迷你播放栏进度指示显示开关（底部直线 + 收起态圆环；设置 → 外观；默认开） */
  miniBarProgress: boolean;
  /**
   * 迷你栏自动展开收起开关（设置 → 外观；默认开）：控制「屏幕上滑展开、
   * 下滑收起迷你栏」的全屏手势（Index 的 parallelGesture）。关闭后仅保留
   * 点按收起圆盘 / onExpandRequest 等显式交互，浏览列表的竖向滑动不再触发收放。
   */
  miniBarAutoExpand: boolean;
  /** 倍速播放总开关（设置 → 播放；默认关）：开启后播放页功能行出现倍速选择入口 */
  speedEnabled: boolean;
  /** 倍速值（档位见 PLAYBACK_SPEED_OPTIONS；开关关闭时由设置页归 1.0） */
  playbackSpeed: number;
  /** 与其他应用同时播放（设置 → 播放；默认关）：开启后激活 AudioSession（CONCURRENCY_MIX_WITH_OTHERS，与其他应用音频双向混音），关闭停用会话恢复默认焦点行为 */
  audioMixEnabled: boolean;
  /**
   * 淡入淡出时长（ms；0 = 关，档位见 FADE_DURATION_OPTIONS）：切歌旧曲淡出/新曲淡入、
   * 暂停淡出/恢复淡入的音量过渡时长。来电/蓝牙断开等系统打断不淡出（立即停声）；
   * 关闭时保留启动后首次播放的短淡入（FIRST_PLAY_FADE_MS）不变。
   */
  fadeDurationMs: number;
  /** 在 B 站打开原视频（设置 → 播放；默认开）：开启后播放页功能行出现跳转 B 站客户端入口 */
  openInBilibiliEnabled: boolean;
  /** 在 PiLink 打开原视频（设置 → 播放；默认开）：开启后播放页功能行出现跳转 PiLink（com.chai.Pilink）入口 */
  openInPilinkEnabled: boolean;
  /** 定时停止入口（设置 → 播放；默认关）：开启后播放页功能行出现定时停止快捷入口（图标 / 倒计时） */
  sleepTimerEntryEnabled: boolean;
  /**
   * 限定播放进度入口（设置 → 播放；默认关）：开启后播放页功能行出现按曲「限定播放进度」
   * 设置入口（文本片 + 双滑块区间条弹窗，片头/片尾秒数存 IntroSkipStore）。
   * 键名保留 skipIntroEntryEnabled 历史字段名（旧版「跳过开头」升级而来，免数据迁移）。
   */
  skipIntroEntryEnabled: boolean;
  /** 进入 UP 主页入口（设置 → 播放；默认关）：开启后播放页功能行出现「进入 UP 主页」跳转入口 */
  upSpaceEntryEnabled: boolean;
  /**
   * 单曲音量入口（设置 → 播放；默认关）：开启后播放页功能行出现按曲
   * 「单曲音量」调节入口（气泡滑条，0-100% 仅衰减，系数存 TrackVolumeStore）。
   */
  trackVolumeEntryEnabled: boolean;
  /**
   * 音量均衡（设置 → 播放；默认开，参照 B 站官方播放器同名功能）：开启后按
   * playurl 下发的音轨响度（LUFS）把每首歌拉平到统一目标响度（归一增益经
   * AVPlayer.setLoudnessGain 与「单曲音量」增益叠加生效）；元数据缺失的曲目
   * 静默跳过。无 AppStorage 镜像：MusicPlayer 在换源 prepared 与开关切换
   * （applyVolumeNormalizeNow）时就近读 AppPreferences。
   */
  volumeNormalizeEnabled: boolean;
  /**
   * 分段列表入口（设置 → 播放；默认关）：开启后播放页功能行出现「分段列表」
   * 入口（章节列表弹层 seek 跳转 + 进度条分段刻度；无分段视频弹层展示空态）。
   * 运行时镜像 STORE_CHAPTERS_ENTRY_ENABLED。
   */
  chaptersEntryEnabled: boolean;
  /**
   * 视频简介入口（设置 → 播放；默认关）：开启后播放页功能行出现「视频简介」
   * 入口（弹层上半视频简介、下半置顶评论，无置顶回落热门首评）。
   * 运行时镜像 STORE_DESC_ENTRY_ENABLED。
   */
  descEntryEnabled: boolean;
  /** 歌词居中显示（长按歌词面板可切，默认关）：开启后每行歌词水平居中绘制（Apple Music 风格） */
  lyricCentered: boolean;
  /**
   * 拖动歌词跳进度（设置 → 播放「歌词」区块 + 长按歌词面板，两处同步；默认关）：
   * 开启后拖动歌词显示目标行时间指示，松手 seek 到该行起点（含歌词整体偏移补偿）；
   * 关闭时拖动仅浏览（松手 3.5s 滚回当前行，不触发跳转）。
   * 运行时镜像 STORE_DRAG_LYRIC_SEEK。
   */
  dragLyricSeek: boolean;
  /**
   * 沉浸光感材质档位（设置 → 外观，三档；默认 IMMERSIVE_TIER_EXQUISITE）：
   * exquisite 精美（MaterialLevel.EXQUISITE，设备能力门控）/ gentle 轻柔
   * （GENTLE）/ smooth 流畅（SMOOTH）。生效面：底部胶囊 + 二级页播放栏
   * （@StorageProp 即时）+ 各页标题栏（页面下次重建时）。
   * 运行时镜像 STORE_IMMERSIVE_MATERIAL_TIER。
   */
  immersiveMaterialTier: string;
  /**
   * 听后缓存（设置 → 播放；默认开）：自然听完的
   * 歌曲后台缓存整首音频到独立 listen_cache 目录（512MB LRU），重播秒开、
   * 离线可播。流量策略跟随「仅 WiFi 下载」；不混入下载管理列表。
   */
  listenCacheEnabled: boolean;
  /**
   * 保存到系统下载目录（设置 → 下载与存储；默认关）：开启后每首下载完成自动
   * 搬入 DOWNLOAD 模式授权的「下载/包名」目录（单份存储，文件管理可见）。
   */
  saveToPublicDownloads: boolean;
  /** 「下载/包名」目录 URI（DOWNLOAD 模式 Picker 返回的持久授权凭证）：路径经 fileUri 现转，不存绝对路径 */
  publicDownloadsDirUri: string;
  /**
   * 公共目录迁移完成标记：true = 启动时已执行过「沙箱 downloads 存量搬入
   * 下载/包名目录」的一次性迁移。标记在迁移动身前先行写入（at-most-once）：
   * 即便中途失败也不再自动重跑，避免每次启动重复弹授权 / 重复搬移；
   * 残留文件经设置页「手动同步」补齐。
   */
  publicDirMigrated: boolean;
  /**
   * CDN 播放线路（设置 → 播放；默认 'auto'）：upos 直链的镜像 host 替换策略。
   * 'auto' = 播放失败时自动探测镜像线路（见 utils/CdnLine.ts）；
   * 'default' / 具体线路 id = 不替换 / 手动指定。
   */
  playCdnLine: string;
  /**
   * 「自动」线路模式下探测命中的线路 id（'' = 尚未命中）。持久化的目的：
   * 探测一次全网可用线路后，后续解析直接沿用，不用每首都「先失败再探测」。
   * 用户切手动线路时清空。
   */
  autoPickedCdnLine: string;
  /**
   * 播放页功能行功能项顺序（取值域与默认序见 DEFAULT_FUNC_ITEM_ORDER）：
   * 前 4 位 = 播放页默认页图标，其余经左右滑动分页切换查看；6 个开关入口项
   * 仍受各自入口开关控制（关 = 不渲染该槽位，但占位顺序保留）。
   * 运行时镜像 STORE_FUNC_ITEM_ORDER（EntryAbility 启动首发、排序页拖动后重发）。
   */
  funcItemOrder: string[];
  /**
   * 定时停止结束时刻（ms 时间戳，0 = 未开启）。与运行时镜像
   * STORE_SLEEP_TIMER_END 同值，持久化的目的是让卡片两个进程
   * （Form 扩展 / UIAbility）都能读到定时状态 —— AppStorage 不跨进程，
   * LockScreenCard 的 chip 文案（「HH:mm 停」）以此为准。
   */
  sleepTimerEnd: number;
  /**
   * 桌面歌词总开关（播放页功能行入口一键开 / 关；默认关）：开启后调用
   * AVSession Kit 系统「歌词组件」（avSession.enableDesktopLyric +
   * setDesktopLyricVisible），由系统以悬浮窗形式在桌面显示当前行歌词
   * （歌词源 = 已上报的 AVMetadata.lyric 标准 LRC）。无需任何悬浮窗权限。
   * 用户也可在系统组件侧关闭/锁定，监听回调会回写本标记。
   * 运行时镜像 STORE_FLOAT_LYRIC_ENABLED。
   */
  floatLyricEnabled: boolean;
  /**
   * 桌面歌词锁定（默认关）：锁定后系统歌词组件固定位置、禁止拖拽与设置
   *（avSession.setDesktopLyricState({ isLocked })，样式由系统统一渲染）。
   * 运行时镜像 STORE_FLOAT_LYRIC_LOCKED。
   */
  floatLyricLocked: boolean;
  /**
   * 「桌面歌词入口」显隐开关（播放设置「播放页入口」区块；默认开）：
   * 开 = 播放页功能行渲染桌面歌词一键开 / 关按钮，关 = 隐藏该按钮
   * （已开启的桌面歌词不受影响，仍由系统继续显示）。
   * 运行时镜像 STORE_FLOAT_LYRIC_ENTRY_ENABLED。
   */
   floatLyricEntryEnabled: boolean;
  /**
   * 首页页签显隐（设置 → 外观；默认开）：关闭后底部导航不渲染首页页签，
   * 歌单页恒保留，其余页签按顺序前移。运行时镜像 STORE_SHOW_HOME_TAB。
   */
  showHomeTab: boolean;
  /**
   * 拾音页签显隐（设置 → 外观；默认开）：关闭后底部导航不渲染拾音页签
   * （Index 按 AppStorage 镜像条件渲染 TabContent），听歌记录照常采集，
   * 重新打开即恢复完整数据展示。运行时镜像 STORE_SHOW_DIARY_TAB。
   */
  showDiaryTab: boolean;
  /**
   * 设置页签显隐（设置 → 外观；默认开）：关闭后底部导航不渲染设置页签；
   * 恢复入口 = 长按首页「BiliMusic」标题（写回偏好 + 自动切到设置页签）。
   * 运行时镜像 STORE_SHOW_SETTINGS_TAB。
   */
  showSettingsTab: boolean;
  /**
   * 字体大小缩放系数（设置 → 外观「字体大小」，四档见 FONT_SCALE_OPTIONS；默认 1.0）：
   * 经 ApplicationContext.setFontSizeScale 全局缩放所有 fp 单位文字（全仓 fontSize
   * 数值字面量均为 fp 单位），Canvas 自绘歌词（LrcView，vp 单位）不随该通道缩放，
   * 由 LyricsComponent 按运行时镜像 STORE_FONT_SCALE 手动乘系数。
   * 运行时镜像 STORE_FONT_SCALE。
   */
   fontScale: number;
  /**
   * 首页快捷卡显隐（设置 → 外观「底部导航与迷你栏」区块；默认开）：关闭后
   * 首页搜索框下方的快捷卡行（最近播放卡 + 歌单卡）整行隐藏，卡片数据照常
   * 维护、重新打开即恢复。运行时镜像 STORE_SHOW_HOME_CARDS。
   */
  showHomeCards: boolean;
  /**
   * 精简模式（设置 → 外观「底部导航与迷你栏」；默认关）：开启后隐藏全部底部
   * 页签，只保留歌单页与二级页，底部迷你栏常驻展开（复用二级页悬浮栏）。
   * 运行时镜像 STORE_LITE_MODE。
   */
  liteMode: boolean;
}

export const DEFAULT_APP_SETTINGS: AppSettings = {
  sidebarState: 'auto',
  playQuality: '高品质',
  downloadQuality: '高品质',
  downloadDir: '',
  autoPlay: true,
  autoPlayOnStart: false,
  autoPlayOnBluetooth: false,
  resumeFromProgress: true,
  wifiOnlyDownload: DEFAULT_WIFI_ONLY_DOWNLOAD,
  wifiOnlyPlay: false,
  themeMode: ThemeMode.SYSTEM,
  themeColor: 'pink',
  barLayout: BAR_LAYOUT_HORIZONTAL,
  progressStyle: PROGRESS_STYLE_CLASSIC,
  closeAnimStyle: PLAYER_CLOSE_STYLE_MORPH_SWIPE,
  playerCoverStyle: PLAYER_COVER_STYLE_DISC,
  itemDisplayStyle: ITEM_DISPLAY_LIST,
  miniBarProgress: true,
  miniBarAutoExpand: true,
  speedEnabled: false,
  playbackSpeed: 1.0,
  audioMixEnabled: false,
  fadeDurationMs: 0,
  openInBilibiliEnabled: true,
  openInPilinkEnabled: true,
  sleepTimerEntryEnabled: false,
  skipIntroEntryEnabled: false,
  upSpaceEntryEnabled: false,
  trackVolumeEntryEnabled: false,
  volumeNormalizeEnabled: true,
  chaptersEntryEnabled: false,
  descEntryEnabled: false,
  lyricCentered: false,
  dragLyricSeek: false,
  immersiveMaterialTier: IMMERSIVE_TIER_EXQUISITE,
  listenCacheEnabled: true,
  saveToPublicDownloads: false,
  publicDownloadsDirUri: '',
  publicDirMigrated: false,
  playCdnLine: 'auto',
  autoPickedCdnLine: '',
  funcItemOrder: DEFAULT_FUNC_ITEM_ORDER,
  sleepTimerEnd: 0,
  floatLyricEnabled: false,
  floatLyricLocked: false,
  floatLyricEntryEnabled: true,
  showHomeTab: true,
  showDiaryTab: true,
  showSettingsTab: true,
  fontScale: 1.0,
  showHomeCards: true,
  liteMode: false
};

/** 播放倍速档位（与 media.PlaybackSpeed 枚举成员一一对应） */
export const PLAYBACK_SPEED_OPTIONS: number[] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0];

/** 倍速显示标签：1 → "1.0x"，0.25 → "0.25x"，1.5 → "1.5x" */
export function speedLabelOf(v: number): string {
  return `${v % 1 === 0 ? v.toFixed(1) : String(v)}x`;
}

/** 播放页进度条样式显示标签（设置页后缀 / toast 用；未知值回落「经典」） */
export function progressStyleLabelOf(style: string): string {
  if (style === PROGRESS_STYLE_SHIMMER) {
    return '流光';
  }
  if (style === PROGRESS_STYLE_PULSE) {
    return '波点';
  }
  if (style === PROGRESS_STYLE_WAVE) {
    return '频谱';
  }
  return '经典';
}

/** 播放页收起动画风格显示标签（设置页后缀 / toast 用；未知值回落「柔退」） */
export function closeStyleLabelOf(style: string): string {
  if (style === PLAYER_CLOSE_STYLE_MORPH_SWIPE) {
    return '柔退+手势';
  }
  if (style === PLAYER_CLOSE_STYLE_SLIDE) {
    return '下滑';
  }
  return '柔退';
}

/** 播放页封面风格显示标签（设置页后缀 / toast 用；未知值回落「唱片」） */
export function coverStyleLabelOf(style: string): string {
  if (style === PLAYER_COVER_STYLE_SQUARE) {
    return '方卡';
  }
  return '唱片';
}

/** 条目展示显示标签（设置页后缀 / toast 用；未知值回落「长条」） */
export function itemDisplayLabelOf(style: string): string {
  if (style === ITEM_DISPLAY_GRID) {
    return '大封面';
  }
  if (style === ITEM_DISPLAY_WIDE) {
    return '16:9长条';
  }
  return '长条';
}

/** 沉浸光感材质档位显示标签（设置页后缀 / toast 用；未知值回落默认档标签「精美」） */
export function immersiveTierLabelOf(tier: string): string {
  if (tier === IMMERSIVE_TIER_GENTLE) {
    return '轻柔';
  }
  if (tier === IMMERSIVE_TIER_SMOOTH) {
    return '流畅';
  }
  return '精美';
}

/**
 * 字体大小档位（设置 → 外观「字体大小」；数值 = 全局 fp 文字缩放系数）。
 * 上限取 1.3：迷你栏胶囊 / 底部页签标签 / 功能行 chips 均为固定高度布局，
 * 1.3 是布局安全上限（主流音乐类 App 同款口径）。
 */
export const FONT_SCALE_OPTIONS: number[] = [0.85, 1.0, 1.15, 1.3];

/** 字体大小档位显示标签（设置页后缀 / toast 用；未知值回落「标准」） */
export function fontScaleLabelOf(scale: number): string {
  if (scale === 0.85) {
    return '小';
  }
  if (scale === 1.15) {
    return '大';
  }
  if (scale === 1.3) {
    return '特大';
  }
  return '标准';
}

/** 逐字片段（卡拉 OK 高亮用） */
export interface LyricWord {
  text: string;
  /** 相对该行起始的偏移（ms） */
  offset: number;
  /** 持续时长（ms） */
  duration: number;
}

export interface LyricLine {
  /** 行起始时刻（秒）。静态歌词（无时间轴）也按 4s 均匀排布 */
  time: number;
  text: string;
  /** 翻译（无则空串；网易云 tlyric / QQ trans） */
  translation?: string;
  /** 罗马音（无则空串；只有网易云提供） */
  romaji?: string;
  /** 逐字时间轴（无则空数组） */
  words?: LyricWord[];
}

export interface LyricResult {
  lines: LyricLine[];
  synced: boolean;
  instrumental: boolean;
  trackName: string;
  artistName: string;
  sourceId: string;
  /** 命中的歌词源（LyricSourceApi.SOURCE_*；旧缓存无此字段） */
  source?: string;
  /** 是否带翻译轨 */
  hasTranslation?: boolean;
  /** 是否带逐字轨 */
  dynamic?: boolean;
}

export interface LyricCandidate {
  id: string;
  songId: string | number;
  mid: string;
  trackName: string;
  artistName: string;
  albumName: string;
  /** 时长（秒） */
  duration: number;
  image: string;
  /** 歌词源（netease / qq / oiapi） */
  source?: string;
  /** 源内 id（取歌词用；与 songId 同义但统一成字符串） */
  remoteId?: string;
}

export interface DownloadTask {
  id: string;
  musicId: string;
  title: string;
  artist: string;
  coverUrl: string;
  url: string;
  totalBytes: number;
  downloadedBytes: number;
  /**
   * 实时下载速度（字节/秒）。
   *
   * ⚠️ **只在内存里流转、不落库**（download_task 表没有这一列，也不该有：
   * 速度是瞬时量，重启后残留一个旧读数比显示 0 更误导）。字段为 0 时界面不显示速度。
   */
  speed: number;
  /**
   * 本条实际采用的音频档位 id（30216 / 30232 / 30280 …）与实测带宽（bps）。
   *
   * ⚠️ 同样**不落库**（download_task 表没有这两列，本项目刻意不为它做 DB 迁移）。
   * 用途是让用户看见「到底下到了什么音质」——尤其是遇到服务端只有低码率源的投稿时，
   * 界面上那句「192kbps」如果来自档位标签就是在骗人，必须用实测 bandwidth 说话。
   */
  audioQuality: number;
  audioBandwidth: number;
  status: DownloadStatus;
  errorMessage: string;
  createdAt: number;
  completedAt: number;
  localFilePath: string;
  /**
   * 来源歌单 id / 歌单名（空串 = 不是从歌单整单下载来的）。
   *
   * 为什么要落库：整单下载的一堆任务在下载管理里必须**聚成一张歌单卡片**、
   * 展开才看到单曲。若只放内存，重启 App 后分组就没了。
   *
   * ⚠️ 表结构变化走 `RdbHelper` 的幂等迁移（`PRAGMA table_info` 查列 →
   * 缺则 `ALTER TABLE ADD COLUMN`）—— 鸿蒙 RDB 的 `StoreConfig` 没有
   * version 字段、`RdbStore.version` 只读，指望不上自动升级，
   * `CREATE TABLE IF NOT EXISTS` 对已存在的表也**不会补列**。
   */
  playlistId: string;
  playlistName: string;
  /**
   * 合集归属三件套（多 P 视频下载的显式标记）：
   * - collectionTitle：展开前的原视频标题（用户视角的「合集名」）；
   * - partNo / partTotal：分 P 序号（1 起）与总 P 数。
   *
   * 为什么要落库：合集信息若只隐式存活在「首个分P复用 base 标题」这一约定里，
   * 下载页分组只能靠 musicId 的 bvid 前缀反推——首 P 被删后组标题退化成分P名、
   * 单 P 视频与「删剩 1 条的多 P 合集」无法区分、分 P 序号更是无从展示。
   * 与 playlistId/playlistName 同一套「归属标记」范式，RdbHelper 幂等迁移补列。
   * 单视频：collectionTitle 为空串、partNo/partTotal 为 0。
   */
  collectionTitle: string;
  partNo: number;
  partTotal: number;
}

// ===== B 站 API 原始结构（仅用于解析，字段按需保留） =====

export interface SearchResultItem {
  bvid: string;
  aid: number;
  title: string;
  author: string;
  /**
   * 投稿者 mid。**接口一直有返回**，声明成可选：字段缺失时退化成空串，
   * 不影响整块列表。
   */
  mid?: number;
  play: number;
  videoReview: number;
  duration: string;
  pubdate: number;
  pic: string;
  description: string;
}

export interface VideoOwner {
  mid: number;
  name: string;
  face: string;
}

export interface VideoStat {
  view: number;
  danmaku: number;
  like: number;
  coin: number;
  favorite: number;
  share: number;
}

export interface VideoPageInfo {
  cid: number;
  /** 分 P 序号（从 1 开始）。部分响应不携带，仅用于生成稳定 id。 */
  page?: number;
  part: string;
  duration: number;
}

/** 分段来源：官方 view_points（x/player/wbi/v2 服务端下发） */
export const CHAPTER_SOURCE_OFFICIAL: string = 'official';
/** 分段来源：视频简介时间戳行解析（公开 view 接口，不依赖登录与风控敏感端点） */
export const CHAPTER_SOURCE_DESC: string = 'desc';
/** 分段来源：UP 主置顶评论时间戳行解析（公开 reply 接口，仅取 isTop=true 真置顶楼） */
export const CHAPTER_SOURCE_TOP_COMMENT: string = 'topReply';

/**
 * B 站视频「章节分段」（UP 主在稿件编辑器添加的分段，web 端进度条上的章节标记）。
 * 来源：`x/player/wbi/v2` 响应的 `view_points` 字段（type === 'chapter' 条目），
 * from/to 单位秒。由 SubtitleLyricApi 解析、ChapterStore 按 cid 缓存发布
 * （STORE_VIDEO_CHAPTERS），播放页功能行「分段列表」与进度条刻度消费。
 */
export interface VideoChapter {
  /** 章节起点（秒） */
  from: number;
  /** 章节终点（秒） */
  to: number;
  /** 章节标题 */
  title: string;
  /**
   * 分段数据来源：'official'（view_points）/ 'desc'（简介时间戳解析）/
   * 'topReply'（置顶评论时间戳解析）。可选字段 —— 缺省按 official 处理
   * （兼容旧持久化数据与未打标的既有产物）；进度条刻度只读 from，不感知
   * 本字段；分段列表弹层据它显示来源标识。
   */
  source?: string;
}

export interface VideoDetail {
  bvid: string;
  aid: number;
  title: string;
  desc: string;
  pic: string;
  owner: VideoOwner;
  stat: VideoStat;
  duration: number;
  cid: number;
  videos: number;
  pages: VideoPageInfo[];
  pubdate: number;
  /**
   * B 站「合集」（ugc_season）：多个**独立视频**的集合。
   * 与多 P（pages，同一视频的分页）是两种形态：合集条目自带 bvid/cid，
   * 各自独立解析音源。无合集的视频该字段缺省（view 响应里无此键）。
   */
  ugc_season?: UgcSeason;
}

/** 合集条目的分 P 信息（episode.page，结构与 VideoPageInfo 同源的精简版） */
interface SeasonEpisodePage {
  cid: number;
  part: string;
  duration: number;
}

/** 合集条目：一个独立投稿视频（arc 里的字段摊平，只取构建 Track 需要的） */
export interface SeasonEpisode {
  bvid: string;
  aid: number;
  cid: number;
  title: string;
  /** 视频封面（arc.pic，可能是 http，使用前转 https） */
  pic?: string;
  /** 视频时长（秒，arc.duration） */
  duration?: number;
  author?: VideoOwner;
  page?: SeasonEpisodePage;
}

interface UgcSeasonSection {
  episodes: SeasonEpisode[];
}

/** B 站「合集」（ugc_season）：标题 / 封面 / 分 section 的条目列表（多数只有一个 section） */
export interface UgcSeason {
  id: number;
  title: string;
  cover?: string;
  sections?: UgcSeasonSection[];
}

/** B 站评论楼层：评论人信息（member，只取弹层展示消费的字段） */
export interface ReplyMember {
  mid: string;
  uname: string;
  avatar: string;
}

/** B 站评论楼层：内容体（content，只取展示消费的 message；emote / jump_url 等富文本结构不消费） */
export interface ReplyContent {
  message: string;
}

/** B 站评论楼层（/x/v2/reply/wbi/main 的 replies / top_replies 条目，只取展示消费的字段） */
export interface ReplyItem {
  rpid: number;
  mid: number;
  member: ReplyMember;
  content: ReplyContent;
  like: number;
  /** 发布时间（Unix 秒） */
  ctime: number;
}

/** /x/v2/reply/wbi/main 响应的 data 体（只取消费字段） */
export interface ReplyMainData {
  /** 置顶评论（UP 主置顶楼；多数视频无置顶为 null / 缺省） */
  top_replies?: ReplyItem[] | null;
  /** 普通评论楼列表（mode=2 请求时按热度排序） */
  replies?: ReplyItem[] | null;
}

/**
 * 「视频简介」弹层消费的规范化评论结果（getTopReply 返回）：
 * 置顶楼优先，无置顶回落热门首评（isTop=false），全无时返回 null。
 */
export interface TopReplyResult {
  /** 是否为 UP 置顶楼（false = 热门首评回落） */
  isTop: boolean;
  uname: string;
  message: string;
  like: number;
  /** 发布时间（Unix 秒） */
  ctime: number;
}

export interface AudioStream {
  id: number;
  quality: number;
  bandwidth: number;
  mimeType: string;
  codecid: number;
  baseUrl: string;
  backupUrl: string[];
  /**
   * 该音轨综合响度（LUFS，B 站 playurl 响应实测字段，官方未公开文档化）：
   * 「音量均衡」归一增益的数据源。缺失 = 服务端未下发 → 音量均衡对该曲不生效。
   */
  loudness?: number;
}

/** 杜比音轨容器：B 站把杜比全景声放在 dash.dolby.audio，不混入 dash.audio */
export interface DolbyData {
  audio: AudioStream[];
}

/**
 * Hi-Res FLAC 容器：`dash.flac = { display, audio }`。
 * 音轨本体在 **flac.audio（单对象，不是数组、也不直接挂在 flac 上）**；无无损音轨或账号
 * 无权限时整个 flac 为 null（audio 亦可为 null）—— 使用处一律真值判断。
 * audio 对象结构与 dash.audio 条目相同（id=30251、baseUrl、bandwidth…）。
 */
export interface FlacStream {
  /** 是否在播放器显示「Hi-Res 无损」切换按钮 */
  display: boolean;
  /** Hi-Res 音轨本体；缺失 / 无权限时为 null */
  audio?: AudioStream;
}

export interface DashData {
  audio: AudioStream[];
  video: AudioStream[];
  /** 杜比全景声档（30250）。仅 fnval 含对应位且登录态下服务端才下发，可为空。 */
  dolby?: DolbyData;
  /** Hi-Res 无损 FLAC 档（30251）。仅 fnval 含对应位且登录态下服务端才下发，可为空。 */
  flac?: FlacStream;
}

/**
 * durl 形态的播放流条目（老视频 / 服务端把 fnval 降级时的**唯一的**兜底）。
 *
 * 这一类响应**完全没有 dash 字段**：整段 mp4（音视频合一）以分段地址给出。
 * 对只看音轨的播放器来说它照样能出声 —— 视频轨白白解码，但没有更好选择：
 * 不接这条兜底，这类视频的表现就是「点哪首都播不出来」。
 */
export interface DurlItem {
  /** 分段序号，从 1 开始 */
  order: number;
  /**
   * 该分段时长，**单位毫秒**（实测 BV1GJ411x7h7 返回 212394）。
   * 用它算码率必须先 /1000。
   */
  length: number;
  /** 该分段字节数 */
  size: number;
  url: string;
  backup_url?: string[];
}

export interface PlayUrlData {
  quality: number;
  format: string;
  /** 正常响应必有；**降级到 durl 形态时整体缺失**，使用处必须判空 */
  dash?: DashData;
  /** 老视频 / 降级响应的分段流；与 dash 互斥（dash 缺失时才有值） */
  durl?: DurlItem[];
}

export interface TrackSource {
  bvid: string;
  aid: number;
  cid: number;
  title: string;
  artist: string;
  coverUrl: string;
  duration: number;
  audioUrl: string;
  /** 备用直链（dash.audio[].backupUrl 取前 3 条）：主直链挂死/被拒时的快速回退。 */
  audioBackupUrls: string[];
  audioQuality: number;
  audioMimeType: string;
  /** 所选音轨的实测带宽（bps）。见 DownloadTask.audioBandwidth 的说明。 */
  audioBandwidth: number;
  /** 所选音轨的综合响度（LUFS，见 AudioStream.loudness）：音量均衡归一增益数据源，缺失 = 不归一 */
  audioLoudness?: number;
}

