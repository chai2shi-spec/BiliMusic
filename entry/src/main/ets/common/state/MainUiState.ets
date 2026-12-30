@ObservedV2
export class MainUiState {
  private static instance_: MainUiState | null = null;

  @Trace public activeTab: number = 0;
  @Trace public settingsSubtitle: string = '';
  @Trace public tabSwitchRequest: number = 0;
  @Trace public tabSwitchTarget: number = -1;
  @Trace public subPageActive: boolean = false;
  @Trace public appForeground: boolean = true;
  @Trace public pickPlaylistAdd: number = 0;
  @Trace public hotChartMatchingIndex: number = -1;

  static instance(): MainUiState {
    let inst: MainUiState | null = MainUiState.instance_;
    if (inst === null) {
      inst = new MainUiState();
      MainUiState.instance_ = inst;
    }
    return inst;
  }
}
