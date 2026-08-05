/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

/**
 * 桌面设置模型：preferences 键定义与默认值。
 * 与 plan.md Data Model 一致。
 */
export class DesktopSettings {
  /** 自动保存/恢复点总开关 */
  static readonly KEY_AUTOSAVE_ENABLED: string = 'autosave_enabled';
  /** 恢复点快照间隔（秒） */
  static readonly KEY_RESTORE_INTERVAL_SEC: string = 'restore_interval_sec';
  /** 恢复点保留份数 */
  static readonly KEY_RESTORE_KEEP_COUNT: string = 'restore_keep_count';
  /** 上次保存位置（URI，尽力而为） */
  static readonly KEY_LAST_SAVE_DIR: string = 'last_save_dir';

  static readonly DEFAULT_AUTOSAVE_ENABLED: boolean = true;
  static readonly DEFAULT_RESTORE_INTERVAL_SEC: number = 30;
  static readonly DEFAULT_RESTORE_KEEP_COUNT: number = 5;
  static readonly DEFAULT_LAST_SAVE_DIR: string = '';
}
