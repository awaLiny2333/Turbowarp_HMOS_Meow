/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { RestorePointInfo } from '../model/BridgeProtocol';
import { RestoreDecision, RestorePointService } from '../service/RestorePointService';
import { EditorBridge } from '../service/EditorBridge';
import { FileService } from '../service/FileService';
import EntryAbility from '../entryability/EntryAbility';

const DOMAIN: number = 0x0007;
const TAG: string = 'EditorViewModel';

/** 页面三态 */
export enum EditorViewState {
  Loading = 0,
  Ready = 1,
  Error = 2
}

/**
 * 页面状态与桥接编排（State Management V2）。
 * 职责：三态切换、Web 生命周期（onPageEnd）、启动恢复决策。
 */
@ObservedV2
export class EditorViewModel {
  /** 页面状态：Loading / Ready / Error */
  @Trace state: EditorViewState = EditorViewState.Loading;
  /** 加载失败信息 */
  @Trace errorMessage: string = '';
  /** 恢复点列表（启动恢复提示） */
  @Trace restorePoints: RestorePointInfo[] = [];
  /** 是否展示原生恢复提示 */
  @Trace showRestorePrompt: boolean = false;

  private bridge: EditorBridge | undefined = undefined;
  private reloadHandler: (() => void) | undefined = undefined;
  private webReady: boolean = false;
  /** 启动恢复决策：undecided / restore / none */
  private decision: string = RestoreDecision.UNDECIDED;
  private pendingRestoreBase64: string = '';
  private pendingRestoreName: string = '';
  private pendingRestoreId: string = '';
  private pendingRestoreUri: string = '';
  private pendingRestoreSize: number = 0;

  attachBridge(bridge: EditorBridge): void {
    this.bridge = bridge;
  }

  setReloadHandler(handler: () => void): void {
    this.reloadHandler = handler;
  }

  /** 启动初始化：优先注入"文件关联打开"的项目（viewData 拉起，uri 源分块读取，任何窗口实例都处理）；
   *  否则检查 native 沙箱恢复点决定是否展示恢复提示（仅进程首个窗口实例提示，
   *  multiton 下新开窗口不重复提示，避免误导与跨窗口清理） */
  init(): void {
    // 文件关联打开优先：走分块读取通道（__twOnChunkBegin → shim 拉取拼接）。
    // 必须放在实例数检查之前：已运行应用再双击文件时新窗口实例数 >1，同样要处理打开
    const openUri: string = EntryAbility.takePendingOpenUri();
    if (openUri !== '') {
      this.pendingRestoreUri = openUri; // Ctrl+S 覆盖原文件用
      this.pendingRestoreName = EntryAbility.takePendingOpenName();
      this.pendingRestoreSize = EntryAbility.takePendingOpenSize();
      this.pendingRestoreId = ''; // 非恢复点文件：推送成功后无需删除
      this.decision = RestoreDecision.RESTORE;
      hilog.info(DOMAIN, TAG, 'opening file from viewData want: %{public}s size=%{public}d',
        this.pendingRestoreName, this.pendingRestoreSize);
      return;
    }
    if (EntryAbility.getLiveInstances() > 1) {
      this.decision = RestoreDecision.NONE;
      hilog.info(DOMAIN, TAG, 'non-first window instance, skip restore prompt');
      return;
    }
    const service: RestorePointService = RestorePointService.getInstance();
    const points: RestorePointInfo[] = service.getRestorePoints();
    if (points.length > 0) {
      this.restorePoints = points;
      this.showRestorePrompt = true;
      // decision 保持 undecided：等待用户在原生提示中选择
      hilog.info(DOMAIN, TAG, '%{public}d restore point(s) found, prompting', points.length);
      // 决策超时（与 shim getInitialFile 120s 兜底对齐）：自动收起提示，
      // 避免用户长时间后点"恢复"被 shim 静默忽略（恢复点文件保留，下次启动可再恢复）
      setTimeout(() => {
        if (this.showRestorePrompt && this.decision === RestoreDecision.UNDECIDED) {
          this.showRestorePrompt = false;
          this.decision = RestoreDecision.NONE;
          this.pushDecision();
          hilog.info(DOMAIN, TAG, 'restore prompt auto-dismissed (decision timeout)');
        }
      }, 120000);
    } else {
      this.decision = RestoreDecision.NONE;
    }
  }

  // ------------------------------------------------------------------
  // Web 生命周期
  // ------------------------------------------------------------------

  /** onPageEnd：页面加载完成 → 就绪；随后推送启动恢复决策。
   *  始终推送（含 Error 态）：决策推送对半加载页面无害（shim 侧已决则忽略），
   *  避免错误态导致 getInitialFile 永久挂起（编辑器卡 loading） */
  onPageEnd(): void {
    this.webReady = true;
    if (this.state === EditorViewState.Loading) {
      this.state = EditorViewState.Ready;
    }
    hilog.info(DOMAIN, TAG, 'onPageEnd state=%{public}d decision=%{public}s webReady=%{public}s',
      this.state, this.decision, this.webReady);
    this.pushDecision();
  }

  /** 主框架加载错误 → 错误页 */
  onWebError(info: string): void {
    hilog.error(DOMAIN, TAG, 'onWebError: %{public}s (state=%{public}d)', info, this.state);
    if (this.state === EditorViewState.Error) {
      return;
    }
    this.errorMessage = info;
    this.state = EditorViewState.Error;
  }

