/**
 * 应用内更新检测（GitHub Releases + ghproxy 镜像加速 + 应用内 HAP 下载）。
 *
 * BiliMusic 是 sideload HAP、无应用市场更新通道，本模块补上这条通道：
 *   · 检查：GET `{mirror}https://api.github.com/repos/{repo}/releases/latest`
 *     （ghproxy 类镜像前缀逐个尝试 + 直连兜底；国内直连 api.github.com 时通时断，
 *     镜像前缀代理完整目标 URL，对 API 与 release 下载同样适用）；
 *   · 比较：release tag（剥 'v' 前缀）与当前 versionName 语义化比较
 *     （compareVersion，ChangelogEntries 既有实现）；
 *   · 提示：发现新版本写 STORE_UPDATE_INFO（AppStorage），Index 根部挂载的
 *     UpdateDialogHost 订阅弹窗 —— 设置页手动检查与启动自动检查同一通道；
 *   · 下载：release assets 里取第一个 .hap 资产，http 流式下载（dataReceive
 *     分块落盘 + 写链模式，简化：不做断点续传 / SHA-256，失败重下）优先落
 *     公共 Download/BiliMusic（不可写回落应用沙箱 update 目录），引导用户到
 *     文件管理器点击安装（第三方应用无自装权限，ohos.permission.INSTALL_BUNDLE
 *     是系统权限）。
 *
 * 节流：自动检查 24h 一次（PREF_LAST_UPDATE_CHECK_AT，失败也计入 ——
 * 防镜像不可达时每次启动都重试）；同一版本自动弹窗至多一次
 * （PREF_LAST_PROMPTED_VERSION）。手动检查不受节流限制。
 *
 * 发布侧约定：每个 release 恰挂一个与已装版本**同签名证书**的 .hap 资产
 * （否则用户点击安装会报签名不一致）；tag 建议 `v{versionName}`。
 */

import http from '@ohos.net.http';
import { fileIo as fs } from '@kit.CoreFileKit';
import { bundleManager } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import common from '@ohos.app.ability.common';
import { HttpUtil } from '../utils/HttpUtil';
import { compareVersion } from '../model/ChangelogEntries';
import { AppPreferences } from '../preferences/AppPreferences';
import { STORE_UPDATE_INFO, PREF_LAST_UPDATE_CHECK_AT, PREF_LAST_PROMPTED_VERSION } from '../common/Constants';

const TAG: string = '[AppUpdater]';

/** 更新源仓库（owner/repo） */
const UPDATE_REPO: string = 'chai2shi-spec/BiliMusic';

/** GitHub releases/latest API 直连地址 */
const RELEASE_API_URL: string = `https://api.github.com/repos/${UPDATE_REPO}/releases/latest`;

/** 更新 HAP 公共落盘目录（文件管理器「下载/BiliMusic」）；不可写回落应用沙箱 */
const UPDATE_HAP_PUBLIC_DIR: string = '/storage/Users/currentUser/Download/BiliMusic';

/**
 * ghproxy 类镜像前缀（拼接完整目标 URL 在后，代理 API 与 release 下载）。
 * 镜像可用性随时间漂移，失效改本数组即可（逐个尝试 + 直连兜底）。
 * 2026-12 实测：gh-proxy.com 可用；ghfast.top 境外 IP 403 但国内通路常见可用；
 * ghproxy.cn 域名已死（DNS 解析失败），移除。
 */
const UPDATE_MIRROR_PREFIXES: string[] = ['https://gh-proxy.com/', 'https://ghfast.top/'];

/** API 请求超时（ms）：镜像逐个尝试，单个超时不宜长（检查是低优先级后台行为） */
const API_TIMEOUT_MS: number = 8000;

/** 自动检查间隔（ms）：24h */
const AUTO_CHECK_INTERVAL_MS: number = 24 * 60 * 60 * 1000;

/** 下载流空闲超时（ms）：连续这么久一个字节都没来判死 */
const STREAM_IDLE_TIMEOUT_MS: number = 30000;

/** 进度回调节流（ms）：dataReceive 每个 chunk 都触发，Dialog @State 刷新按此节流 */
const PROGRESS_THROTTLE_MS: number = 200;

/** GitHub release 资产（assets 数组元素，raw 结构） */
interface GithubAssetRaw {
  name: string;
  browser_download_url: string;
  size: number;
}

