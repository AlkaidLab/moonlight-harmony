/* Moonlight for HarmonyOS — SPDX-License-Identifier: GPL-3.0-or-later */
import { common } from '@kit.AbilityKit';
import { ComputerState } from '../model/ComputerInfo';
import { EasyTierDirectService } from '../service/easytier/EasyTierDirectService';
import { ObservableComputer } from './ComputerViewModel';
import { Logger } from '../common/Logger';

/** 单实例只预热一台，已验证的路径留给用户点击接管。 */
export class PcDirectPreflight {
  private service: EasyTierDirectService = EasyTierDirectService.getInstance();
  private attempted: Map<string, string> = new Map();
  private current: ObservableComputer | null = null;
  private hosts: ObservableComputer[] = [];
  private epoch: number = -1;
  private revision: number = 0;
  private timer: number = -1;

  private eligible(host: ObservableComputer): boolean {
    return host.state === ComputerState.OFFLINE && !host.isOnline && host.isPaired && !!host.serverCert;
  }

  stop(hosts: ObservableComputer[]): void {
    this.revision++;
    if (this.timer !== -1) clearTimeout(this.timer);
    this.timer = -1;
    this.current = null;
    this.attempted.clear();
    hosts.forEach((host: ObservableComputer) => { host.probeState = 'idle'; });
    this.release();
  }

  private release(): void {
    try {
      this.service.cancelPreflight();
    } catch (err) {
      Logger.warn('PcDirectPreflight', '释放预探测失败', err);
    }
  }

  retry(hosts: ObservableComputer[]): void {
    for (const host of hosts) {
      if (host !== this.current) this.attempted.delete(host.uuid);
    }
  }

  update(hosts: ObservableComputer[], context: common.Context, epoch: number): void {
    this.hosts = hosts;
    const current = this.current;
    if (epoch !== this.epoch || (current && (!hosts.includes(current) || !this.eligible(current) ||
      this.attempted.get(current.uuid) !== current.serverCert))) {
      this.stop(hosts);
      this.epoch = epoch;
    }
    for (const host of hosts) {
      if (!this.eligible(host) || this.attempted.get(host.uuid) !== host.serverCert) {
        this.attempted.delete(host.uuid);
        host.probeState = 'idle';
      }
    }
    if (this.current || !this.service.canPreflight()) return;
    const next = hosts.find((host: ObservableComputer) => this.eligible(host) && !this.attempted.has(host.uuid));
    if (!next) return;
    this.current = next;
    this.attempted.set(next.uuid, next.serverCert);
    this.run(next, context, this.revision);
  }

  private async run(host: ObservableComputer, context: common.Context,
    revision: number): Promise<void> {
    const info = host.toComputerInfo();
    const valid = (): boolean => revision === this.revision && this.current === host &&
      this.eligible(host) && info.serverCert === host.serverCert;
    let ready = false;
    try {
      if (await this.service.hasEnrollment(info, context) && valid() && this.service.canPreflight()) {
        host.probeState = 'checking';
        ready = await this.service.preflight(info, context, valid);
      }
    } catch (err) {
      if (valid()) host.probeState = 'failed';
    }
    if (revision !== this.revision) return;
    if (ready && valid()) {
      host.probeState = 'ready';
      this.timer = setTimeout(() => {
        this.timer = -1;
        this.monitor(host, context, revision);
      }, 5000);
      return;
    }
    if (host.probeState === 'checking') host.probeState = 'idle';
    this.current = null;
    this.release();
    this.update(this.hosts, context, this.epoch);
  }

  private async monitor(host: ObservableComputer, context: common.Context,
    revision: number): Promise<void> {
    let healthy = false;
    try {
      healthy = await this.service.checkPreflight(host.toComputerInfo(), context);
    } catch (err) {
      healthy = false;
    }
    if (revision !== this.revision) return;
    if (healthy && this.eligible(host)) {
      this.timer = setTimeout(() => {
        this.timer = -1;
        this.monitor(host, context, revision);
      }, 5000);
      return;
    }
    host.probeState = 'failed';
    this.current = null;
    this.release();
    this.update(this.hosts, context, this.epoch);
  }
}
