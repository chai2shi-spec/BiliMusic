import { DownloadTask } from '../../model/MusicModels';
import { RestoreState, emptyRestoreState } from '../../service/DownloadRestoreManager';

@ObservedV2
export class DownloadsState {
  private static instance_: DownloadsState | null = null;

  @Trace public downloadTasks: DownloadTask[] = [];
  @Trace public downloadPaused: boolean = false;
  @Trace public dlBarSelecting: boolean = false;
  @Trace public dlBarHasTasks: boolean = false;
  @Trace public dlBarAllSelected: boolean = false;
  @Trace public dlBarQueueActive: boolean = false;
  @Trace public dlBarQueuePaused: boolean = false;
  @Trace public dlBarSelectedCount: number = 0;
  @Trace public dlBarCanRetry: boolean = false;
  @Trace public downloadRestoreState: RestoreState = emptyRestoreState();

  static instance(): DownloadsState {
    let inst: DownloadsState | null = DownloadsState.instance_;
    if (inst === null) {
      inst = new DownloadsState();
      DownloadsState.instance_ = inst;
    }
    return inst;
  }
}
