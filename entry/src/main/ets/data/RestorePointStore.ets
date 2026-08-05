/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Constants, TextUtils } from '../common/Constants';
import { RestorePointInfo } from '../model/BridgeProtocol';

const DOMAIN: number = 0x0002;
const TAG: string = 'RestorePointStore';

/**
 * 恢复点存储：沙箱 <filesDir>/restore/ 目录。
 * 文件：restore_<timestamp>.bin，内容为项目数据 base64（web 侧推送）。
 * 全部使用同步 fs 接口（EditorBridge javaScriptProxy 方法面为同步）。
 */
export class RestorePointStore {
  private static instance: RestorePointStore | undefined = undefined;
  /** 文件名自增序号（防同毫秒多窗口并发快照冲突） */
  private static writeSeq: number = 0;

  private dirPath: string = '';

  static getInstance(): RestorePointStore {
    if (RestorePointStore.instance === undefined) {
      RestorePointStore.instance = new RestorePointStore();
    }
    return RestorePointStore.instance;
  }

  /** 在 EntryAbility.onCreate 中初始化 */
  init(context: common.UIAbilityContext): void {
    this.dirPath = context.filesDir + '/' + Constants.RESTORE_DIR;
    try {
      fs.mkdirSync(this.dirPath, true);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'mkdir restore dir: %{public}s', JSON.stringify(err));
    }
  }

  /** 恢复点目录路径（分块落定用） */
  getDirPath(): string {
    return this.dirPath;
  }

  /** 恢复点文件完整路径（分块恢复用）；非法 id 返回 '' */
  getFilePath(id: string): string {
    if (!RestorePointStore.isValidRestoreId(id) || this.dirPath === '') {
      return '';
    }
    return this.dirPath + '/' + id;
  }

  /** 写入恢复点，返回文件名（id）。文件名带自增后缀防同毫秒冲突（多窗口并发快照）；循环写满 */
  write(dataBase64: string, timestamp: number): string {
    if (this.dirPath === '') {
      return '';
    }
    const name: string = Constants.RESTORE_FILE_PREFIX + timestamp + '_' +
      (RestorePointStore.writeSeq++) + Constants.RESTORE_FILE_SUFFIX;
    try {
      const file: fs.File = fs.openSync(
        this.dirPath + '/' + name,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC
      );
      try {
        // writeSync(fd, string) 返回写入字节数；循环推进直至写满（短写兜底）
        let offset: number = 0;
        while (offset < dataBase64.length) {
          const written: number = fs.writeSync(file.fd, dataBase64.substring(offset));
          if (written <= 0) {
            break;
          }
          offset += written;
        }
        if (offset < dataBase64.length) {
          hilog.error(DOMAIN, TAG, 'write short: %{public}d/%{public}d', offset, dataBase64.length);
          return '';
        }
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'write(%{public}s) failed: %{public}s', name, JSON.stringify(err));
      return '';
    }
    return name;
  }

  /** 列举恢复点（按时间戳倒序） */
  list(): RestorePointInfo[] {
    if (this.dirPath === '') {
      return [];
    }
    const result: RestorePointInfo[] = [];
    let names: string[] = [];
    try {
      names = fs.listFileSync(this.dirPath);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'list failed: %{public}s', JSON.stringify(err));
      return result;
    }
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      if (!name.startsWith(Constants.RESTORE_FILE_PREFIX) || !name.endsWith(Constants.RESTORE_FILE_SUFFIX)) {
        continue;
      }
      const tsStr: string = name.substring(
        Constants.RESTORE_FILE_PREFIX.length,
        name.length - Constants.RESTORE_FILE_SUFFIX.length
      );
      // 新格式 restore_<ts>_<seq>.bin：ts 段含自增序号后缀，取第一段为时间戳（兼容旧格式）
      let tsPart: string = tsStr;
      const usIdx: number = tsStr.indexOf('_');
      if (usIdx >= 0) {
        tsPart = tsStr.substring(0, usIdx);
      }
      const ts: number = Number(tsPart);
      if (isNaN(ts)) {
        continue;
      }
      const info: RestorePointInfo = new RestorePointInfo();
      info.id = name;
      info.timestamp = ts;
      info.size = this.fileSize(this.dirPath + '/' + name);
      result.push(info);
    }
    result.sort((a: RestorePointInfo, b: RestorePointInfo): number => b.timestamp - a.timestamp);
    return result;
  }

  private fileSize(filePath: string): number {
    try {
      const stat: fs.Stat = fs.statSync(filePath);
      return stat.size;
    } catch (err) {
      return 0;
    }
  }

  /** 读取恢复点内容（base64 字符串）；循环读满 + 大小上限（防截断/OOM） */
  read(id: string): string {
    if (this.dirPath === '') {
      return '';
    }
    if (!RestorePointStore.isValidRestoreId(id)) {
      hilog.warn(DOMAIN, TAG, 'read: rejected invalid id: %{public}s', id);
      return '';
    }
    const filePath: string = this.dirPath + '/' + id;
    try {
      const file: fs.File = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
      try {
        const stat: fs.Stat = fs.statSync(file.fd);
        if (stat.size <= 0 || stat.size > Constants.MAX_BRIDGE_BASE64_LENGTH) {
          // 空文件或超大（损坏）恢复点：按读取失败处理（调用方走"损坏删除"路径）
          return '';
        }
        const buffer: ArrayBuffer = new ArrayBuffer(stat.size);
        const out: Uint8Array = new Uint8Array(buffer);
        let offset: number = 0;
        let first: boolean = true;
        // 首读直接写入 ArrayBuffer（零拷贝）；短读才 tmp+拷贝（readSync 运行时仅接受 ArrayBuffer）
        while (offset < out.length) {
          fs.lseek(file.fd, offset);
          if (first) {
            const readLen: number = fs.readSync(file.fd, buffer);
            if (readLen <= 0) {
              break;
            }
            if (readLen >= out.length) {
              offset = out.length;
              break;
            }
            offset = readLen;
            first = false;
          } else {
            const tmp: ArrayBuffer = new ArrayBuffer(out.length - offset);
            const readLen: number = fs.readSync(file.fd, tmp);
            if (readLen <= 0) {
              break;
            }
            out.set(new Uint8Array(tmp).subarray(0, readLen), offset);
            offset += readLen;
          }
        }
        if (offset < out.length) {
          hilog.error(DOMAIN, TAG, 'read short: %{public}d/%{public}d', offset, out.length);
          return '';
        }
        return TextUtils.bytesToString(out);
      } finally {
        fs.closeSync(file);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'read(%{public}s) failed: %{public}s', id, JSON.stringify(err));
      return '';
    }
  }

  /** 删除指定恢复点 */
  delete(id: string): void {
    if (this.dirPath === '') {
      return;
    }
    if (!RestorePointStore.isValidRestoreId(id)) {
      hilog.warn(DOMAIN, TAG, 'delete: rejected invalid id: %{public}s', id);
      return;
    }
    try {
      fs.unlinkSync(this.dirPath + '/' + id);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'delete(%{public}s) failed: %{public}s', id, JSON.stringify(err));
    }
  }

  /** 恢复点文件名白名单：restore_<数字>[_<数字>].bin（防路径穿越/任意文件删除；
   *  自增序号段可选，兼容旧格式） */
  static isValidRestoreId(id: string): boolean {
    if (typeof id !== 'string' || id.length === 0) {
      return false;
    }
    if (!id.startsWith(Constants.RESTORE_FILE_PREFIX) || !id.endsWith(Constants.RESTORE_FILE_SUFFIX)) {
      return false;
    }
    if (id.indexOf('/') >= 0 || id.indexOf('\\') >= 0 || id.indexOf('..') >= 0) {
      return false;
    }
    const ts: string = id.substring(Constants.RESTORE_FILE_PREFIX.length,
      id.length - Constants.RESTORE_FILE_SUFFIX.length);
    if (ts === '') {
      return false;
    }
    // 格式：<数字> 或 <数字>_<数字>
    const parts: string[] = ts.split('_');
    if (parts.length > 2) {
      return false;
    }
    for (let p = 0; p < parts.length; p++) {
      const seg: string = parts[p];
      if (seg === '') {
        return false;
      }
      for (let i = 0; i < seg.length; i++) {
        const c: number = seg.charCodeAt(i);
        if (c < 48 || c > 57) {
          return false;
        }
      }
    }
    return true;
  }

  /** 清空全部恢复点 */
  clearAll(): void {
    const list: RestorePointInfo[] = this.list();
    for (let i = 0; i < list.length; i++) {
      this.delete(list[i].id);
    }
  }

  /** 按保留数量清理（保留最新 keep 份） */
  prune(keep: number): void {
    if (keep < 1) {
      keep = 1;
    }
    const list: RestorePointInfo[] = this.list();
    for (let i = keep; i < list.length; i++) {
      this.delete(list[i].id);
    }
  }
}
