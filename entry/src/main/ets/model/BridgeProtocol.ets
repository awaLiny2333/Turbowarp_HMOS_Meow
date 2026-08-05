/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

/**
 * 桥接消息/回调协议类型（plan.md Contracts & Interfaces + T005 定稿修正）。
 * 桥接方法见 EditorBridge；shim 侧协议见 shim-interface-notes.md。
 */

/** 保存结果值（web 回调 __twOnSaveProject 第一参数） */
export class SaveOutcome {
  static readonly OK: string = 'ok';
  static readonly CANCEL: string = 'cancel';
  static readonly ERROR: string = 'error';
}

/** 恢复点信息（沙箱 restore/ 目录文件） */
export class RestorePointInfo {
  /** 文件名（restore_<ts>.bin），作为桥接 id */
  id: string = '';
  /** 快照时间戳（毫秒） */
  timestamp: number = 0;
  /** 文件大小（字节） */
  size: number = 0;
}

/** 打开项目结果（FileService 输出；大文件不预读内容，size 供分块通道使用） */
export class ProjectFile {
  /** 文档 URI（picker 返回） */
  uri: string = '';
  /** 文件名（含扩展名） */
  name: string = '';
  /** 文件大小（字节）；base64 预留字段（旧路径兼容） */
  base64: string = '';
  /** 文件大小（字节） */
  size: number = 0;
}

/** 保存结果（FileService.saveProject 输出；uri 供覆盖保存注册） */
export class SaveResult {
  /** 结果值（SaveOutcome） */
  outcome: string = SaveOutcome.ERROR;
  /** 目标文档 URI（outcome=ok 时有效） */
  uri: string = '';
}

/** 平台信息（getPlatformInfo 返回 JSON） */
export class PlatformInfo {
  platform: string = 'ohos';
  desktop: boolean = true;
  /** 应用版本（abilityInfo.versionName，About 页展示） */
  version: string = '';
}

/** 分块保存状态（写通道：沙箱临时文件 → 落定目标） */
export class ChunkedSave {
  /** 临时文件句柄 */
  fd: number = -1;
  /** 目标 uri（落定时 copyFileSync 目标） */
  uri: string = '';
  /** 沙箱临时文件路径 */
  tmpPath: string = '';
}

/** 分块读取源（读通道：按需偏移读，不预载全量） */
export class ChunkSource {
  /** 源类型：'file'（磁盘文件） */
  kind: string = 'file';
  /** 源 uri/路径（fs.openSync 可读） */
  uri: string = '';
  /** 源总字节数 */
  totalBytes: number = 0;
}
