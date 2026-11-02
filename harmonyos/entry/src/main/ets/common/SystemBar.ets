/**
 * 系统栏配色（状态栏 + 底部导航条）。
 *
 * 为什么不靠 `expandSafeArea`：那个只让**布局**延伸到安全区，改不了系统栏
 * 下面垫的底色。深色主题下底部会露出一条系统白底——浅色下看不出来（都是白的），
 * 所以这个问题一直到深色主题上线才暴露。
 *
 * 必须在窗口层把系统栏设成透明（露出应用自己的背景），并指定图标明暗，
 * 否则深色背景上会出现看不清的深色图标。
 */

import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

/**
 * 按当前主题给系统栏配色。
 *
 * 失败只记日志、不抛：系统栏配色属于观感优化，不值得让它把界面拖崩。
 */
export function applySystemBar(ctx: common.UIAbilityContext, dark: boolean): void {
  if (ctx === undefined || ctx === null) {
    return;
  }
  window.getLastWindow(ctx)
    .then((win: window.Window) => {
      const content = dark ? '#FFFFFF' : '#000000';
      win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: content,
        navigationBarContentColor: content,
      });
    })
    .catch(() => {
      // 拿不到窗口就算了：最坏情况就是系统栏保持系统默认配色。
    });
}