  /** 错误页重试 */
  onRetry(): void {
    this.state = EditorViewState.Loading;
    // 重置就绪与决策状态，避免重试加载期间旧决策被重复推送；复位恢复超时标志（新页面新决策窗口）
    this.webReady = false;
    if (this.decision === RestoreDecision.UNDECIDED) {
      this.decision = RestoreDecision.NONE;
    }
    const bridge: EditorBridge | undefined = this.bridge;
    if (bridge !== undefined) {
      bridge.resetRestoreTimedOut();
    }
    const handler: (() => void) | undefined = this.reloadHandler;
    if (handler !== undefined) {
      handler();
    }
  }

  // ------------------------------------------------------------------
  // 启动恢复决策
  // ------------------------------------------------------------------

  /** 用户确认恢复指定恢复点（分块恢复：基于恢复点文件路径，不预读全量） */
  onRestoreConfirmed(id: string): void {
    const service: RestorePointService = RestorePointService.getInstance();
    const uri: string = service.getRestorePointUri(id);
    if (uri === '') {
      // 恢复点数据不可用（损坏/非法 id）：删除该点并提示，不阻塞正常启动（spec Edge Cases）
      service.deleteRestorePoint(id);
      this.restorePoints = service.getRestorePoints();
      if (this.restorePoints.length === 0) {
        this.decision = RestoreDecision.NONE;
        this.showRestorePrompt = false;
        this.pushDecision();
      }
      return;
    }
    // 文件大小：优先用列表缓存（避免再 stat）；兜底 fileSize
    let size: number = 0;
    for (let i = 0; i < this.restorePoints.length; i++) {
      if (this.restorePoints[i].id === id) {
        size = this.restorePoints[i].size;
        break;
      }
    }
    if (size <= 0) {
      size = FileService.fileSize(uri);
    }
    this.pendingRestoreUri = uri;
    this.pendingRestoreSize = size;
    this.pendingRestoreName = 'restore-project.sb3';
    this.pendingRestoreId = id;
    // 注意：不在此处删除恢复点文件——推送成功（shim 已接收缓存）且未超时才删除（见 pushDecision），
    // 推送失败/超时则保留文件，下次启动仍可恢复（防数据丢失）
    this.decision = RestoreDecision.RESTORE;
    this.showRestorePrompt = false;
    this.pushDecision();
  }

  /** 用户放弃恢复：清空恢复点，正常进入默认项目 */
  onRestoreDeclined(): void {
    RestorePointService.getInstance().clearAll();
    this.decision = RestoreDecision.NONE;
    this.showRestorePrompt = false;
    this.pushDecision();
  }

  /** 决策就绪且 web 就绪后推送（shim getInitialFile 挂起直到收到决策）。
   *  推送后决策复位为 NONE（防止二次 onPageEnd 重复推送）；恢复点文件在推送成功且未超时后删除 */
  private pushDecision(): void {
    if (!this.webReady) {
      return;
    }
    const bridge: EditorBridge | undefined = this.bridge;
    if (bridge === undefined) {
      return;
    }
    if (this.decision === RestoreDecision.RESTORE) {
      const b64: string = this.pendingRestoreBase64;
      const name: string = this.pendingRestoreName;
      const id: string = this.pendingRestoreId;
      const uri: string = this.pendingRestoreUri;
      const size: number = this.pendingRestoreSize;
      const timedOut: boolean = bridge.isRestoreTimedOut();
      // 复位决策与 pending，防止二次推送（空数据）
      this.pendingRestoreBase64 = '';
      this.pendingRestoreName = '';
      this.pendingRestoreId = '';
      this.pendingRestoreUri = '';
      this.pendingRestoreSize = 0;
      this.decision = RestoreDecision.NONE;
      // uri 源：分块读取通道（大文件不预载；恢复点文件由 native chunkApplied 确认后删除，失败保留）
      // base64 源：直推（兼容小数据；推送成功且未超时才删除）
      if (uri !== '') {
        bridge.pushRestoreDataUri(name, uri, size, id).catch((err: Error) => {
          hilog.error(DOMAIN, TAG, 'pushRestoreDataUri failed: %{public}s', err.message);
        });
      } else {
        bridge.pushRestoreData(b64, name, '').then((ok: boolean) => {
          if (ok && !timedOut && id !== '') {
            // shim 已接收并缓存恢复数据：删除恢复点文件（一次性的会话恢复）
            try {
              RestorePointService.getInstance().deleteRestorePoint(id);
              hilog.info(DOMAIN, TAG, 'restore point consumed: %{public}s', id);
            } catch (err) {
              hilog.error(DOMAIN, TAG, 'delete restore point failed: %{public}s', JSON.stringify(err));
            }
          } else {
            // 推送失败或决策超时：保留恢复点文件，下次启动可再次提示恢复（防数据丢失）
            hilog.info(DOMAIN, TAG, 'restore point kept (pushed=%{public}s timedOut=%{public}s)', ok, timedOut);
          }
        });
      }
      // 关键：RESTORE 分支处理完毕必须立即返回，避免 fall-through 到下方 NONE 分支
      // 导致「恢复数据推送 + 无恢复推送」双推送（分块拉取异步进行时 no-restore 会先到，
      // 使 >64MB 的恢复/文件关联打开静默失败）
      return;
    }
    if (this.decision === RestoreDecision.NONE) {
      bridge.pushNoRestore();
    }
  }
}
