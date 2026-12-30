/**
 * 歌单页唱片架「拾音摘要」两张卡（听歌节奏 + 本周标签）。
 *
 * 仅在外观设置关闭「拾音页签」后，挂在未取碟态信息区（DownloadsShelfCard 下方）：
 * 拾音页签隐藏后仍能一眼看到本周听歌节奏与标签，标签点击直达搜索。
 *
 * 数据链与拾音页同口径：PlaySessionStore.querySessions → computeDiaryReport(Week)
 * → VideoTagStore.getTagsForBatch → computeDiaryTagCloud。
 * 冷启动纪律：首次全量会话查询门控到歌单页签激活（activeTab === 1），
 * 不裸跑在启动路径上；sessionRev 落库信号去抖刷新。
 */

import { querySessions, PlaySession } from '../service/PlaySessionStore';
import { getTagsForBatch } from '../service/VideoTagStore';
import {
  DiaryPeriod,
  DiaryReport,
  DiaryBucket,
  DiaryTopTrack,
  DiaryTagEntry,
  computeDiaryReport,
  computeDiaryTagCloud
} from '../service/ListenDiaryStats';
import { NavStackHolder } from '../service/NavStackHolder';
import { SearchRouteParam } from '../service/NavRouteParams';
import { ThemeState } from '../common/state/ThemeState';
import { MainUiState } from '../common/state/MainUiState';
import { SignalsState } from '../common/state/SignalsState';

/** 柱状图绘图区高度（vp，与拾音页节奏卡同规格） */
const CHART_PLOT_HEIGHT: number = 92;
/** 均值虚线的短横条槽数（每槽 2.5% 宽 × 40 = 全宽） */
const DASH_SEGMENTS: number[] = [];
for (let i = 0; i < 40; i++) {
  DASH_SEGMENTS.push(i);
}
/** 标签云展示条数上限（权重降序取前 N） */
const TAG_CLOUD_MAX: number = 10;
/** 标签批量拉取并发数（与拾音页一致） */
const TAG_FETCH_CONCURRENCY: number = 4;
/** 实时刷新去抖（ms） */
const SESSION_RELOAD_DEBOUNCE_MS: number = 800;
/** 歌单页签逻辑下标（与 Index 的 TAB_PLAYLISTS 同值；模块私有常量跨文件不可引用） */
const PLAYLISTS_TAB_INDEX: number = 1;