/** GitHub release（releases/latest 响应，raw 结构；多余字段忽略） */
interface GithubReleaseRaw {
  tag_name: string;
  name: string;
  body: string;
  published_at: string;
  html_url: string;
  assets: GithubAssetRaw[];
}

/** 检查结果（供 UpdateDialog 展示 + 下载） */
export interface UpdateInfo {
  /** 新版本号（tag 剥 'v' 前缀，与 versionName 同口径比较） */
  version: string;
  /** release 标题（空串时 Dialog 落回「v{version}」） */
  title: string;
  /** 更新说明（release body，Markdown 原文；Dialog 展示前清洗） */
  body: string;
  /** 发布日期（'YYYY-MM-DD'） */
  publishedAt: string;
  /** release 网页地址（无 .hap 资产时的「去 GitHub 查看」兜底） */
  htmlUrl: string;
  /** .hap 资产下载地址（空串 = 该版本未附安装包） */
  hapUrl: string;
  /** .hap 资产大小（字节，0 = 未知；进度分母） */
  hapSize: number;
}

/** 下载过程回调（Dialog 注入：进度刷新 + 取消探测） */
export interface UpdateDownloadCallbacks {
  /** 进度回调（received 已收字节，total 总字节 —— total 可能为 0=未知） */
  onProgress: (received: number, total: number) => void;
  /** 取消探测：返回 true 时中止下载并清理半文件 */
  isCancelled: () => boolean;
}

/** 最近一次检查成功的镜像前缀（'' = 直连成功或从未成功）；下载优先走同一条路 */
let lastGoodMirrorPrefix: string = '';

/** 删文件（不存在忽略） */
function removeIfExists(path: string): void {
  try {
    if (fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (e) {
    // 忽略
  }
}

/** 目录可写探测：缺则递归建目录 + 写探针 + 删（mkdir 成功 ≠ 可写，公共目录挂载点可能只读） */
function ensureUpdateDirWritable(dir: string): boolean {
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    const probe: string = `${dir}/.probe`;
    const f: fs.File = fs.openSync(probe,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, 'ok');
    } finally {
      fs.closeSync(f);
    }
    fs.unlinkSync(probe);
    return true;
  } catch (e) {
    console.warn(`${TAG} update dir unusable: ${dir}`
      + ` (${e instanceof Error ? e.message : JSON.stringify(e)})`);
    return false;
  }
}

/**
 * 更新 HAP 落盘目录：优先公共 Download/BiliMusic，不可写回落应用沙箱
 * filesDir/update（context 由调用方传入 —— 本文件是非组件纯逻辑模块，
 * 不持有 UIAbility 上下文）。
 */
function resolveUpdateHapDir(context: common.UIAbilityContext): string {
  if (ensureUpdateDirWritable(UPDATE_HAP_PUBLIC_DIR)) {
    console.info(`${TAG} update hap dir: ${UPDATE_HAP_PUBLIC_DIR}`);
    return UPDATE_HAP_PUBLIC_DIR;
  }
  const fallback: string = `${context.filesDir}/update`;
  if (ensureUpdateDirWritable(fallback)) {
    console.warn(`${TAG} fallback update dir: ${fallback}`);
    return fallback;
  }
  console.error(`${TAG} no writable update dir`);
  return '';
}

/** 当前 versionName（读不到抛 Error） */
async function getSelfVersionName(): Promise<string> {
  const info: bundleManager.BundleInfo =
    await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
  if (info.versionName.length === 0) {
    throw new Error('read versionName failed');
  }
  return info.versionName;
}

/** tag → 版本号：剥 'v'/'V' 前缀（兼容 v1.2.0 / 1.2.0 两种命名） */
function tagToVersion(tag: string): string {
  return tag.startsWith('v') || tag.startsWith('V') ? tag.substring(1) : tag;
}

/**
 * 网络层错误 → 简短中文描述。
 * ohos http 超时抛出的 BusinessError.message 是携带完整 extendInfo 诊断
 * （DNS/TCP/TLS 分段计时，近千字符）的超长 JSON，直接拼进用户 toast 完全
 * 不可读；按错误码映射短语，未识别的截断到 60 字符。完整诊断照常进
 * console.warn 留痕。
 */
function describeNetError(e: Object): string {
  const be: BusinessError = e as BusinessError;
  if (be.code === 2300028) {
    return '网络连接超时';
  }
  if (be.code === 2300006) {
    return '域名解析失败';
  }
  if (be.code === 2300007) {
    return '无法连接服务器';
  }
  const msg: string = e instanceof Error ? e.message : JSON.stringify(e);
  if (msg.length > 60) {
    return `${msg.substring(0, 60)}…`;
  }
  return msg;
}

