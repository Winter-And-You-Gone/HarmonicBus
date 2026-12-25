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
import { DiagnosticsLog } from './DiagnosticsLog';

export type KeepAliveMode = 'audioRecording' | 'audioPlayback';

class KeepAlive {
  /** Sessions that need the process to stay alive (sender + receiver). */
  private users: number = 0;
  /** Non-null while a continuous task is requested or running. */
  private mode: KeepAliveMode | null = null;

  /** Idempotent per session: call once when the session actually starts. */
  start(context: common.UIAbilityContext, mode: KeepAliveMode): void {
    this.users++;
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
    if (this.users > 0 || this.mode === null) {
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
}

export const keepAlive: KeepAlive = new KeepAlive();
