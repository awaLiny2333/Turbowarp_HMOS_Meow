/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

const TAG: string = 'WindowProvider';

/**
 * 每窗口 Window 句柄注册表（multiton 多窗口场景）。
 * EntryAbility 在 onWindowStageCreate 时按本实例 context 注册主窗口；
 * EditorBridge 按自己的 context 取回本窗口句柄（替代 window.getLastWindow——
 * 后者返回应用最后创建的窗口，多窗口下会误操作其他窗口）。
 */
export class WindowProvider {
  private static windows: Map<object, window.Window> = new Map<object, window.Window>();

  /** EntryAbility.onWindowStageCreate 中注册本实例主窗口 */
  static register(context: common.UIAbilityContext, win: window.Window): void {
    WindowProvider.windows.set(context, win);
  }

  /** EntryAbility.onWindowStageDestroy 中注销 */
  static unregister(context: common.UIAbilityContext): void {
    WindowProvider.windows.delete(context);
  }

  /** 按本窗口 context 获取主窗口；未注册返回 undefined */
  static getWindow(context: common.UIAbilityContext): window.Window | undefined {
    const win: window.Window | undefined = WindowProvider.windows.get(context);
    return win;
  }
}
