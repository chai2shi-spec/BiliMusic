@ObservedV2
export class TranscribeState {
  private static instance_: TranscribeState | null = null;

  @Trace public lyricTranscribeRunning: boolean = false;
  @Trace public lyricTranscribePhase: string = '';
  @Trace public lyricTranscribeProgress: number = 0;
  @Trace public lyricTranscribeTrackId: string = '';
  @Trace public lyricTranscribeDoneSeq: number = 0;
  @Trace public asrEngineId: string = '';
  @Trace public asrModelProgress: string = '';

  static instance(): TranscribeState {
    let inst: TranscribeState | null = TranscribeState.instance_;
    if (inst === null) {
      inst = new TranscribeState();
      TranscribeState.instance_ = inst;
    }
    return inst;
  }
}
