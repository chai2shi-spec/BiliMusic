@ObservedV2
export class ThemeState {
  private static instance_: ThemeState | null = null;

  @Trace public themeColor: string = '';
  @Trace public themePrimary: string = '#FB7299';
  @Trace public themeDeep: string = '#C2185B';
  @Trace public themeSurface: string = '#FFF1F5';
  @Trace public themeOn: string = '#3D0018';
  @Trace public playerBgDark: boolean = true;
  @Trace public playerImageColor: string = 'rgba(0, 0, 2, 1)';
  @Trace public immersiveMaterialTier: string = 'exquisite';

  static instance(): ThemeState {
    let inst: ThemeState | null = ThemeState.instance_;
    if (inst === null) {
      inst = new ThemeState();
      ThemeState.instance_ = inst;
    }
    return inst;
  }
}
