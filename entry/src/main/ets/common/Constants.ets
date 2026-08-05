/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { util } from '@kit.ArkTS';

/**
 * 全局常量：桥名、虚拟 origin、rawfile 路径、扩展名/MIME 表。
 * 依据：spec/turbowarp-hos/shim-interface-notes.md（T005 定稿）
 */
export class Constants {
  /** javaScriptProxy 注入的桥接对象名（window.turbowarpNative） */
  static readonly BRIDGE_NAME: string = 'turbowarpNative';

  /** 虚拟 origin（无实际网络请求，全部经 onInterceptRequest 拦截） */
  static readonly VIRTUAL_ORIGIN: string = 'https://turbowarp.local';

  /** 入口页面路径（上游产物实际入口为 gui/gui.html，见 T005） */
  static readonly ENTRY_PATH: string = '/gui.html';

  /** Web 组件加载地址 */
  static readonly ENTRY_URL: string = 'https://turbowarp.local/gui.html';

  /** shim 脚本路径（注入到 gui.html </head> 前） */
  static readonly SHIM_PATH: string = '/shim.js';

  /** Addons 设置页路径（上游产物 addons/addons.html，iframe 内嵌） */
  static readonly ADDONS_PATH: string = '/addons/addons.html';

  /** Addons 设置页资源前缀 */
  static readonly ADDONS_PREFIX: string = '/addons/';

  /** 桌面设置页路径（上游 src-renderer/desktop-settings/desktop-settings.html，iframe 内嵌） */
  static readonly DESKTOP_SETTINGS_PATH: string = '/desktop-settings.html';

  /** 隐私政策页路径（上游 src-renderer/privacy/privacy.html，iframe 内嵌） */
  static readonly PRIVACY_PATH: string = '/privacy.html';

  /** About 页路径（上游 src-renderer/about/about.html，iframe 内嵌） */
  static readonly ABOUT_PATH: string = '/about.html';

  /** 上游版本信息路径（构建期生成，About 页展示"基于 TurboWarp vX"） */
  static readonly UPSTREAM_INFO_PATH: string = '/upstream-info.json';

  /** rawfile 根目录 */
  static readonly RAWFILE_EDITOR: string = 'editor';

  /** gui 子目录（webpack 产物） */
  static readonly RAWFILE_GUI: string = 'editor/gui';

  /** gui.html 原始文件 */
  static readonly RAWFILE_GUI_HTML: string = 'editor/gui/gui.html';

  /** addons 子目录（addons 设置页产物） */
  static readonly RAWFILE_ADDONS: string = 'editor/addons';

  /** addons.html 原始文件 */
  static readonly RAWFILE_ADDONS_HTML: string = 'editor/addons/addons.html';

  /** desktop-settings.html 原始文件（上游单文件页面） */
  static readonly RAWFILE_DESKTOP_SETTINGS_HTML: string = 'editor/desktop-settings.html';

  /** privacy.html 原始文件（上游单文件页面） */
  static readonly RAWFILE_PRIVACY_HTML: string = 'editor/privacy.html';

  /** about.html 原始文件（上游单文件页面） */
  static readonly RAWFILE_ABOUT_HTML: string = 'editor/about.html';

  /** upstream-info.json（构建期生成：{version, commit}） */
  static readonly RAWFILE_UPSTREAM_INFO: string = 'editor/upstream-info.json';

  /** 注入 autosave 区段的标记（desktop-settings.html 中 </body> 前） */
  static readonly AUTOSAVE_INJECT_MARKER: string = '</body>';

  /** shim.js 原始文件 */
  static readonly RAWFILE_SHIM: string = 'editor/shim.js';

  /** 素材库（brotli 已预解压） */
  static readonly RAWFILE_LIBRARY_FILES: string = 'editor/library-files';

  /** 扩展库（brotli 已预解压） */
  static readonly RAWFILE_EXTENSIONS: string = 'editor/extensions';

  /** 注入 shim 的标记与脚本 */
  static readonly SHIM_INJECT_MARKER: string = '</head>';
  static readonly SHIM_INJECT_SCRIPT: string =
    '<script src="https://turbowarp.local/shim.js"></script>';

  /** 恢复点沙箱目录名（相对 filesDir） */
  static readonly RESTORE_DIR: string = 'restore';

  /** 桥接 base64 字符串长度上限（200MiB，约 150MB 解码后文件；防 OOM/磁盘填充） */
  static readonly MAX_BRIDGE_BASE64_LENGTH: number = 209715200;

  /** 应用主题强调色（TurboWarp 品牌红；对话框按钮/原生控件高亮统一使用） */
  static readonly THEME_COLOR: string = '#ff4d4d';

