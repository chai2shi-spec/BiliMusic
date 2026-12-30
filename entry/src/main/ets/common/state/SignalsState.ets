@ObservedV2
export class SignalsState {
  private static instance_: SignalsState | null = null;

  @Trace public libraryRev: number = 0;
  @Trace public loginRev: number = 0;
  @Trace public favSyncRev: number = 0;
  @Trace public feedFilterRev: number = 0;
  @Trace public sessionRev: number = 0;
  @Trace public cloudSyncRev: number = 0;
  @Trace public netRetryRev: number = 0;

  static instance(): SignalsState {
    let inst: SignalsState | null = SignalsState.instance_;
    if (inst === null) {
      inst = new SignalsState();
      SignalsState.instance_ = inst;
    }
    return inst;
  }
}
