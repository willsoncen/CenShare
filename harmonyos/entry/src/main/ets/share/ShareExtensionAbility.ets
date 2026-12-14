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
import wantConstant from '@ohos.app.ability.wantConstant';
import { AppState } from '../common/AppState';
import { PendingShareFile } from '../protocol/Types';

export default class CenShareShareExtension extends ShareExtensionAbility {
  async onSessionCreate(want: Want): Promise<void> {
    const files: PendingShareFile[] = [];
    const params = want.parameters ?? {};
    const rawUris: string[] = [];
    if (typeof want.uri === 'string' && want.uri.length > 0) {
      rawUris.push(want.uri);
    }
    if (typeof params['uri'] === 'string' && (params['uri'] as string).length > 0) {
      rawUris.push(params['uri'] as string);
    }
    if (Array.isArray(params['uris'])) {
      (params['uris'] as string[]).forEach((u: string) => {
        if (typeof u === 'string' && u.length > 0) {
          rawUris.push(u);
        }
      });
    }
    if (Array.isArray(params['ability.params.stream'])) {
      (params['ability.params.stream'] as string[]).forEach((u: string) => {
        if (typeof u === 'string' && u.length > 0) {
          rawUris.push(u);
        }
      });
    }
    const seen = new Set<string>();
    const mime = (typeof want.type === 'string' && want.type)
      ? want.type
      : ((params['type'] as string) ?? 'application/octet-stream');
    rawUris.forEach((uri: string) => {
      if (seen.has(uri)) {
        return;
      }
      seen.add(uri);
      const rawName = (uri.split('?')[0] ?? uri).split('/').pop() ?? '未命名文件';
      let decoded = rawName;
      try {
        decoded = decodeURIComponent(rawName);
      } catch {
        decoded = rawName;
      }
      files.push({ uri: uri, fileName: decoded, mimeType: mime });
    });
    AppState.pendingShareFiles = files;

    // 拉起主应用发送页，并透传临时 URI 读权限
    const launchWant: Want = {
      bundleName: 'com.cen.censhare',
      abilityName: 'EntryAbility',
      uri: files.length > 0 ? files[0].uri : undefined,
      type: mime,
      flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
      parameters: {
        'censhare_share_files': files,
        'censhare_open_page': 'SendPage',
        'ability.params.stream': Array.from(seen)
      }
    };
    try {
      await this.context.startAbility(launchWant);
    } finally {
      await this.context.terminateSelf();
    }
  }

  onSessionDestroy(): void {
    // 会话结束，无需额外清理
  }
}
