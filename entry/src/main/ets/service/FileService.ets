/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Constants } from '../common/Constants';
import { DesktopSettings } from '../model/DesktopSettings';
import { ProjectFile, SaveOutcome, SaveResult } from '../model/BridgeProtocol';
import { SettingsStore } from '../data/SettingsStore';

const DOMAIN: number = 0x0003;
const TAG: string = 'FileService';

/**
 * 文件服务：DocumentViewPicker 打开/保存 + fileIo 读写 + base64 编解码。
 * 每窗口实例（非单例）：context 绑定所属窗口（picker 对话框归属正确窗口），
 * openedUris（覆盖保存映射）随窗口隔离。由 EditorBridge.init 注入 context。
 */
export class FileService {
  private context: common.UIAbilityContext | undefined = undefined;
  /** 桥接文件 id → 文档 URI（打开过的文件，供覆盖保存） */
  private openedUris: Map<string, string> = new Map<string, string>();
  /** 注册顺序（配合上限清理，防长会话无限增长） */
  private openedOrder: string[] = [];

  init(context: common.UIAbilityContext): void {
    this.context = context;
  }

  /** 注册已打开文件（EditorBridge 打开成功后调用）；超过上限（32）时淘汰最早注册项。
   *  同 id 重新注册时更新 uri（最新意图优先，防静默写错目标） */
  registerOpenedUri(bridgeId: string, uri: string): void {
    if (this.openedUris.has(bridgeId)) {
      this.openedUris.set(bridgeId, uri);
      return;
    }
    this.openedOrder.push(bridgeId);
    if (this.openedOrder.length > 32) {
      const old: string | undefined = this.openedOrder.shift();
      if (old !== undefined) {
        this.openedUris.delete(old);
      }
    }
    this.openedUris.set(bridgeId, uri);
  }

  /** 按桥接 id 查已打开文件 uri（覆盖保存用） */
  getUriByBridgeId(bridgeId: string): string | undefined {
    return this.openedUris.get(bridgeId);
  }

