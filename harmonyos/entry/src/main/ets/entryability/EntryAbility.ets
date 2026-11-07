import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { DiagnosticsLog } from '../common/DiagnosticsLog';

const DOMAIN = 0x0001;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'HarmonicBus', 'EntryAbility onCreate');
    // 日志落盘到应用私有目录 files/logs（只保留最近 24 小时）。
    // 失败时内部静默停用，绝不影响启动。
    DiagnosticsLog.init(this.context.filesDir);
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
