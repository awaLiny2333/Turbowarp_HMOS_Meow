/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { resourceManager } from '@kit.LocalizationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Constants, MimeTypes, TextUtils } from '../common/Constants';

const DOMAIN: number = 0x0005;
const TAG: string = 'BundleInterceptService';

/** 慢资源阈值（ms）：超过则打印明细（用于启动性能剖析） */
const SLOW_MS: number = 100;

/**
 * Bundle 拦截服务：onInterceptRequest 拦截
 *  - https://turbowarp.local/*          → rawfile/editor[/gui]/*（gui.html 注入 shim）
 *  - https://assets.scratch.mit.edu/*   → rawfile/editor/library-files/*（离线素材库）
 *  - https://extensions.turbowarp.org/* → rawfile/editor/extensions/*（离线扩展）
 * 映射依据：spec/turbowarp-hos/shim-interface-notes.md §4。
 */
export class BundleInterceptService {
  private static instance: BundleInterceptService | undefined = undefined;

  private resourceManager: resourceManager.ResourceManager | undefined = undefined;

  // ---- 性能剖析统计（启动性能优化 A 步：量化拦截链路耗时/字节） ----
  private static serveCount: number = 0;
  private static serveBytes: number = 0;
  private static serveMs: number = 0;
  private static maxMs: number = 0;
  private static slowestUrl: string = '';
  /** 按扩展名统计字节（首屏资源构成分析） */
  private static bytesByExt: Map<string, number> = new Map<string, number>();
  private static countByHost: Map<string, number> = new Map<string, number>();

  /** 打印拦截链路汇总（由壳层在 onPageEnd 时调用，对比优化前后）；返回摘要文本（壳层落盘，绕开 hilog 缓冲竞争） */
  logStats(): string {
    const n: number = BundleInterceptService.serveCount;
    hilog.info(DOMAIN, TAG, 'PERF serveCount=%{public}d bytes=%{public}d totalMs=%{public}d avgMs=%{public}d maxMs=%{public}d slowest=%{public}s',
      n, BundleInterceptService.serveBytes, BundleInterceptService.serveMs,
      n > 0 ? Math.round(BundleInterceptService.serveMs / n * 10) / 10 : 0,
      BundleInterceptService.maxMs, BundleInterceptService.slowestUrl);
    // 按扩展名统计首屏字节构成
    let extDetail: string = '';
    BundleInterceptService.bytesByExt.forEach((bytes: number, ext: string): void => {
      extDetail += ext + '=' + bytes + ';';
    });
    hilog.info(DOMAIN, TAG, 'PERF bytesByExt: %{public}s', extDetail);
    let hostDetail: string = '';
    BundleInterceptService.countByHost.forEach((cnt: number, host: string): void => {
      hostDetail += host + '=' + cnt + ';';
    });
    hilog.info(DOMAIN, TAG, 'PERF countByHost: %{public}s', hostDetail);
    const summary: string = 'serveCount=' + n + ' bytes=' + BundleInterceptService.serveBytes +
      ' totalMs=' + BundleInterceptService.serveMs + ' maxMs=' + BundleInterceptService.maxMs +
      ' slowest=' + BundleInterceptService.slowestUrl + ' ext[' + extDetail + '] hosts[' + hostDetail + ']';
    BundleInterceptService.serveCount = 0;
    BundleInterceptService.serveBytes = 0;
    BundleInterceptService.serveMs = 0;
    BundleInterceptService.maxMs = 0;
    BundleInterceptService.slowestUrl = '';
    BundleInterceptService.bytesByExt.clear();
    BundleInterceptService.countByHost.clear();
    return summary;
  }

  static getInstance(): BundleInterceptService {
    if (BundleInterceptService.instance === undefined) {
      BundleInterceptService.instance = new BundleInterceptService();
    }
    return BundleInterceptService.instance;
  }

  init(context: common.UIAbilityContext): void {
    this.resourceManager = context.resourceManager;
    MimeTypes.init();
    hilog.info(DOMAIN, TAG, 'interceptor initialized');
  }

  /** 拦截入口（Web 组件 onInterceptRequest 回调） */
  intercept(event: OnInterceptRequestEvent): WebResourceResponse | undefined {
    const url: string = event.request.getRequestUrl();
    const host: string = BundleInterceptService.parseHost(url);
    const path: string = BundleInterceptService.parsePath(url);
    try {
      if (host === 'turbowarp.local') {
        return this.serveBundle(path);
      }
      if (host === 'assets.scratch.mit.edu' || host === 'cdn.assets.scratch.mit.edu') {
        return this.serveAsset(path);
      }
      if (host === 'extensions.turbowarp.org') {
        return this.serveExtension(path);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'intercept(%{public}s) error: %{public}s', url, JSON.stringify(err));
      return undefined;
    }
    return undefined;
  }