  /**
   * 打开项目（不预读内容）：原生选择器 → uri + 文件名 + 大小。
   * 大文件由分块通道（EditorBridge chunked 读）按需读取，避免全量进内存。
   * @returns 取消/失败返回 undefined
   */
  async selectProject(): Promise<ProjectFile | undefined> {
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      hilog.error(DOMAIN, TAG, 'context not initialized');
      return undefined;
    }
    let uris: Array<string> = [];
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.fileSuffixFilters = Constants.PROJECT_EXTENSIONS;
      options.maxSelectNumber = 1;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
      uris = await documentPicker.select(options);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'select cancelled/failed: %{public}s', e.message);
      return undefined;
    }
    if (uris.length === 0) {
      return undefined;
    }
    const uri: string = uris[0];
    const name: string = FileService.displayNameFromUri(uri);
    const size: number = FileService.fileSize(uri);
    if (size <= 0 || size > Constants.MAX_BRIDGE_BASE64_LENGTH) {
      hilog.error(DOMAIN, TAG, 'select rejected (size %{public}d): %{public}s', size, uri);
      return undefined;
    }
    const result: ProjectFile = new ProjectFile();
    result.uri = uri;
    result.name = name;
    result.size = size;
    return result;
  }

  /** 文件大小（字节）；失败返回 0 */
  static fileSize(uri: string): number {
    try {
      const file: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      try {
        const stat: fs.Stat = fs.statSync(file.fd);
        return stat.size;
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'fileSize failed: %{public}s', JSON.stringify(err));
      return 0;
    }
  }

  /**
   * 保存项目：原生保存对话框 → 写入解码后的文件。
   * @returns SaveResult（outcome: 'ok' | 'cancel' | 'error'；成功时含目标 uri，供后续覆盖保存注册）
   */
  async saveProject(dataBase64: string, suggestedName: string): Promise<SaveResult> {
    const result: SaveResult = new SaveResult();
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      return result;
    }
    let uris: Array<string> = [];
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      // 通用保存：保留建议文件名后缀（.sb3/.json 等），由 suffixChoicesFor 决定类型选项
      const safeName: string = FileService.sanitizeFileName(suggestedName, false);
      options.newFileNames = [safeName];
      options.fileSuffixChoices = FileService.suffixChoicesFor(safeName);
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
      uris = await documentPicker.save(options);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      // 13900042 = 用户取消（picker）；其他异常为真实失败（上报 error，避免伪装成取消导致"假保存成功"）
      hilog.warn(DOMAIN, TAG, 'save failed: %{public}s', e.message);
      result.outcome = (e.code === 13900042) ? SaveOutcome.CANCEL : SaveOutcome.ERROR;
      return result;
    }
    if (uris.length === 0) {
      result.outcome = SaveOutcome.CANCEL;
      return result;
    }
    const ok: boolean = FileService.writeBase64(uris[0], dataBase64);
    if (ok) {
      result.outcome = SaveOutcome.OK;
      result.uri = uris[0];
      SettingsStore.getInstance().put(DesktopSettings.KEY_LAST_SAVE_DIR, uris[0]);
      return result;
    }
    return result;
  }

  /** 仅选择保存路径（不写内容）：showSaveFilePicker 阶段弹框，与上游行为一致（取消在保存流程开始前）。
   *  @returns SaveResult（outcome=ok 时 uri 有效；cancel 表示用户取消） */
  async pickSaveUri(suggestedName: string): Promise<SaveResult> {
    const result: SaveResult = new SaveResult();
    const ctx: common.UIAbilityContext | undefined = this.context;
    if (ctx === undefined) {
      return result;
    }
    let uris: Array<string> = [];
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      const safeName: string = FileService.sanitizeFileName(suggestedName, false);
      options.newFileNames = [safeName];
      options.fileSuffixChoices = FileService.suffixChoicesFor(safeName);
      // 注：autoCreateEmptyFile 属性在 phone 设备不可用（lint），保持系统默认行为；
      // 空文件由后续 writeBase64 的 CREATE|TRUNC 覆写
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
      uris = await documentPicker.save(options);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(DOMAIN, TAG, 'pick save uri failed: %{public}s', e.message);
      result.outcome = (e.code === 13900042) ? SaveOutcome.CANCEL : SaveOutcome.ERROR;
      return result;
    }
    if (uris.length === 0) {
      result.outcome = SaveOutcome.CANCEL;
      return result;
    }
    result.outcome = SaveOutcome.OK;
    result.uri = uris[0];
    SettingsStore.getInstance().put(DesktopSettings.KEY_LAST_SAVE_DIR, uris[0]);
    return result;
  }

  /** 覆盖保存到已打开的文件（免弹窗） */
  overwrite(uri: string, dataBase64: string): boolean {
    return FileService.writeBase64(uri, dataBase64);
  }

  /** 按文件后缀返回保存对话框的类型选项（picker.fileSuffixChoices 格式） */
  static suffixChoicesFor(fileName: string): Array<string> {
    const lower: string = fileName.toLowerCase();
    if (lower.endsWith('.sb3')) {
      return ['Scratch 3 Project|.sb3', '.sb3'];
    }
    if (lower.endsWith('.sb2')) {
      return ['Scratch 2 Project|.sb2', '.sb2'];
    }
    if (lower.endsWith('.sprite3')) {
      return ['Sprite3|.sprite3', '.sprite3'];
    }
    if (lower.endsWith('.turbo')) {
      return ['TurboWarp Project|.turbo', '.turbo'];
    }
    if (lower.endsWith('.json')) {
      return ['JSON|.json', '.json'];
    }
    if (lower.endsWith('.txt')) {
      return ['Text|.txt', '.txt'];
    }
    if (lower.endsWith('.js')) {
      return ['JavaScript|.js', '.js'];
    }
    if (lower.endsWith('.css')) {
      return ['CSS|.css', '.css'];
    }
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      return ['HTML|.html', '.html'];
    }
    if (lower.endsWith('.svg')) {
      return ['SVG Image|.svg', '.svg'];
    }
    if (lower.endsWith('.png')) {
      return ['PNG Image|.png', '.png'];
    }
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
      return ['JPEG Image|.jpg', '.jpg'];
    }
    if (lower.endsWith('.gif')) {
      return ['GIF Image|.gif', '.gif'];
    }
    if (lower.endsWith('.wav')) {
      return ['WAV Audio|.wav', '.wav'];
    }
    if (lower.endsWith('.mp3')) {
      return ['MP3 Audio|.mp3', '.mp3'];
    }
    if (lower.endsWith('.ogg')) {
      return ['OGG Audio|.ogg', '.ogg'];
    }
    return ['All Files|.*', '.*'];
  }

  // ------------------------------------------------------------------

  /** 读取文档内容并 base64 编码；失败返回 ''。含大小上限（防超大文件 OOM） */
  static readBase64(uri: string): string {
    try {
      const file: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      try {
        const stat: fs.Stat = fs.statSync(file.fd);
        if (stat.size <= 0 || stat.size > Constants.MAX_BRIDGE_BASE64_LENGTH) {
          hilog.warn(DOMAIN, TAG, 'readBase64 rejected (size %{public}d)', stat.size);
          return '';
        }
        const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
        const bytes: Uint8Array = new Uint8Array(buffer);
        let offset: number = 0;
        let first: boolean = true;
        // 首读直接写入 ArrayBuffer（零拷贝）；短读才 tmp+拷贝（readSync 运行时仅接受 ArrayBuffer）
        while (offset < bytes.length) {
          fs.lseek(file.fd, offset);
          if (first) {
            const readLen: number = fs.readSync(file.fd, buffer);
            if (readLen <= 0) {
              break;
            }
            if (readLen >= bytes.length) {
              offset = bytes.length;
              break;
            }
            offset = readLen;
            first = false;
          } else {
            const tmp: ArrayBuffer = new ArrayBuffer(bytes.length - offset);
            const readLen: number = fs.readSync(file.fd, tmp);
            if (readLen <= 0) {
              break;
            }
            bytes.set(new Uint8Array(tmp).subarray(0, readLen), offset);
            offset += readLen;
          }
        }
        if (offset < bytes.length) {
          hilog.error(DOMAIN, TAG, 'readBase64 short read: %{public}d/%{public}d', offset, bytes.length);
          return '';
        }
        const helper: util.Base64Helper = new util.Base64Helper();
        return helper.encodeToStringSync(bytes);
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'readBase64 failed: %{public}s', JSON.stringify(err));
      return '';
    }
  }

  /** base64 解码后写入文档；循环写满，失败返回 false */
  static writeBase64(uri: string, dataBase64: string): boolean {
    try {
      const helper: util.Base64Helper = new util.Base64Helper();
      const bytes: Uint8Array = helper.decodeSync(dataBase64);
      const buffer: ArrayBuffer = new ArrayBuffer(bytes.length);
      new Uint8Array(buffer).set(bytes);
      const file: fs.File = fs.openSync(uri, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        let offset: number = 0;
        // 循环写：每次绝对定位（lseek）+ 切片 + 无 offset 写入。
        // WriteOptions.offset 语义为「文件指针 + offset」（文件偏移），不能用于 buffer 内定位
        while (offset < buffer.byteLength) {
          fs.lseek(file.fd, offset);
          const chunk: ArrayBuffer = buffer.slice(offset);
          const written: number = fs.writeSync(file.fd, chunk);
          if (written <= 0) {
            hilog.error(DOMAIN, TAG, 'writeBase64 short write: %{public}d/%{public}d',
              offset, buffer.byteLength);
            return false;
          }
          offset += written;
        }
        return true;
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'writeBase64 failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  /** 从文档 uri 提取显示名（最后一个路径段，URL 解码） */
  static displayNameFromUri(uri: string): string {
    const idx: number = uri.lastIndexOf('/');
    const raw: string = idx >= 0 ? uri.substring(idx + 1) : uri;
    try {
      return decodeURIComponent(raw);
    } catch (err) {
      return raw;
    }
  }

  /** 清理文件名中的非法字符（Windows 保留字符）。
   *  forceSb3Suffix=true 时强制 .sb3 后缀（项目保存语义）；false 时保留原后缀（通用文件保存）。
   *  同时处理：首尾空白、`.`/`..`/空名兜底、长度截断（255，先截基名再拼后缀避免切掉扩展名） */
  static sanitizeFileName(name: string, forceSb3Suffix: boolean): string {
    let result: string = name.trim();
    if (result === '' || result === '.' || result === '..') {
      result = forceSb3Suffix ? 'project.sb3' : 'file';
    }
    const illegal: string = '\\/:*?"<>|';
    for (let i = 0; i < illegal.length; i++) {
      result = result.split(illegal.charAt(i)).join('_');
    }
    const suffix: string = forceSb3Suffix && !result.toLowerCase().endsWith('.sb3') ? '.sb3' : '';
    if (result.length > 255 - suffix.length) {
      result = result.substring(0, 255 - suffix.length);
    }
    result = result + suffix;
    if (result === '') {
      result = forceSb3Suffix ? 'project.sb3' : 'file';
    }
    return result;
  }
}
