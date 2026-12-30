import { ImportState, emptyImportState } from '../../service/PlaylistImporter';

@ObservedV2
export class PlaylistsBarState {
  private static instance_: PlaylistsBarState | null = null;

  @Trace public plBarSelecting: boolean = false;
  @Trace public plBarCanSelect: boolean = false;
  @Trace public plBarAllSelected: boolean = false;
  @Trace public plBarSubtitle: string = '';
  @Trace public plBarSelectedCount: number = 0;
  /** 歌单页视图：true = 唱片架，false = 列表（顶栏分段开关的选中态数据源） */
  @Trace public plBarShelf: boolean = true;
  @Trace public plExitSelectRequest: number = 0;
  /** 唱片架取碟态（true = 已取出封套）：系统返回先放回架子 */
  @Trace public plShelfTaken: boolean = false;
  /** 唱片架放回请求 seq（Index.onBackPress 递增，PlaylistShelf 消费） */
  @Trace public plShelfExitRequest: number = 0;
  @Trace public selectIconsHintShown: boolean = false;
  @Trace public playlistImportState: ImportState = emptyImportState();

  static instance(): PlaylistsBarState {
    let inst: PlaylistsBarState | null = PlaylistsBarState.instance_;
    if (inst === null) {
      inst = new PlaylistsBarState();
      PlaylistsBarState.instance_ = inst;
    }
    return inst;
  }
}
