/*
 * shim.js — TurboWarp HarmonyOS 桥接 shim
 * ------------------------------------------------------------------
 * 注入位置：gui.html </head> 之前（BundleInterceptService 注入），先于 index.js 执行。
 * 职责：
 *   1. 定义 window.EditorPreload / window.PromptsPreload
 *      （等价上游 src-preload/editor.js 的 contextBridge 暴露面，见
 *       spec/turbowarp-hos/shim-interface-notes.md T005 定稿）
 *   2. 将文件打开/保存/设置/恢复点能力转发到 window.turbowarpNative
 *      （ArkTS 侧 javaScriptProxy 注入的桥接对象）
 *   3. 实现 renderer 的 File System Access 重实现所需协议：
 *      - showOpenFilePicker / showSaveFilePicker / getFile
 *      - MessageChannel 写流（window.postMessage ipcStartWriteStream）
 *   4. 定时恢复点推送（native 沙箱恢复点，与上游 IndexedDB 恢复点并存）
 *   5. 容错降级：native 桥缺失时编辑器本体仍可运行
 * ------------------------------------------------------------------
 */
(function () {
  'use strict';

  // ---- 启动性能打点（native 在 onPageEnd 时经 __twGetPerfMarks 拉取） ----
  var perfMarks = [];
  function mark(name) {
    try {
      perfMarks.push([name, Math.round(performance.now() * 100) / 100]);
    } catch (e) {
      // ignore
    }
  }
  mark('shim-eval');
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', function () {
      mark('dom-content-loaded');
    });
  } else {
    mark('dom-content-loaded');
  }
  window.addEventListener('load', function () {
    mark('window-load');
  });
  window.__twGetPerfMarks = function () {
    return perfMarks;
  };

  var native = window.turbowarpNative;

  var TAG = '[tw-shim]';

  function log() {
    try {
      var args = Array.prototype.slice.call(arguments);
      args.unshift(TAG);
      console.log.apply(console, args);
    } catch (e) {
      // ignore
    }
  }

  function warn() {
    try {
      var args = Array.prototype.slice.call(arguments);
      args.unshift(TAG);
      console.warn.apply(console, args);
    } catch (e) {
      // ignore
    }
  }

  // ------------------------------------------------------------------
  // base64 <-> bytes
  // ------------------------------------------------------------------
  function base64ToBytes(b64) {
    if (typeof atob !== 'function') {
      throw new Error('atob unavailable');
    }
    var bin = atob(b64);
    var len = bin.length;
    var out = new Uint8Array(len);
    for (var i = 0; i < len; i++) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  }

  function bytesToBase64(bytes) {
    if (typeof btoa !== 'function') {
      throw new Error('btoa unavailable');
    }
    var CHUNK = 0x8000;
    var bin = '';
    for (var i = 0; i < bytes.length; i += CHUNK) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + CHUNK));
    }
    return btoa(bin);
  }

  function concatBytes(chunks, total) {
    var out = new Uint8Array(total);
    var off = 0;
    for (var i = 0; i < chunks.length; i++) {
      var c = chunks[i];
      out.set(c, off);
      off += c.byteLength;
    }
    return out;
  }

  // ------------------------------------------------------------------
  // 状态
  // ------------------------------------------------------------------
  var openCounter = 0;
  var saveCounter = 0;
  var restoreCounter = 0;

  /** @type {Object<string, {name: string, base64: string, type: string}>} */
  var openedFiles = {};

  /** @type {Object<string, {name: string}>} 可写句柄（保存/覆盖保存用） */
  var savedHandles = {};

  /** @type {null | {resolve: Function, reject: Function}} */
  var pendingOpen = null;

  /** @type {Function|null} setExportForPackager 注册的快照回调 */
  var exportForPackager = null;

  /** @type {number|null} 定时器句柄 */
  var restoreTimer = null;
  var cachedIntervalSec = -1;
  var cachedAutosaveEnabled = true;

  // 初始文件（启动恢复决策）：undefined=未决 / null=无恢复 / {id}=有恢复
  var initialFileState = undefined;
  var initialFileResolvers = [];
  var initialFileTimeout = null;
  var INITIAL_FILE_TIMEOUT_MS = 120000;

  // ------------------------------------------------------------------
  // 下载导出（sprite/costume/sound/列表导出等，scratch-gui 走 a[download] + Blob URL）
  // ArkWeb 不处理 a[download]：拦截点击 → fetch Blob → base64 → native 保存对话框
  // ------------------------------------------------------------------
  document.addEventListener('click', function (e) {
    try {
      // 忽略修饰键点击（新标签意图）与已被其他处理器拦截的链接
      if (e.defaultPrevented || e.button !== 0 || e.ctrlKey || e.metaKey || e.shiftKey || e.altKey) {
        return;
      }
      var node = e.target;
      while (node && node !== document && node.tagName !== 'A') {
        node = node.parentNode;
      }
      if (!node || node.tagName !== 'A') {
        return;
      }
      if (!node.hasAttribute('download')) {
        return;
      }
      var href = node.href;
      if (!href) {
        return;
      }
      e.preventDefault();
      handleBlobDownload(href, node.getAttribute('download'));
    } catch (err) {
      // ignore
    }
  }, true);

  function handleBlobDownload(url, filename) {
    var name = (typeof filename === 'string' && filename.length > 0) ? filename : 'download';
    try {
      fetch(url).then(function (res) {
        if (!res.ok) {
          throw new Error('fetch failed: ' + res.status);
        }
        return res.arrayBuffer();
      }).then(function (buf) {
        var bytes = new Uint8Array(buf);
        if (!native || typeof native.saveProject !== 'function') {
          log('download (no native):', name, bytes.length);
          return;
        }
        var id = 'twDl_' + (++saveCounter);
        // 分块保存通道（大导出分块传输，native 流式写）
        if (typeof native.saveChunkPrepare === 'function') {
          var DL_CHUNK = 4 * 1024 * 1024;
          chunkStreams[id] = {
            onReady: function () {
              try {
                // 注册保存结果接收（saveChunkEnd 回调 __twOnSaveProject 需要 responder；
                // 缺失会导致导出失败静默 + 每次刷 unexpected 警告）
                saveResponders[id] = function (err, result) {
                  delete saveResponders[id];
                  if (err && err.name === 'AbortError') {
                    log('download cancelled:', name);
                  } else if (err) {
                    warn('download save failed:', name, (err && err.message) || err);
                  } else {
                    log('download saved:', name);
                  }
                };
                saveResponders[id]._twKind = 'download';
                for (var off = 0; off < bytes.length; off += DL_CHUNK) {
                  var b64 = bytesToBase64(bytes.subarray(off, Math.min(off + DL_CHUNK, bytes.length)));
                  if (native.saveChunkAppend(id, b64) !== true) {
                    try {
                      native.saveChunkAbort(id);
                    } catch (e3) {
                      // ignore
                    }
                    delete chunkStreams[id];
                    return;
                  }
                }
                native.saveChunkEnd(id);
              } catch (e2) {
                try {
                  native.saveChunkAbort(id);
                } catch (e4) {
                  // ignore
                }
                delete chunkStreams[id];
              }
            },
            onFailed: function () {
              delete chunkStreams[id];
              log('download cancelled:', name);
            }
          };
          try {
            native.saveChunkPrepare(id, name);
          } catch (e2) {
            delete chunkStreams[id];
            warn('download save threw:', name);
          }
          return;
        }
        // 旧路径（无分块桥）
        var b64;
        try {
          b64 = bytesToBase64(bytes);
        } catch (e) {
          warn('download encode failed:', name);
          return;
        }
        saveResponders[id] = function (err, result) {
          delete saveResponders[id];
          if (err && err.name === 'AbortError') {
            log('download cancelled:', name);
          } else if (err) {
            warn('download save failed:', name, (err && err.message) || err);
          } else if (result === undefined) {
            log('download cancelled:', name);
          } else {
            log('download saved:', name);
          }
        };
        saveResponders[id]._twKind = 'download';
        try {
          native.saveProject(b64, name, id);
        } catch (e2) {
          delete saveResponders[id];
          warn('download save threw:', name);
        }
      }).catch(function (err) {
        warn('download fetch failed:', url, err);
      });
    } catch (err) {
      // ignore
    }
  }

  // ------------------------------------------------------------------
  // 初始文件 / 启动恢复（native -> shim 回调）
  // ------------------------------------------------------------------
  function flushInitialFileResolvers() {
    var resolvers = initialFileResolvers;
    initialFileResolvers = [];
    var value = (initialFileState === null) ? null : initialFileState.id;
    for (var i = 0; i < resolvers.length; i++) {
      try {
        resolvers[i](value);
      } catch (e) {
        // ignore
      }
    }
    if (initialFileTimeout) {
      clearTimeout(initialFileTimeout);
      initialFileTimeout = null;
    }
  }

  /**
   * native 推送恢复数据（用户在原生恢复提示中确认恢复）或文件关联打开的项目。
   * @param {string} base64 项目数据（sb3/sb2 等原样 base64）
   * @param {string} fileName 建议文件名
   * @param {string} bridgeId 可选：native 预注册的桥接文件 id（文件关联打开时传入，
   *   Ctrl+S 保存直接覆盖原文件免弹框；恢复点场景为空，shim 自生成 id）
   */
  window.__twOnRestoreData = function (base64, fileName, bridgeId) {
    if (initialFileState !== undefined) {
      warn('late restore data ignored');
      return;
    }
    if (typeof base64 !== 'string' || base64.length === 0) {
      initialFileState = null;
      flushInitialFileResolvers();
      return;
    }
    var id = (typeof bridgeId === 'string' && bridgeId.length > 0) ? bridgeId : ('twRestore_' + (++restoreCounter));
    openedFiles[id] = {
      name: (typeof fileName === 'string' && fileName.length > 0) ? fileName : 'restore.sb3',
      base64: base64,
      type: 'file'
    };
    savedHandles[id] = { name: openedFiles[id].name };
    initialFileState = { id: id };
    flushInitialFileResolvers();
    log('restore data ready:', id, openedFiles[id].name);
  };

  /** native 通知：无恢复点 / 用户放弃恢复 */
  window.__twOnNoRestore = function () {
    if (initialFileState !== undefined) {
      return;
    }
    initialFileState = null;
    flushInitialFileResolvers();
    log('no restore');
  };

  // ------------------------------------------------------------------
  // 编辑器"完全显示"检测（冷启动时间线打点：pageEnd → 编辑器可用）
  // 两阶段：先等 gui loading 屏出现（loadProject 开始）→ 再等其消失（项目构建完成）
  // ------------------------------------------------------------------
  var editorReadyTimer = null;
  var editorReadyT0 = 0;

  function watchEditorReady(tag) {
    if (editorReadyTimer !== null) {
      return;
    }
    editorReadyT0 = performance.now();
    var phase = 0; // 0: 等 loading 出现；1: 等 loading 消失
    var tries = 0;
    editorReadyTimer = setInterval(function () {
      tries++;
      var loadingVisible = false;
      var loadingEls = [];
      try {
        loadingEls = document.querySelectorAll('[class*="loading"]');
        for (var i = 0; i < loadingEls.length; i++) {
          var el = loadingEls[i];
          if (el && el.style && el.style.display !== 'none' && el.offsetParent !== null) {
            loadingVisible = true;
            break;
          }
        }
      } catch (e) {
        loadingVisible = false;
      }
      // 探针：前 2 次与 50 次打印 DOM 中 loading 元素详情（诊断检测目标）
      if (tries === 1 || tries === 2 || tries === 50) {
        var info = [];
        try {
          for (var j = 0; j < loadingEls.length; j++) {
            var le = loadingEls[j];
            info.push(String(le.className || le.id || '?').substring(0, 60) +
              '|visible=' + (le.offsetParent !== null));
          }
        } catch (e) {
          info.push('probe-error');
        }
        try {
          console.log('[tw-perf] loading-probe tries=' + tries + ' visible=' + loadingVisible +
            ' els=' + loadingEls.length + ' ' + JSON.stringify(info));
        } catch (e) {
          // ignore
        }
      }
      if (phase === 0) {
        if (loadingVisible) {
          phase = 1;
        } else if (tries > 100) {
          // 10s 未出现 loading：直接进入消失阶段（兼容无 loading 的加载路径）
          phase = 1;
        }
      } else {
        var menuBar = null;
        try {
          menuBar = document.querySelector('[class*="menu-bar"], [class*="menuBar"]');
        } catch (e) {
          menuBar = null;
        }
        if ((!loadingVisible && !!menuBar) || tries > 600) {
          // 60s 上限
          clearInterval(editorReadyTimer);
          editorReadyTimer = null;
          try {
            console.log('[tw-perf] editor-ready ' + tag + ' ms=' +
              Math.round((performance.now() - editorReadyT0) * 10) / 10 + ' tries=' + tries);
          } catch (e) {
            // ignore
          }
        }
      }
    }, 100);
  }

  // ------------------------------------------------------------------
  // 打开项目（shim -> native -> shim）
  // ------------------------------------------------------------------
  /**
   * native 打开项目成功回调。
   * @param {string} base64 项目文件内容
   * @param {string} fileName 文件名（含扩展名）
   * @param {string} fileId native 生成的桥接文件 id（保存时原样回传以覆盖原文件）
   */
  window.__twOnOpenProject = function (base64, fileName, fileId) {
    var p = pendingOpen;
    if (!p) {
      warn('unexpected __twOnOpenProject');
      return;
    }
    pendingOpen = null;
    if (typeof base64 !== 'string' || base64.length === 0) {
      p.reject(new Error('Empty project data'));
      return;
    }
    var id = (typeof fileId === 'string' && fileId.length > 0) ? fileId : ('twOpen_' + (++openCounter));
    var name = (typeof fileName === 'string' && fileName.length > 0) ? fileName : 'project.sb3';
    openedFiles[id] = { name: name, base64: base64, type: 'file' };
    savedHandles[id] = { name: name };
    log('open project:', id, name);
    p.resolve({ id: id, name: name });
  };

  /** native 原生解压打开成功回调：project.json 文本直推（renderer loadProject 自动识别 json，
   *  绕开 JSZip 解压；asset 由 native 拦截器按需提供）。
   *  @param {string} json project.json 内容
   *  @param {string} fileName 文件名（含扩展名）
   *  @param {string} fileId 桥接文件 id */
  window.__twOnOpenProjectNative = function (json, fileName, fileId) {
    var p = pendingOpen;
    if (!p) {
      // 非交互打开（文件关联/恢复点）：走 initialFileState 注入路径
      if (initialFileState === undefined) {
        var id2 = (typeof fileId === 'string' && fileId.length > 0) ? fileId : ('twOpen_' + (++openCounter));
        var name2 = (typeof fileName === 'string' && fileName.length > 0) ? fileName : 'project.sb3';
        openedFiles[id2] = { name: name2, json: json, type: 'file' };
        savedHandles[id2] = { name: name2 };
        initialFileState = { id: id2 };
        flushInitialFileResolvers();
        log('native zip open (inject):', id2, name2);
        watchEditorReady('native-zip-inject');
      }
      return;
    }
    pendingOpen = null;
    if (typeof json !== 'string' || json.length === 0) {
      p.reject(new Error('Empty project json'));
      return;
    }
    var id = (typeof fileId === 'string' && fileId.length > 0) ? fileId : ('twOpen_' + (++openCounter));
    var name = (typeof fileName === 'string' && fileName.length > 0) ? fileName : 'project.sb3';
    openedFiles[id] = { name: name, json: json, type: 'file' };
    savedHandles[id] = { name: name };
    log('native zip open:', id, name);
    watchEditorReady('native-zip');
    p.resolve({ id: id, name: name });
  };

  window.__twOnOpenProjectError = function (message) {
    var p = pendingOpen;
    if (!p) {
      return;
    }
    pendingOpen = null;
    var err = new Error(typeof message === 'string' ? message : 'Open cancelled');
    err.name = 'AbortError';
    p.reject(err);
  };

  // ------------------------------------------------------------------
  // 保存（写流 finish 后 native 回调）
  // ------------------------------------------------------------------
  /** @type {Object<string, Function>} 保存响应器（按桥接 id 分发，支持并发保存链路） */
  var saveResponders = {};
  /** 保存写流性能统计（fetch POST 直传通道耗时），__twOnSaveProject ok 时落盘 */
  var writePerfMs = 0;
  var writePerfChunks = 0;

  window.__twOnSaveProject = function (result, message, id) {
    var key = (typeof id === 'string' && id.length > 0) ? id : '__main__';
    var r = saveResponders[key];
    if (!r) {
      warn('unexpected __twOnSaveProject for id:', key);
      return;
    }
    delete saveResponders[key];
    if (result === 'ok') {
      // 保存成功：写流耗时落盘（经 onConsole 转发）
      try {
        console.log('[tw-perf-chunk] save ok id=' + key + ' ipcMs=' +
          Math.round(writePerfMs * 10) / 10 + ' chunks=' + writePerfChunks + ' total=' +
          Math.round((writePerfMs + (writePerfMs > 0 ? 0 : 0)) * 10) / 10);
      } catch (e) {
        // ignore
      }
      writePerfMs = 0;
      writePerfChunks = 0;
      r(null, null);
    } else if (result === 'cancel') {
      // 用户取消：按 responder 类型分流——
      //   写流（write）：上报失败（renderer 显示保存失败，避免"假保存成功"）
      //   下载/导出（download/addons）：静默结束（等价上游取消）
      if (r._twKind === 'write') {
        r({ name: 'SaveError', message: 'Save cancelled' }, null);
      } else {
        r(null, undefined);
      }
    } else {
      // 真实失败：回 error（普通对象，postMessage 可克隆；Error 实例无法克隆）
      r({ name: 'SaveError', message: typeof message === 'string' ? message : 'Save failed' }, null);
    }
  };

  // ------------------------------------------------------------------
  // EditorPreload 实现
  // ------------------------------------------------------------------
  var LOCALE_STRINGS = {
    'prompt.ok': 'OK',
    'prompt.cancel': 'Cancel',
    'in-app-about.desktop-settings': 'Desktop Settings',
    'in-app-about.privacy': 'Privacy Policy',
    'in-app-about.about': 'About',
    'in-app-about.source-code': 'Source Code'
  };

  /** Desktop Settings 页面文案（上游 src-main/l10n/en.json 提取，英文兜底） */
  var DESKTOP_STRINGS = {
    'desktop-settings.title': 'Desktop Settings',
    'desktop-settings.update-checker-not-allowed': 'Updates are managed by the store you installed the app from.',
    'desktop-settings.update-checker': 'Update Checker',
    'desktop-settings.notify-unstable': 'Notify me about unstable updates',
    'desktop-settings.notify-stable': 'Notify me about stable updates',
    'desktop-settings.notify-security': 'Notify me about security updates',
    'desktop-settings.notify-never': 'Never notify me about updates',
    'desktop-settings.disabled-updates': 'Disabling the update checker is not recommended as you will not be notified about security updates.',
    'desktop-settings.microphone': 'Selected Microphone',
    'desktop-settings.camera': 'Selected Camera',
    'desktop-settings.loading': 'Loading...',
    'desktop-settings.no-devices': 'No devices',
    'desktop-settings.error': 'Error: {error}',
    'desktop-settings.editor-must-be-open': 'Error: Open editor to configure devices',
    'desktop-settings.media-devices-changed': 'You may have to restart the application for microphone or camera changes to apply.',
    'desktop-settings.hardware-acceleration-when-available': 'Use graphics acceleration when available (requires restart)',
    'desktop-settings.hardware-acceleration': 'Use graphics acceleration (requires restart)',
    'desktop-settings.hardware-acceleration-disabled': 'Disabling graphics acceleration significantly reduces performance. Some projects can run over 100x slower as all rendering will be done by your CPU. This should only be done as a last resort if graphics acceleration is causing crashes.',
    'desktop-settings.background-throttling': 'Sleep hidden windows',
    'desktop-settings.background-throttling-disabled': 'Allowing hidden windows to remain active will result in higher CPU usage and lower battery life.',
    'desktop-settings.bypass-cors': 'Allow extensions to access any website',
    'desktop-settings.bypass-cors-enabled': 'This disables several web security features designed to protect you. Malicious projects or extensions will be able to access any website or device on your network.',
    'desktop-settings.spellchecker': 'Enable spell checker',
    'desktop-settings.exit-fullscreen-on-escape': 'Exit F11 fullscreen mode (not the fullscreen button in the editor) when pressing escape',
    'desktop-settings.rich-presence': 'Enable Rich Presence',
    'desktop-settings.rich-presence-unavailable': 'Rich Presence is not available in this version of the app',
    'desktop-settings.more-information': '(more information)',
    'desktop-settings.open-user-data': 'Open User Data',
    'desktop-settings.crash-dumps': 'Crash dump logging (requires restart)',
    'desktop-settings.open-crash-dumps': 'Open Crash Dumps',
    'desktop-settings.crash-dumps-none': 'Disabled',
    'desktop-settings.crash-dumps-local': 'Store on my computer (makes app start slightly slower)'
  };

  function getInitialFile() {
    return new Promise(function (resolve) {
      if (initialFileState !== undefined) {
        resolve(initialFileState === null ? null : initialFileState.id);
        return;
      }
      initialFileResolvers.push(resolve);
      if (!initialFileTimeout) {
        initialFileTimeout = setTimeout(function () {
          if (initialFileState === undefined) {
            initialFileState = null;
          }
          // 通知 native 决策已超时：用户稍后确认恢复时保留恢复点文件（本次推送不再被接受，
          // 数据留待下次启动恢复，防丢失）
          try {
            if (native && typeof native.onRestoreDecisionTimeout === 'function') {
              native.onRestoreDecisionTimeout();
            }
          } catch (e) {
            // ignore
          }
          flushInitialFileResolvers();
        }, INITIAL_FILE_TIMEOUT_MS);
      }
    });
  }

  function getFile(id) {
    return Promise.resolve().then(function () {
      var f = openedFiles[id];
      if (!f) {
        throw new Error('File "' + id + '" not found');
      }
      // 原生解压路径：project.json 文本直传（renderer loadProject 自动识别 json）
      if (f.json !== undefined) {
        return {
          name: f.name,
          type: f.type || 'file',
          data: f.json
        };
      }
      // bytes 模式（分块读取，避免再次 base64 解码峰值）
      if (f.bytes) {
        return {
          name: f.name,
          type: f.type || 'file',
          data: f.bytes
        };
      }
      return {
        name: f.name,
        type: f.type || 'file',
        data: base64ToBytes(f.base64)
      };
    });
  }

  // ------------------------------------------------------------------
  // 分块读取通道（native → web）：大文件分块拉取拼接
  //   __twOnChunkBegin(fileId, fileName, totalBytes)
  //   → 循环 native.takeChunk(fileId, idx)（按块数确定性拉取，每 8 块让出主线程）
  // ------------------------------------------------------------------
  // 块大小：16MB（实测 javaScriptProxy 大字符串传参 ~152ms/次，大块减少 IPC 次数；
  // 与 native EditorBridge.CHUNK_SIZE 必须一致）
  var CHUNK_READ_SIZE = 16 * 1024 * 1024;
  // 分块链路计时（IPC 调用 / atob 解码 / 字节拷贝），finishChunk 时 console 落盘
  var chunkPerf = { ipcMs: 0, atobMs: 0, copyMs: 0, chunks: 0 };

  window.__twOnChunkBegin = function (fileId, fileName, totalBytes) {
    if (typeof fileId !== 'string' || fileId.length === 0 || typeof totalBytes !== 'number' ||
      totalBytes <= 0 || totalBytes > 536870912) {
      // 超 512MB 拒绝（web 内存保护）
      failChunk(fileId, new Error('File too large'));
      return;
    }
    var name = (typeof fileName === 'string' && fileName.length > 0) ? fileName : 'project.sb3';

    // 首选：onInterceptRequest 同源 fetch 直读（该通道实测 ~720MB/s，远高于 javaScriptProxy 字符串 ~27MB/s）
    // 大文件（>32MB）并发分片拉取（4 片），小文件单次
    var tFetch0 = performance.now();
    var PARTS = 8;
    var promises = [];
    if (totalBytes > 32 * 1024 * 1024) {
      var partSize = Math.ceil(totalBytes / PARTS);
      for (var p = 0; p < PARTS; p++) {
        var pStart = p * partSize;
        var pLen = Math.min(partSize, totalBytes - pStart);
        if (pLen <= 0) {
          break;
        }
        (function (pi, ps, pl) {
          promises.push(
            fetch('https://turbowarp.local/chunkread/' + fileId + '/' + ps + '/' + pl)
              .then(function (res) {
                if (!res.ok) {
                  throw new Error('part ' + pi + ' status ' + res.status);
                }
                return res.arrayBuffer();
              })
              .then(function (buf) {
                return { p: pi, buf: buf };
              })
          );
        })(p, pStart, pLen);
      }
    } else {
      promises.push(
        fetch('https://turbowarp.local/chunkread/' + fileId)
          .then(function (res) {
            if (!res.ok) {
              throw new Error('chunkread fetch status ' + res.status);
            }
            return res.arrayBuffer();
          })
          .then(function (buf) {
            return { p: 0, buf: buf };
          })
      );
    }
    Promise.all(promises)
      .then(function (parts) {
        var bytes = new Uint8Array(totalBytes);
        for (var i = 0; i < parts.length; i++) {
          var part = parts[i];
          bytes.set(new Uint8Array(part.buf), part.p * partSize);
        }
        if (bytes.length !== totalBytes) {
          throw new Error('fetch length mismatch ' + bytes.length + ' vs ' + totalBytes);
        }
        chunkPerf.ipcMs = performance.now() - tFetch0;
        chunkPerf.chunks = parts.length;
        chunkPerf.fast = true;
        finishChunk(fileId, name, bytes);
      })
      .catch(function (err) {
        // 降级：takeChunk base64 分块（旧通道）
        log('chunkread fetch failed, fallback chunk:', err && err.message);
        pullChunks(fileId, name, totalBytes);
      });
  };

  /** 降级通道：takeChunk base64 分块拉取 */
  function pullChunks(fileId, fileName, totalBytes) {
    if (!native || typeof native.takeChunk !== 'function') {
      failChunk(fileId, new Error('Native bridge unavailable'));
      return;
    }
    var bytes = new Uint8Array(totalBytes);
    var next = 0;
    var totalChunks = Math.ceil(totalBytes / CHUNK_READ_SIZE);

    function pull() {
      try {
        for (var i = 0; i < 8; i++) {
          if (next >= totalChunks) {
            finishChunk(fileId, fileName, bytes);
            return;
          }
          var t0 = performance.now();
          var b64 = native.takeChunk(fileId, next);
          chunkPerf.ipcMs += performance.now() - t0;
          if (typeof b64 !== 'string' || b64.length === 0) {
            failChunk(fileId, new Error('Chunk fetch failed at ' + next));
            return;
          }
          var bin;
          var t1 = performance.now();
          try {
            bin = atob(b64);
          } catch (e) {
            failChunk(fileId, e);
            return;
          }
          chunkPerf.atobMs += performance.now() - t1;
          var base = next * CHUNK_READ_SIZE;
          var t3 = performance.now();
          for (var j = 0; j < bin.length; j++) {
            bytes[base + j] = bin.charCodeAt(j);
          }
          chunkPerf.copyMs += performance.now() - t3;
          chunkPerf.chunks++;
          next++;
        }
        setTimeout(pull, 0);
      } catch (e) {
        failChunk(fileId, e);
      }
    }

    log('chunk begin (fallback):', fileId, fileName, totalBytes);
    pull();
  }

  function finishChunk(fileId, fileName, bytes) {
    // 分块链路耗时落盘（经 onConsole 转发到 perf.log）
    try {
      console.log('[tw-perf-chunk]', fileId, JSON.stringify(chunkPerf), 'bytes=' + bytes.length);
    } catch (e) {
      // ignore
    }
    openedFiles[fileId] = {
      name: fileName,
      type: 'file',
      bytes: bytes
    };
    if (pendingOpen) {
      var p = pendingOpen;
      pendingOpen = null;
      savedHandles[fileId] = { name: fileName };
      log('chunk open done:', fileId, fileName);
      watchEditorReady('chunk');
      p.resolve({ id: fileId, name: fileName });
    } else if (initialFileState === undefined) {
      // 恢复/文件关联注入：通知 native 拉取完成（恢复点场景删除对应文件）
      savedHandles[fileId] = { name: fileName };
      initialFileState = { id: fileId };
      flushInitialFileResolvers();
      try {
        if (native && typeof native.chunkApplied === 'function') {
          native.chunkApplied(fileId);
        }
      } catch (e) {
        // ignore
      }
      log('chunk restore done:', fileId, fileName);
    } else {
      // 非预期（页面已决）：仅缓存
      log('chunk cached (late):', fileId, fileName);
    }
  }

  function failChunk(fileId, err) {
    warn('chunk failed:', fileId, err && err.message);
    // 触发 native 侧清理分块源状态（越界 takeChunk → native delete）
    try {
      if (native && typeof native.takeChunk === 'function') {
        native.takeChunk(fileId, 999999999);
      }
    } catch (e) {
      // ignore
    }
    if (pendingOpen) {
      var p = pendingOpen;
      pendingOpen = null;
      var e = new Error('Failed to read project');
      e.name = 'AbortError';
      p.reject(e);
    } else if (initialFileState === undefined) {
      initialFileState = null;
      flushInitialFileResolvers();
    }
  }

  function showOpenFilePicker() {
    return new Promise(function (resolve, reject) {
      if (!native || typeof native.openProject !== 'function') {
        reject(new Error('Native bridge unavailable'));
        return;
      }
      if (pendingOpen) {
        reject(new Error('Picker already open'));
        return;
      }
      pendingOpen = { resolve: resolve, reject: reject };
      try {
        native.openProject();
      } catch (e) {
        pendingOpen = null;
        reject(e);
        return;
      }
      // 安全兜底：桥接异常时避免加载态卡死
      setTimeout(function () {
        if (pendingOpen) {
          pendingOpen = null;
          var err = new Error('Open timed out');
          err.name = 'AbortError';
          reject(err);
        }
      }, 120000);
    });
  }

  // 保存路径选择挂起（showSaveFilePicker 阶段弹框；与上游一致，取消发生在保存流程开始前）
  var pendingSavePicks = {};

  /** native 路径选择成功回调：注册句柄，resolve 给 renderer（写流 finish 时直接覆盖写免弹框） */
  window.__twOnSavePathPicked = function (id, pickedName) {
    var p = pendingSavePicks[id];
    if (!p) {
      warn('unexpected __twOnSavePathPicked:', id);
      return;
    }
    delete pendingSavePicks[id];
    var name = (typeof pickedName === 'string' && pickedName.length > 0) ? pickedName : 'project.sb3';
    savedHandles[id] = { name: name };
    log('save path picked:', id, name);
    p.resolve({ id: id, name: name });
  };

  /** native 路径选择取消回调：AbortError → renderer 静默（与上游 showSaveFilePicker 返回 null 等价） */
  window.__twOnSavePathCancelled = function (id) {
    var p = pendingSavePicks[id];
    if (!p) {
      return;
    }
    delete pendingSavePicks[id];
    var err = new Error('Save cancelled');
    err.name = 'AbortError';
    p.reject(err);
  };

  function showSaveFilePicker(suggestedName) {
    var id = 'twSave_' + (++saveCounter);
    var name = (typeof suggestedName === 'string' && suggestedName.length > 0)
      ? suggestedName
      : 'project.sb3';
    return new Promise(function (resolve, reject) {
      if (!native || typeof native.selectSavePath !== 'function') {
        // 降级：无桥接时回退旧行为（立即 resolve，写流 finish 时再弹框）
        savedHandles[id] = { name: name };
        resolve({ id: id, name: name });
        return;
      }
      pendingSavePicks[id] = { resolve: resolve, reject: reject };
      try {
        native.selectSavePath(name, id);
      } catch (e) {
        delete pendingSavePicks[id];
        savedHandles[id] = { name: name };
        resolve({ id: id, name: name });
        return;
      }
      // 安全兜底：native 异常时避免挂起
      setTimeout(function () {
        if (pendingSavePicks[id]) {
          delete pendingSavePicks[id];
          var err = new Error('Save pick timed out');
          err.name = 'AbortError';
          reject(err);
        }
      }, 120000);
    });
  }

  function openDesktopSettings() {
    try {
      openDesktopSettingsFrame();
    } catch (e) {
      warn('openDesktopSettings failed', e);
    }
    return Promise.resolve();
  }

  // ------------------------------------------------------------------
  // MessageChannel 写流（renderer 保存链路核心协议）
  // 安全：仅接受顶层页面自身（e.source === window 且同源）的消息，
  // 拒绝扩展 iframe / 其他来源伪造的写流请求
  // ------------------------------------------------------------------
  window.addEventListener('message', function (e) {
    if (e.source !== window || e.origin !== window.origin) {
      return;
    }
    var data = e.data;
    if (!data || typeof data.ipcStartWriteStream !== 'string') {
      return;
    }
    if (!e.ports || e.ports.length === 0) {
      warn('write stream without port');
      return;
    }
    handleWriteStream(data.ipcStartWriteStream, e.ports[0]);
  });

  // ------------------------------------------------------------------
  // 分块保存（写流转发）：saveChunkPrepare → Ready → 逐块 saveChunkAppend → End/Abort
  // 全局回调按 id 分发（支持并发写流：编辑器保存 + 导出等）
  // ------------------------------------------------------------------
  var chunkStreams = {};

  window.__twOnSaveChunkReady = function (chunkId) {
    var s = chunkStreams[chunkId];
    if (s && s.onReady) {
      s.onReady();
    }
  };

  window.__twOnSaveChunkFailed = function (chunkId, message) {
    var s = chunkStreams[chunkId];
    if (s && s.onFailed) {
      s.onFailed(typeof message === 'string' ? message : 'Save failed');
    }
  };

  function handleWriteStream(id, port) {
    var handle = savedHandles[id];
    if (!handle) {
      try {
        port.postMessage({ error: 'Unknown file id: ' + id });
      } catch (e) {
        // ignore
      }
      return;
    }
    var chunks = [];
    var total = 0;
    var chunkMode = !!(native && typeof native.saveChunkPrepare === 'function');
    var prepared = false;
    var ready = false;
    var finished = false;
    var pendingFinishId = null;
    var prepareTimer = null;

    function respondOk(msgId) {
      try {
        port.postMessage({ response: { id: msgId, result: undefined } });
      } catch (e) {
        // ignore
      }
    }

    function respondError(msgId, err) {
      try {
        port.postMessage({ error: err });
      } catch (e) {
        // ignore
      }
    }

    // 写缓冲合并：renderer 小块（~1MB）攒到 WRITE_FLUSH_SIZE 才发一次 fetch POST
    // （每次 fetch 固定开销 ~30ms，合并后 90MB 从 85 次 → 6 次）
    var WRITE_FLUSH_SIZE = 16 * 1024 * 1024;
    var writeBufParts = [];
    var writeBufTotal = 0;
    var writeChain = Promise.resolve(true);

    function fetchPost(data) {
      // 快通道：同源 fetch POST（WebSchemeHandler 读 body 写临时文件，绕开 base64 桥接瓶颈）
      if (typeof fetch === 'function') {
        var t0 = performance.now();
        return fetch('https://turbowarp.local/chunkwrite/' + id, {
          method: 'POST',
          body: data,
          headers: { 'Content-Type': 'application/octet-stream' }
        }).then(function (res) {
          writePerfMs += performance.now() - t0;
          writePerfChunks++;
          if (!res.ok) {
            throw new Error('chunkwrite status ' + res.status);
          }
          return true;
        }).catch(function () {
          // 降级：base64（旧通道）
          try {
            var b64 = bytesToBase64(data);
            return native.saveChunkAppend(id, b64) === true;
          } catch (e) {
            return false;
          }
        });
      }
      try {
        var b64 = bytesToBase64(data);
        if (typeof native.saveChunkAppend === 'function') {
          return native.saveChunkAppend(id, b64) === true;
        }
      } catch (e) {
        // fallthrough
      }
      return false;
    }

    /** 将当前缓冲入队（串行链保证顺序写）；入队即固定数据，abort 只清未入队部分 */
    function enqueueFlush() {
      if (writeBufTotal === 0) {
        return writeChain;
      }
      var data = concatBytes(writeBufParts, writeBufTotal);
      writeBufParts = [];
      writeBufTotal = 0;
      writeChain = writeChain.then(function (ok) {
        if (!ok) {
          return false;
        }
        return fetchPost(data);
      }).then(function (ok) {
        if (!ok) {
          abortFlow('Write failed');
        }
        return ok;
      });
      return writeChain;
    }

    /** 同步收下 renderer 块：攒缓冲（满则入队 flush）；返回 true（响应立即，写入延迟串行） */
    function appendChunk(chunk) {
      writeBufParts.push(chunk);
      writeBufTotal += (chunk.byteLength || chunk.length || 0);
      if (writeBufTotal >= WRITE_FLUSH_SIZE) {
        enqueueFlush();
      }
      return true;
    }

    function abortFlow(message) {
      if (finished) {
        return;
      }
      finished = true;
      delete chunkStreams[id];
      pendingFinishId = null;
      prepared = false;
      ready = false;
      chunks.length = 0;
      writeBufParts = [];
      writeBufTotal = 0;
      if (prepareTimer) {
        clearTimeout(prepareTimer);
        prepareTimer = null;
      }
      var responded = false;
      var responder = function (err) {
        if (responded) {
          return;
        }
        responded = true;
        delete saveResponders[id];
        respondError(null, err || { name: 'SaveError', message: message || 'Save failed' });
      };
      saveResponders[id] = responder;
      saveResponders[id]._twKind = 'write';
      try {
        window.__twOnSaveProject('cancel', message || 'Save failed', id);
      } catch (e) {
        // ignore
      }
      try {
        if (typeof native.saveChunkAbort === 'function') {
          native.saveChunkAbort(id);
        }
      } catch (e) {
        // ignore
      }
    }

    function flushBuffered() {
      // preparing 期间攒的块转入写缓冲并整体入队（串行链）
      for (var i = 0; i < chunks.length; i++) {
        writeBufParts.push(chunks[i]);
        writeBufTotal += (chunks[i].byteLength || chunks[i].length || 0);
      }
      chunks.length = 0;
      total = 0;
      enqueueFlush();
      return writeChain;
    }

    // 发起 prepare（首个 write 或零写 finish 均会触发；preparing 超时兜底）
    function ensurePrepared() {
      if (prepared) {
        return;
      }
      prepared = true;
      chunkStreams[id] = {
        onReady: function () {
          ready = true;
          if (prepareTimer) {
            clearTimeout(prepareTimer);
            prepareTimer = null;
          }
          flushBuffered().then(function (ok) {
            if (!ok) {
              return;
            }
            if (pendingFinishId !== null) {
              var mId = pendingFinishId;
              pendingFinishId = null;
              try {
                native.saveChunkEnd(id);
                registerWriteResponder(mId);
                finished = true;
                delete chunkStreams[id];
              } catch (e) {
                abortFlow('Save failed');
              }
            }
          });
        },
        onFailed: function (message) {
          // 路径选择取消/失败：中止保存（显示保存失败，诚实语义）
          abortFlow(message);
        }
      };
      try {
        native.saveChunkPrepare(id, handle.name);
      } catch (e) {
        // prepare 抛异常：降级旧路径（攒齐 → finishSave）
        chunkMode = false;
        ready = false;
        prepared = false;
        delete chunkStreams[id];
        return;
      }
      // preparing 超时（native 无回调）：中止，避免挂起
      prepareTimer = setTimeout(function () {
        if (!ready && !finished && prepared) {
          abortFlow('Save timed out');
        }
      }, 120000);
    }

    function registerWriteResponder(msgId) {
      var responded = false;
      var responder = function (err, result) {
        if (responded) {
          return;
        }
        responded = true;
        if (responder._twTimer) {
          clearTimeout(responder._twTimer);
          responder._twTimer = null;
        }
        delete saveResponders[id];
        try {
          if (err) {
            port.postMessage({ error: err });
          } else {
            port.postMessage({ response: { id: msgId, result: result } });
          }
        } catch (e) {
          // ignore
        }
      };
      responder._twKind = 'write';
      // 300s 超时兜底（与旧路径 finishSave 对称）：回调丢失时避免保存指示永久挂起
      responder._twTimer = setTimeout(function () {
        if (saveResponders[id] === responder) {
          delete saveResponders[id];
          try {
            port.postMessage({ error: { name: 'SaveError', message: 'Save timed out' } });
          } catch (e) {
            // ignore
          }
        }
      }, 300000);
      saveResponders[id] = responder;
    }

    port.onmessage = function (event) {
      var msg = event.data;
      try {
        if (msg && msg.write !== undefined && msg.write !== null) {
          if (chunkMode) {
            if (!ready) {
              // preparing：缓冲（块小），首个块发起 prepare
              chunks.push(msg.write);
              total += (msg.write.byteLength || msg.write.length || 0);
              ensurePrepared();
            } else {
              // 同步收下（攒缓冲，满 16MB 入队 flush）；响应立即，renderer 流控继续
              if (!appendChunk(msg.write)) {
                abortFlow('Write failed');
                return;
              }
            }
          } else {
            chunks.push(msg.write);
            total += (msg.write.byteLength || msg.write.length || 0);
          }
          respondOk(msg.id);
        } else if (msg && msg.finish) {
          if (chunkMode && ready) {
            // 剩余缓冲入队 → 排空后落定
            enqueueFlush();
            writeChain.then(function (ok) {
              if (!ok || finished) {
                return;
              }
              finished = true;
              delete chunkStreams[id];
              try {
                native.saveChunkEnd(id);
                registerWriteResponder(msg.id);
              } catch (e) {
                respondError(msg.id, { name: 'SaveError', message: 'Save failed' });
              }
            });
          } else if (chunkMode && !ready) {
            // 等待 prepare 完成（零写流也发起 prepare，避免永久挂起）
            pendingFinishId = msg.id;
            ensurePrepared();
          } else {
            var data = concatBytes(chunks, total);
            chunks.length = 0;
            finishSave(handle, data, msg.id, port, id);
          }
        } else if (msg && msg.abort) {
          if (chunkMode) {
            abortFlow('Save cancelled');
          } else {
            chunks.length = 0;
            total = 0;
            respondOk(msg.id);
          }
        } else {
          throw new Error('Unknown write stream message');
        }
      } catch (err) {
        try {
          port.postMessage({ error: String((err && err.message) || err) });
        } catch (e2) {
          // ignore
        }
      }
    };
  }
  function finishSave(handle, data, msgId, port, id) {
    if (!native || typeof native.saveProject !== 'function') {
      port.postMessage({ error: 'Native bridge unavailable' });
      return;
    }
    var b64;
    try {
      b64 = bytesToBase64(data);
    } catch (e) {
      port.postMessage({ error: String((e && e.message) || e) });
      return;
    }

    var responded = false;
    var responder = function (err, result) {
      if (responded) {
        return;
      }
      responded = true;
      if (responder._twTimer) {
        clearTimeout(responder._twTimer);
        responder._twTimer = null;
      }
      try {
        if (err) {
          port.postMessage({ error: err });
        } else {
          port.postMessage({ response: { id: msgId, result: result } });
        }
      } catch (e) {
        // ignore
      }
    };
    // 写流保存：取消也按失败上报（renderer 显示保存失败，避免"假保存成功"）
    responder._twKind = 'write';

    saveResponders[id] = responder;
    // 超时兜底：native 异常不回包时避免挂起（保存指示卡死）
    responder._twTimer = setTimeout(function () {
      if (saveResponders[id] === responder) {
        delete saveResponders[id];
        try {
          port.postMessage({ error: { name: 'SaveError', message: 'Save timed out' } });
        } catch (e) {
          // ignore
        }
      }
    }, 300000);
    try {
      // 第三个参数 id：用于「保存到原文件」（覆盖打开/保存过的文件，native 免弹窗）
      native.saveProject(b64, handle.name, id);
    } catch (e) {
      delete saveResponders[id];
      clearTimeout(responder._twTimer);
      responder(String((e && e.message) || e), null);
    }
  }

  // ------------------------------------------------------------------
  // 设置读取（native preferences，JSON 编码）
  // ------------------------------------------------------------------
  function nativeGetSetting(key) {
    try {
      if (!native || typeof native.getSetting !== 'function') {
        return undefined;
      }
      var raw = native.getSetting(key);
      if (raw === undefined || raw === null || raw === '') {
        return undefined;
      }
      try {
        return JSON.parse(raw);
      } catch (e) {
        return raw;
      }
    } catch (e) {
      return undefined;
    }
  }

  // ------------------------------------------------------------------
  // 定时恢复点推送（native 沙箱恢复点；上游 IndexedDB 恢复点并存）
  // ------------------------------------------------------------------
  function readRestoreSettings() {
    var enabled = nativeGetSetting('autosave_enabled');
    var intervalRaw = nativeGetSetting('restore_interval_sec');
    var interval = parseInt(intervalRaw, 10);
    if (isNaN(interval) || interval <= 0) {
      interval = 30;
    }
    return {
      enabled: enabled === undefined ? true : !!enabled,
      intervalSec: interval
    };
  }

  function syncRestoreSchedule() {
    var s = readRestoreSettings();
    var changed = (s.enabled !== cachedAutosaveEnabled) || (s.intervalSec !== cachedIntervalSec);
    cachedAutosaveEnabled = s.enabled;
    cachedIntervalSec = s.intervalSec;

    // 与上游编辑器内恢复点系统同步（localStorage；-1 = 关闭）
    try {
      localStorage.setItem('tw:restore-point-interval', s.enabled ? String(s.intervalSec * 1000) : '-1');
    } catch (e) {
      // ignore
    }

    if (!changed) {
      return;
    }
    if (restoreTimer) {
      clearInterval(restoreTimer);
      restoreTimer = null;
    }
    if (!s.enabled || s.intervalSec <= 0) {
      return;
    }
    restoreTimer = setInterval(function () {
      pushRestorePoint();
    }, s.intervalSec * 1000);
    log('restore schedule:', s.intervalSec + 's enabled=' + s.enabled);
  }

  function pushRestorePoint() {
    syncRestoreSchedule();
    if (!exportForPackager || !native) {
      return;
    }
    var promise;
    try {
      promise = exportForPackager();
    } catch (e) {
      return;
    }
    if (!promise || typeof promise.then !== 'function') {
      return;
    }
    promise.then(function (res) {
      if (!res || !res.data) {
        return;
      }
      var bytes;
      try {
        bytes = new Uint8Array(res.data);
      } catch (e) {
        return;
      }
      // 分块写入恢复点（大快照不整体过桥）
      if (typeof native.restoreChunkBegin === 'function') {
        var rid;
        try {
          rid = native.restoreChunkBegin();
        } catch (e) {
          rid = '';
        }
        if (rid !== '') {
          var RP_CHUNK = 4 * 1024 * 1024;
          try {
            for (var off = 0; off < bytes.length; off += RP_CHUNK) {
              var b64 = bytesToBase64(bytes.subarray(off, Math.min(off + RP_CHUNK, bytes.length)));
              if (native.restoreChunkAppend(rid, b64) === false) {
                try {
                  native.restoreChunkAbort(rid);
                } catch (e2) {
                  // ignore
                }
                return;
              }
            }
            native.restoreChunkEnd(rid);
          } catch (e) {
            try {
              native.restoreChunkAbort(rid);
            } catch (e3) {
              // ignore
            }
          }
          return;
        }
      }
      // 旧路径（无分块桥）
      try {
        if (typeof native.saveRestorePoint === 'function') {
          native.saveRestorePoint(bytesToBase64(bytes));
        }
      } catch (e) {
        // ignore
      }
    }).catch(function () {
      // 静默：编辑器未就绪 / 快照失败时跳过本次
    });
  }

  // ------------------------------------------------------------------
  // 子页面（addons 设置 / desktop settings）内嵌全屏 iframe，避免导航导致编辑器状态丢失
  // ------------------------------------------------------------------
  function openChildFrame(frameId, url, search) {
    // 先移除全部 tw-* 子 frame（多页面叠加时只留最新的一个，避免 Back 露出下层）
    var olds = document.querySelectorAll('iframe[id^="tw-"]');
    for (var i = 0; i < olds.length; i++) {
      if (olds[i].parentNode) {
        olds[i].parentNode.removeChild(olds[i]);
      }
    }
    var frame = document.createElement('iframe');
    frame.id = frameId;
    var src = url;
    if (typeof search === 'string' && search.length > 0) {
      // 上游 addons 窗口用 #fragment 传搜索词（消费 location.hash）；?search= 不被识别
      src += '#' + encodeURIComponent(search);
    }
    frame.src = src;
    frame.style.cssText =
      'position:fixed;top:0;left:0;width:100%;height:100%;border:0;' +
      'z-index:2147483647;background:#ffffff;';
    document.body.appendChild(frame);
    log('child frame opened:', src);
  }

  function openAddonsFrame(search) {
    openChildFrame('tw-addons-frame', 'https://turbowarp.local/addons/addons.html', search);
  }

  function openDesktopSettingsFrame() {
    openChildFrame('tw-desktop-frame', 'https://turbowarp.local/desktop-settings.html', '');
  }

  function openPrivacyFrame() {
    openChildFrame('tw-privacy-frame', 'https://turbowarp.local/privacy.html', '');
  }

  function openAboutFrame() {
    openChildFrame('tw-about-frame', 'https://turbowarp.local/about.html', '');
  }

  // 隐私页内「open desktop settings」链接：关闭隐私页并打开桌面设置页
  window.addEventListener('message', function (e) {
    var d = e.data;
    if (!d || d.type !== 'tw-open-desktop-settings') {
      return;
    }
    if (e.origin !== window.origin) {
      return;
    }
    var privacyFrame = document.getElementById('tw-privacy-frame');
    if (!privacyFrame || e.source !== privacyFrame.contentWindow) {
      return;
    }
    if (privacyFrame.parentNode) {
      privacyFrame.parentNode.removeChild(privacyFrame);
    }
    openDesktopSettingsFrame();
  });

  // 子页（addons / desktop settings / privacy / about iframe）请求关闭 → 移除 iframe（编辑器状态保留）。
  // 安全：仅接受对应 iframe（同源）的关闭请求；通用遍历所有 tw-* 子 frame
  window.addEventListener('message', function (e) {
    var d = e.data;
    if (!d || d.type !== 'tw-child-close') {
      return;
    }
    if (e.origin !== window.origin) {
      return;
    }
    var frames = document.querySelectorAll('iframe[id^="tw-"]');
    var frame = null;
    for (var i = 0; i < frames.length; i++) {
      if (e.source === frames[i].contentWindow) {
        frame = frames[i];
        break;
      }
    }
    if (!frame) {
      return;
    }
    if (frame.parentNode) {
      frame.parentNode.removeChild(frame);
    }
    log('child frame closed:', frame.id);
  });

  // ------------------------------------------------------------------
  // addons iframe 导出设置 → native 保存（跨帧转发）
  //   addons 页调 AddonsPreload.exportSettings(json) → postMessage 到父页
  //   → 父页调 native.saveProject（复用 __twOnSaveProject 回调链）
  //   → 结果 postMessage 回传给 iframe 的 Promise
  // ------------------------------------------------------------------
  var exportCounter = 0;
  var pendingExports = {}; // 仅 addons 页（iframe）使用：reqId -> {resolve, reject}

  function utf8ToBase64(str) {
    return btoa(unescape(encodeURIComponent(str)));
  }

  /**
   * Enhanced full screen addon 是否启用（addon id: fullscreen）。
   * 设置存储于 localStorage['tw:addons']，格式 {addonId: {enabled, ...settings}}。
   * 未启用时全屏按钮 = scratch-gui 页面内舞台全屏（窗口不应变化）。
   */
  function isEnhancedFullScreenEnabled() {
    try {
      var raw = localStorage.getItem('tw:addons');
      if (!raw) {
        return false;
      }
      var obj = JSON.parse(raw);
      var s = obj['fullscreen'];
      return !!(s && s.enabled);
    } catch (e) {
      return false;
    }
  }

  // 顶层（gui 页）处理 addons iframe 的保存请求。
  // 安全：仅接受 addons iframe（同源）；响应器按 reqId 注册（多槽，与编辑器写流保存并发安全）
  window.addEventListener('message', function (e) {
    var d = e.data;
    if (!d || d.type !== 'tw-native-save') {
      return;
    }
    var frame = document.getElementById('tw-addons-frame');
    if (!frame || e.source !== frame.contentWindow || e.origin !== window.origin) {
      warn('tw-native-save rejected: bad source');
      return;
    }
    if (typeof d.payload !== 'string' || typeof d.reqId !== 'string' || d.reqId.length === 0) {
      return;
    }
    if (!native || typeof native.saveProject !== 'function') {
      try {
        e.source.postMessage({
          type: 'tw-save-result', reqId: d.reqId, result: 'error', message: 'Native bridge unavailable'
        }, '*');
      } catch (e2) {
        // ignore
      }
      return;
    }
    // 按 reqId 注册响应器（__twOnSaveProject(result, msg, id) 分发），结果转发回 iframe。
    // addons 导出：取消按成功结束（静默，与上游一致）
    saveResponders[d.reqId] = function (err) {
      var outcome = 'ok';
      var message = '';
      if (err) {
        outcome = (err && err.name === 'AbortError') ? 'cancel' : 'error';
        message = String((err && err.message) || err);
      }
      try {
        e.source.postMessage({ type: 'tw-save-result', reqId: d.reqId, result: outcome, message: message }, '*');
      } catch (e2) {
        // ignore
      }
    };
    saveResponders[d.reqId]._twKind = 'addons';
    try {
      native.saveProject(d.payload, typeof d.name === 'string' ? d.name : 'file.json', d.reqId);
    } catch (e3) {
      delete saveResponders[d.reqId];
      try {
        e.source.postMessage({
          type: 'tw-save-result', reqId: d.reqId, result: 'error', message: String(e3)
        }, '*');
      } catch (e4) {
        // ignore
      }
    }
  });

  // ------------------------------------------------------------------
  // addons / desktop-settings 页面模式（iframe 内运行的独立页面）
  //   - 注入「← Back」返回按钮（postMessage 通知父页关闭）
  //   - 覆盖 window.close（等价 Electron 关窗语义）
  //   - 定义 AddonsPreload / DesktopSettingsPreload（上游 preload 等价面）
  //   - 恢复点定时器仅在顶层 gui 页启动（见 IIFE 末尾）
  // ------------------------------------------------------------------
  function setupAddonsPageMode() {
    var path = window.location.pathname || '';
    var isAddons = path.indexOf('/addons/') !== -1 || path.indexOf('addons.html') !== -1;
    var isDesktop = path.indexOf('desktop-settings') !== -1;
    var isPrivacy = path.indexOf('privacy.html') !== -1;
    var isAbout = path.indexOf('about.html') !== -1;
    if (!isAddons && !isDesktop && !isPrivacy && !isAbout) {
      return;
    }
    var inFrame = window.self !== window.top;

    function persistSetting(key, value) {
      try {
        if (native && typeof native.setSetting === 'function') {
          native.setSetting(key, JSON.stringify(value));
        }
      } catch (e) {
        // ignore
      }
    }

    function notifyUnsupported(featureName) {
      try {
        if (window.PromptsPreload && typeof window.PromptsPreload.alert === 'function') {
          window.PromptsPreload.alert(featureName + ' is not supported on HarmonyOS');
        }
      } catch (e) {
        // ignore
      }
    }

    if (isAddons) {
      // AddonsPreload（上游 src-preload/addons.js 等价面）
      window.AddonsPreload = {
      exportSettings: function (settings) {
        var json = String(settings);
        if (inFrame) {
          // iframe：postMessage 请求父页转 native 保存，等待 tw-save-result
          var reqId = 'twExp_' + (++exportCounter);
          return new Promise(function (resolve, reject) {
            pendingExports[reqId] = { resolve: resolve, reject: reject };
            try {
              window.parent.postMessage({
                type: 'tw-native-save',
                payload: utf8ToBase64(json),
                name: 'addons-settings.json',
                reqId: reqId
              }, '*');
            } catch (e) {
              delete pendingExports[reqId];
              reject(e);
            }
          });
        }
        // 顶层兜底（独立打开 addons.html 场景）：直接走 native，响应器按 reqId 注册
        if (!native || typeof native.saveProject !== 'function') {
          return Promise.reject(new Error('Native bridge unavailable'));
        }
        var topReqId = 'twExpTop_' + (++exportCounter);
        return new Promise(function (resolve, reject) {
          saveResponders[topReqId] = function (err) {
            delete saveResponders[topReqId];
            if (err && err.name !== 'AbortError') {
              reject(err);
            } else {
              resolve();
            }
          };
          saveResponders[topReqId]._twKind = 'addons';
          try {
            native.saveProject(utf8ToBase64(json), 'addons-settings.json', topReqId);
          } catch (e) {
            delete saveResponders[topReqId];
            reject(e);
          }
        });
      }
      };
    }

    if (isPrivacy) {
      // PrivacyPreload（上游 src-preload/privacy.js 等价面）
      window.PrivacyPreload = {
        isUpdateCheckerAllowed: function () {
          // HarmonyOS 无更新检查能力（与 updateCheckerAllowed=false 一致）
          return false;
        },
        openDesktopSettings: function () {
          // 通知父页：关闭隐私页并打开桌面设置页（上游为打开新窗口）
          try {
            window.parent.postMessage({ type: 'tw-open-desktop-settings' }, '*');
          } catch (e) {
            // ignore
          }
          return Promise.resolve();
        }
      };
    }

    if (isAbout) {
      // 上游版本（构建期生成 upstream-info.json，同步 XHR 读取；About 页同步初始化需要）
      var upstreamVersion = '1.16.0';
      try {
        var xhr = new XMLHttpRequest();
        xhr.open('GET', 'https://turbowarp.local/upstream-info.json', false);
        xhr.send();
        if (xhr.status === 200 && xhr.responseText) {
          var upstreamInfo = JSON.parse(xhr.responseText);
          if (upstreamInfo && typeof upstreamInfo.version === 'string' && upstreamInfo.version.length > 0) {
            upstreamVersion = upstreamInfo.version;
          }
        }
      } catch (e) {
        // ignore
      }

      // AboutPreload（上游 src-preload/about.js 等价面）
      window.AboutPreload = {
        getInfo: function () {
          var chrome = '0';
          try {
            var m = navigator.userAgent.match(/Chrome\/(\d+)/);
            if (m) {
              chrome = m[1];
            }
          } catch (e) {
            // ignore
          }
          return {
            // 版本显示为「基于的上游 TurboWarp 版本」
            version: upstreamVersion,
            dist: 'HarmonyOS (based on TurboWarp v' + upstreamVersion + ')',
            electron: 'HarmonyOS (ArkWeb ' + chrome + ')',
            platform: 'ohos',
            arch: 'x64'
          };
        }
      };
    }

    if (isDesktop) {
      // DesktopSettingsPreload（上游 src-preload/desktop-settings.js 等价面）。
      // HarmonyOS 能力映射：可持久化选项经 native 存储（重启保持，部分项由系统决定实际不生效）；
      // 更新检查/Rich Presence/崩溃转储/媒体设备选择不可用（settings 字段驱动页面降级展示）
      window.DesktopSettingsPreload = {
        init: function () {
          var settings = {
            updateCheckerAllowed: false,
            updateChecker: 'never',
            microphone: '',
            camera: '',
            hardwareAcceleration: true,
            backgroundThrottling: false,
            bypassCORS: true,
            spellchecker: false,
            exitFullscreenOnEscape: true,
            richPresenceAvailable: false,
            richPresence: false,
            crashDumps: 'none'
          };
          try {
            var ha = nativeGetSetting('desktop_hardware_acceleration');
            if (ha !== undefined) settings.hardwareAcceleration = !!ha;
            var bt = nativeGetSetting('desktop_background_throttling');
            if (bt !== undefined) settings.backgroundThrottling = !!bt;
            var bc = nativeGetSetting('desktop_bypass_cors');
            if (bc !== undefined) settings.bypassCORS = !!bc;
            var sp = nativeGetSetting('desktop_spellchecker');
            if (sp !== undefined) settings.spellchecker = !!sp;
            var ef = nativeGetSetting('desktop_exit_fullscreen_on_escape');
            if (ef !== undefined) settings.exitFullscreenOnEscape = !!ef;
            var cd = nativeGetSetting('desktop_crash_dumps');
            if (cd !== undefined) settings.crashDumps = String(cd);
          } catch (e) {
            // ignore
          }
          return { locale: 'en', strings: DESKTOP_STRINGS, settings: settings };
        },
        setUpdateChecker: function (v) { persistSetting('desktop_update_checker', v); return Promise.resolve(); },
        enumerateMediaDevices: function () {
          // 真实枚举（权限已授予时返回带标签的设备；否则仅 deviceId）
          try {
            if (navigator.mediaDevices && typeof navigator.mediaDevices.enumerateDevices === 'function') {
              return navigator.mediaDevices.enumerateDevices().then(function (devices) {
                var out = [];
                for (var i = 0; i < devices.length; i++) {
                  var d = devices[i];
                  out.push({
                    deviceId: d.deviceId,
                    kind: d.kind,
                    label: (d.label && d.label.length > 0) ? d.label : ('Device ' + String(d.deviceId).slice(0, 4))
                  });
                }
                return out;
              }).catch(function () {
                return [];
              });
            }
          } catch (e) {
            // ignore
          }
          return Promise.resolve([]);
        },
        setMicrophone: function (v) { persistSetting('desktop_microphone', v); return Promise.resolve(); },
        setCamera: function (v) { persistSetting('desktop_camera', v); return Promise.resolve(); },
        setHardwareAcceleration: function (v) { persistSetting('desktop_hardware_acceleration', v); return Promise.resolve(); },
        setBackgroundThrottling: function (v) { persistSetting('desktop_background_throttling', v); return Promise.resolve(); },
        setBypassCORS: function (v) { persistSetting('desktop_bypass_cors', v); return Promise.resolve(); },
        setSpellchecker: function (v) { persistSetting('desktop_spellchecker', v); return Promise.resolve(); },
        setExitFullscreenOnEscape: function (v) { persistSetting('desktop_exit_fullscreen_on_escape', v); return Promise.resolve(); },
        setRichPresence: function (v) { persistSetting('desktop_rich_presence', v); return Promise.resolve(); },
        setCrashDumps: function (v) { persistSetting('desktop_crash_dumps', v); return Promise.resolve(); },
        openUserData: function () {
          // HarmonyOS 无"打开目录"系统接口：显示用户数据目录实际路径供用户自行访问
          var path = '';
          try {
            if (native && typeof native.getUserDataPath === 'function') {
              path = native.getUserDataPath();
            }
          } catch (e) {
            // ignore
          }
          if (path !== '') {
            notifyUnsupported('User data is stored at:\n' + path +
              '\n\n(Shared with the editor: settings, restore points and opened-file cache.)');
          } else {
            notifyUnsupported('Open User Data is not available on HarmonyOS');
          }
          return Promise.resolve();
        },
        openCrashDumps: function () {
          // HarmonyOS 崩溃日志由系统 faultlog 管理，应用无独立崩溃转储目录
          notifyUnsupported('Crash dumps are managed by the HarmonyOS system ' +
            '(faultlog), this app does not collect crash dumps separately');
          return Promise.resolve();
        }
      };
    }

    // 子页面（privacy/about/desktop-settings/addons）内外部链接 → 系统浏览器，不在应用内打开。
    // 内部链接（turbowarp.local）放行；onLoadIntercept 作为兜底（JS 跳转等）
    document.addEventListener('click', function (e) {
      try {
        var node = e.target;
        while (node && node !== document && node.tagName !== 'A') {
          node = node.parentNode;
        }
        if (!node || node.tagName !== 'A') {
          return;
        }
        var href = node.getAttribute('href');
        if (!href) {
          return;
        }
        var full = node.href;
        if (!full) {
          return;
        }
        // 仅拦截 http(s) 外部链接；内部（turbowarp.local 精确 host）放行；
        // mailto: 等非 http(s) 协议不拦截（走默认行为，onLoadIntercept 兜底）
        if (!/^https?:\/\//i.test(full)) {
          return;
        }
        var isInternal = false;
        try {
          var u = new URL(full);
          isInternal = u.hostname === 'turbowarp.local';
        } catch (e2) {
          isInternal = false;
        }
        if (isInternal) {
          return;
        }
        e.preventDefault();
        if (native && typeof native.openExternal === 'function') {
          native.openExternal(full);
        } else {
          log('external link (no native):', full);
        }
      } catch (err) {
        // ignore
      }
    }, true);

    // 监听父页转发的保存结果（导出设置）。
    // 安全：仅接受父页（window.parent）且同源的消息
    window.addEventListener('message', function (e) {
      if (e.source !== window.parent || e.origin !== window.origin) {
        return;
      }
      var d = e.data;
      if (!d || d.type !== 'tw-save-result' || typeof d.reqId !== 'string') {
        return;
      }
      var p = pendingExports[d.reqId];
      if (!p) {
        return;
      }
      delete pendingExports[d.reqId];
      if (d.result === 'ok' || d.result === 'cancel') {
        p.resolve();
      } else {
        p.reject(new Error(d.message || 'Export failed'));
      }
    });

    function closeAddons() {
      if (inFrame) {
        try {
          window.parent.postMessage({ type: 'tw-child-close' }, '*');
        } catch (e) {
          // ignore
        }
      } else {
        try {
          window.location.href = 'https://turbowarp.local/gui.html';
        } catch (e) {
          // ignore
        }
      }
    }

    try {
      window.close = closeAddons;
    } catch (e) {
      // ignore
    }

    document.addEventListener('DOMContentLoaded', function () {
      try {
        var theme = 'light';
        try {
          theme = localStorage.getItem('tw:theme') || 'light';
        } catch (e2) {
          // ignore
        }
        var dark = theme === 'dark';
        var btn = document.createElement('button');
        btn.type = 'button';
        btn.textContent = '\u2190 Back';
        btn.setAttribute('aria-label', 'Back to editor');
        btn.style.cssText =
          'position:fixed;top:12px;right:12px;z-index:2147483647;' +
          'font:14px/1.4 sans-serif;padding:8px 14px;border:1px solid ' +
          (dark ? '#666666' : '#cccccc') + ';' +
          'background:' + (dark ? '#333333' : '#ffffff') + ';' +
          'color:' + (dark ? '#eeeeee' : '#222222') + ';' +
          'border-radius:6px;cursor:pointer;box-shadow:0 1px 4px rgba(0,0,0,0.3);';
        btn.onclick = function () {
          closeAddons();
        };
        document.body.appendChild(btn);
        log('addons page mode ready, inFrame=' + inFrame);
      } catch (e) {
        warn('addons page button failed', e);
      }
    });
  }

  // ------------------------------------------------------------------
  // 暴露全局对象（上游 preload 等价面）
  // ------------------------------------------------------------------
  var originalAlert = window.alert;
  var originalConfirm = window.confirm;

  window.EditorPreload = {
    isInitiallyFullscreen: function () {
      return false;
    },
    getInitialFile: getInitialFile,
    getFile: getFile,
    openedFile: function () {
      return Promise.resolve();
    },
    closedFile: function () {
      return Promise.resolve();
    },
    showOpenFilePicker: showOpenFilePicker,
    showSaveFilePicker: showSaveFilePicker,
    setLocale: function (locale) {
      return { strings: LOCALE_STRINGS };
    },
    setChanged: function () {
      return Promise.resolve();
    },
    openNewWindow: function () {
      try {
        if (native && typeof native.openNewWindow === 'function') {
          native.openNewWindow();
        }
      } catch (e) {
        warn('openNewWindow failed', e);
      }
      return Promise.resolve();
    },
    openAddonSettings: function (search) {
      try {
        openAddonsFrame(typeof search === 'string' ? search : '');
      } catch (e) {
        warn('openAddonSettings failed', e);
      }
      return Promise.resolve();
    },
    openPackager: function () {
      log('openPackager: not supported on HarmonyOS');
      return Promise.resolve();
    },
    openDesktopSettings: openDesktopSettings,
    openPrivacy: function () {
      try {
        openPrivacyFrame();
      } catch (e) {
        warn('openPrivacy failed', e);
      }
      return Promise.resolve();
    },
    openAbout: function () {
      try {
        openAboutFrame();
      } catch (e) {
        warn('openAbout failed', e);
      }
      return Promise.resolve();
    },
    getPreferredMediaDevices: function () {
      // 读取桌面设置中保存的默认麦克风/摄像头偏好（HarmonyOS 无全局默认设备概念，
      // 值仅供扩展/调用方参考，实际设备由系统按需分配）
      var mic = nativeGetSetting('desktop_microphone');
      var cam = nativeGetSetting('desktop_camera');
      return Promise.resolve({
        microphone: (typeof mic === 'string') ? mic : '',
        camera: (typeof cam === 'string') ? cam : ''
      });
    },
    getAdvancedCustomizations: function () {
      return Promise.resolve({ userscript: '', userstyle: '' });
    },
    setExportForPackager: function (callback) {
      exportForPackager = (typeof callback === 'function') ? callback : null;
    },
    setIsFullScreen: function (isFullScreen) {
      try {
        // 仅 Enhanced full screen addon 启用时最大化窗口；
        // 未启用时全屏为 scratch-gui 页面内舞台全屏（不动窗口）
        if (isEnhancedFullScreenEnabled() && native && typeof native.setFullScreen === 'function') {
          native.setFullScreen(!!isFullScreen);
        }
      } catch (e) {
        warn('setIsFullScreen failed', e);
      }
      return Promise.resolve();
    }
  };

  window.PromptsPreload = {
    alert: function (message) {
      // prompt.js 会覆盖 window.alert，因此必须使用捕获的原生实现
      try {
        if (typeof originalAlert === 'function') {
          originalAlert.call(window, String(message));
        }
      } catch (e) {
        warn('alert failed', e);
      }
    },
    confirm: function (message) {
      try {
        if (typeof originalConfirm === 'function') {
          return originalConfirm.call(window, String(message));
        }
      } catch (e) {
        warn('confirm failed', e);
      }
      return true;
    }
  };

  // 平台信息（供调试/扩展点使用）
  window.__twGetPlatformInfo = function () {
    try {
      if (native && typeof native.getPlatformInfo === 'function') {
        return native.getPlatformInfo();
      }
    } catch (e) {
      // ignore
    }
    return JSON.stringify({ platform: 'ohos', desktop: true });
  };

  // native 设置变更通知（设置页保存后由 native 调用，立即生效）
  window.__twSyncSettings = function () {
    syncRestoreSchedule();
    log('settings resynced');
  };

  // ------------------------------------------------------------------
  // 启动
  // ------------------------------------------------------------------
  if (native) {
    log('bridge ready');
  } else {
    warn('turbowarpNative unavailable — desktop features degraded');
  }

  // addons 设置页（iframe 内）只注入返回能力，不启动恢复点调度
  setupAddonsPageMode();
  if (window.self === window.top) {
    syncRestoreSchedule();
    // 每 30 秒复查设置（native 侧可能被修改），同时兜底首轮定时
    setInterval(syncRestoreSchedule, 30000);
  }
})();
