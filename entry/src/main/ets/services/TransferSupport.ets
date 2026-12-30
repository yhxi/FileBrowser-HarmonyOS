import { common, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';

export async function startTransferBackground(context: common.UIAbilityContext):
  Promise<backgroundTaskManager.ContinuousTaskNotification> {
  const notification = await wantAgent.getWantAgent({
    wants: [{ bundleName: context.abilityInfo.bundleName, abilityName: context.abilityInfo.name }],
    operationType: wantAgent.OperationType.START_ABILITY,
    requestCode: 1,
    wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
  });
  return backgroundTaskManager.startBackgroundRunning(context, ['dataTransfer'], notification);
}

export async function stopTransferBackground(context: common.UIAbilityContext): Promise<void> {
  await backgroundTaskManager.stopBackgroundRunning(context);
}

export async function publishTransferProgress(id: number, label: string, progress: number): Promise<void> {
  const template: notificationManager.NotificationTemplate = {
    name: 'downloadTemplate', data: { title: '文件空间', fileName: label, progressValue: progress }
  };
  await notificationManager.publish({
    id: id, notificationSlotType: notificationManager.SlotType.LIVE_VIEW, template: template,
    content: {
      notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
      systemLiveView: { typeCode: 8, title: '文件空间', text: label }
    }
  });
}

export function historyFailed(finished: boolean, description: string): boolean {
  return !finished && !/^(已取消|已跳过|已另存)/.test(description);
}

export class TransferRate {
  private lastAt: number = 0;
  private lastBytes: number = 0;
  private currentRate: number = 0;

  reset(): void {
    this.lastAt = 0;
    this.lastBytes = 0;
    this.currentRate = 0;
  }

  sample(bytes: number, now: number = Date.now()): number {
    if (!this.lastAt || bytes < this.lastBytes) {
      this.lastAt = now;
      this.lastBytes = bytes;
      this.currentRate = 0;
      return 0;
    }
    const elapsed = now - this.lastAt;
    if (elapsed >= 450) {
      this.currentRate = Math.max(0, (bytes - this.lastBytes) * 1000 / elapsed);
      this.lastAt = now;
      this.lastBytes = bytes;
    }
    return this.currentRate;
  }
}
