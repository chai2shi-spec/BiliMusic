/**
 * B 站链接深链处理（Deep Linking 入口）。
 *
 * 触发链路：浏览器 / 分享面板打开 `m.bilibili.com`、`www.bilibili.com`、
 * `b23.tv` 的 https 链接 → 系统按 module.json5 里注册的 browsable skills
 * 匹配到本应用 → EntryAbility onCreate / onNewWant 收到带 uri 的 Want →
 * 本服务解析并直接播放：
 *   · `m.bilibili.com/audio/au{id}`（音频区独立音频投稿）→ 取歌曲信息播 m4a/flac；
 *   · `…/video/BV…`（视频稿件）→ 与站内点播同链路（view + playurl 取音轨）；
 *   · `b23.tv/{code}`（分享短链）→ 302 反查真实地址后再按上两条分流。
 * 不支持的路径明确 toast，不静默吞（用户是从「用 BiliMusic 打开」进来的，
 * 没有反馈会被当成点了没反应）。
 *
 * 时序保障：播放前必须 await AppContainer.initRest（幂等 Promise）——
 * 冷启动深链到达 onCreate 时 MusicPlayer 尚未 init，直接 playTrack 会
 * 在未就绪的播放器上挂音源。该 await 由调用方（EntryAbility）完成。
 */

import { buildAudioAreaTrack, BiliApiError, fetchAudioAreaSongInfo, getVideoDetail, AudioAreaSongInfo } from '../api/BilibiliApi';
import { buildTrack, Track, VideoDetail } from '../model/MusicModels';
import { MusicPlayer } from '../player/MusicPlayer';
import { showAppToast } from '../components/AppToast';
import { HttpUtil } from '../utils/HttpUtil';
import { toHttpsUrl } from '../utils/TextUtil';
import { BILI_REFERER, STORE_CARD_OPEN_PLAYER_SEQ } from '../common/Constants';

/** 音频区作品链接：`bilibili.com/audio/au{id}`（m. / www. 均匹配） */
const AU_ID_PATTERN: RegExp = /bilibili\.com\/audio\/au(\d{1,15})/i;
/** 视频稿件链接：`bilibili.com/video/BV…`（仅 BV 号形态，av 号不在此列） */
const BV_ID_PATTERN: RegExp = /bilibili\.com\/video\/(BV[1-9A-HJ-NP-Za-km-z]{10})/i;

/**
 * Want 的 uri 是否本应用注册的 B 站深链域。
 * 未注册域（如第三方站外链接）直接忽略，不影响正常启动。
 */
export function isBiliLinkUri(uri: string): boolean {
  return uri.indexOf('bilibili.com/') >= 0 || uri.indexOf('b23.tv/') >= 0;
}

/**
 * 解析并播放一条 B 站链接（深链统一入口，含错误兜底）。
 * 必须在 AppContainer.initRest 完成后调用（见文件头注释）。
 */
export async function playBiliLink(uri: string): Promise<void> {
  try {
    let target: string = uri;
    // b23.tv 分享短链：302 反查真实地址（Location 与 UA 无关，见
    // HttpUtil.probeRedirectLocation 注释）。解析失败明确提示 ——
    // 短链是分享面板最常见形态，静默吞会被当成「点了没反应」。
    if (target.indexOf('b23.tv/') >= 0) {
      const redirected: string = await HttpUtil.probeRedirectLocation(target);
      if (redirected.length === 0) {
        showAppToast('分享短链解析失败，请稍后重试', 2200);
        return;
      }
      target = redirected;
    }
    const auMatch: RegExpMatchArray | null = target.match(AU_ID_PATTERN);
    if (auMatch !== null && auMatch.length > 1) {
      await playAudioArea(auMatch[1]);
      return;
    }
    const bvMatch: RegExpMatchArray | null = target.match(BV_ID_PATTERN);
    if (bvMatch !== null && bvMatch.length > 1) {
      await playVideo(bvMatch[1]);
      return;
    }
    showAppToast('该链接暂不支持在 BiliMusic 打开', 2200);
  } catch (e) {
    // -404：B 站侧查无此稿件 / 音频（已删除 / 仅特定用户可见）——
    // 与「网络抖动稍后可试」分化文案，避免用户对失效链接反复重试
    const gone: boolean = e instanceof BiliApiError && e.code === -404;
    const detail: string = e instanceof Error ? e.message : JSON.stringify(e);
    console.error(`[DeepLink] play bili link failed: ${detail}`);
    showAppToast(gone ? '作品不存在或已下架' : '链接打开失败，请稍后重试', 2200);
  }
}

/**
 * 音频区作品：取歌曲信息（标题 / UP 主 / 封面 / 时长）构建 isAudioArea
 * 条目播放 —— 音源直链由播放内核 loadAndPlay 的音频区分支按 auId 实时
 * 解析（与直播同款「直链绝不提前缓存」约定）。
 */
async function playAudioArea(auid: string): Promise<void> {
  const info: AudioAreaSongInfo = await fetchAudioAreaSongInfo(auid);
  playTrackAndOpenPlayer(buildAudioAreaTrack(info));
}

/**
 * 视频稿件：与站内点播同链路 —— 预取 view 详情补齐标题 / UP 主 / 封面 /
 * cid（loadAndPlay 的点播分支按 bvid 实时解析音轨，不依赖这里的直链）。
 */
async function playVideo(bvid: string): Promise<void> {
  const detail: VideoDetail = await getVideoDetail(bvid);
  const track: Track = buildTrack({
    id: detail.bvid,
    bvid: detail.bvid,
    aid: String(detail.aid),
    cid: String(detail.cid),
    title: detail.title,
    artist: detail.owner.name,
    coverUrl: toHttpsUrl(detail.pic),
    duration: detail.duration,
    upMid: String(detail.owner.mid),
    playCount: detail.stat.view,
    pubdate: detail.pubdate,
    videoUrl: `${BILI_REFERER}/video/${detail.bvid}`
  });
  playTrackAndOpenPlayer(track);
}

/**
 * 播放并展开全屏播放页：递增 STORE_CARD_OPEN_PLAYER_SEQ（桌面卡片拉起
 * 播放页的既有跨层信号），Index 的 @Watch / aboutToAppear 补刀双时序
 * 消费，冷启动（页面未挂）与热启动（已在播）都能直达播放页。
 */
function playTrackAndOpenPlayer(track: Track): void {
  MusicPlayer.getInstance().playTrack(track);
  const seq: number = (AppStorage.get<number>(STORE_CARD_OPEN_PLAYER_SEQ) ?? 0) + 1;
  AppStorage.setOrCreate(STORE_CARD_OPEN_PLAYER_SEQ, seq);
}
