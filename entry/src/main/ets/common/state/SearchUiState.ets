import { SearchStateHolder } from '../../service/SearchStateHolder';

@ObservedV2
export class SearchUiState {
  private static instance_: SearchUiState | null = null;

  @Trace public searchKeyword: string = SearchStateHolder.keyword;
  @Trace public searchTab: string = 'recommend';
  @Trace public homeSearchEntryActive: boolean = true;
  @Trace public homeChipsActive: boolean = true;

  static instance(): SearchUiState {
    let inst: SearchUiState | null = SearchUiState.instance_;
    if (inst === null) {
      inst = new SearchUiState();
      SearchUiState.instance_ = inst;
    }
    return inst;
  }
}