/**
 * 拉取 releases/latest 响应：镜像前缀逐个尝试（8s 超时），全败直连兜底。
 * 任一路径成功即返回并记录 lastGoodMirrorPrefix（下载复用同一条通路）。
 * @throws 全部路径失败（网络不通 / 仓库无 release 返回 404）
 */
async function fetchReleaseRaw(): Promise<GithubReleaseRaw> {
  // 尝试序列：镜像在前、直连兜底（'' 前缀 = 直连）
  const prefixes: string[] = UPDATE_MIRROR_PREFIXES.slice();
  prefixes.push('');
  let lastError: string = '';
  for (let i = 0; i < prefixes.length; i++) {
    const url: string = `${prefixes[i]}${RELEASE_API_URL}`;
    try {
      const rel: GithubReleaseRaw = await HttpUtil.requestJson<GithubReleaseRaw>(url, {
        timeoutMs: API_TIMEOUT_MS,
        skipCookie: true,
        skipReferer: true
      });
      lastGoodMirrorPrefix = prefixes[i];
      console.info(`${TAG} release fetched via ${prefixes[i].length > 0 ? prefixes[i] : 'direct'}`);
      return rel;
    } catch (e) {
      // 完整诊断（含 extendInfo JSON）进日志，toast 只拿短语
      lastError = describeNetError(e);
      const detail: string = e instanceof Error ? e.message : JSON.stringify(e);
      console.warn(`${TAG} fetch release failed via ${prefixes[i].length > 0 ? prefixes[i] : 'direct'}: ${detail}`);
    }
  }
  throw new Error(`检查更新失败（${lastError}）`);
}

/**
 * 检查 GitHub 最新版本。
 * @returns UpdateInfo = 有新版本；null = 已是最新
 * @throws 网络 / 解析失败（手动入口 toast，自动入口 catch 静默）
 */
export async function checkForUpdate(): Promise<UpdateInfo | null> {
  const raw: GithubReleaseRaw = await fetchReleaseRaw();
  if (raw.tag_name === undefined || raw.tag_name === null || raw.tag_name.length === 0) {
    // 仓库无 release 时 GitHub 回 404（requestJson 抛错进不了这里）；
    // 到这里说明响应结构异常（镜像插了广告页 / API 变更），按失败处理
    throw new Error('发布信息解析失败');
  }
  const remoteVersion: string = tagToVersion(raw.tag_name);
  const currentVersion: string = await getSelfVersionName();
  if (compareVersion(remoteVersion, currentVersion) <= 0) {
    return null;
  }
  // 取第一个 .hap 资产（发布约定：每个 release 恰挂一个 HAP）
  let hapUrl: string = '';
  let hapSize: number = 0;
  const assets: GithubAssetRaw[] = raw.assets ?? [];
  for (let i = 0; i < assets.length; i++) {
    if (assets[i].name.toLowerCase().endsWith('.hap')) {
      hapUrl = assets[i].browser_download_url;
      hapSize = assets[i].size;
      break;
    }
  }
  const info: UpdateInfo = {
    version: remoteVersion,
    title: raw.name ?? '',
    body: raw.body ?? '',
    publishedAt: (raw.published_at ?? '').substring(0, 10),
    htmlUrl: raw.html_url ?? `https://github.com/${UPDATE_REPO}/releases/latest`,
    hapUrl: hapUrl,
    hapSize: hapSize
  };
  console.info(`${TAG} update available: ${remoteVersion} (current ${currentVersion}) hap=${hapUrl.length > 0}`);
  return info;
}

/**
 * 启动静默检查入口（Index aboutToAppear 延迟调用）。
 * 24h 节流（失败也计入）；发现新版本且未弹过时写 STORE_UPDATE_INFO
 * 弹更新弹窗；任何失败静默（console 记录），绝不打扰启动。
 */