  // ------------------------------------------------------------------
  // bundle（turbowarp.local）
  // ------------------------------------------------------------------

  private serveBundle(path: string): WebResourceResponse | undefined {
    if (path === Constants.ENTRY_PATH) {
      return this.serveGuiHtml();
    }
    if (path === Constants.ADDONS_PATH) {
      return this.serveAddonsHtml();
    }
    if (path === Constants.DESKTOP_SETTINGS_PATH) {
      return this.serveDesktopSettingsHtml();
    }
    if (path === Constants.PRIVACY_PATH) {
      return this.serveSimpleHtml(Constants.RAWFILE_PRIVACY_HTML, 'privacy');
    }
    if (path === Constants.ABOUT_PATH) {
      return this.serveSimpleHtml(Constants.RAWFILE_ABOUT_HTML, 'about');
    }
    let rawPath: string = '';
    if (path === Constants.SHIM_PATH) {
      rawPath = Constants.RAWFILE_SHIM;
    } else if (path.startsWith(Constants.ADDONS_PREFIX)) {
      // addons 设置页产物：URL /addons/<file> → rawfile editor/addons/<file>
      // （ADDONS_PREFIX.length - 1 保留前导 '/'，避免多一层 addons 目录）
      rawPath = Constants.RAWFILE_ADDONS + path.substring(Constants.ADDONS_PREFIX.length - 1);
    } else {
      // webpack 产物全部位于 gui/ 子目录；入口 URL 位于 origin 根（相对引用解析到根）
      rawPath = Constants.RAWFILE_GUI + path;
    }
    const mime: string = MimeTypes.get(rawPath);
    if (mime === '') {
      return undefined;
    }
    return this.serveRaw(rawPath, mime, undefined);
  }