@ComponentV2
export struct DiaryShelfCards {
  theme: ThemeState = ThemeState.instance();
  mainUi: MainUiState = MainUiState.instance();
  signals: SignalsState = SignalsState.instance();

  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }

  @Computed
  get themeDeep(): string {
    return this.theme.themeDeep;
  }

  @Computed
  get themeSurface(): string {
    return this.theme.themeSurface;
  }

  /** 当前活动页签（只读镜像 MainUiState.activeTab） */
  @Computed get activeTab(): number {
    return this.mainUi.activeTab;
  }

  /** 播放会话 rev（PlaySessionStore.appendSession 落库递增） */
  @Computed get sessionRev(): number {
    return this.signals.sessionRev;
  }

  /** 本周报告（与拾音页周视图同口径） */
  @Local report: DiaryReport = computeDiaryReport(DiaryPeriod.Week, Date.now(), []);
  /** 本周标签云（空数组 = 无标签 / 拉取未完成，卡片整块隐藏） */
  @Local tagCloud: DiaryTagEntry[] = [];

  private historySessions: PlaySession[] = [];
  private loadSeq: number = 0;
  private tagCloudSeq: number = 0;
  private statsLoaded: boolean = false;
  private loadedSessionRev: number = -1;
  private reloadDebounceId: number = -1;
  private alive: boolean = true;

  aboutToAppear(): void {
    this.loadStatsOnce();
  }

  aboutToDisappear(): void {
    this.alive = false;
    if (this.reloadDebounceId >= 0) {
      clearTimeout(this.reloadDebounceId);
      this.reloadDebounceId = -1;
    }
  }

  /** 首次全量会话查询门控到歌单页签激活；后续激活只补拉过期快照 */
  private loadStatsOnce(): void {
    if (this.activeTab !== PLAYLISTS_TAB_INDEX) {
      return;
    }
    if (this.statsLoaded) {
      this.reloadIfStale();
      return;
    }
    this.statsLoaded = true;
    this.reload();
  }

  private reloadIfStale(): void {
    if (this.sessionRev !== this.loadedSessionRev) {
      this.reload();
    }
  }

  @SyncMonitor('activeTab')
  onTabActivated(m: IMonitor): void {
    this.loadStatsOnce();
  }

  @SyncMonitor('sessionRev')
  onSessionRevChanged(m: IMonitor): void {
    if (this.activeTab !== PLAYLISTS_TAB_INDEX || this.reloadDebounceId >= 0) {
      return;
    }
    this.reloadDebounceId = setTimeout((): void => {
      this.reloadDebounceId = -1;
      if (this.alive && this.activeTab === PLAYLISTS_TAB_INDEX) {
        this.reloadIfStale();
      }
    }, SESSION_RELOAD_DEBOUNCE_MS);
  }

  private async reload(): Promise<void> {
    const seq: number = ++this.loadSeq;
    const sessions: PlaySession[] = await querySessions(0, Date.now());
    if (!this.alive || seq !== this.loadSeq) {
      return;
    }
    this.historySessions = sessions;
    this.loadedSessionRev = this.sessionRev;
    this.rebuild();
  }

  private rebuild(): void {
    this.report = computeDiaryReport(DiaryPeriod.Week, Date.now(), this.historySessions);
    this.tagCloud = [];
    this.refreshTagCloud();
  }

  private async refreshTagCloud(): Promise<void> {
    const seq: number = ++this.tagCloudSeq;
    const tagTracks: DiaryTopTrack[] = this.report.tagTracks;
    if (tagTracks.length === 0) {
      this.tagCloud = [];
      return;
    }
    const seen: Set<string> = new Set<string>();
    const bvids: string[] = [];
    for (let i = 0; i < tagTracks.length; i++) {
      const bvid: string = tagTracks[i].bvid;
      if (bvid.length > 0 && !seen.has(bvid)) {
        seen.add(bvid);
        bvids.push(bvid);
      }
    }
    const tagsByBvid: Map<string, string[]> =
      await getTagsForBatch(bvids, TAG_FETCH_CONCURRENCY);
    if (!this.alive || seq !== this.tagCloudSeq) {
      return;
    }
    this.tagCloud = computeDiaryTagCloud(tagTracks, tagsByBvid, TAG_CLOUD_MAX);
  }

  /** 柱高百分比：峰值 100%，其余按比例，0 也有 4% 的点 */
  private barPct(ms: number, maxMs: number): number {
    if (maxMs <= 0) {
      return 4;
    }
    return Math.max(4, Math.round(ms / maxMs * 100));
  }

  private isPeakBar(ms: number, maxMs: number): boolean {
    return maxMs > 0 && ms >= maxMs;
  }

  private avgLineVp(): number {
    if (this.report.maxBucketMs <= 0) {
      return 0;
    }
    return Math.min(CHART_PLOT_HEIGHT,
      this.report.avgMsPerBucket / this.report.maxBucketMs * CHART_PLOT_HEIGHT);
  }

  private completionText(): string {
    let text: string = `完播 ${this.report.completionPct}%`;
    if (this.report.abandonedCount > 0) {
      text = `${text} · ${this.report.abandonedCount} 首中途切走`;
    }
    return text;
  }

  private chartAccessibilityText(): string {
    let text: string = `${this.report.sectionPrefix}听歌节奏，${this.report.peakLabel}`;
    if (this.report.avgLabel.length > 0) {
      text = `${text}，${this.report.avgLabel}`;
    }
    if (this.report.completionPct >= 0) {
      text = `${text}，${this.completionText()}`;
    }
    return text;
  }

  private tagRel(entry: DiaryTagEntry): number {
    const max: number = this.tagCloud.length > 0 ? this.tagCloud[0].weight : 0;
    return max > 0 ? entry.weight / max : 1;
  }

  private tagFontSize(rel: number): number {
    if (rel >= 0.6) {
      return 20;
    }
    if (rel >= 0.3) {
      return 16;
    }
    return 13;
  }

  private openTagSearch(entry: DiaryTagEntry): void {
    NavStackHolder.push('Search', new SearchRouteParam(entry.name));
  }

  /** 听歌节奏卡（与拾音页周视图节奏卡同款视觉） */
  @Builder
  rhythmCard() {
    Column() {
      Row() {
        Text('听歌节奏')
          .fontSize(16)
          .fontWeight(600)
          .fontColor($r('app.color.text_primary'))
        Blank()
        Text(this.report.peakLabel)
          .fontSize(13)
          .fontColor(this.themeDeep)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Stack({ alignContent: Alignment.BottomStart }) {
        Row() {
          ForEach(this.report.buckets, (b: DiaryBucket): void => {
            Column() {
              Row()
                .width(this.report.barWidthVp)
                .height(`${this.barPct(b.ms, this.report.maxBucketMs)}%`)
                .borderRadius(this.report.barWidthVp / 2)
                .backgroundColor(this.themePrimary)
                .opacity(this.isPeakBar(b.ms, this.report.maxBucketMs) ? 1 : 0.24)
            }
            .layoutWeight(1)
            .height('100%')
            .justifyContent(FlexAlign.End)
            .alignItems(HorizontalAlign.Center)
          }, (b: DiaryBucket): string => `${b.label}_${b.ms}`)
        }
        .width('100%')
        .height('100%')

        if (this.report.maxBucketMs > 0) {
          Row() {
            ForEach(DASH_SEGMENTS, (n: number): void => {
              Row() {
                Row()
                  .width(4)
                  .height(2)
                  .borderRadius(1)
                  .backgroundColor(this.themePrimary)
                  .opacity(0.55)
              }
              .width('2.5%')
              .justifyContent(FlexAlign.Center)
            }, (n: number): string => `d${n}`)
          }
          .width('100%')
          .height(2)
          .margin({ bottom: this.avgLineVp() })
        }
      }
      .width('100%')
      .height(CHART_PLOT_HEIGHT)
      .margin({ top: 12 })

      Row() {
        ForEach(this.report.buckets, (b: DiaryBucket): void => {
          Text(b.label)
            .fontSize(11)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .height(15)
            .layoutWeight(1)
            .textAlign(TextAlign.Center)
        }, (b: DiaryBucket): string => `axis_${b.label}_${b.ms}`)
      }
      .width('100%')
      .margin({ top: 4 })

      if (this.report.avgLabel.length > 0 || this.report.completionPct >= 0) {
        Row() {
          if (this.report.avgLabel.length > 0) {
            Text(this.report.avgLabel)
              .fontSize(11)
              .fontColor($r('app.color.text_tertiary'))
              .maxLines(1)
          }
          Blank()
          if (this.report.completionPct >= 0) {
            Text(this.completionText())
              .fontSize(11)
              .fontColor($r('app.color.text_tertiary'))
              .textAlign(TextAlign.End)
              .maxLines(1)
          }
        }
        .width('100%')
        .margin({ top: 8 })
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 8 })
    .backgroundColor(this.themeSurface)
    .borderRadius(12)
    .accessibilityText(this.chartAccessibilityText())
    .accessibilityLevel('yes')
  }

  /** 本周标签卡（纯文字字号分层标签云，点击进搜索） */
  @Builder
  tagCard() {
    Column() {
      Row() {
        Text(`${this.report.sectionPrefix}标签`)
          .fontSize(16)
          .fontWeight(600)
          .fontColor($r('app.color.text_primary'))
        Blank()
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.tagCloud, (entry: DiaryTagEntry): void => {
          Row() {
            Text(entry.name)
              .fontSize(this.tagFontSize(this.tagRel(entry)))
              .fontWeight(this.tagRel(entry) >= 0.6 ? 600 : FontWeight.Normal)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
          }
          .padding({ left: 4, right: 4, top: 6, bottom: 6 })
          .margin({ right: 4 })
          .stateStyles({
            pressed: { .backgroundColor($r('app.color.press_overlay')) },
            normal: { .backgroundColor(Color.Transparent) }
          })
          .borderRadius(6)
          .accessibilityText(`搜索标签${entry.name}`)
          .accessibilityLevel('yes')
          .onClick((): void => {
            this.openTagSearch(entry);
          })
        }, (entry: DiaryTagEntry): string => `${entry.name}_${entry.weight}`)
      }
      .width('100%')
      .margin({ top: 8 })
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 14, bottom: 10 })
    .backgroundColor(this.themeSurface)
    .borderRadius(12)
    .accessibilityText(`${this.report.sectionPrefix}标签，共 ${this.tagCloud.length} 个`)
    .accessibilityLevel('yes')
  }

  build() {
    Column({ space: 12 }) {
      this.rhythmCard()
      if (this.tagCloud.length > 0) {
        this.tagCard()
      }
    }
    .width('100%')
  }
}