export async function maybeAutoCheckUpdate(): Promise<void> {
  try {
    const lastAt: number = AppPreferences.getLastUpdateCheckAt();
    if (Date.now() - lastAt < AUTO_CHECK_INTERVAL_MS) {
      return;
    }
    // 先写时刻再检查：失败也计入节流，防镜像不可达时每次启动都重试
    await AppPreferences.setLastUpdateCheckAt(Date.now());
    const info: UpdateInfo | null = await checkForUpdate();
    if (info === null) {
      return;
    }
    if (AppPreferences.getLastPromptedVersion() === info.version) {
      // 同版本已弹过：不打扰（手动检查不受此限）
      return;
    }
    await AppPreferences.setLastPromptedVersion(info.version);
    AppStorage.setOrCreate(STORE_UPDATE_INFO, info);
  } catch (e) {
    const err: Error = e instanceof Error ? e : new Error(JSON.stringify(e));
    console.warn(`${TAG} auto check failed: ${err.message}`);
  }
}

/**
 * 手动检查入口（设置页「检查更新」）。
 * 与自动检查的差异：不受 24h 节流限制；无新版本返回 false 由调用方 toast
 * 「已是最新版本」；有新版本写 STORE_UPDATE_INFO（弹窗由 UpdateDialogHost
 * 展示）并记录已提示版本。
 * @returns true = 发现新版本（弹窗已触发）；false = 已是最新
 * @throws 网络失败（调用方 toast「检查失败」）
 */
export async function manualCheckUpdate(): Promise<boolean> {
  const info: UpdateInfo | null = await checkForUpdate();
  if (info === null) {
    return false;
  }
  await AppPreferences.setLastPromptedVersion(info.version);
  AppStorage.setOrCreate(STORE_UPDATE_INFO, info);
  return true;
}

/**
 * 单次流式下载（dataReceive 分块落盘 + 写链；无续传 / 无校验和）。
 * @returns 落盘文件大小
 * @throws 取消 / HTTP 错误 / 空闲超时 / 写失败 / 大小校验不过
 */
async function downloadHapOnce(url: string, outPath: string,
  cb: UpdateDownloadCallbacks): Promise<number> {
  const request: http.HttpRequest = http.createHttp();
  let fd: number = -1;
  let dataEnded: boolean = false;
  let writeChain: Promise<void> = Promise.resolve();
  let writeFailed: boolean = false;
  let fatalError: string = '';
  let total: number = 0;
  let received: number = 0;
  let lastDataAt: number = Date.now();
  let lastProgressAt: number = 0;

  try {
    const fileHandle: fs.File = await fs.open(outPath,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fd = fileHandle.fd;
  } catch (e) {
    request.destroy();
    throw new Error('创建下载文件失败');
  }

  request.on('headersReceive', (header: Object): void => {
    try {
      const h: Record<string, Object> = header as Record<string, Object>;
      let rawCl: Object | undefined = h['content-length'];
      if (rawCl === undefined) {
        rawCl = h['Content-Length'];
      }
      if (rawCl !== undefined && rawCl !== null) {
        const n: number = Number(rawCl);
        // 重定向链每一跳都会触发 headersReceive（302 中转跳的 Content-Length
        // 只有 1KB 上下），只接受更大的值
        if (n > total) {
          total = n;
        }
      }
    } catch (e) {
      // 头解析失败不影响下载，total 保持 0（进度显示「未知」）
    }
  });

  // ⚠️ 整个回调体包 try/catch：回调里抛出的异常没有 Promise 链能接住，
  // 会变成主线程未捕获异常直接闪退
  request.on('dataReceive', (data: ArrayBuffer): void => {
    try {
      if (cb.isCancelled()) {
        fatalError = 'cancelled';
        return;
      }
      if (writeFailed || fatalError.length > 0) {
        return;
      }
      const offset: number = received;
      received += data.byteLength;
      lastDataAt = Date.now();
      // ⚠️ 拷贝一份再排队：回调的 ArrayBuffer 由网络层持有，异步落盘时可能
      // 已被下一批数据覆盖；fs.write 可能短写，必须循环补齐
      const chunk: ArrayBuffer = data.slice(0);
      writeChain = writeChain.then(async (): Promise<void> => {
        try {
          let done: number = 0;
          while (done < chunk.byteLength) {
            const rest: ArrayBuffer = done === 0 ? chunk : chunk.slice(done);
            const n: number = await fs.write(fd, rest, {
              offset: offset + done,
              length: rest.byteLength
            });
            if (n <= 0) {
              throw new Error(`write returned ${n}`);
            }
            done += n;
          }
        } catch (e) {
          writeFailed = true;
          fatalError = '写文件失败';
        }
      });
      // 进度节流：每 chunk 都回调太频繁，Dialog @State 刷新按 200ms 节流
      const now: number = Date.now();
      if (now - lastProgressAt >= PROGRESS_THROTTLE_MS || received >= total) {
        lastProgressAt = now;
        cb.onProgress(received, total);
      }
    } catch (e) {
      writeFailed = true;
      fatalError = '接收数据失败';
    }
  });

  request.on('dataEnd', (): void => {
    dataEnded = true;
  });

  try {
    const opts: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: {},
      connectTimeout: 15000,
      readTimeout: 60000
    };
    const code: number = await request.requestInStream(url, opts);
    if (code !== 200) {
      fatalError = `HTTP ${code}`;
    }
    // requestInStream 的 Promise 只代表响应头到达，必须等 dataEnd
    // （判据是空闲超时：连续这么久一个字节都没来才算断）
    while (!dataEnded && fatalError.length === 0 && !cb.isCancelled()
      && Date.now() - lastDataAt < STREAM_IDLE_TIMEOUT_MS) {
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, 50);
      });
    }
    if (cb.isCancelled() && fatalError.length === 0) {
      fatalError = 'cancelled';
    }
    if (!dataEnded && fatalError.length === 0) {
      fatalError = '连接空闲超时';
    }
    await writeChain;
    if (fatalError === 'cancelled') {
      throw new Error('已取消');
    }
    if (writeFailed) {
      throw new Error(fatalError.length > 0 ? fatalError : '写文件失败');
    }
    if (fatalError.length > 0) {
      throw new Error(fatalError);
    }
    // 大小校验：content-length 已知时严格对齐（HAP 二进制不会被 gzip 改长度）
    const st: fs.Stat = fs.statSync(outPath);
    if (st.size <= 0) {
      throw new Error('下载内容为空');
    }
    if (total > 0 && st.size !== total) {
      throw new Error('下载不完整，请重试');
    }
    cb.onProgress(st.size, total > 0 ? total : st.size);
    return st.size;
  } finally {
    // 严格顺序：摘监听 → 等写链 → 关文件 → 销毁请求
    try {
      request.off('dataReceive');
      request.off('headersReceive');
      request.off('dataEnd');
    } catch (e) {
      // 忽略
    }
    try {
      await writeChain;
    } catch (e) {
      // 忽略
    }
    if (fd >= 0) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        // 忽略
      }
    }
    request.destroy();
  }
}