  /** gui.html：注入 shim 引用后返回 */
  private serveGuiHtml(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType('text/html');
    response.setResponseEncoding('utf-8');
    const rm: resourceManager.ResourceManager | undefined = this.resourceManager;
    if (rm === undefined) {
      response.setResponseCode(500);
      response.setResponseData('<html><body>Resource manager unavailable</body></html>');
      return response;
    }
    try {
      const raw: Uint8Array = rm.getRawFileContentSync(Constants.RAWFILE_GUI_HTML);
      const html: string = TextUtils.bytesToString(raw);
      const injected: string = this.injectShim(html);
      response.setResponseData(injected);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'load gui.html failed: %{public}s', e.message);
      // 非 200 状态码：触发 Web onErrorReceive → 壳层 Error 态（而非静默半白屏）
      response.setResponseCode(500);
      response.setResponseData('<html><body>Bundle load error</body></html>');
    }
    return response;
  }

  /** addons.html：注入 shim 引用（PromptsPreload 供 addons 设置页使用）后返回 */
  private serveAddonsHtml(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType('text/html');
    response.setResponseEncoding('utf-8');
    const rm: resourceManager.ResourceManager | undefined = this.resourceManager;
    if (rm === undefined) {
      response.setResponseCode(500);
      response.setResponseData('<html><body>Resource manager unavailable</body></html>');
      return response;
    }
    try {
      const raw: Uint8Array = rm.getRawFileContentSync(Constants.RAWFILE_ADDONS_HTML);
      const html: string = TextUtils.bytesToString(raw);
      const injected: string = this.injectShim(html);
      response.setResponseData(injected);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'load addons.html failed: %{public}s', e.message);
      response.setResponseCode(500);
      response.setResponseData('<html><body>Addons bundle load error</body></html>');
    }
    return response;
  }

  /** desktop-settings.html：注入 shim 引用（DesktopSettingsPreload 供设置页使用）+
   *  注入「Autosave & Restore points」区段（HarmonyOS 移植特有设置，上游页面无对应项） */
  private serveDesktopSettingsHtml(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType('text/html');
    response.setResponseEncoding('utf-8');
    const rm: resourceManager.ResourceManager | undefined = this.resourceManager;
    if (rm === undefined) {
      response.setResponseCode(500);
      response.setResponseData('<html><body>Resource manager unavailable</body></html>');
      return response;
    }
    try {
      const raw: Uint8Array = rm.getRawFileContentSync(Constants.RAWFILE_DESKTOP_SETTINGS_HTML);
      let html: string = TextUtils.bytesToString(raw);
      html = this.injectShim(html);
      html = this.injectAutosaveSection(html);
      response.setResponseData(html);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'load desktop-settings.html failed: %{public}s', e.message);
      response.setResponseCode(500);
      response.setResponseData('<html><body>Desktop settings bundle load error</body></html>');
    }
    return response;
  }

  /** 简单单文件页面（privacy/about）：注入 shim 引用（对应 preload 等价面）后返回 */
  private serveSimpleHtml(rawHtmlPath: string, pageName: string): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType('text/html');
    response.setResponseEncoding('utf-8');
    const rm: resourceManager.ResourceManager | undefined = this.resourceManager;
    if (rm === undefined) {
      response.setResponseCode(500);
      response.setResponseData('<html><body>Resource manager unavailable</body></html>');
      return response;
    }
    try {
      const raw: Uint8Array = rm.getRawFileContentSync(rawHtmlPath);
      const html: string = TextUtils.bytesToString(raw);
      const injected: string = this.injectShim(html);
      response.setResponseData(injected);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.error(DOMAIN, TAG, 'load %{public}s failed: %{public}s', pageName, e.message);
      response.setResponseCode(500);
      response.setResponseData('<html><body>' + pageName + ' bundle load error</body></html>');
    }
    return response;
  }

  /** 在 </head> 前注入 <script src="https://turbowarp.local/shim.js"></script> */
  private injectShim(html: string): string {
    const markerIdx: number = html.indexOf(Constants.SHIM_INJECT_MARKER);
    if (markerIdx < 0) {
      hilog.warn(DOMAIN, TAG, 'injectShim: marker </head> not found');
      return html;
    }
    const head: string = html.substring(0, markerIdx);
    const tail: string = html.substring(markerIdx);
    return head + Constants.SHIM_INJECT_SCRIPT + tail;
  }

  /** 在 </body> 前注入「自动保存与恢复点」设置区段（读取/写入 window.turbowarpNative 偏好） */
  private injectAutosaveSection(html: string): string {
    const markerIdx: number = html.indexOf(Constants.AUTOSAVE_INJECT_MARKER);
    if (markerIdx < 0) {
      hilog.warn(DOMAIN, TAG, 'injectAutosaveSection: marker </body> not found');
      return html;
    }
    const head: string = html.substring(0, markerIdx);
    const tail: string = html.substring(markerIdx);
    const section: string =
      '<section style="margin:1.5rem 0;padding:1rem;border:1px solid #ff4d4d;border-radius:0.25rem">' +
      '<h2 style="margin-top:0">Autosave &amp; Restore points</h2>' +
      '<label><input type="checkbox" id="tw-autosave-enabled" autocomplete="off"> ' +
      '<span>Enable autosave / restore points</span></label>' +
      '<label style="margin-top:0.5rem">Snapshot interval (seconds) ' +
      '<input type="number" id="tw-restore-interval" min="1" max="3600" style="width:6rem"></label>' +
      '<label style="margin-top:0.5rem">Keep count ' +
      '<input type="number" id="tw-restore-keep" min="1" max="50" style="width:6rem"></label>' +
      '</section>' +
      '<script>' +
      '(function(){var N=window.turbowarpNative;if(!N)return;' +
      'function read(k,d){try{var v=N.getSetting(k);if(v===undefined||v===null||v==="")return d;' +
      'return JSON.parse(v);}catch(e){return d;}}' +
      'function write(k,v){try{N.setSetting(k,JSON.stringify(v));}catch(e){}}' +
      'var en=document.getElementById("tw-autosave-enabled");' +
      'var iv=document.getElementById("tw-restore-interval");' +
      'var kp=document.getElementById("tw-restore-keep");' +
      'en.checked=read("autosave_enabled",true);' +
      'iv.value=read("restore_interval_sec",30);' +
      'kp.value=read("restore_keep_count",5);' +
      'en.onchange=function(){write("autosave_enabled",en.checked);};' +
      'iv.onchange=function(){var n=parseInt(iv.value,10);if(!isNaN(n)&&n>=1&&n<=3600)write("restore_interval_sec",n);};' +
      'kp.onchange=function(){var n=parseInt(kp.value,10);if(!isNaN(n)&&n>=1&&n<=50)write("restore_keep_count",n);};' +
      '})();' +
      '</script>';
    return head + section + tail;
  }

  // ------------------------------------------------------------------
  // 素材库（assets.scratch.mit.edu）
  // ------------------------------------------------------------------

  private serveAsset(path: string): WebResourceResponse | undefined {
    const name: string = BundleInterceptService.parseAssetName(path);
    if (name === '') {
      return this.empty404();
    }
    const rawPath: string = Constants.RAWFILE_LIBRARY_FILES + '/' + name;
    const mime: string = MimeTypes.get(rawPath);
    if (mime === '') {
      return this.empty404();
    }
    return this.serveRaw(rawPath, mime, BundleInterceptService.buildCorsHeaders());
  }

  // ------------------------------------------------------------------
  // 扩展库（extensions.turbowarp.org）
  // ------------------------------------------------------------------

  private serveExtension(path: string): WebResourceResponse | undefined {
    let p: string = path;
    if (p.startsWith('/')) {
      p = p.substring(1);
    }
    if (p === '') {
      return this.empty404();
    }
    // 目录索引（上游 tw-extensions 协议 directoryIndex: index.html）
    if (p.endsWith('/')) {
      p = p + 'index.html';
    }
    // 无扩展名的路径按文档页处理（上游 defaultExtension: .html）
    const lastDot: number = p.lastIndexOf('.');
    const lastSlash: number = p.lastIndexOf('/');
    if (lastDot < 0 || lastDot < lastSlash) {
      p = p + '.html';
    }
    const rawPath: string = Constants.RAWFILE_EXTENSIONS + '/' + p;
    const mime: string = MimeTypes.get(rawPath);
    if (mime === '') {
      return this.empty404();
    }
    return this.serveRaw(rawPath, mime, BundleInterceptService.buildCorsHeaders());
  }

  /** 空 404 响应（拦截域内未知资源：不回落真实网络，保证离线边界闭合） */
  private empty404(): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType('text/plain');
    response.setResponseCode(404);
    response.setResponseData('');
    return response;
  }

  // ------------------------------------------------------------------
  // 公共响应构造
  // ------------------------------------------------------------------

  /** 从 rawfile 同步读取并构造响应；失败返回 404 空响应 */
  private serveRaw(rawPath: string, mime: string, corsHeaders: Header[] | undefined): WebResourceResponse {
    const response: WebResourceResponse = new WebResourceResponse();
    response.setResponseMimeType(mime);
    response.setResponseEncoding('utf-8');
    if (corsHeaders !== undefined) {
      response.setResponseHeader(corsHeaders);
    }
    const rm: resourceManager.ResourceManager | undefined = this.resourceManager;
    if (rm === undefined) {
      response.setResponseCode(500);
      response.setResponseData('');
      return response;
    }
    try {
      const t0: number = Date.now();
      const raw: Uint8Array = rm.getRawFileContentSync(rawPath);
      const serveMs: number = Date.now() - t0;
      BundleInterceptService.serveCount++;
      BundleInterceptService.serveBytes += raw.byteLength;
      BundleInterceptService.serveMs += serveMs;
      // 分类统计（按扩展名与资源来源目录）
      const dotIdx: number = rawPath.lastIndexOf('.');
      const ext: string = dotIdx >= 0 ? rawPath.substring(dotIdx) : '(none)';
      BundleInterceptService.bytesByExt.set(ext,
        (BundleInterceptService.bytesByExt.get(ext) ?? 0) + raw.byteLength);
      const bucket: string = BundleInterceptService.bucketOf(rawPath);
      BundleInterceptService.countByHost.set(bucket,
        (BundleInterceptService.countByHost.get(bucket) ?? 0) + 1);
      if (serveMs > BundleInterceptService.maxMs) {
        BundleInterceptService.maxMs = serveMs;
        BundleInterceptService.slowestUrl = rawPath;
      }
      if (serveMs > SLOW_MS) {
        hilog.info(DOMAIN, TAG, 'PERF slow %{public}dms %{public}s (%{public}d bytes)', serveMs, rawPath, raw.byteLength);
      }
      response.setResponseData(raw.buffer);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'rawfile missing: %{public}s', rawPath);
      response.setResponseCode(404);
      response.setResponseData('');
    }
    return response;
  }

  private static buildCorsHeaders(): Header[] {
    const result: Header[] = [];
    result.push(BundleInterceptService.makeHeader('Access-Control-Allow-Origin', '*'));
    result.push(BundleInterceptService.makeHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS'));
    result.push(BundleInterceptService.makeHeader('Access-Control-Allow-Headers', '*'));
    return result;
  }

  private static makeHeader(key: string, value: string): Header {
    const header: Header = { headerKey: key, headerValue: value };
    return header;
  }

  /** rawfile 路径 → 来源分类（首屏构成分析用） */
  private static bucketOf(rawPath: string): string {
    if (rawPath.startsWith(Constants.RAWFILE_LIBRARY_FILES)) {
      return 'library';
    }
    if (rawPath.startsWith(Constants.RAWFILE_EXTENSIONS)) {
      return 'extensions';
    }
    if (rawPath.startsWith(Constants.RAWFILE_ADDONS)) {
      return 'addons';
    }
    if (rawPath.startsWith(Constants.RAWFILE_GUI)) {
      return 'gui';
    }
    return 'misc';
  }

  // ------------------------------------------------------------------
  // URL 解析工具
  // ------------------------------------------------------------------

  /** 内部虚拟 origin / 离线资源域白名单（onLoadIntercept 放行；其余 http(s) 唤起系统浏览器）。
   *  host 不区分大小写（URL 规范） */
  static isWhitelistedHost(host: string): boolean {
    const h: string = host.toLowerCase();
    if (h === 'turbowarp.local') {
      return true;
    }
    if (h === 'assets.scratch.mit.edu' || h === 'cdn.assets.scratch.mit.edu') {
      return true;
    }
    if (h === 'extensions.turbowarp.org') {
      return true;
    }
    return false;
  }

  /** 取 URL 的 host（去端口；解析失败返回 ''）。
   *  带端口 host（如 turbowarp.local:443）归一化到裸 host，避免误放行到真实网络 */
  static parseHost(url: string): string {
    const schemeIdx: number = url.indexOf('://');
    if (schemeIdx < 0) {
      return '';
    }
    const rest: string = url.substring(schemeIdx + 3);
    let host: string = rest;
    const slashIdx: number = rest.indexOf('/');
    if (slashIdx >= 0) {
      host = rest.substring(0, slashIdx);
    }
    const colonIdx: number = host.indexOf(':');
    if (colonIdx >= 0) {
      host = host.substring(0, colonIdx);
    }
    return host;
  }

  /** 取 URL 的 pathname（去 query/hash；percent-encoding 解码；拒绝路径穿越）。
   *  非法输入返回 '/__invalid__'（由拦截映射 404 拒绝，不回落真实网络） */
  static parsePath(url: string): string {
    const schemeIdx: number = url.indexOf('://');
    if (schemeIdx < 0) {
      return '/__invalid__';
    }
    const rest: string = url.substring(schemeIdx + 3);
    const slashIdx: number = rest.indexOf('/');
    if (slashIdx < 0) {
      return '/__invalid__';
    }
    let path: string = rest.substring(slashIdx);
    const qIdx: number = path.indexOf('?');
    if (qIdx >= 0) {
      path = path.substring(0, qIdx);
    }
    const hIdx: number = path.indexOf('#');
    if (hIdx >= 0) {
      path = path.substring(0, hIdx);
    }
    try {
      path = decodeURIComponent(path);
    } catch (err) {
      return '/__invalid__';
    }
    if (path.indexOf('..') >= 0 || path.indexOf('\\') >= 0) {
      return '/__invalid__';
    }
    return path;
  }

  /**
   * 解析素材请求路径 → 素材文件名（<md5>.<ext>）。
   * 支持 /internalapi/asset/<md5>.<ext>/get/ 与 /<md5>.<ext> 两种形态。
   */
  static parseAssetName(path: string): string {
    let p: string = path;
    const marker: string = '/internalapi/asset/';
    const mIdx: number = p.indexOf(marker);
    if (mIdx >= 0) {
      p = p.substring(mIdx + marker.length);
      if (p.endsWith('/get/')) {
        p = p.substring(0, p.length - 5);
      } else if (p.endsWith('/get')) {
        p = p.substring(0, p.length - 4);
      }
    } else {
      if (p.startsWith('/')) {
        p = p.substring(1);
      }
      if (p.indexOf('/') >= 0) {
        return '';
      }
    }
    if (p === '' || p.indexOf('/') >= 0) {
      return '';
    }
    // 轻量校验：<32位hex>.<ext>
    const dotIdx: number = p.indexOf('.');
    if (dotIdx !== 32 || dotIdx === p.length - 1) {
      return '';
    }
    if (!BundleInterceptService.isHex32(p.substring(0, 32))) {
      return '';
    }
    return p;
  }

  private static isHex32(s: string): boolean {
    if (s.length !== 32) {
      return false;
    }
    for (let i = 0; i < s.length; i++) {
      const c: string = s.charAt(i);
      const code: number = c.charCodeAt(0);
      const isDigit: boolean = code >= 48 && code <= 57;
      const isLower: boolean = code >= 97 && code <= 102;
      const isUpper: boolean = code >= 65 && code <= 70;
      if (!isDigit && !isLower && !isUpper) {
        return false;
      }
    }
    return true;
  }
}
