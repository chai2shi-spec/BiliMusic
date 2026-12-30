import { ITEM_DISPLAY_LIST, DEFAULT_FUNC_ITEM_ORDER } from '../../model/MusicModels';

@ObservedV2
export class UiSettingsState {
  private static instance_: UiSettingsState | null = null;

  @Trace public showHomeTabOn: boolean = true;
  @Trace public showDiaryTabOn: boolean = true;
  @Trace public showSettingsTabOn: boolean = true;
  @Trace public showHomeCardsOn: boolean = true;
  @Trace public liteModeOn: boolean = false;
  @Trace public itemDisplayStyle: string = ITEM_DISPLAY_LIST;
  @Trace public openInBilibiliEnabled: boolean = true;
  @Trace public openInPilinkEnabled: boolean = true;
  @Trace public sleepTimerEntryEnabled: boolean = false;
  @Trace public skipIntroEntryEnabled: boolean = false;
  @Trace public upSpaceEntryEnabled: boolean = false;
  @Trace public trackVolumeEntryEnabled: boolean = false;
  @Trace public chaptersEntryEnabled: boolean = false;
  @Trace public descEntryEnabled: boolean = false;
  @Trace public lyricCenteredShown: boolean = false;
  @Trace public dragLyricSeekOn: boolean = false;
  @Trace public floatLyricEnabled: boolean = false;
  @Trace public floatLyricLocked: boolean = false;
  @Trace public floatLyricEntryEnabled: boolean = true;
  @Trace public playerFuncItemOrder: string[] = DEFAULT_FUNC_ITEM_ORDER;

  static instance(): UiSettingsState {
    let inst: UiSettingsState | null = UiSettingsState.instance_;
    if (inst === null) {
      inst = new UiSettingsState();
      UiSettingsState.instance_ = inst;
    }
    return inst;
  }
}
