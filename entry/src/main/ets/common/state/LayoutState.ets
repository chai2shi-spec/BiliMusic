import { BreakpointConstants } from '../constants/BreakpointConstants';

@ObservedV2
export class LayoutState {
  private static instance_: LayoutState | null = null;

  @Trace public currentBreakpoint: string = BreakpointConstants.BREAKPOINT_SM;
  @Trace public isLandscape: boolean = false;
  @Trace public safeTop: number = 0;
  @Trace public safeBottom: number = 0;
  @Trace public safeLeft: number = 0;
  @Trace public safeRight: number = 0;
  @Trace public navBarBottom: number = 0;
  @Trace public navIndicatorBottom: number = 0;
  @Trace public windowWidthVp: number = 0;
  @Trace public windowHeightVp: number = 0;
  @Trace public fontScale: number = 1.0;
  @Trace public foldExpanded: boolean = false;
  @Trace public deviceFoldable: boolean = false;

  static instance(): LayoutState {
    let inst: LayoutState | null = LayoutState.instance_;
    if (inst === null) {
      inst = new LayoutState();
      LayoutState.instance_ = inst;
    }
    return inst;
  }
}
