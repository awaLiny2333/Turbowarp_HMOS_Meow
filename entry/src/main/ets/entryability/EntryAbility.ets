/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import { AbilityConstant, ConfigurationConstant, UIAbility, Want, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { SettingsStore } from '../data/SettingsStore';
import { RestorePointStore } from '../data/RestorePointStore';
import { RestorePointService } from '../service/RestorePointService';
import { BundleInterceptService } from '../service/BundleInterceptService';
import { WindowProvider } from '../common/WindowProvider';
import { Constants } from '../common/Constants';
import { FileService } from '../service/FileService';

const DOMAIN = 0x0000;
const TAG: string = 'EntryAbility';

/** 冷启动时间戳落盘（与 Index 的 perfT0/pageEnd 时间戳对比，量化启动各段耗时） */
function appendPerfLog(context: common.UIAbilityContext, line: string): void {
  try {
    const file: fs.File = fs.openSync(context.filesDir + '/perf.log',
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND);
    const text: string = '[' + new Date().toISOString() + '] ' + line + '\n';
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(text);
    fs.writeSync(file.fd, bytes.buffer);
    fs.closeSync(file);
  } catch (err) {
    hilog.warn(DOMAIN, TAG, 'appendPerfLog failed: %{public}s', JSON.stringify(err));
  }
}

export default class EntryAbility extends UIAbility {
  /** 进程内存活实例计数（multiton 多窗口）：最后一个实例销毁时才清理恢复点 */
  private static liveInstances: number = 0;
  /** 待打开文件（文件管理器/分享以 viewData 拉起）：uri + 文件名 + 大小，页面就绪后分块注入编辑器 */
  private static pendingOpenUri: string = '';
  private static pendingOpenName: string = '';
  private static pendingOpenSize: number = 0;

  /** 当前存活窗口实例数（供 EditorViewModel 判定"是否首个窗口"） */
  static getLiveInstances(): number {
    return EntryAbility.liveInstances;
  }

  /** 取走待打开文件（EditorViewModel 启动流程消费；取走后清空） */
  static takePendingOpenUri(): string {
    const v: string = EntryAbility.pendingOpenUri;
    EntryAbility.pendingOpenUri = '';
    return v;
  }

  static takePendingOpenName(): string {
    const v: string = EntryAbility.pendingOpenName;
    EntryAbility.pendingOpenName = '';
    return v;
  }

  static takePendingOpenSize(): number {
    const v: number = EntryAbility.pendingOpenSize;
    EntryAbility.pendingOpenSize = 0;
    return v;
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    EntryAbility.liveInstances++;
    hilog.info(DOMAIN, TAG, 'Ability onCreate, live instances: %{public}d', EntryAbility.liveInstances);
    try {
      appendPerfLog(this.context, 'ability onCreate');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'perf log failed: %{public}s', JSON.stringify(err));
    }
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    // 初始化各服务（单例，注入 UIAbilityContext / ResourceManager）
    // 注：SettingsStore/RestorePointStore 等单例共享 per-bundle 存储，多实例无冲突；
    // FileService 为每窗口实例（由各窗口的 EditorBridge.init 注入本实例 context，picker 归属正确窗口）
    try {
      SettingsStore.getInstance().init(this.context);
      RestorePointStore.getInstance().init(this.context);
      RestorePointService.getInstance().init();
      BundleInterceptService.getInstance().init(this.context);
      hilog.info(DOMAIN, TAG, 'services initialized');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'services init failed: %{public}s', JSON.stringify(err));
    }
    this.handleOpenFileWant(want);
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onCreate');
  }

  /**
   * 文件关联打开：文件管理器/其他应用以 ohos.want.action.viewData 拉起（uri 为 file://...）。
   * 只缓存 uri + 大小（不预读内容），由 EditorViewModel 启动流程经分块通道注入编辑器
   * （multiton 下每次打开创建独立窗口实例，天然支持多文件并行编辑）。
   */
  private handleOpenFileWant(want: Want): void {
    const uri: string | undefined = want.uri;
    if (uri === undefined || !uri.startsWith('file://')) {
      return;
    }
    if (want.action !== undefined && want.action !== 'ohos.want.action.viewData') {
      return;
    }
    try {
      const size: number = FileService.fileSize(uri);
      if (size <= 0 || size > Constants.MAX_BRIDGE_BASE64_LENGTH) {
        hilog.warn(DOMAIN, TAG, 'open file want rejected (size %{public}d): %{public}s', size, uri);
        return;
      }
      EntryAbility.pendingOpenUri = uri;
      EntryAbility.pendingOpenName = FileService.displayNameFromUri(uri);
      EntryAbility.pendingOpenSize = size;
      hilog.info(DOMAIN, TAG, 'open file want accepted: %{public}s size=%{public}d',
        EntryAbility.pendingOpenName, size);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'open file want failed: %{public}s', JSON.stringify(err));
    }
  }

  onDestroy(): void {
    // 正常退出：仅当最后一个窗口实例销毁时清空恢复点（避免误清其他窗口的恢复点；
    // 异常强杀不会走到此处，恢复点保留供下次启动恢复）
    EntryAbility.liveInstances--;
    hilog.info(DOMAIN, TAG, 'Ability onDestroy, live instances: %{public}d', EntryAbility.liveInstances);
    if (EntryAbility.liveInstances <= 0) {
      try {
        RestorePointStore.getInstance().clearAll();
        hilog.info(DOMAIN, TAG, 'restore points cleared (last window closed)');
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'clear restore points failed: %{public}s', JSON.stringify(err));
      }
    }
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageCreate');
    try {
      appendPerfLog(this.context, 'ability onWindowStageCreate');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'perf log failed: %{public}s', JSON.stringify(err));
    }

    // 注册本实例主窗口句柄（多窗口下 EditorBridge 按 context 取回本窗口，避免 getLastWindow 错窗）
    try {
      windowStage.getMainWindow().then((win: window.Window): void => {
        WindowProvider.register(this.context, win);
        hilog.info(DOMAIN, TAG, 'main window registered');
        // 沉浸式全屏：隐藏状态栏 + 导航条（须先置全屏布局，否则系统栏隐藏不生效）
        try {
          win.setWindowLayoutFullScreen(true);
          win.setWindowSystemBarEnable([]);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'immersive fullscreen failed: %{public}s', JSON.stringify(e));
        }
      }).catch((err: BusinessError): void => {
        hilog.warn(DOMAIN, TAG, 'getMainWindow failed: %{public}s', err.message);
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'register main window failed: %{public}s', JSON.stringify(err));
    }

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'Succeeded in loading the content.');
    });
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    WindowProvider.unregister(this.context);
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    // Ability has brought to foreground
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    // Ability has back to background
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onBackground');
  }
}
