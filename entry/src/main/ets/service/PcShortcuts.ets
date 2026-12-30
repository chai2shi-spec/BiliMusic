/**
 * PC / 2in1 键盘快捷键与右键菜单统一处理。
 *
 * 快捷键约定（仅 PC / 2in1 生效，物理键盘外接场景）：
 *   · 空格                 播放 / 暂停
 *   · ← / →                快退 / 快进 5 秒（Shift + ← / → 为 30 秒）
 *   · Ctrl + ← / →         上一首 / 下一首
 *   · Ctrl + F             打开搜索页
 *   · Ctrl + L             收藏 / 取消收藏当前曲
 *   · Ctrl + 1~4           切换首页 / 歌单 / 拾音 / 设置页签
 *   · Esc                  收起播放页 / 返回上一页
 *   · 多媒体键             播放暂停 / 上一首 / 下一首 / 停止
 *
 * 无修饰键的单键（空格 / 方向键 / Esc / 多媒体键）走根组件 onKeyEvent；
 * 带 Ctrl 的组合键由 Index 根组件用 keyboardShortcut 全局绑定（无需组件获焦）。
 */

import { KeyCode } from '@kit.InputKit';
import { Track } from '../model/MusicModels';
import { MusicPlayer } from '../player/MusicPlayer';
import { NavStackHolder } from './NavStackHolder';
import { IS_PC_DEVICE } from '../common/utils/DevicePlatform';
import {
  STORE_CURRENT_TRACK,
  STORE_DURATION,
  STORE_PROGRESS,
  STORE_PLAYER_OPEN,
  STORE_PLAYER_OVERLAY_MOUNTED,
  STORE_PLAYER_CLOSE_REQUEST,
  STORE_TAB_SWITCH_REQUEST,
  STORE_TAB_SWITCH_TARGET,
  STORE_SUB_PAGE_ACTIVE,
  STORE_SHOW_DIARY_TAB,
  STORE_SHOW_SETTINGS_TAB
} from '../common/Constants';

/** 方向键快进 / 快退步长（秒） */
const SEEK_STEP_SEC: number = 5;
/** Shift + 方向键大步长（秒） */
const SEEK_STEP_LARGE_SEC: number = 30;

export class PcShortcuts {
  /** 装饰键是否按下（能力缺失按未按下处理） */
  private static modifierPressed(event: KeyEvent, key: string): boolean {
    try {
      if (event.getModifierKeyState !== undefined) {
        return event.getModifierKeyState([key]);
      }
    } catch (e) {
      return false;
    }
    return false;
  }

  /**
   * 根组件 onKeyEvent 入口：处理无修饰键的单键与方向键组合。
   * 返回 true 表示已消费，调用方应阻止冒泡。
   */
  static handleKeyEvent(event: KeyEvent): boolean {
    if (!IS_PC_DEVICE) {
      return false;
    }
    if (event.type !== KeyType.Down) {
      return false;
    }
    const keyCode: number = event.keyCode;
    const ctrl: boolean = PcShortcuts.modifierPressed(event, 'Ctrl');
    const shift: boolean = PcShortcuts.modifierPressed(event, 'Shift');
    const player: MusicPlayer = MusicPlayer.getInstance();

    if (keyCode === KeyCode.KEYCODE_SPACE && !ctrl) {
      player.togglePlay();
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_DPAD_LEFT) {
      if (ctrl) {
        player.prev();
      } else {
        PcShortcuts.seekBy(shift ? -SEEK_STEP_LARGE_SEC : -SEEK_STEP_SEC);
      }
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_DPAD_RIGHT) {
      if (ctrl) {
        player.next();
      } else {
        PcShortcuts.seekBy(shift ? SEEK_STEP_LARGE_SEC : SEEK_STEP_SEC);
      }
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_ESCAPE) {
      PcShortcuts.handleEscape();
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_MEDIA_PLAY_PAUSE) {
      player.togglePlay();
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_MEDIA_NEXT) {
      player.next();
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_MEDIA_PREVIOUS) {
      player.prev();
      PcShortcuts.consume(event);
      return true;
    }
    if (keyCode === KeyCode.KEYCODE_MEDIA_STOP) {
      player.pause();
      PcShortcuts.consume(event);
      return true;
    }
    return false;
  }

  private static consume(event: KeyEvent): void {
    try {
      event.stopPropagation();
    } catch (e) {
      // 事件对象不提供 stopPropagation 时忽略
    }
  }

  /** 相对当前进度跳转（秒），seek 内部钳到 [0, 时长] */
  private static seekBy(deltaSec: number): void {
    const progress: number = AppStorage.get<number>(STORE_PROGRESS) ?? 0;
    const duration: number = AppStorage.get<number>(STORE_DURATION) ?? 0;
    let target: number = progress + deltaSec;
    if (target < 0) {
      target = 0;
    }
    if (duration > 0 && target > duration) {
      target = duration;
    }
    MusicPlayer.getInstance().seek(target);
  }

  /** Esc：优先收起播放页，其次返回上一级路由 */
  private static handleEscape(): void {
    const open: boolean = AppStorage.get<boolean>(STORE_PLAYER_OPEN) ?? false;
    const mounted: boolean = AppStorage.get<boolean>(STORE_PLAYER_OVERLAY_MOUNTED) ?? false;
    if (open || mounted) {
      const seq: number = (AppStorage.get<number>(STORE_PLAYER_CLOSE_REQUEST) ?? 0) + 1;
      AppStorage.setOrCreate(STORE_PLAYER_CLOSE_REQUEST, seq);
      return;
    }
    if (NavStackHolder.stack.getAllPathName().length > 0) {
      NavStackHolder.stack.pop();
    }
  }

  // ── keyboardShortcut 回调（带 Ctrl 组合键） ──

  /** Ctrl + F：打开搜索页（栈顶已是搜索页则不重复压栈） */
  static openSearch(): void {
    if (!IS_PC_DEVICE) {
      return;
    }
    const names: string[] = NavStackHolder.stack.getAllPathName();
    if (names.length > 0 && names[names.length - 1] === 'Search') {
      return;
    }
    NavStackHolder.push('Search', undefined);
  }

  /** Ctrl + L：收藏 / 取消收藏当前曲 */
  static toggleLikeCurrent(): void {
    if (!IS_PC_DEVICE) {
      return;
    }
    const track: Track | undefined = AppStorage.get<Track>(STORE_CURRENT_TRACK);
    if (track === undefined) {
      return;
    }
    MusicPlayer.getInstance().toggleLike(track);
  }

  /** Ctrl + 1~4：切换一级页签（二级页在顶或页签已隐藏时忽略） */
  static switchTab(logicalTab: number): void {
    if (!IS_PC_DEVICE) {
      return;
    }
    const subPageActive: boolean = AppStorage.get<boolean>(STORE_SUB_PAGE_ACTIVE) ?? false;
    if (subPageActive) {
      return;
    }
    if (logicalTab === 2) {
      const showDiary: boolean = AppStorage.get<boolean>(STORE_SHOW_DIARY_TAB) ?? true;
      if (!showDiary) {
        return;
      }
    }
    if (logicalTab === 3) {
      const showSettings: boolean = AppStorage.get<boolean>(STORE_SHOW_SETTINGS_TAB) ?? true;
      if (!showSettings) {
        return;
      }
    }
    AppStorage.setOrCreate(STORE_TAB_SWITCH_TARGET, logicalTab);
    const seq: number = (AppStorage.get<number>(STORE_TAB_SWITCH_REQUEST) ?? 0) + 1;
    AppStorage.setOrCreate(STORE_TAB_SWITCH_REQUEST, seq);
  }
}
