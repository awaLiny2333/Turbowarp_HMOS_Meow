/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { DesktopSettings } from '../model/DesktopSettings';
import { RestorePointInfo } from '../model/BridgeProtocol';
import { SettingsStore } from '../data/SettingsStore';
import { RestorePointStore } from '../data/RestorePointStore';

const DOMAIN: number = 0x0004;
const TAG: string = 'RestorePointService';

/**
 * 恢复点编排：快照（含保留数清理）/ 列举 / 读取 / 删除。
 * 数据源为 web 侧 shim 定时推送的 base64 快照（见 shim.js pushRestorePoint）。
 */
export class RestorePointService {
  private static instance: RestorePointService | undefined = undefined;

  private store: RestorePointStore | undefined = undefined;

  static getInstance(): RestorePointService {
    if (RestorePointService.instance === undefined) {
      RestorePointService.instance = new RestorePointService();
    }
    return RestorePointService.instance;
  }

  init(): void {
    this.store = RestorePointStore.getInstance();
  }

  /** 保存快照并按设置清理 */
  saveSnapshot(dataBase64: string): void {
    if (this.store === undefined || dataBase64 === '') {
      return;
    }
    const keep: number = SettingsStore.getInstance().getNumber(
      DesktopSettings.KEY_RESTORE_KEEP_COUNT,
      DesktopSettings.DEFAULT_RESTORE_KEEP_COUNT
    );
    const id: string = this.store.write(dataBase64, Date.now());
    if (id !== '') {
      this.store.prune(keep);
      hilog.info(DOMAIN, TAG, 'snapshot saved: %{public}s keep=%{public}d', id, keep);
    }
  }

  /** 恢复点列表（倒序） */
  getRestorePoints(): RestorePointInfo[] {
    if (this.store === undefined) {
      return [];
    }
    return this.store.list();
  }

  /** 恢复点文件完整路径（分块恢复用）；非法 id 返回 '' */
  getRestorePointUri(id: string): string {
    if (this.store === undefined) {
      return '';
    }
    return this.store.getFilePath(id);
  }

  /** 读取指定恢复点（base64） */
  loadRestorePoint(id: string): string {
    if (this.store === undefined) {
      return '';
    }
    try {
      return this.store.read(id);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'load(%{public}s) failed: %{public}s', id, JSON.stringify(err));
      return '';
    }
  }

  /** 删除指定恢复点 */
  deleteRestorePoint(id: string): void {
    if (this.store !== undefined) {
      this.store.delete(id);
    }
  }

  /** 清空全部恢复点 */
  clearAll(): void {
    if (this.store !== undefined) {
      this.store.clearAll();
    }
  }
}

/** 供 EditorViewModel 使用的恢复决策类型 */
export class RestoreDecision {
  static readonly UNDECIDED: string = 'undecided';
  static readonly RESTORE: string = 'restore';
  static readonly NONE: string = 'none';
}
