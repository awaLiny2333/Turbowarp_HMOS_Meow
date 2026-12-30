/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { bundleManager, common, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { taskpool, util } from '@kit.ArkTS';
import { BusinessError, zlib } from '@kit.BasicServicesKit';
import { Constants, TextUtils } from '../common/Constants';
import { WindowProvider } from '../common/WindowProvider';
import { DesktopSettings } from '../model/DesktopSettings';
import { PlatformInfo, ProjectFile, SaveOutcome, SaveResult, ChunkedSave, ChunkSource } from '../model/BridgeProtocol';
import { SettingsStore } from '../data/SettingsStore';
import { FileService } from './FileService';
import { RestorePointService } from './RestorePointService';
import { RestorePointStore } from '../data/RestorePointStore';

const DOMAIN: number = 0x0006;
const TAG: string = 'EditorBridge';

// ------------------------------------------------------------------
// asset 预读缓存（taskpool 多线程并行读取，多核利用）：
// 打开项目解压完成后，后台并行读全部 asset 文件到内存 Map，
// asset 请求命中内存（~0.1ms）而非串行磁盘 IO（~1.9ms）
// ------------------------------------------------------------------

/** taskpool 并行读文件任务：md5s/paths 平行数组，返回对齐的 ArrayBuffer 列表
 *  （失败项为空 ArrayBuffer(0)，调用方按 index 配对 md5 跳过）。
 *  @Concurrent 限制：仅可用 import 变量与局部变量/参数，故用基础类型数组 */
@Concurrent
function readAssetFiles(md5s: string[], paths: string[]): Array<ArrayBuffer> {
  const out: Array<ArrayBuffer> = new Array<ArrayBuffer>(md5s.length);
  for (let i = 0; i < md5s.length; i++) {
    try {
      const file: fs.File = fs.openSync(paths[i], fs.OpenMode.READ_ONLY);
      try {
        const stat = fs.statSync(file.fd);
        if (stat.size > 0) {
          const buf: ArrayBuffer = new ArrayBuffer(stat.size);
          const read: number = fs.readSync(file.fd, buf);
          out[i] = read === stat.size ? buf : new ArrayBuffer(0);
        } else {
          out[i] = new ArrayBuffer(0);
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      out[i] = new ArrayBuffer(0);
    }
  }
  return out;
}

/**
 * 桥接对象：经 Web 组件 javaScriptProxy 以 window.turbowarpNative 注入。
 * 方法面 = plan.md Contracts & Interfaces + T005 定稿修正（见 shim-interface-notes.md）：
 *   openProject / saveProject / getSetting / setSetting / saveRestorePoint /
 *   getRestorePoints / loadRestorePoint / deleteRestorePoint / getPlatformInfo /
 *   setFullScreen / openNewWindow / onRestoreDecisionTimeout / openExternal
 * 全部方法同步（javaScriptProxy 同步调用），异步流程经 runJavaScript 回调 web 侧函数。
 * 注：桌面设置/隐私/About 由 shim 以 iframe 打开上游官方页面（不再经 native 面板）。
 */
export class EditorBridge {
  /** 文件关联打开 bridgeId 自增序号（防同毫秒冲突） */
  private static openSeq: number = 0;
  /** 分块大小（原始字节）：读写通道共用 */
  private static readonly CHUNK_SIZE: number = 16 * 1024 * 1024;

  /** 恢复点分块序号（进程级静态，防多窗口同毫秒冲突） */
  private static restoreTmpSeq: number = 0;

  private controller: webview.WebviewController | undefined = undefined;
  private context: common.UIAbilityContext | undefined = undefined;
  /** 每窗口实例的文件服务（context 归属本窗口，picker 对话框在正确窗口弹出） */
  private fileService: FileService = new FileService();
  private restoreService: RestorePointService = RestorePointService.getInstance();
  private settingsStore: SettingsStore = SettingsStore.getInstance();
  /** 启动恢复决策是否已超时（shim getInitialFile 120s 超时后通知；此时确认恢复不删除恢复点文件） */
  private restoreTimedOut: boolean = false;
  /** 保存全流程计时起点（saveChunkPrepare 时记录，saveChunkEnd 落盘） */
  private saveT0: number = 0;
  /** 原生解压打开：当前项目解压目录（asset 按需读取）与临时 zip（下次打开时清理） */
  private projectAssetDir: string | undefined = undefined;
  private projectZipPath: string | undefined = undefined;
  /** asset 加载统计（打开后 10s 落盘，评估 asset 阶段瓶颈） */
  private assetHits: number = 0;
  private assetMs: number = 0;
  private assetMiss: number = 0;
  private assetDumpTimer: number = -1;
  /** asset 预读缓存（taskpool 并行读入内存；换项目时清空） */
  private assetCache: Map<string, ArrayBuffer> = new Map<string, ArrayBuffer>();
  private prefetchGen: number = 0;

  /** 打开成功后调度 asset 统计落盘（10s 后；asset 加载集中在这段时间）。
   *  同时清空预读缓存：asset 请求高峰已过，释放 ~100MB native 内存副本
   *  （renderer Storage 已持有同一份数据；后续延迟请求走磁盘读兜底） */
  private scheduleAssetPerfDump(): void {
    if (this.assetDumpTimer >= 0) {
      clearTimeout(this.assetDumpTimer);
    }
    this.assetHits = 0;
    this.assetMs = 0;
    this.assetMiss = 0;
    this.assetDumpTimer = setTimeout(() => {
      this.appendPerfLog('asset stats hits=' + this.assetHits + ' ms=' + this.assetMs +
        ' avgMs=' + (this.assetHits > 0 ? Math.round(this.assetMs / this.assetHits * 10) / 10 : 0) +
        ' miss=' + this.assetMiss + ' cached=' + this.assetCache.size);
      // 释放预读缓存（内存优化：避免同一份数据的 native 副本常驻）
      this.assetCache.clear();
      this.assetDumpTimer = -1;
    }, 10000);
  }

  /** 后台并行预读 asset 文件到内存缓存（多核利用：串行 924 次磁盘 IO → 并行一次读完）。
   *  分片提交 taskpool 任务；任务完成时校验代数（换项目则丢弃结果） */
  private startAssetPrefetch(dir: string): void {
    const gen: number = ++this.prefetchGen;
    this.assetCache.clear();
    try {
      const names: string[] = fs.listFileSync(dir);
      const md5s: string[] = [];
      const paths: string[] = [];
      for (let i = 0; i < names.length; i++) {
        const dot: number = names[i].indexOf('.');
        if (dot === 32) {
          md5s.push(names[i].substring(0, 32));
          paths.push(dir + '/' + names[i]);
        }
      }
      // 分片提交（每片 120 个文件 → 6-8 个并行任务）
      const CHUNK: number = 120;
      for (let i = 0; i < md5s.length; i += CHUNK) {
        const chunkMd5s: string[] = md5s.slice(i, i + CHUNK);
        const chunkPaths: string[] = paths.slice(i, i + CHUNK);
        const g: number = gen;
        taskpool.execute(readAssetFiles, chunkMd5s, chunkPaths).then((res: Object) => {
          if (g !== this.prefetchGen) {
            return; // 已切换项目：丢弃
          }
          const datas: Array<ArrayBuffer> = res as Array<ArrayBuffer>;
          for (let j = 0; j < datas.length; j++) {
            if (datas[j].byteLength > 0) {
              this.assetCache.set(chunkMd5s[j], datas[j]);
            }
          }
        }).catch((err: Error) => {
          hilog.warn(DOMAIN, TAG, 'asset prefetch task failed: %{public}s', err.message);
        });
      }
      hilog.info(DOMAIN, TAG, 'asset prefetch started: %{public}d files', md5s.length);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'startAssetPrefetch failed: %{public}s', JSON.stringify(err));
    }
  }
  /** 应用版本（init 时异步缓存自 bundleManager；兜底 '1.0.0'） */
  private appVersion: string = '1.0.0';

  /** 分块保存状态（写通道：沙箱临时文件 → 落定到目标） */
  private chunkedSaves: Map<string, ChunkedSave> = new Map<string, ChunkedSave>();
  /** 分块读取状态（读通道：按需偏移读，不预载全量） */
  private chunkSources: Map<string, ChunkSource> = new Map<string, ChunkSource>();
  /** 分块读取 fileId → 恢复点 id（chunkApplied 时删除恢复点文件） */
  private chunkRestoreMap: Map<string, string> = new Map<string, string>();

  /** 由页面装配时注入 WebviewController */
  attachController(controller: webview.WebviewController): void {
    this.controller = controller;
  }

  /** 追加一行到 <filesDir>/perf.log（保存流程耗时诊断，hdc 可拉取） */
  private appendPerfLog(line: string): void {
    try {
      const ctx: common.UIAbilityContext | undefined = this.context;
      if (ctx === undefined) {
        return;
      }
      const file: fs.File = fs.openSync(ctx.filesDir + '/perf.log',
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND);
      const text: string = '[' + new Date().toISOString() + '] ' + line + '\n';
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(text);
      fs.writeSync(file.fd, bytes.buffer);
      fs.closeSync(file);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'appendPerfLog failed: %{public}s', JSON.stringify(err));
    }
  }

  /** 由页面装配时注入 UIAbilityContext（全屏/新窗口/文件选择器等窗口能力需要） */
  init(context: common.UIAbilityContext): void {
    this.context = context;
    this.fileService.init(context);
    // 异步缓存真实应用版本（getPlatformInfo 为同步桥接，About 页打开时缓存必已就绪）
    try {
      bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
      ).then((bundleInfo: bundleManager.BundleInfo): void => {
        this.appVersion = bundleInfo.versionName;
      }).catch((err: BusinessError): void => {
        hilog.warn(DOMAIN, TAG, 'getBundleInfoForSelf failed: %{public}s', err.message);
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getBundleInfoForSelf threw: %{public}s', JSON.stringify(err));
    }
  }

  // ==================================================================
  // web → native（javaScriptProxy 方法，方法名须与 Index methodList 一致）
  // ==================================================================

  /** 触发原生文件选择器（.sb3/.sb2/.sb/.turbo），结果经 __twOnOpenProject 回调。
   *  优先原生解压（decompressFile → project.json 直推）；失败降级分块读取 */
  openProject(): void {
    this.fileService.selectProject().then((project: ProjectFile | undefined) => {
      if (project === undefined) {
        this.runJs('window.__twOnOpenProjectError && window.__twOnOpenProjectError("No file selected")');
        return;
      }
      // 桥接文件 id 由 native 生成并回传 web（shim 在保存时原样回传以实现覆盖保存）
      const fileId: string = 'open_' + Date.now() + '_' + (EditorBridge.openSeq++);
      this.fileService.registerOpenedUri(fileId, project.uri);
      this.tryOpenWithNativeZip(project.uri, project.name, fileId, '').then((ok: boolean) => {
        if (ok) {
          return;
        }
        // 降级：分块读取（旧通道）
        this.chunkSources.set(fileId, {
          kind: 'file',
          uri: project.uri,
          totalBytes: project.size
        });
        hilog.info(DOMAIN, TAG, 'project opened (chunked fallback): %{public}s size=%{public}d',
          project.name, project.size);
        const script: string = 'window.__twOnChunkBegin && window.__twOnChunkBegin(' +
          JSON.stringify(fileId) + ',' + JSON.stringify(project.name) + ',' +
          project.size + ')';
        this.runJs(script);
      });
    }).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'openProject failed: %{public}s', err.message);
      this.runJs('window.__twOnOpenProjectError && window.__twOnOpenProjectError(' +
        JSON.stringify(err.message) + ')');
    });
  }

  // ==================================================================
  // 分块读取通道（native → web）：openProject / 文件关联 / 恢复点恢复
  // ==================================================================

  /** 递归删除目录（fileIo rmdirSync 不支持 recursive） */
  private removeDirRecursive(path: string): void {
    try {
      const names: string[] = fs.listFileSync(path);
      for (let i = 0; i < names.length; i++) {
        const p: string = path + '/' + names[i];
        try {
          const stat = fs.statSync(p);
          if (stat.isDirectory()) {
            this.removeDirRecursive(p);
          } else {
            try {
              fs.unlinkSync(p);
            } catch (e) {
              // ignore
            }
          }
        } catch (e) {
          // ignore
        }
      }
      try {
        fs.rmdirSync(path);
      } catch (e) {
        // ignore
      }
    } catch (e) {
      // ignore（目录不存在等）
    }
  }

  /** 原生解压打开（快通道）：复制到沙箱 → decompressFile 全量解压 → project.json 直推 renderer。
   *  成功返回 true；失败（非 zip/损坏/异常）返回 false 由调用方降级。
   *  restoreId 非空：解压成功即删除恢复点文件（等价 chunkApplied 语义） */
  private async tryOpenWithNativeZip(uri: string, fileName: string, fileId: string,
    restoreId: string): Promise<boolean> {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      return false;
    }
    const t0: number = Date.now();
    const zipPath: string = ctx.cacheDir + '/.twproj_' + fileId + '.sb3';
    const destDir: string = ctx.cacheDir + '/.twproj_' + fileId + '_x';
    try {
      // 1. 尝试直接解压文档 uri（支持则省去复制 90MB）；失败（不支持 uri）→ 复制后解压
      this.removeDirRecursive(destDir);
      fs.mkdirSync(destDir);
      let copyMs: number = 0;
      try {
        await zlib.decompressFile(uri, destDir);
      } catch (uriErr) {
        // uri 直解失败：清空可能的部分解压残留，回退复制路径
        this.removeDirRecursive(destDir);
        fs.mkdirSync(destDir);
        const tCopy: number = Date.now();
        this.streamCopyTo(uri, zipPath);
        copyMs = Date.now() - tCopy;
        await zlib.decompressFile(zipPath, destDir);
      }
      // 3. 读 project.json（sb3 必需；非 zip/损坏 → 降级）
      const pjPath: string = destDir + '/project.json';
      const pjStat: fs.Stat = await fs.stat(pjPath);
      if (pjStat.size <= 0 || pjStat.size > 64 * 1024 * 1024) {
        throw new Error('project.json invalid size');
      }
      const pjBuf: ArrayBuffer = new ArrayBuffer(pjStat.size);
      const pjFile: fs.File = await fs.open(pjPath, fs.OpenMode.READ_ONLY);
      let pjRead: number = 0;
      try {
        pjRead = await fs.read(pjFile.fd, pjBuf);
      } finally {
        await fs.close(pjFile);
      }
      if (pjRead !== pjStat.size) {
        throw new Error('project.json short read');
      }
      const pjText: string = TextUtils.bytesToString(new Uint8Array(pjBuf));
      // 4. 清理上一次项目（asset 目录/临时 zip），注册新项目资源
      this.cleanupPrevProject();
      this.projectAssetDir = destDir;
      this.projectZipPath = zipPath;
      if (restoreId !== '') {
        try {
          RestorePointService.getInstance().deleteRestorePoint(restoreId);
          hilog.info(DOMAIN, TAG, 'restore point consumed (native zip): %{public}s', restoreId);
        } catch (e) {
          // ignore
        }
      }
      hilog.info(DOMAIN, TAG, 'native zip open ok: %{public}s zipMs=%{public}d', fileName, Date.now() - t0);
      // 落盘：解压耗时 + 解压目录条目结构（诊断 asset 匹配问题）
      let dirCount: number = 0;
      let dirSample: string = '';
      try {
        const names: string[] = fs.listFileSync(destDir);
        dirCount = names.length;
        for (let i = 0; i < names.length && i < 3; i++) {
          dirSample += names[i] + ';';
        }
      } catch (e) {
        // ignore
      }
      this.appendPerfLog('native zip open ok file=' + fileName + ' zipMs=' + (Date.now() - t0) +
        ' copyMs=' + copyMs + ' entries=' + dirCount + ' sample=' + dirSample);
      const script: string = 'window.__twOnOpenProjectNative && window.__twOnOpenProjectNative(' +
        JSON.stringify(pjText) + ',' + JSON.stringify(fileName) + ',' + JSON.stringify(fileId) + ')';
      this.runJs(script);
      // asset 预读缓存（后台并行，多核利用）+ 加载统计
      this.startAssetPrefetch(destDir);
      this.scheduleAssetPerfDump();
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'native zip open failed (fallback chunk): %{public}s',
        err instanceof Error ? err.message : JSON.stringify(err));
      this.appendPerfLog('native zip open FAILED file=' + fileName + ' zipMs=' + (Date.now() - t0) +
        ' err=' + (err instanceof Error ? err.message : JSON.stringify(err)));
      // 清理失败残留
      try {
        fs.unlinkSync(zipPath);
      } catch (e) {
        // ignore
      }
      try {
        this.removeDirRecursive(destDir);
      } catch (e) {
        // ignore
      }
      return false;
    }
  }

  /** 清理上一次项目的解压目录与临时 zip（新项目注册前调用） */
  private cleanupPrevProject(): void {
    const dir: string | undefined = this.projectAssetDir;
    const zip: string | undefined = this.projectZipPath;
    this.projectAssetDir = undefined;
    this.projectZipPath = undefined;
    // 预读缓存失效（代数递增使未完成任务丢弃结果）
    this.prefetchGen++;
    this.assetCache.clear();
    try {
      if (dir !== undefined) {
        this.removeDirRecursive(dir);
      }
    } catch (e) {
      // ignore
    }
    try {
      if (zip !== undefined) {
        fs.unlinkSync(zip);
      }
    } catch (e) {
      // ignore
    }
  }

  /** 按 md5 读取 asset（拦截器 assets 域优先查询）：先命中预读内存缓存，未命中磁盘读兜底 */
  getProjectAsset(md5: string): ArrayBuffer | undefined {
    const t0: number = Date.now();
    // 1. 预读内存缓存命中（~0.1ms）
    const cached: ArrayBuffer | undefined = this.assetCache.get(md5);
    if (cached !== undefined) {
      this.assetHits++;
      this.assetMs += Date.now() - t0;
      return cached;
    }
    // 2. 磁盘读兜底（预读未完成/预读失败）
    const dir: string | undefined = this.projectAssetDir;
    if (dir === undefined || md5 === '' || md5.length !== 32) {
      return undefined;
    }
    try {
      const names: string[] = fs.listFileSync(dir);
      for (let i = 0; i < names.length; i++) {
        if (names[i].startsWith(md5 + '.')) {
          const path: string = dir + '/' + names[i];
          const stat = fs.statSync(path);
          const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
          const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
          try {
            const read: number = fs.readSync(file.fd, buffer);
            if (read !== stat.size) {
              return undefined;
            }
          } finally {
            fs.closeSync(file);
          }
          this.assetHits++;
          this.assetMs += Date.now() - t0;
          return buffer;
        }
      }
      this.assetMiss++;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getProjectAsset(%{public}s) failed: %{public}s', md5, JSON.stringify(err));
      this.assetMiss++;
    }
    return undefined;
  }

  /** 文件关联/恢复点恢复：优先原生解压（decompressFile → project.json 直推）；
   *  失败降级分块读取（__twOnChunkBegin）。
   *  restoreId 非空（恢复点恢复）：原生解压成功即删除恢复点文件（等价 chunkApplied 语义）。
   *  restoreId 为空（文件关联打开）：注册 openedUris（Ctrl+S 直接覆盖原文件，免弹框）。
   *  @returns Promise<boolean>：runJavaScript 成功执行（原生/分块流程已启动）为 true */
  async pushRestoreDataUri(fileName: string, uri: string, totalBytes: number, restoreId: string): Promise<boolean> {
    if (uri === '' || totalBytes <= 0) {
      this.runJs('window.__twOnNoRestore && window.__twOnNoRestore()');
      return false;
    }
    const fileId: string = 'chunk_' + Date.now() + '_' + (EditorBridge.openSeq++);
    if (restoreId !== '') {
      this.chunkRestoreMap.set(fileId, restoreId);
    } else {
      // 文件关联打开：Ctrl+S 覆盖原文件（与打开项目的 smart-save 语义一致）
      this.fileService.registerOpenedUri(fileId, uri);
    }
    // 原生解压优先（快通道）
    const ok: boolean = await this.tryOpenWithNativeZip(uri, fileName, fileId, restoreId);
    if (ok) {
      return true;
    }
    // 降级：分块读取
    this.chunkSources.set(fileId, { kind: 'file', uri: uri, totalBytes: totalBytes });
    hilog.info(DOMAIN, TAG, 'chunked restore data (fallback): %{public}s size=%{public}d', fileName, totalBytes);
    const script: string = 'window.__twOnChunkBegin && window.__twOnChunkBegin(' +
      JSON.stringify(fileId) + ',' + JSON.stringify(fileName) + ',' + totalBytes + ')';
    return this.runJsResult(script);
  }

  /** shim 分块拉取完成确认（恢复点恢复场景）：删除对应恢复点文件 */
  chunkApplied(fileId: string): void {
    const rid: string | undefined = this.chunkRestoreMap.get(fileId);
    this.chunkRestoreMap.delete(fileId);
    if (rid !== undefined && rid !== '') {
      try {
        RestorePointService.getInstance().deleteRestorePoint(rid);
        hilog.info(DOMAIN, TAG, 'restore point consumed (chunk applied): %{public}s', rid);
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'delete restore point failed: %{public}s', JSON.stringify(err));
      }
    }
  }

  /** 同步拉取第 idx 块 base64（越界返回 '' 并清理状态）。
   *  注：javaScriptProxy 仅支持字符串返回（ArrayBuffer 会被序列化为空对象），
   *  大数据传递带宽 ~27MB/s（实测），大文件打开已规划 WebSchemeHandler fetch 通道替代 */
  takeChunk(fileId: string, idx: number): string {
    const src: ChunkSource | undefined = this.chunkSources.get(fileId);
    if (src === undefined || idx < 0) {
      return '';
    }
    const start: number = idx * EditorBridge.CHUNK_SIZE;
    if (start >= src.totalBytes) {
      this.chunkSources.delete(fileId);
      this.chunkRestoreMap.delete(fileId);
      return '';
    }
    const length: number = Math.min(EditorBridge.CHUNK_SIZE, src.totalBytes - start);
    try {
      const file: fs.File = fs.openSync(src.uri, fs.OpenMode.READ_ONLY);
      try {
        const buffer: ArrayBuffer = new ArrayBuffer(length);
        const view: Uint8Array = new Uint8Array(buffer);
        let offset: number = 0;
        let first: boolean = true;
        // 首读直接写入 ArrayBuffer（零拷贝）；短读才 tmp+拷贝（readSync 运行时仅接受 ArrayBuffer）
        while (offset < length) {
          fs.lseek(file.fd, start + offset);
          if (first) {
            const readLen: number = fs.readSync(file.fd, buffer);
            if (readLen <= 0) {
              break;
            }
            if (readLen >= length) {
              offset = length;
              break;
            }
            offset = readLen;
            first = false;
          } else {
            const tmp: ArrayBuffer = new ArrayBuffer(length - offset);
            const readLen: number = fs.readSync(file.fd, tmp);
            if (readLen <= 0) {
              break;
            }
            view.set(new Uint8Array(tmp).subarray(0, readLen), offset);
            offset += readLen;
          }
        }
        if (offset < length) {
          // 短读：视为失败，清理状态
          this.chunkSources.delete(fileId);
          this.chunkRestoreMap.delete(fileId);
          return '';
        }
        const helper: util.Base64Helper = new util.Base64Helper();
        const result: string = helper.encodeToStringSync(view);
        // 最后一块读取完成：清理状态（shim 完成后不再拉取）
        if (start + length >= src.totalBytes) {
          this.chunkSources.delete(fileId);
        }
        return result;
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'takeChunk(%{public}s,%{public}d) failed: %{public}s',
        fileId, idx, JSON.stringify(err));
      this.chunkSources.delete(fileId);
      this.chunkRestoreMap.delete(fileId);
      return '';
    }
  }

  // ==================================================================
  // 分块读取通道（native → web）：大文件打开/恢复点（WebSchemeHandler 直读 + takeChunk 降级）
  // ==================================================================

  /** WebSchemeHandler 上传通道：POST body 追加写入临时文件（同 saveChunkAppend 语义，绕开 base64 桥接瓶颈） */
  appendChunkFromScheme(id: string, data: ArrayBuffer): boolean {
    const st: ChunkedSave | undefined = this.chunkedSaves.get(id);
    if (st === undefined || data.byteLength === 0) {
      return false;
    }
    try {
      // 无 offset 顺序写（从当前文件指针追加）；WriteOptions.offset 为文件偏移语义不可用。
      // 首写直接传 data（零 slice 拷贝），短写续写才 slice（罕见；与 readRange 模式对称）
      let offset: number = 0;
      let first: boolean = true;
      while (offset < data.byteLength) {
        const w: number = fs.writeSync(st.fd, first ? data : data.slice(offset));
        if (w <= 0) {
          return false;
        }
        offset += w;
        first = false;
      }
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'appendChunkFromScheme(%{public}s) failed: %{public}s', id, JSON.stringify(err));
      return false;
    }
  }

  /** 查看分块源信息（拦截器判断全量读取大小用）；不清理状态 */
  peekChunkSource(fileId: string): ChunkSource | undefined {
    return this.chunkSources.get(fileId);
  }
  /** onInterceptRequest 直读：按偏移读一段并返回；最后一段读完清理状态。
   *  返回 undefined 表示 fileId 不存在或读取失败（拦截器应 404）。
   *  实现：首读直接写入目标 ArrayBuffer（零拷贝；readSync 运行时仅接受 ArrayBuffer，
   *  不接受 Uint8Array 视图——此前传 view.subarray 导致运行异常）；短读才走 tmp+拷贝（罕见） */
  readRange(fileId: string, start: number, length: number): ArrayBuffer | undefined {
    const src: ChunkSource | undefined = this.chunkSources.get(fileId);
    if (src === undefined || start < 0 || length <= 0) {
      return undefined;
    }
    try {
      const file: fs.File = fs.openSync(src.uri, fs.OpenMode.READ_ONLY);
      try {
        const buffer: ArrayBuffer = new ArrayBuffer(length);
        const view: Uint8Array = new Uint8Array(buffer);
        let offset: number = 0;
        let first: boolean = true;
        while (offset < length) {
          fs.lseek(file.fd, start + offset);
          if (first) {
            const readLen: number = fs.readSync(file.fd, buffer);
            if (readLen <= 0) {
              break;
            }
            if (readLen >= length) {
              offset = length;
              break;
            }
            offset = readLen;
            first = false;
          } else {
            const tmp: ArrayBuffer = new ArrayBuffer(length - offset);
            const readLen: number = fs.readSync(file.fd, tmp);
            if (readLen <= 0) {
              break;
            }
            view.set(new Uint8Array(tmp).subarray(0, readLen), offset);
            offset += readLen;
          }
        }
        if (offset < length) {
          hilog.error(DOMAIN, TAG, 'readRange short read: %{public}d/%{public}d', offset, length);
          return undefined;
        }
        // 最后一段读取完成：清理状态
        if (start + length >= src.totalBytes) {
          this.chunkSources.delete(fileId);
          this.chunkRestoreMap.delete(fileId);
        }
        return buffer;
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'readRange(%{public}s) failed: %{public}s', fileId, JSON.stringify(err));
      return undefined;
    }
  }

  // ==================================================================
  // 分块写入通道（web → native）：保存 / 导出 / 恢复点（先临时文件后落定）
  // ==================================================================

  /** 开始分块保存：确定目标（覆盖已注册 uri 或弹框选路径）并打开沙箱临时文件。
   *  完成/失败经 __twOnSaveChunkReady / __twOnSaveChunkFailed 回调 */
  saveChunkPrepare(id: string, suggestedName: string): void {
    if (typeof id !== 'string' || id.length === 0) {
      return;
    }
    this.saveT0 = Date.now();
    const uri: string | undefined = this.fileService.getUriByBridgeId(id);
    if (uri !== undefined) {
      if (this.openChunkTarget(id, uri)) {
        this.runJs('window.__twOnSaveChunkReady && window.__twOnSaveChunkReady(' + JSON.stringify(id) + ')');
      } else {
        this.runJs('window.__twOnSaveChunkFailed && window.__twOnSaveChunkFailed(' +
          JSON.stringify(id) + ',' + JSON.stringify('Open failed') + ')');
      }
      return;
    }
    // 新文件：弹框选路径（异步）
    this.fileService.pickSaveUri(suggestedName).then((sr: SaveResult) => {
      if (sr.outcome === SaveOutcome.OK && sr.uri !== '') {
        this.fileService.registerOpenedUri(id, sr.uri);
        if (this.openChunkTarget(id, sr.uri)) {
          this.runJs('window.__twOnSaveChunkReady && window.__twOnSaveChunkReady(' + JSON.stringify(id) + ')');
        } else {
          this.runJs('window.__twOnSaveChunkFailed && window.__twOnSaveChunkFailed(' +
            JSON.stringify(id) + ',' + JSON.stringify('Open failed') + ')');
        }
      } else {
        // 用户取消/失败：取消保存
        this.runJs('window.__twOnSaveChunkFailed && window.__twOnSaveChunkFailed(' +
          JSON.stringify(id) + ',' + JSON.stringify('Save cancelled') + ')');
      }
    }).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'saveChunkPrepare pick failed: %{public}s', err.message);
      this.runJs('window.__twOnSaveChunkFailed && window.__twOnSaveChunkFailed(' +
        JSON.stringify(id) + ',' + JSON.stringify('Save failed') + ')');
    });
  }

  /** 追加一块数据到临时文件；失败返回 false（调用方中止并报错）。
   *  无 offset 顺序写（从当前文件指针追加）：WriteOptions.offset 为「文件指针+offset」文件偏移语义，
   *  不能用于 buffer 内定位（短写会跳位产生数据空洞） */
  saveChunkAppend(id: string, b64Chunk: string): boolean {
    const st: ChunkedSave | undefined = this.chunkedSaves.get(id);
    if (st === undefined || b64Chunk === '') {
      return false;
    }
    try {
      const helper: util.Base64Helper = new util.Base64Helper();
      const bytes: Uint8Array = helper.decodeSync(b64Chunk);
      const buffer: ArrayBuffer = new ArrayBuffer(bytes.length);
      new Uint8Array(buffer).set(bytes);
      let offset: number = 0;
      while (offset < buffer.byteLength) {
        const chunk: ArrayBuffer = buffer.slice(offset);
        const written: number = fs.writeSync(st.fd, chunk);
        if (written <= 0) {
          return false;
        }
        offset += written;
      }
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'saveChunkAppend(%{public}s) failed: %{public}s', id, JSON.stringify(err));
      return false;
    }
  }

  /** 完成分块保存：临时文件落定到目标 uri，结果经 __twOnSaveProject 回调 */
  saveChunkEnd(id: string): void {
    const st: ChunkedSave | undefined = this.chunkedSaves.get(id);
    this.chunkedSaves.delete(id);
    if (st === undefined) {
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(SaveOutcome.ERROR) + ',' + JSON.stringify('Save target unavailable') + ',' +
        JSON.stringify(id) + ')');
      return;
    }
    const tEnd0: number = Date.now();
    try {
      fs.closeSync(st.fd);
      // 流式落定到目标 uri（openSync 支持 uri；copyFileSync 对文档 uri 目标不可靠）
      this.streamCopyTo(st.tmpPath, st.uri);
      const copyMs: number = Date.now() - tEnd0;
      try {
        fs.unlinkSync(st.tmpPath);
      } catch (e) {
        // ignore（临时文件残留无害，cacheDir 可清）
      }
      this.appendPerfLog('save end id=' + id + ' endMs=' + copyMs + ' totalMs=' +
        (Date.now() - this.saveT0) + ' bytes=' + st.uri);
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(SaveOutcome.OK) + ',' + JSON.stringify('') + ',' + JSON.stringify(id) + ')');
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'saveChunkEnd(%{public}s) failed: %{public}s', id, JSON.stringify(err));
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(SaveOutcome.ERROR) + ',' + JSON.stringify('Write failed') + ',' +
        JSON.stringify(id) + ')');
    }
  }

  /** 中止分块保存：丢弃临时文件，结果经 __twOnSaveProject(cancel) 回调 */
  saveChunkAbort(id: string): void {
    const st: ChunkedSave | undefined = this.chunkedSaves.get(id);
    this.chunkedSaves.delete(id);
    if (st !== undefined) {
      try {
        fs.closeSync(st.fd);
      } catch (e) {
        // ignore
      }
      try {
        fs.unlinkSync(st.tmpPath);
      } catch (e) {
        // ignore
      }
    }
    this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
      JSON.stringify(SaveOutcome.CANCEL) + ',' + JSON.stringify('') + ',' + JSON.stringify(id) + ')');
  }

  /** 流式复制 srcPath → dstTarget（dst 为沙箱路径或文档 uri，openSync 均支持）。
   *  1MB 分块读写，写侧 lseek 绝对定位 + 无 offset（WriteOptions.offset 为文件偏移语义不可用）；
   *  失败抛异常（由调用方捕获）；dst 以 TRUNC 打开（覆盖） */
  private streamCopyTo(srcPath: string, dstTarget: string): void {
    const src: fs.File = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
    let dst: fs.File | undefined = undefined;
    try {
      dst = fs.openSync(dstTarget, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      const BUF: number = 1024 * 1024;
      let dstOffset: number = 0;
      while (true) {
        const buf: ArrayBuffer = new ArrayBuffer(BUF);
        const r: number = fs.readSync(src.fd, buf);
        if (r <= 0) {
          break;
        }
        const data: ArrayBuffer = buf.slice(0, r);
        let woff: number = 0;
        while (woff < data.byteLength) {
          fs.lseek(dst.fd, dstOffset + woff);
          const w: number = fs.writeSync(dst.fd, data.slice(woff));
          if (w <= 0) {
            throw new Error('streamCopyTo short write');
          }
          woff += w;
        }
        dstOffset += data.byteLength;
      }
    } finally {
      try {
        fs.closeSync(src);
      } catch (e) {
        // ignore
      }
      if (dst !== undefined) {
        try {
          fs.closeSync(dst);
        } catch (e) {
          // ignore
        }
      }
    }
  }

  /** 打开临时文件作为分块写入目标（先临时后落定，避免中途失败破坏原文件） */
  private openChunkTarget(id: string, targetUri: string): boolean {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      return false;
    }
    try {
      const tmpPath: string = ctx.cacheDir + '/.twsave_' + id + '.tmp';
      const file: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      const st: ChunkedSave = new ChunkedSave();
      st.fd = file.fd;
      st.uri = targetUri;
      st.tmpPath = tmpPath;
      this.chunkedSaves.set(id, st);
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'openChunkTarget(%{public}s) failed: %{public}s', id, JSON.stringify(err));
      return false;
    }
  }

  /** 开始分块恢复点快照：写沙箱临时文件，返回 id（失败返回 ''） */
  restoreChunkBegin(): string {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      return '';
    }
    const id: string = 'rst_' + Date.now() + '_' + (EditorBridge.restoreTmpSeq++);
    const tmpPath: string = ctx.cacheDir + '/.twrestore_' + id + '.tmp';
    try {
      const file: fs.File = fs.openSync(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      const st: ChunkedSave = new ChunkedSave();
      st.fd = file.fd;
      st.uri = '';
      st.tmpPath = tmpPath;
      this.chunkedSaves.set(id, st);
      return id;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'restoreChunkBegin failed: %{public}s', JSON.stringify(err));
      return '';
    }
  }

  /** 恢复点分块追加（同 saveChunkAppend） */
  restoreChunkAppend(id: string, b64Chunk: string): boolean {
    return this.saveChunkAppend(id, b64Chunk);
  }

  /** 完成恢复点：临时文件落定到 restore 目录并清理（prune 保留数） */
  restoreChunkEnd(id: string): void {
    const st: ChunkedSave | undefined = this.chunkedSaves.get(id);
    this.chunkedSaves.delete(id);
    if (st === undefined) {
      return;
    }
    try {
      fs.closeSync(st.fd);
      const store: RestorePointStore = RestorePointStore.getInstance();
      const name: string = Constants.RESTORE_FILE_PREFIX + Date.now() + '_' +
        (EditorBridge.restoreTmpSeq++) + Constants.RESTORE_FILE_SUFFIX;
      // 流式落定（统一模式，避免 copyFileSync 大文件/兼容性问题）
      this.streamCopyTo(st.tmpPath, store.getDirPath() + '/' + name);
      try {
        fs.unlinkSync(st.tmpPath);
      } catch (e) {
        // ignore
      }
      // 按设置清理旧恢复点
      const keep: number = this.settingsStore.getNumber(
        DesktopSettings.KEY_RESTORE_KEEP_COUNT,
        DesktopSettings.DEFAULT_RESTORE_KEEP_COUNT);
      store.prune(keep);
      hilog.info(DOMAIN, TAG, 'restore point chunked saved: %{public}s keep=%{public}d', name, keep);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'restoreChunkEnd failed: %{public}s', JSON.stringify(err));
    }
  }

  /** 中止恢复点分块：丢弃临时文件 */
  restoreChunkAbort(id: string): void {
    const st: ChunkedSave | undefined = this.chunkedSaves.get(id);
    this.chunkedSaves.delete(id);
    if (st !== undefined) {
      try {
        fs.closeSync(st.fd);
      } catch (e) {
        // ignore
      }
      try {
        fs.unlinkSync(st.tmpPath);
      } catch (e) {
        // ignore
      }
    }
  }

  /**
   * 保存项目：base64 + 建议文件名 + 桥接文件 id。
   * id 命中已打开/已保存过的文件时直接覆盖保存（免弹窗）；否则弹原生保存对话框，
   * 成功后按 id 注册 URI（smart-save 复用同一 id 即可静默覆盖）。
   * 结果经 __twOnSaveProject(result, message, id) 回调（带 id 供 shim 多槽分发）。
   */
  saveProject(base64: string, suggestedName: string, id: string): void {
    if (base64.length > Constants.MAX_BRIDGE_BASE64_LENGTH) {
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(SaveOutcome.ERROR) + ',' + JSON.stringify('Data too large') + ',' +
        JSON.stringify(id) + ')');
      return;
    }
    const uri: string | undefined = this.fileService.getUriByBridgeId(id);
    if (uri !== undefined) {
      // 覆盖保存到已打开/已保存过的文件
      const ok: boolean = this.fileService.overwrite(uri, base64);
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(ok ? SaveOutcome.OK : SaveOutcome.ERROR) + ',' +
        JSON.stringify(ok ? '' : 'Overwrite failed') + ',' + JSON.stringify(id) + ')');
      return;
    }
    this.fileService.saveProject(base64, suggestedName).then((sr: SaveResult) => {
      if (sr.outcome === SaveOutcome.OK && id !== '') {
        // 首次保存后注册 URI：后续 Ctrl+S（同 id 写流）免弹窗静默覆盖
        this.fileService.registerOpenedUri(id, sr.uri);
      }
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(sr.outcome) + ',' + JSON.stringify('') + ',' + JSON.stringify(id) + ')');
    }).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'saveProject failed: %{public}s', err.message);
      this.runJs('window.__twOnSaveProject && window.__twOnSaveProject(' +
        JSON.stringify(SaveOutcome.ERROR) + ',' + JSON.stringify('Save failed') + ',' +
        JSON.stringify(id) + ')');
    });
  }

  /**
   * 保存路径选择（showSaveFilePicker 阶段弹原生对话框，与上游一致：取消发生在保存流程开始前）。
   * 选中后按 callbackId 注册 uri（写流 finish 时直接覆盖写、免弹框），结果经
   * __twOnSavePathPicked / __twOnSavePathCancelled 回调。
   */
  selectSavePath(suggestedName: string, callbackId: string): void {
    if (typeof callbackId !== 'string' || callbackId.length === 0) {
      return;
    }
    this.fileService.pickSaveUri(suggestedName).then((sr: SaveResult) => {
      if (sr.outcome === SaveOutcome.OK && sr.uri !== '') {
        this.fileService.registerOpenedUri(callbackId, sr.uri);
        this.runJs('window.__twOnSavePathPicked && window.__twOnSavePathPicked(' +
          JSON.stringify(callbackId) + ',' +
          JSON.stringify(FileService.displayNameFromUri(sr.uri)) + ')');
      } else {
        this.runJs('window.__twOnSavePathCancelled && window.__twOnSavePathCancelled(' +
          JSON.stringify(callbackId) + ')');
      }
    }).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'selectSavePath failed: %{public}s', err.message);
      this.runJs('window.__twOnSavePathCancelled && window.__twOnSavePathCancelled(' +
        JSON.stringify(callbackId) + ')');
    });
  }

  /** 读偏好（返回 JSON 编码字符串，shim 侧 JSON.parse）。
   *  已知键返回对应类型默认值；未知键（desktop_* 等）直接返回存储的原始 JSON 字符串
   *  （shim persistSetting 写入时已 JSON.stringify，此处不得二次编码，否则双重编码损坏） */
  getSetting(key: string): string {
    if (key === DesktopSettings.KEY_AUTOSAVE_ENABLED) {
      return JSON.stringify(this.settingsStore.getBoolean(key, DesktopSettings.DEFAULT_AUTOSAVE_ENABLED));
    }
    if (key === DesktopSettings.KEY_RESTORE_INTERVAL_SEC) {
      return JSON.stringify(this.settingsStore.getNumber(key, DesktopSettings.DEFAULT_RESTORE_INTERVAL_SEC));
    }
    if (key === DesktopSettings.KEY_RESTORE_KEEP_COUNT) {
      return JSON.stringify(this.settingsStore.getNumber(key, DesktopSettings.DEFAULT_RESTORE_KEEP_COUNT));
    }
    if (key === DesktopSettings.KEY_LAST_SAVE_DIR) {
      return JSON.stringify(this.settingsStore.getString(key, DesktopSettings.DEFAULT_LAST_SAVE_DIR));
    }
    // 未知键（desktop_*）：存储值已是 JSON 字符串（shim 侧 JSON.stringify 写入），原样返回
    return this.settingsStore.getString(key, '');
  }

  /** 写偏好（值按 JSON 编码字符串传入）并落盘。
   *  数值键：空串忽略、非法忽略、范围 clamp（interval 1-3600s，keep 1-50 份） */
  setSetting(key: string, value: string): void {
    if (key === DesktopSettings.KEY_AUTOSAVE_ENABLED) {
      this.settingsStore.put(key, value === 'true');
      this.notifySettingsChanged();
      return;
    }
    if (key === DesktopSettings.KEY_RESTORE_INTERVAL_SEC ||
      key === DesktopSettings.KEY_RESTORE_KEEP_COUNT) {
      const trimmed: string = value.trim();
      if (trimmed === '') {
        return;
      }
      const num: number = Number(trimmed);
      if (isNaN(num) || !isFinite(num)) {
        return;
      }
      if (key === DesktopSettings.KEY_RESTORE_INTERVAL_SEC) {
        this.settingsStore.put(key, Math.max(1, Math.min(3600, Math.floor(num))));
      } else {
        this.settingsStore.put(key, Math.max(1, Math.min(50, Math.floor(num))));
      }
      this.notifySettingsChanged();
      return;
    }
    this.settingsStore.put(key, value);
    this.notifySettingsChanged();
  }

  /** 设置变更后通知 shim 立即重新读取（恢复点调度即时生效，不必等 30s 轮询） */
  private notifySettingsChanged(): void {
    this.runJs('window.__twSyncSettings && window.__twSyncSettings()');
  }

  /** web 定时推送恢复点快照（base64） */
  saveRestorePoint(dataBase64: string): void {
    if (dataBase64 === '' || dataBase64.length > Constants.MAX_BRIDGE_BASE64_LENGTH) {
      return;
    }
    this.restoreService.saveSnapshot(dataBase64);
  }

  /** 恢复点列表 JSON：[{id, timestamp, size}] */
  getRestorePoints(): string {
    const list = this.restoreService.getRestorePoints();
    const parts: string[] = [];
    for (let i = 0; i < list.length; i++) {
      parts.push('{"id":' + JSON.stringify(list[i].id) +
        ',"timestamp":' + list[i].timestamp +
        ',"size":' + list[i].size + '}');
    }
    return '[' + parts.join(',') + ']';
  }

  /** 读取指定恢复点（返回 base64；失败返回 ''） */
  loadRestorePoint(id: string): string {
    return this.restoreService.loadRestorePoint(id);
  }

  /** 删除指定恢复点 */
  deleteRestorePoint(id: string): void {
    this.restoreService.deleteRestorePoint(id);
  }

  /** 平台信息（含真实应用版本：bundleManager versionName，与 app.json5 versionName 联动） */
  getPlatformInfo(): string {
    const info: PlatformInfo = new PlatformInfo();
    info.version = this.appVersion;
    return JSON.stringify(info);
  }

  /** 用户数据目录（沙箱 filesDir；Desktop Settings「Open User Data」展示用，替代系统文件管理器） */
  getUserDataPath(): string {
    const ctx: common.UIAbilityContext | undefined = this.context;
    return ctx === undefined ? '' : ctx.filesDir;
  }

  /** 窗口全屏/最大化切换（编辑器全屏按钮 → Electron win.setFullScreen 等价）。
   *  Enhanced full screen addon 开启时：全屏按钮 → 鸿蒙窗口 maximize（默认 ENTER_IMMERSIVE）；
   *  退出 → recover() 还原到进入前的大小与位置。
   *  （addon 关闭时全屏为 scratch-gui 页面内舞台全屏，不触发本方法）
   *  使用 WindowProvider 按本窗口 context 获取句柄（多窗口下避免 getLastWindow 误操作其他窗口） */
  setFullScreen(full: boolean): void {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      hilog.warn(DOMAIN, TAG, 'setFullScreen: context not attached');
      return;
    }
    const win: window.Window | undefined = WindowProvider.getWindow(ctx);
    if (win === undefined) {
      hilog.warn(DOMAIN, TAG, 'setFullScreen: window not registered');
      return;
    }
    let action: Promise<void>;
    try {
      action = full ? win.maximize() : win.recover();
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'setFullScreen(%{public}s) threw: %{public}s',
        String(full), JSON.stringify(err));
      return;
    }
    action.catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'setFullScreen(%{public}s) failed: %{public}s',
        String(full), err.message);
    });
  }

  /** 新建窗口（File → New window → Electron 新 BrowserWindow 等价）。
   *  EntryAbility 配置 launchType: multiton，每次 startAbility 创建独立窗口实例。 */
  openNewWindow(): void {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      hilog.warn(DOMAIN, TAG, 'openNewWindow: context not attached');
      return;
    }
    const want: Want = {
      bundleName: ctx.abilityInfo.bundleName,
      abilityName: ctx.abilityInfo.name
    };
    ctx.startAbility(want).then(() => {
      hilog.info(DOMAIN, TAG, 'new window requested');
    }).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'openNewWindow failed: %{public}s', err.message);
    });
  }

  // ==================================================================
  // native → web（runJavaScript 回调）
  // ==================================================================

  /**
   * 启动恢复/文件打开：推送项目数据（base64 + 文件名）。
   * uri 非空（文件关联打开）时：native 预注册 id→uri（Ctrl+S 直接覆盖原文件、免弹框），
   * 并把 bridgeId 传给 shim（__twOnRestoreData 第三参）。
   * @returns Promise<boolean>：runJavaScript 成功执行（shim 已接收并缓存）为 true；
   *          空数据/控制器缺失/执行异常为 false（调用方据此决定是否删除恢复点文件）
   */
  pushRestoreData(base64: string, fileName: string, uri: string): Promise<boolean> {
    if (base64 === '') {
      return Promise.resolve(false);
    }
    let bridgeId: string = '';
    if (typeof uri === 'string' && uri.length > 0) {
      bridgeId = 'open_' + Date.now() + '_' + (EditorBridge.openSeq++);
      this.fileService.registerOpenedUri(bridgeId, uri);
    }
    const script: string = 'window.__twOnRestoreData && window.__twOnRestoreData(' +
      JSON.stringify(base64) + ',' + JSON.stringify(fileName) + ',' +
      JSON.stringify(bridgeId) + ')';
    return this.runJsResult(script);
  }

  /** 启动恢复：无恢复点 / 用户放弃 */
  pushNoRestore(): void {
    this.runJs('window.__twOnNoRestore && window.__twOnNoRestore()');
  }

  /** shim 启动恢复决策超时通知（getInitialFile 120s 兜底触发）：
   *  置标志后，用户若再确认恢复，恢复点文件保留（本次推送已不被 shim 接受，留待下次启动） */
  onRestoreDecisionTimeout(): void {
    this.restoreTimedOut = true;
    hilog.info(DOMAIN, TAG, 'restore decision timed out (keep restore point files)');
  }

  /** 重试/重新加载后复位超时标志（新页面有新的 120s 决策窗口） */
  resetRestoreTimedOut(): void {
    this.restoreTimedOut = false;
  }

  /** 用系统浏览器打开外部链接（startAbility viewData；仅 http/https）。
   *  应用内链接（privacy/about/desktop-settings 等页面与 onLoadIntercept 兜底）均走此通道 */
  openExternal(url: string): void {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      hilog.warn(DOMAIN, TAG, 'openExternal: context not attached');
      return;
    }
    if (typeof url !== 'string' ||
      (!url.startsWith('http://') && !url.startsWith('https://'))) {
      hilog.warn(DOMAIN, TAG, 'openExternal rejected: %{public}s', String(url).substring(0, 60));
      return;
    }
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url
    };
    ctx.startAbility(want).then(() => {
      hilog.info(DOMAIN, TAG, 'external opened: %{public}s', url.substring(0, 60));
    }).catch((err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'openExternal failed: %{public}s', err.message);
    });
  }

  /** 查询启动恢复决策是否已超时（供 EditorViewModel 决定是否删除恢复点） */
  isRestoreTimedOut(): boolean {
    return this.restoreTimedOut;
  }

  private runJs(script: string): void {
    const controller: webview.WebviewController | undefined = this.controller;
    if (controller === undefined) {
      hilog.warn(DOMAIN, TAG, 'controller not attached, skip: %{public}s', script.substring(0, 80));
      return;
    }
    try {
      controller.runJavaScript(script);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'runJavaScript failed: %{public}s', JSON.stringify(err));
    }
  }

  /** runJavaScript 并返回执行结果（成功 true / 失败 false） */
  private runJsResult(script: string): Promise<boolean> {
    const controller: webview.WebviewController | undefined = this.controller;
    if (controller === undefined) {
      hilog.warn(DOMAIN, TAG, 'controller not attached, skip: %{public}s', script.substring(0, 80));
      return Promise.resolve(false);
    }
    try {
      return controller.runJavaScript(script).then((): boolean => {
        return true;
      }).catch((): boolean => {
        hilog.error(DOMAIN, TAG, 'runJavaScript rejected: %{public}s', script.substring(0, 80));
        return false;
      });
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'runJavaScript threw: %{public}s', JSON.stringify(err));
      return Promise.resolve(false);
    }
  }
}
