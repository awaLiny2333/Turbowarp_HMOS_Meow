/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { webview } from '@kit.ArkWeb';
import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Constants } from '../common/Constants';
import { EditorViewState, EditorViewModel } from '../viewmodel/EditorViewModel';
import { EditorBridge } from '../service/EditorBridge';
import { BundleInterceptService } from '../service/BundleInterceptService';
import { LoadingView } from '../views/LoadingView';
import { ErrorView } from '../views/ErrorView';
import { RestorePromptView } from '../views/RestorePromptView';
import { PromptDialog } from '../views/PromptDialog';

const DOMAIN: number = 0x0008;
const TAG: string = 'Index';

/**
 * 主页面：三态装配 + Web 组件托管编辑器 bundle。
 * - src=https://turbowarp.local/gui.html（经 onInterceptRequest 映射 rawfile）
 * - javaScriptProxy 注入 window.turbowarpNative（EditorBridge）
 * - onPageEnd → EditorViewModel 就绪 + 启动恢复决策推送
 */
@Entry
@ComponentV2
struct Index {
  @Local vm: EditorViewModel = new EditorViewModel();
  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: EditorBridge = new EditorBridge();
  private interceptor: BundleInterceptService = BundleInterceptService.getInstance();

  /** 启动性能剖析：页面加载时间线（PERF 标记） */
  private perfT0: number = 0;

  /** onConsole 转发限流（防编辑器/扩展高频 console 导致 getMessage 拷贝 + 文件写开销） */
  private consoleWindowT0: number = 0;
  private consoleForwardCount: number = 0;
  private static readonly CONSOLE_WINDOW_MS: number = 10000;
  private static readonly CONSOLE_FWD_LIMIT: number = 100;

