import { TOAST_HOLD_MS } from '../constants/InteractionConstants';
import { UpdateInfo } from '../../service/AppUpdater';

@ObservedV2
export class ToastState {
  private static instance_: ToastState | null = null;

  @Trace public toastMsg: string = '';
  @Trace public toastHoldMs: number = TOAST_HOLD_MS;
  @Trace public toastSeq: number = -1;
  @Trace public startupHintMsg: string = '';
  @Trace public startupHintSeq: number = 0;
  @Trace public btPermReqSeq: number = 0;
  @Trace public updateDialogInfo: UpdateInfo | null = null;

  static instance(): ToastState {
    let inst: ToastState | null = ToastState.instance_;
    if (inst === null) {
      inst = new ToastState();
      ToastState.instance_ = inst;
    }
    return inst;
  }
}
