import { BAR_LAYOUT_HORIZONTAL, PLAYER_COVER_STYLE_DISC } from '../../model/MusicModels';
import { MINI_BAR_ANIM_IDLE } from '../Constants';

@ObservedV2
export class PlayerOverlayState {
  private static instance_: PlayerOverlayState | null = null;

  @Trace public playerOpen: boolean = false;
  @Trace public playerTransitioning: boolean = false;
  @Trace public playerOverlayMounted: boolean = false;
  @Trace public playerContentExit: number = 0;
  @Trace public playerCloseRequest: number = 0;
  @Trace public playerCloseAnim: string = '';
  @Trace public playerCoverStyle: string = PLAYER_COVER_STYLE_DISC;
  @Trace public playerGeometryOff: boolean = false;
  @Trace public playerSlideOutActive: boolean = false;
  @Trace public playerSlideOffsetY: number = 0;
  @Trace public playerSlideAlpha: number = 1;
  @Trace public playerSlideCloseRequest: number = 0;
  @Trace public playerDragActive: boolean = false;
  @Trace public playerSlideIn: boolean = false;
  @Trace public cardOpenPlayerSeq: number = 0;
  @Trace public miniBarExpanded: boolean = false;
  @Trace public miniBarAnimPhase: number = MINI_BAR_ANIM_IDLE;
  @Trace public mainMiniBarWidth: number = 0;
  @Trace public barLayoutMode: string = BAR_LAYOUT_HORIZONTAL;
  @Trace public progressStyle: string = '';
  @Trace public miniBarProgressShown: boolean = true;
  @Trace public miniBarAutoExpandOn: boolean = true;

  static instance(): PlayerOverlayState {
    let inst: PlayerOverlayState | null = PlayerOverlayState.instance_;
    if (inst === null) {
      inst = new PlayerOverlayState();
      PlayerOverlayState.instance_ = inst;
    }
    return inst;
  }
}