  /** PERF 摘要追加到 <filesDir>/perf.log（hdc file recv 拉取，绕开 hilog 缓冲竞争） */
  private appendPerf(line: string): void {
    try {
      const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const file: fs.File = fs.openSync(ctx.filesDir + '/perf.log',
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND);
      const text: string = '[' + new Date().toISOString() + '] ' + line + '\n';
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(text);
      fs.writeSync(file.fd, bytes.buffer);
      fs.closeSync(file);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'appendPerf failed: %{public}s', JSON.stringify(err));
    }
  }

  aboutToAppear(): void {
    this.perfT0 = Date.now();
    this.bridge.attachController(this.controller);
    this.bridge.init(this.getUIContext().getHostContext() as common.UIAbilityContext);
    this.vm.attachBridge(this.bridge);
    this.vm.setReloadHandler((): void => {
      this.controller.refresh();
    });
    this.vm.init();
  }

  /** 注册 https scheme handler：拦截 POST /chunkwrite/<id> 上传（读 HttpBodyStream 写入临时文件，
   *  绕开 javaScriptProxy base64 瓶颈）；其余请求 return false 放行（静态资源仍走 onInterceptRequest） */
  private registerHttpsSchemeHandler(): void {
    const schemeHandler: webview.WebSchemeHandler = new webview.WebSchemeHandler();
    schemeHandler.onRequestStart((request: webview.WebSchemeHandlerRequest,
      resourceHandler: webview.WebResourceHandler): boolean => {
      try {
        const url: string = request.getRequestUrl();
        const method: string = request.getRequestMethod();
        const marker: string = '/chunkwrite/';
        const mIdx: number = url.indexOf(marker);
        if (method !== 'POST' || mIdx < 0) {
          return false; // 放行：静态资源/读取走 onInterceptRequest 与默认网络栈
        }
        const fileId: string = url.substring(mIdx + marker.length);
        const respond = (code: number): void => {
          try {
            const response: webview.WebSchemeHandlerResponse = new webview.WebSchemeHandlerResponse();
            response.setStatus(code);
            response.setStatusText(code === 200 ? 'OK' : 'Failed');
            response.setMimeType('text/plain');
            resourceHandler.didReceiveResponse(response);
            if (code === 200) {
              resourceHandler.didFinish();
            } else {
              resourceHandler.didFail(-2);
            }
          } catch (e) {
            // ignore
          }
        };
        const stream = request.getHttpBodyStream();
        if (!stream) {
          respond(500);
          return true;
        }
        stream.initialize().then((): void => {
          const size: number = stream.getSize();
          stream.read(size).then((body: ArrayBuffer): void => {
            const ok: boolean = this.bridge.appendChunkFromScheme(fileId, body);
            hilog.info(DOMAIN, TAG, 'chunkwrite %{public}s ok=%{public}d (%{public}d bytes)',
              fileId, ok ? 1 : 0, body.byteLength);
            respond(ok ? 200 : 500);
          }).catch((err: Error): void => {
            hilog.error(DOMAIN, TAG, 'chunkwrite read failed: %{public}s', err.message);
            respond(500);
          });
        }).catch((err: Error): void => {
          hilog.error(DOMAIN, TAG, 'chunkwrite init failed: %{public}s', err.message);
          respond(500);
        });
        return true;
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'https scheme handler error: %{public}s', JSON.stringify(err));
        try {
          resourceHandler.didFail(-2);
        } catch (e) {
          // ignore
        }
        return true;
      }
    });
    schemeHandler.onRequestStop((request: webview.WebSchemeHandlerRequest): void => {
      hilog.info(DOMAIN, TAG, 'scheme request stop: %{public}s', request.getRequestUrl());
    });
    this.controller.setWebSchemeHandler('https', schemeHandler);
  }

  /**
   * Web 页面媒体权限请求（getUserMedia：视频侦测/人脸侦测/录音/响度侦测等扩展）。
   * 流程：页面请求 → 系统侧授权（requestPermissionsFromUser，已授权自动跳过弹窗）→
   *       应用侧授权（event.request.grant/deny）。非媒体权限（地理位置等）一律拒绝。
   * 授权结果以 verifyAccessTokenSync 校验为准（不读取 PermissionRequestResult.authResults——
   * 该字段在新 SDK 类型面被标记设备限制）。用户拒绝不影响其他功能（对应扩展按 web 侧逻辑降级）。
   */
  private handlePermissionRequest(event: OnPermissionRequestEvent): void {
    const resources: string[] = event.request.getAccessibleResource();
    const mediaResources: string[] = [];
    const permissions: Array<Permissions> = [];
    for (let i = 0; i < resources.length; i++) {
      const r: string = resources[i];
      // 资源类型为 ArkWeb ProtectedResourceType 枚举值（SDK web.d.ts）：
      //   VIDEO_CAPTURE = 'TYPE_VIDEO_CAPTURE'，AUDIO_CAPTURE = 'TYPE_AUDIO_CAPTURE'
      if (r === 'TYPE_VIDEO_CAPTURE') {
        mediaResources.push(r);
        permissions.push('ohos.permission.CAMERA');
      } else if (r === 'TYPE_AUDIO_CAPTURE') {
        mediaResources.push(r);
        permissions.push('ohos.permission.MICROPHONE');
      }
    }
    if (mediaResources.length === 0 || permissions.length === 0) {
      // 非摄像头/麦克风权限请求：拒绝
      event.request.deny();
      return;
    }
    const ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    this.grantMediaWithSystemPermission(ctx, permissions, mediaResources, event);
  }

  private async grantMediaWithSystemPermission(ctx: common.UIAbilityContext,
    permissions: Array<Permissions>, mediaResources: string[], event: OnPermissionRequestEvent): Promise<void> {
    try {
      const bundleInfo: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId: number = bundleInfo.appInfo.accessTokenId;
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      let allGranted: boolean = Index.allPermissionsGranted(atManager, tokenId, permissions);
      if (!allGranted) {
        // 请求系统授权（未授权才弹窗；用户可拒绝）
        await atManager.requestPermissionsFromUser(ctx, permissions);
        allGranted = Index.allPermissionsGranted(atManager, tokenId, permissions);
      }
      if (allGranted) {
        event.request.grant(mediaResources);
      } else {
        event.request.deny();
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'media permission flow failed: %{public}s', JSON.stringify(err));
      event.request.deny();
    }
  }

  private static allPermissionsGranted(atManager: abilityAccessCtrl.AtManager,
    tokenId: number, permissions: Array<Permissions>): boolean {
    for (let i = 0; i < permissions.length; i++) {
      let granted: boolean = false;
      try {
        granted = atManager.verifyAccessTokenSync(tokenId, permissions[i]) ===
          abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      } catch (err) {
        granted = false;
      }
      if (!granted) {
        return false;
      }
    }
    return true;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Web({ src: Constants.ENTRY_URL, controller: this.controller })
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .javaScriptProxy({
          object: this.bridge,
          name: Constants.BRIDGE_NAME,
          methodList: [
            'openProject',
            'saveProject',
            'getSetting',
            'setSetting',
            'saveRestorePoint',
            'getRestorePoints',
            'loadRestorePoint',
            'deleteRestorePoint',
            'getPlatformInfo',
            'getUserDataPath',
            'setFullScreen',
            'openNewWindow',
            'onRestoreDecisionTimeout',
            'openExternal',
            'selectSavePath',
            'takeChunk',
            'chunkApplied',
            'saveChunkPrepare',
            'saveChunkAppend',
            'saveChunkEnd',
            'saveChunkAbort',
            'restoreChunkBegin',
            'restoreChunkAppend',
            'restoreChunkEnd',
            'restoreChunkAbort'
          ],
          controller: this.controller
        })
        .onControllerAttached(() => {
          // https scheme handler 须在 controller 与 Web 组件关联后注册（此前调用抛 17100001）
          this.registerHttpsSchemeHandler();
        })
        .onInterceptRequest((event: OnInterceptRequestEvent): WebResourceResponse | undefined => {
          const reqUrl: string = event.request.getRequestUrl();
          // 项目 asset 优先：assets.scratch.mit.edu/<md5> 先查原生解压的项目资源，未命中回落 library-files
          const host: string = BundleInterceptService.parseHost(reqUrl);
          if (host === 'assets.scratch.mit.edu' || host === 'cdn.assets.scratch.mit.edu') {
            const assetName: string = BundleInterceptService.parseAssetName(
              BundleInterceptService.parsePath(reqUrl));
            if (assetName !== '') {
              const dot: number = assetName.indexOf('.');
              const md5: string = dot > 0 ? assetName.substring(0, dot) : '';
              if (md5 !== '') {
                const data: ArrayBuffer | undefined = this.bridge.getProjectAsset(md5);
                if (data !== undefined) {
                  const resp: WebResourceResponse = new WebResourceResponse();
                  resp.setResponseMimeType('application/octet-stream');
                  resp.setResponseCode(200);
                  // 跨域 fetch 必需 CORS 头（与 library-files 路径一致）
                  resp.setResponseHeader([
                    { headerKey: 'Access-Control-Allow-Origin', headerValue: '*' },
                    { headerKey: 'Access-Control-Allow-Methods', headerValue: 'GET, POST, OPTIONS' },
                    { headerKey: 'Access-Control-Allow-Headers', headerValue: '*' }
                  ]);
                  resp.setResponseData(data);
                  return resp;
                }
              }
            }
          }
          // 大文件直读通道（同源 fetch）：
          //   /chunkread/<fileId>              → 全量（旧格式，兼容）
          //   /chunkread/<fileId>/<start>/<len> → 按偏移读片（并发分片）
          const marker: string = '/chunkread/';
          const mIdx: number = reqUrl.indexOf(marker);
          if (mIdx >= 0) {
            const tail: string = reqUrl.substring(mIdx + marker.length);
            const segs: string[] = tail.split('/');
            const fileId: string = segs[0];
            let data: ArrayBuffer | undefined = undefined;
            if (segs.length === 3) {
              const start: number = parseInt(segs[1], 10);
              const len: number = parseInt(segs[2], 10);
              if (!isNaN(start) && !isNaN(len) && start >= 0 && len > 0) {
                data = this.bridge.readRange(fileId, start, len);
              }
            } else {
              const src = this.bridge.peekChunkSource(fileId);
              if (src !== undefined) {
                data = this.bridge.readRange(fileId, 0, src.totalBytes);
              }
            }
            const resp: WebResourceResponse = new WebResourceResponse();
            if (data !== undefined) {
              resp.setResponseMimeType('application/octet-stream');
              resp.setResponseCode(200);
              resp.setResponseData(data);
            } else {
              resp.setResponseMimeType('text/plain');
              resp.setResponseCode(404);
              resp.setResponseData('');
            }
            return resp;
          }
          return this.interceptor.intercept(event);
        })
        .onLoadIntercept((event: OnLoadInterceptEvent): boolean => {
          // 外链兜底：仅主 frame 且非白名单的 http(s) 导航唤起系统浏览器；
          // 子 frame（扩展 iframe 等）导航外部域静默拦截（不弹浏览器打断编辑）；
          // 非 http(s) 协议（mailto:/tel: 等）放行内核处理（拦截可能中断 Web 内部导航）
          const url: string = event.data.getRequestUrl();
          if (!url.startsWith('http://') && !url.startsWith('https://')) {
            return false;
          }
          const host: string = BundleInterceptService.parseHost(url);
          if (BundleInterceptService.isWhitelistedHost(host)) {
            return false;
          }
          let isMain: boolean = true;
          try {
            isMain = event.data.isMainFrame();
          } catch (err) {
            isMain = true;
          }
          if (isMain) {
            this.bridge.openExternal(url);
          }
          return true;
        })
        .onPageBegin(() => {
          hilog.info(DOMAIN, TAG, 'PERF pageBegin +%{public}dms', Date.now() - this.perfT0);
        })
        .onPageEnd(() => {
          hilog.info(DOMAIN, TAG, 'PERF pageEnd +%{public}dms', Date.now() - this.perfT0);
          // 拉取 shim 侧打点（shim-eval → dom-content-loaded → window-load）
          this.controller.runJavaScript('window.__twGetPerfMarks ? JSON.stringify(window.__twGetPerfMarks()) : ""')
            .then((marks: string) => {
              hilog.info(DOMAIN, TAG, 'PERF shimMarks=%{public}s', marks);
              // 摘要落盘（绕开 hilog 缓冲竞争）：<filesDir>/perf.log，hdc file recv 拉取
              this.appendPerf('pageEnd=' + (Date.now() - this.perfT0) + 'ms shimMarks=' + marks +
                ' ' + this.interceptor.logStats());
            })
            .catch((err: Error) => {
              hilog.warn(DOMAIN, TAG, 'PERF shimMarks unavailable: %{public}s', err.message);
              this.appendPerf('pageEnd=' + (Date.now() - this.perfT0) + 'ms shimMarks=unavailable ' +
                this.interceptor.logStats());
            });
          this.vm.onPageEnd();
        })
        .onErrorReceive((event: OnErrorReceiveEvent) => {
          // 仅主资源致命错误进错误页：子资源错误（字体/视频/addon 素材等）忽略，
          // 否则正常页面会被错误页覆盖且无法恢复（onPageEnd 仅 Loading→Ready）
          try {
            if (!event.request.isMainFrame()) {
              return;
            }
            // -3 = ERR_ABORTED（重试/导航主动中止），忽略
            if (event.error.getErrorCode() === -3) {
              return;
            }
            const info: string = event.error.getErrorInfo();
            this.vm.onWebError(info);
          } catch (err) {
            hilog.warn(DOMAIN, TAG, 'onErrorReceive handler error: %{public}s', JSON.stringify(err));
          }
        })
        .onPermissionRequest((event: OnPermissionRequestEvent | undefined): void => {
          if (!event) {
            return;
          }
          this.handlePermissionRequest(event);
        })
        .onConsole((event: OnConsoleEvent): boolean => {
          // 转发限流：10s 窗口内最多转发 100 条（超出静默，避免 getMessage 拷贝/文件写开销）
          const now: number = Date.now();
          if (now - this.consoleWindowT0 > Index.CONSOLE_WINDOW_MS) {
            this.consoleWindowT0 = now;
            this.consoleForwardCount = 0;
          }
          if (this.consoleForwardCount >= Index.CONSOLE_FWD_LIMIT) {
            return false;
          }
          this.consoleForwardCount++;
          // 转发 shim 日志到 perf.log（绕开 hilog 缓冲竞争）
          const msg: string = event.message.getMessage();
          if (msg.indexOf('[tw-perf-chunk]') >= 0 || msg.indexOf('[tw-perf]') >= 0 ||
            msg.indexOf('[tw-shim]') >= 0) {
            this.appendPerf(msg);
          }
          return false;
        })
        .onAlert((event: OnAlertEvent): boolean => {
          this.getUIContext().showAlertDialog({
            title: 'TurboWarp',
            message: event.message,
            confirm: {
              value: '确定',
              fontColor: Constants.THEME_COLOR,
              action: () => {
                event.result.handleConfirm();
              }
            },
            cancel: () => {
              event.result.handleCancel();
            }
          });
          return true;
        })
        .onConfirm((event: OnConfirmEvent): boolean => {
          this.getUIContext().showAlertDialog({
            title: 'TurboWarp',
            message: event.message,
            primaryButton: {
              value: '取消',
              action: () => {
                event.result.handleCancel();
              }
            },
            secondaryButton: {
              value: '确定',
              fontColor: Constants.THEME_COLOR,
              action: () => {
                event.result.handleConfirm();
              }
            },
            cancel: () => {
              event.result.handleCancel();
            }
          });
          return true;
        })
        .onPrompt((event: OnPromptEvent): boolean => {
          // 接管 window.prompt（第三方扩展输入交互）：原生输入对话框
          try {
            const controller: CustomDialogController = new CustomDialogController({
              builder: PromptDialog({
                message: event.message,
                defaultValue: event.value,
                onConfirm: (value: string): void => {
                  event.result.handlePromptConfirm(value);
                },
                onCancel: (): void => {
                  event.result.handleCancel();
                }
              }),
              autoCancel: true,
              cancel: (): void => {
                event.result.handleCancel();
              },
              alignment: DialogAlignment.Center
            });
            controller.open();
          } catch (err) {
            hilog.warn(DOMAIN, TAG, 'prompt dialog failed: %{public}s', JSON.stringify(err));
            try {
              event.result.handleCancel();
            } catch (e) {
              // ignore
            }
          }
          return true;
        })
        .width('100%')
        .height('100%')

      if (this.vm.state === EditorViewState.Loading) {
        LoadingView()
          .width('100%')
          .height('100%')
      } else if (this.vm.state === EditorViewState.Error) {
        ErrorView({ vm: this.vm })
          .width('100%')
          .height('100%')
      }

      if (this.vm.showRestorePrompt) {
        RestorePromptView({ vm: this.vm, points: this.vm.restorePoints })
          .width('70%')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#333333')
  }
}
