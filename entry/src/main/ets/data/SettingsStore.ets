/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'SettingsStore';

/**
 * preferences 封装（get/set/flush），单例。
 * 存储名：tw_desktop_settings。
 */
export class SettingsStore {
  private static readonly STORE_NAME: string = 'tw_desktop_settings';
  private static instance: SettingsStore | undefined = undefined;

  private store: preferences.Preferences | undefined = undefined;

  static getInstance(): SettingsStore {
    if (SettingsStore.instance === undefined) {
      SettingsStore.instance = new SettingsStore();
    }
    return SettingsStore.instance;
  }

  /** 在 EntryAbility.onCreate 中初始化 */
  init(context: common.UIAbilityContext): void {
    try {
      const options: preferences.Options = { name: SettingsStore.STORE_NAME };
      this.store = preferences.getPreferencesSync(context, options);
      hilog.info(DOMAIN, TAG, 'preferences initialized');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'init failed: %{public}s', JSON.stringify(err));
    }
  }

  getString(key: string, defaultValue: string): string {
    if (this.store === undefined) {
      return defaultValue;
    }
    try {
      const value: preferences.ValueType = this.store.getSync(key, defaultValue);
      return value as string;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'getString(%{public}s) failed: %{public}s', key, JSON.stringify(err));
      return defaultValue;
    }
  }

  getBoolean(key: string, defaultValue: boolean): boolean {
    if (this.store === undefined) {
      return defaultValue;
    }
    try {
      const value: preferences.ValueType = this.store.getSync(key, defaultValue);
      return value as boolean;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'getBoolean(%{public}s) failed: %{public}s', key, JSON.stringify(err));
      return defaultValue;
    }
  }

  getNumber(key: string, defaultValue: number): number {
    if (this.store === undefined) {
      return defaultValue;
    }
    try {
      const value: preferences.ValueType = this.store.getSync(key, defaultValue);
      return value as number;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'getNumber(%{public}s) failed: %{public}s', key, JSON.stringify(err));
      return defaultValue;
    }
  }

  /** 写入并异步落盘（flush 失败仅记日志，不影响内存值） */
  put(key: string, value: preferences.ValueType): void {
    if (this.store === undefined) {
      return;
    }
    try {
      this.store.putSync(key, value);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'put(%{public}s) failed: %{public}s', key, JSON.stringify(err));
      return;
    }
    try {
      this.store.flush().catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'flush failed: %{public}s', JSON.stringify(err));
      });
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'flush exception: %{public}s', JSON.stringify(err));
    }
  }
}