  /** 恢复点文件名前缀 */
  static readonly RESTORE_FILE_PREFIX: string = 'restore_';
  static readonly RESTORE_FILE_SUFFIX: string = '.bin';

  /** 打开项目允许的扩展名（原生文件选择器过滤） */
  static readonly PROJECT_EXTENSIONS: string[] = ['.sb3', '.sb2', '.sb', '.turbo'];
}

/**
 * 扩展名 → MIME 表（与上游 src-main/protocols.js MIME_TYPES 对齐，补充 webp/css/mjs）。
 */
export class MimeTypes {
  private static readonly table: Map<string, string> = new Map<string, string>();
  private static initialized: boolean = false;

  static init(): void {
    if (MimeTypes.initialized) {
      return;
    }
    MimeTypes.initialized = true;
    MimeTypes.put('.html', 'text/html');
    MimeTypes.put('.htm', 'text/html');
    MimeTypes.put('.js', 'text/javascript');
    MimeTypes.put('.mjs', 'text/javascript');
    MimeTypes.put('.css', 'text/css');
    MimeTypes.put('.map', 'application/json');
    MimeTypes.put('.txt', 'text/plain');
    MimeTypes.put('.md', 'text/markdown');
    MimeTypes.put('.json', 'application/json');
    MimeTypes.put('.wav', 'audio/wav');
    MimeTypes.put('.svg', 'image/svg+xml');
    MimeTypes.put('.png', 'image/png');
    MimeTypes.put('.jpg', 'image/jpeg');
    MimeTypes.put('.jpeg', 'image/jpeg');
    MimeTypes.put('.gif', 'image/gif');
    MimeTypes.put('.webp', 'image/webp');
    MimeTypes.put('.cur', 'image/x-icon');
    MimeTypes.put('.ico', 'image/x-icon');
    MimeTypes.put('.mp3', 'audio/mpeg');
    MimeTypes.put('.mp4', 'video/mp4');
    MimeTypes.put('.ogg', 'audio/ogg');
    MimeTypes.put('.ttf', 'font/ttf');
    MimeTypes.put('.otf', 'font/otf');
    MimeTypes.put('.woff', 'font/woff');
    MimeTypes.put('.woff2', 'font/woff2');
    MimeTypes.put('.hex', 'application/octet-stream');
    MimeTypes.put('.bin', 'application/octet-stream');
    MimeTypes.put('.zip', 'application/zip');
    MimeTypes.put('.xml', 'text/xml');
    MimeTypes.put('.sb3', 'application/zip');
    MimeTypes.put('.sb2', 'application/zip');
    MimeTypes.put('.sb', 'application/octet-stream');
  }

  private static put(ext: string, mime: string): void {
    MimeTypes.table.set(ext, mime);
  }

  /** 取路径的扩展名（小写，含点）；无扩展名返回 '' */
  static extname(path: string): string {
    const lastSlash: number = path.lastIndexOf('/');
    const lastDot: number = path.lastIndexOf('.');
    if (lastDot < 0 || lastDot < lastSlash) {
      return '';
    }
    return path.substring(lastDot).toLowerCase();
  }

  /** 按扩展名查 MIME；未知返回 '' */
  static get(path: string): string {
    const mime: string | undefined = MimeTypes.table.get(MimeTypes.extname(path));
    return mime === undefined ? '' : mime;
  }
}

/**
 * 文本/字节工具（UTF-8 编解码，无正则依赖）。
 */
export class TextUtils {
  /** Uint8Array → UTF-8 字符串（decodeToString，API 12+；decode 已废弃） */
  static bytesToString(bytes: Uint8Array): string {
    try {
      const decoderOptions: util.TextDecoderOptions = { fatal: false, ignoreBOM: true };
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', decoderOptions);
      const decodeOptions: util.DecodeToStringOptions = { stream: false };
      return decoder.decodeToString(bytes, decodeOptions);
    } catch (err) {
      return '';
    }
  }

  /** 简易时间戳格式化：MM-dd HH:mm */
  static formatTimestamp(ts: number): string {
    const d: Date = new Date(ts);
    const month: string = TextUtils.pad2(d.getMonth() + 1);
    const day: string = TextUtils.pad2(d.getDate());
    const hour: string = TextUtils.pad2(d.getHours());
    const minute: string = TextUtils.pad2(d.getMinutes());
    return month + '-' + day + ' ' + hour + ':' + minute;
  }

  private static pad2(n: number): string {
    return n < 10 ? '0' + n : String(n);
  }
}
