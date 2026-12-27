/**
 * Continuous task (长时任务) keep-alive for the audio sessions.
 *
 * 没有长时任务时，应用切到后台会被系统冻结、AVScreenCapture 被停掉，
 * 会话很快断开——用户看到的就是"切后台就断"。SDK 对 AUDIO_RECORDING 的
 * 定义原文是 "recording and screen capture in the background"，采集端用它；
 * 接收端用 AUDIO_PLAYBACK（"audio/video playback in the background"）。
 *
 * 同一 UIAbility 同时只保留一个长时任务：采集与接收可能短暂并存，
 * 第一个会话负责申请，最后一个会话负责释放。
 */
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { netBoost } from '@kit.NetworkBoostKit';
import { DiagnosticsLog } from './DiagnosticsLog';

export type KeepAliveMode = 'audioRecording' | 'audioPlayback';

class KeepAlive {
  /** Sessions that need the process to stay alive (sender + receiver). */
  private users: number = 0;
  /** Non-null while a continuous task is requested or running. */
  private mode: KeepAliveMode | null = null;
  /** Whether NetworkBoostKit realtimeVoice scene was entered. */
  private netBoostEntered: boolean = false;
  /** Whether NetworkBoostKit low-power mode was explicitly disabled. */
  private lowPowerDisabled: boolean = false;

  /** Idempotent per session: call once when the session actually starts. */
  start(context: common.UIAbilityContext, mode: KeepAliveMode): void {
    const firstUser = this.users === 0;
    this.users++;
    if (firstUser) {
      this.enterNetBoost();
    }
    if (this.mode !== null) {
      return;
    }
    this.mode = mode;
    const bgMode = mode === 'audioRecording'
      ? backgroundTaskManager.BackgroundMode.AUDIO_RECORDING
      : backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK;
    const info: wantAgent.WantAgentInfo = {
      wants: [{ bundleName: context.applicationInfo.name, abilityName: 'EntryAbility' }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
    };
    wantAgent.getWantAgent(info)
      .then((agent: WantAgent) => {
        return backgroundTaskManager.startBackgroundRunning(context, bgMode, agent);
      })
      .then(() => {
        DiagnosticsLog.add(`keep-alive start ok mode=${mode}`);
      })
      .catch((error: BusinessError) => {
        // 失败就退回普通前台运行：会话本身还能用，但切后台可能被系统停掉。
        // 置空 mode 让下一个会话重新尝试。
        this.mode = null;
        DiagnosticsLog.add(`keep-alive start failed mode=${mode}: ${error.code} ${error.message}`);
      });
  }

  /** Call once when the corresponding session stops. */
  stop(context: common.UIAbilityContext): void {
    if (this.users === 0) {
      return;
    }
    this.users--;
    if (this.users > 0) {
      return;
    }
    this.leaveNetBoost();
    if (this.mode === null) {
      return;
    }
    this.mode = null;
    backgroundTaskManager.stopBackgroundRunning(context)
      .then(() => {
        DiagnosticsLog.add('keep-alive stop ok');
      })
      .catch((error: BusinessError) => {
        DiagnosticsLog.add(`keep-alive stop failed: ${error.code} ${error.message}`);
      });
  }

  /**
   * 通知系统进入实时语音低延迟网络场景并关闭传输低功耗模式（best-effort）。
   * 仅当设备具备 NetworkBoost.Core 能力时调用；失败优雅降级，绝不阻断推流/接收。
   */
  private enterNetBoost(): void {
    if (!canIUse('SystemCapability.Communication.NetworkBoost.Core')) {
      DiagnosticsLog.add('netboost enter=unsupported lowpower=unsupported');
      return;
    }
    let enterStatus = 'skipped';
    try {
      netBoost.setSceneDesc({
        scene: 'realtimeVoice',
        sceneEvent: netBoost.SceneEvent.SCENE_EVENT_ENTER,
      });
      this.netBoostEntered = true;
      enterStatus = 'ok';
    } catch (error) {
      const err = error as BusinessError;
      enterStatus = `err(${err.code}:${err.message})`;
    }
    let lowPowerStatus = 'skipped';
    try {
      netBoost.setLowPowerMode(false);
      this.lowPowerDisabled = true;
      lowPowerStatus = 'off';
    } catch (error) {
      const err = error as BusinessError;
      lowPowerStatus = `err(${err.code}:${err.message})`;
    }
    DiagnosticsLog.add(`netboost enter=${enterStatus} lowpower=${lowPowerStatus}`);
  }

  /** 退出实时语音场景并恢复低功耗传输默认状态（best-effort）。 */
  private leaveNetBoost(): void {
    if (!this.netBoostEntered && !this.lowPowerDisabled) {
      return;
    }
    let leaveStatus = 'skipped';
    if (this.netBoostEntered) {
      this.netBoostEntered = false;
      try {
        netBoost.setSceneDesc({
          scene: 'realtimeVoice',
          sceneEvent: netBoost.SceneEvent.SCENE_EVENT_LEAVE,
        });
        leaveStatus = 'ok';
      } catch (error) {
        const err = error as BusinessError;
        leaveStatus = `err(${err.code}:${err.message})`;
      }
    }
    let lowPowerStatus = 'skipped';
    if (this.lowPowerDisabled) {
      this.lowPowerDisabled = false;
      try {
        netBoost.setLowPowerMode(true);
        lowPowerStatus = 'on';
      } catch (error) {
        const err = error as BusinessError;
        lowPowerStatus = `err(${err.code}:${err.message})`;
      }
    }
    DiagnosticsLog.add(`netboost leave=${leaveStatus} lowpower=${lowPowerStatus}`);
  }
}

export const keepAlive: KeepAlive = new KeepAlive();
