/**
 * 分享扩展 Ability：让 CenShare 出现在系统分享面板里。
 * 用户在图库/文件管理器里选文件 → 分享 → 选“CenShare” →
 * 本 Ability 收到 want（action 为 ohos.want.action.sendData，
 * parameters 里带分享的 URI），把文件信息写入 AppState.pendingShareFiles，
 * 然后拉起主应用的发送页，由用户选目标设备后发送。
 *
 * module.json5 里已声明 skills（sendData + 各 MIME）与 type:"share"。
 * 注意：ShareExtensionAbility 是 ExtensionAbility，不是 UIAbility，
 * 不能直接画界面；它只做“接住分享、转交主应用”。
 */
import ShareExtensionAbility from '@ohos.app.ability.ShareExtensionAbility';
import Want from '@ohos.app.ability.Want';
import { AppState } from '../common/AppState';
import { PendingShareFile } from '../protocol/Types';

export default class CenShareShareExtension extends ShareExtensionAbility {
  async onSessionCreate(want: Want): Promise<void> {
    const files: PendingShareFile[] = [];
    const params = want.parameters ?? {};
    // 系统分享传来的 URI 字段在不同应用里可能是 uri / uris / fileUri，
    // 这里按最常见的几种兼容读取。
    const rawUris: string[] = [];
    if (typeof params['uri'] === 'string') {
      rawUris.push(params['uri'] as string);
    }
    if (Array.isArray(params['uris'])) {
      (params['uris'] as string[]).forEach((u: string) => rawUris.push(u));
    }
    rawUris.forEach((uri: string) => {
      const name = uri.split('/').pop() ?? '未命名文件';
      files.push({ uri: uri, fileName: decodeURIComponent(name), mimeType: (params['type'] as string) ?? 'application/octet-stream' });
    });
    AppState.pendingShareFiles = files;

    // 拉起主应用发送页
    const launchWant: Want = {
      bundleName: 'com.cen.censhare',
      abilityName: 'EntryAbility',
      parameters: { censhare_share_files: files, censhare_open_page: 'SendPage' }
    };
    await this.context.startAbility(launchWant);
    await this.context.terminateSelf();
  }

  onSessionDestroy(): void {
    // 会话结束，无需额外清理
  }
}
