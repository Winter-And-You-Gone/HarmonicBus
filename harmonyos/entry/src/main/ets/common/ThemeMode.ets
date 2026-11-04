/**
 * 主题模式：跟随系统 / 浅色 / 深色。
 *
 * 与 Flutter 端的 `AppThemeMode` 一一对应（settings_controller.dart），
 * 三档语义、持久化键名、默认值都相同，这样两端切换表现一致。
 *
 * 调色板本身来自 `generated/Theme.ets`：那里有 `LightColors` 与 `DarkColors`
 * 两套常量，`Colors` 按这里的开关动态取值。本文件只负责"现在该用哪套"。
 */

import { mediaquery, UIContext } from '@kit.ArkUI';
import { Prefs } from './Prefs';
import { setDarkPalette } from './generated/Theme';

/** 三档主题模式（与 Flutter `AppThemeMode` 同序）。 */
export enum AppThemeMode {
  System = 'system',
  Light = 'light',
  Dark = 'dark',
}

const KEY = 'themeMode';

/** 当前的模式选择（用户意图，不是最终渲染结果）。 */
let mode: AppThemeMode = AppThemeMode.System;

/** 系统当前是否深色；仅在 mode === System 时起作用。 */
let systemDark: boolean = false;

/** 系统深色监听的取消函数。 */
let unlisten: (() => void) | null = null;

/**
 * UI 上下文。
 *
 * 2026-11-04（API 26）：模块级的 `mediaquery.matchMediaSync` 从 API 18 起废弃，
 * 官方要求改用 `UIContext.getMediaQuery()`——因为它靠 UI 执行上下文，
 * 在模块层直接调会“上下文不明确”。由页面在 initThemeMode 时传入。
 */
let uiCtx: UIContext | null = null;

/** 当前模式。 */
export function themeMode(): AppThemeMode {
  return mode;
}

/** 当前实际是否深色（已把"跟随系统"折算进去）。 */
export function isDark(): boolean {
  return mode === AppThemeMode.Dark || (mode === AppThemeMode.System && systemDark);
}

/**
 * 读系统深色状态。
 *
 * 用 `mediaquery` 而不是 `resourceManager.getConfiguration`：前者能在系统
 * 配色变化时回调，后者只能轮询。
 */
function probeSystem(): boolean {
  try {
    if (uiCtx === null) {
      return false;
    }
    const query = uiCtx.getMediaQuery().matchMediaSync('(dark-mode: true)');
    return query.matches;
  } catch (error) {
    // 取不到就当作浅色：宁可白底刺眼，也不要黑底不可读。
    return false;
  }
}

/** 订阅系统配色变化（只订阅一次）。 */
function watchSystem(onChange: () => void): void {
  if (unlisten !== null) {
    return;
  }
  try {
    if (uiCtx === null) {
      return;
    }
    const query = uiCtx.getMediaQuery().matchMediaSync('(dark-mode: true)');
    query.on('change', (result: mediaquery.MediaQueryResult) => {
      systemDark = result.matches;
      if (mode === AppThemeMode.System) {
        onChange();
      }
    });
    unlisten = () => query.off('change');
  } catch (error) {
    // 没有 mediaquery 能力时退化为"只认手动选择"。
  }
}

/**
 * 启动时初始化：读持久化选择、探测系统配色、装上监听，并把调色板置位。
 *
 * 必须在首帧渲染前调用（Index.ets 的 aboutToAppear），否则第一帧会用
 * 浅色调色板闪一下。
 */
export function initThemeMode(ctx: UIContext, onChange: () => void): void {
  uiCtx = ctx;
  const saved: string = Prefs.get(KEY, AppThemeMode.System as string);
  mode = saved === AppThemeMode.Dark
    ? AppThemeMode.Dark
    : saved === AppThemeMode.Light
      ? AppThemeMode.Light
      : AppThemeMode.System;
  systemDark = probeSystem();
  watchSystem(onChange);
  setDarkPalette(isDark());
}

/**
 * 改主题：写持久化、置调色板、通知界面重建。
 *
 * 调色板是模块级普通变量，ArkUI 不会因为它变化而重建界面——调用方必须
 * 用 `onChange` 去改一个 @State，让整棵子树重新执行 build()。
 */
export function setThemeMode(next: AppThemeMode, onChange: () => void): void {
  if (mode === next) {
    return;
  }
  mode = next;
  Prefs.set(KEY, next as string);
  setDarkPalette(isDark());
  onChange();
}

/** 供设置页展示用的下拉选项文本键。 */
export function themeModeLabels(): string[] {
  return ['themeSystem', 'themeLight', 'themeDark'];
}
