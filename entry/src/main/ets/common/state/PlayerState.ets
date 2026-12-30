import { Track, RepeatMode, VideoChapter } from '../../model/MusicModels';

@ObservedV2
export class PlayerState {
  private static instance_: PlayerState | null = null;

  @Trace public currentTrack: Track | null = null;
  @Trace public isPlaying: boolean = false;
  @Trace public progress: number = 0;
  @Trace public duration: number = 0;
  @Trace public queue: Track[] = [];
  @Trace public repeatMode: RepeatMode = RepeatMode.NONE;
  @Trace public shuffle: boolean = false;
  @Trace public loadingAudio: boolean = false;
  @Trace public playbackSpeed: number = 1.0;
  @Trace public playbackSpeedEnabled: boolean = false;
  @Trace public sleepTimerEnd: number = 0;
  @Trace public videoChapters: VideoChapter[] = [];
  @Trace public currentChapterIndex: number = -1;
  @Trace public chaptersTrackId: string = '';
  @Trace public audioMixEnabled: boolean = false;
  @Trace public usbDacEnabled: boolean = false;
  @Trace public usbDacSupported: boolean = false;
  @Trace public usbDacInfo: string = '';
  @Trace public usbDacRouted: boolean = false;
  @Trace public usbDacActive: boolean = false;
  @Trace public usbDacRev: number = 0;

  static instance(): PlayerState {
    let inst: PlayerState | null = PlayerState.instance_;
    if (inst === null) {
      inst = new PlayerState();
      PlayerState.instance_ = inst;
    }
    return inst;
  }
}
