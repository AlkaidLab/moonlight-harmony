// Only signal changes through AppStorage. The link contains a temporary private key.
export const INVITE_PREFIX = 'moonlight://remote-connect#';

export class RemoteInviteInbox {
  private static pending: string = '';
  private static timer: number = -1;
  private static revision: number = 0;

  static offer(uri: string): void {
    if (!uri.startsWith(INVITE_PREFIX)) return;
    RemoteInviteInbox.take();
    RemoteInviteInbox.pending = uri.length <= 8192 ? uri : INVITE_PREFIX;
    RemoteInviteInbox.timer = setTimeout(() => { RemoteInviteInbox.take(); }, 300000);
    AppStorage.setOrCreate('remoteInviteRevision', ++RemoteInviteInbox.revision);
  }

  static take(): string {
    clearTimeout(RemoteInviteInbox.timer);
    const uri = RemoteInviteInbox.pending;
    RemoteInviteInbox.pending = '';
    return uri;
  }
}