/**
 * 下载更新 HAP：优先「检查时成功的镜像前缀 + hapUrl」，
 * 失败直连兜底重试一次；取消 / 失败清理半文件。
 *
 * @param context UIAbility 上下文（公共 Download 目录不可写时回落应用沙箱）
 * @returns 落盘路径（优先公共 Download/BiliMusic，不可写回落沙箱 update 目录；
 *          文件名 `BiliMusic_v{version}.hap`）
 * @throws 存储不可用 / 下载失败 / 已取消（调用方 toast）
 */
export async function downloadUpdateHap(info: UpdateInfo,
  cb: UpdateDownloadCallbacks, context: common.UIAbilityContext): Promise<string> {
  if (info.hapUrl.length === 0) {
    throw new Error('该版本未附安装包');
  }
  const root: string = resolveUpdateHapDir(context);
  if (root.length === 0) {
    throw new Error('存储不可用，无法下载');
  }
  const outPath: string = `${root}/BiliMusic_v${info.version}.hap`;
  removeIfExists(outPath);
  // 尝试序列：检查成功的镜像前缀在前，直连兜底
  const urls: string[] = [];
  if (lastGoodMirrorPrefix.length > 0) {
    urls.push(`${lastGoodMirrorPrefix}${info.hapUrl}`);
  }
  urls.push(info.hapUrl);
  let lastError: string = '下载失败';
  for (let i = 0; i < urls.length; i++) {
    try {
      const bytes: number = await downloadHapOnce(urls[i], outPath, cb);
      console.info(`${TAG} hap downloaded: ${outPath} bytes=${bytes}`);
      return outPath;
    } catch (e) {
      const err: Error = e instanceof Error ? e : new Error(JSON.stringify(e));
      lastError = err.message;
      // 用户主动取消不换路重试，直接终止
      if (err.message === '已取消') {
        removeIfExists(outPath);
        throw err;
      }
      console.warn(`${TAG} download attempt ${i + 1} failed: ${err.message}`);
      removeIfExists(outPath);
    }
  }
  throw new Error(lastError);
}
