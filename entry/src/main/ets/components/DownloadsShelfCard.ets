/**
 * 歌单页唱片架模式下的「下载卡片」（原顶栏下载图标移位而来）：
 * 显示已下载完成歌曲数量与占用文件大小（口径同下载页副行：仅 COMPLETED
 * 任务计数 + Σ totalBytes），点击进入下载管理二级页。
 *
 * 快照隔离：本组件自持 DownloadsState 订阅，下载中 5Hz 快照只重渲染本卡片，
 * 不牵动 PlaylistShelf / 歌单页整页 build。
 */

import { DownloadTask, DownloadStatus } from '../model/MusicModels';
import { NavStackHolder } from '../service/NavStackHolder';
import { DownloadsState } from '../common/state/DownloadsState';
import { ThemeState } from '../common/state/ThemeState';
import { formatBytes } from '../utils/SettingsShared';

@ComponentV2
export struct DownloadsShelfCard {
  downloads: DownloadsState = DownloadsState.instance();
  theme: ThemeState = ThemeState.instance();

  /** 下载任务快照（仅驱动已下载数量 / 文件大小重算） */
  @Computed
  get tasks(): DownloadTask[] {
    return this.downloads.downloadTasks;
  }

  @Computed
  get themePrimary(): string {
    return this.theme.themePrimary;
  }

  @Computed
  get themeSurface(): string {
    return this.theme.themeSurface;
  }

  /** 已完成任务数 */
  @Computed
  get doneCount(): number {
    let n: number = 0;
    const list: DownloadTask[] = this.tasks;
    for (let i: number = 0; i < list.length; i++) {
      if (list[i].status === DownloadStatus.COMPLETED) {
        n += 1;
      }
    }
    return n;
  }

  /** 已完成任务文件总大小（字节） */
  @Computed
  get doneBytes(): number {
    let total: number = 0;
    const list: DownloadTask[] = this.tasks;
    for (let i: number = 0; i < list.length; i++) {
      if (list[i].status === DownloadStatus.COMPLETED) {
        total += list[i].totalBytes;
      }
    }
    return total;
  }

  build() {
    Row({ space: 12 }) {
      Column() {
        SymbolGlyph($r('sys.symbol.circle_and_arrow_down'))
          .fontSize(20)
          .fontColor([this.themePrimary])
      }
      .width(40)
      .height(40)
      .borderRadius(12)
      .backgroundColor(this.themeSurface)
      .justifyContent(FlexAlign.Center)

      Column({ space: 2 }) {
        Text('已下载歌曲')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(`${this.doneCount} 首 · ${formatBytes(this.doneBytes)}`)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph($r('sys.symbol.arrow_right'))
        .fontSize(16)
        .fontColor([$r('app.color.text_tertiary')])
    }
    .width('100%')
    .height(64)
    .padding({ left: 12, right: 12 })
    .borderRadius(16)
    .backgroundColor($r('app.color.bg_card'))
    .border({ width: 0.5, color: $r('app.color.bg_divider') })
    .alignItems(VerticalAlign.Center)
    .stateStyles({
      pressed: { .backgroundColor($r('app.color.press_overlay')) },
      normal: { .backgroundColor($r('app.color.bg_card')) }
    })
    .onClick((): void => {
      NavStackHolder.push('Downloads', undefined);
    })
    .accessibilityText(`已下载歌曲 ${this.doneCount} 首，${formatBytes(this.doneBytes)}`)
    .accessibilityLevel('yes')
  }
}
