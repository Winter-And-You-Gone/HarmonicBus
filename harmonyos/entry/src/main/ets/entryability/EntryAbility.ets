import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { DiagnosticsLog } from '../common/DiagnosticsLog';
import { Prefs } from '../common/Prefs';

const DOMAIN = 0x0001;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'HarmonicBus', 'EntryAbility onCreate');
    // 日志落盘到应用私有目录 files/logs（只保留最近 24 小时）。
    // 失败时内部静默停用，绝不影响启动。
    DiagnosticsLog.init(this.context.filesDir);
    // 设置持久化：必须同步初始化——Index.ets 的 @State 初始化器在页面构造时
    // 就读 Prefs，异步加载会输给那次读取。失败时 Prefs 退化为纯内存语义。
    Prefs.init(this.context);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'HarmonicBus', 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
    });
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'HarmonicBus', 'EntryAbility onDestroy');
  }
}
