# Shim Interface Notes（T005 核对定稿）

**日期**: 2026-08-05
**依据**: 上游 TurboWarp/desktop master 源码核对（`src-preload/`、`src-renderer-webpack/editor/`、`node_modules/scratch-gui`、webpack 产物 `dist-renderer-webpack/editor/gui/index.js`）
**状态**: 定稿（shim.js / EditorBridge / BundleInterceptService 的契约依据）

---

## 1. 关键结论：渲染进程实际使用的全局对象

上游 preload（`src-preload/editor.js`）通过 `contextBridge.exposeInMainWorld` 暴露 **两个** 全局对象。renderer 全部经由这二者访问桌面能力：

| 全局对象 | 来源文件 | 用途 |
|---|---|---|
| `window.EditorPreload` | `src-preload/editor.js` | 文件打开/保存、初始文件、窗口操作、媒体设备 |
| `window.PromptsPreload` | `src-preload/editor.js` | `alert(message)` / `confirm(message)`（同步） |

**不存在 `window.desktop` 全局对象**（plan.md 中“定义 window.desktop 等价接口”的假设与上游不符——上游的“desktop”只是 React HOC 内部概念 `isScratchDesktop` prop）。shim 必须定义 `EditorPreload` 与 `PromptsPreload`，而非 `window.desktop`。

其余 preload（file-access.js / desktop-settings.js / addons.js / packager.js 等）**在编辑器 bundle 中 0 引用**（已对产物全文 grep 验证），无需实现。

---

## 2. `window.EditorPreload` 完整方法面（19 个，产物实际调用点）

| 方法 | 签名 | 同步/异步 | 产物调用点 | shim 实现策略 |
|---|---|---|---|---|
| `isInitiallyFullscreen` | `() => boolean` | 同步 | gui.jsx `isFullScreen=` | `false` |
| `getInitialFile` | `() => Promise<string\|null>` | 异步 | desktop-hoc componentDidMount | **挂起 Promise**，由 native 启动决策（`__twOnRestoreData`/`__twOnNoRestore`）解决；超时（120s）兜底 `null` |
| `getFile` | `(id) => Promise<{name, type, data: Uint8Array}>` | 异步 | desktop-hoc、filesystem-api `getFile()` | 按 id 查 shim 内缓存（打开文件/恢复点），data 为 base64 解码的 Uint8Array |
| `openedFile` | `(id) => Promise<void>` | 异步 | desktop-hoc | no-op（记录日志） |
| `closedFile` | `() => Promise<void>` | 异步 | desktop-hoc | no-op |
| `showOpenFilePicker` | `() => Promise<{id, name}\|null>` | 异步 | filesystem-api → sb-file-uploader-hoc | 调 `turbowarpNative.openProject()`；回调 `__twOnOpenProject(base64,fileName)` 后 resolve `{id, name}`；取消/失败 → 抛 `AbortError` |
| `showSaveFilePicker` | `(suggestedName) => Promise<{id, name}\|null>` | 异步 | filesystem-api → SB3Downloader.saveAsNew | 立即 resolve `{id:'twSave_n', name}`（真实保存发生在写入流 finish 时） |
| `setLocale` | `(locale) => {strings: Record}` | 同步 | desktop-hoc 构造函数 | 返回内嵌英文串（见 §5）；locale 变化不处理（MVP） |
| `setChanged` | `(changed: boolean) => Promise<void>` | 异步 | desktop-hoc | no-op |
| `openNewWindow` | `() => Promise<void>` | 异步 | desktop-hoc | **桥接 `turbowarpNative.openNewWindow()` → startAbility 新实例**（EntryAbility launchType: multiton，独立窗口/编辑器状态） |
| `openAddonSettings` | `(search) => Promise<void>` | 异步 | desktop-hoc | **gui 页内嵌全屏 iframe 加载 `https://turbowarp.local/addons/addons.html`**（不导航，编辑器状态不丢失）；addons 页由 BundleInterceptService 同样注入 shim（`PromptsPreload` 可用 + 注入「← Back」返回按钮）；iframe 关闭经 `postMessage({type:'tw-child-close'})` 由父页通用子 frame 匹配移除 |
| `openPackager` | `() => Promise<void>` | 异步 | desktop-hoc | no-op（打包器不在 MVP 范围，spec 已明确） |
| `openDesktopSettings` | `() => Promise<void>` | 异步 | desktop-hoc | **iframe 打开 `https://turbowarp.local/desktop-settings.html`**（上游单文件页面原样托管 + 注入 shim + 注入「Autosave & Restore points」区段）；`DesktopSettingsPreload` 13 方法等价面（init 返回 settings/strings，en 文案内嵌；更新检查/媒体设备/崩溃转储等按能力降级展示；openUserData 提示不受支持） |
| `openPrivacy` | `() => Promise<void>` | 异步 | desktop-hoc | **iframe 打开 `https://turbowarp.local/privacy.html`**（上游单文件页面 + `PrivacyPreload`：isUpdateCheckerAllowed=false；openDesktopSettings 通知父页切换到桌面设置页） |
| `openAbout` | `() => Promise<void>` | 异步 | desktop-hoc | **iframe 打开 `https://turbowarp.local/about.html`**（上游单文件页面 + `AboutPreload.getInfo`：version 从 native bundleManager 读取，与 app.json5 versionName 联动） |
| `getPreferredMediaDevices` | `() => Promise<{microphone, camera}>` | 异步 | media-device-chooser-impl | 读取桌面设置偏好 `desktop_microphone`/`desktop_camera`（HarmonyOS 无全局默认设备概念，值仅供扩展参考） |
| `getAdvancedCustomizations` | `() => Promise<{userscript, userstyle}>` | 异步 | bundle（自定义 JS/CSS 特性） | `{userscript:'', userstyle:''}` |
| `setExportForPackager` | `(callback) => void` | 同步 | desktop-hoc | **保存回调**（`() => Promise<{data: ArrayBuffer, name}>`）；shim 定时恢复点借此取快照 |
| `setIsFullScreen` | `(isFullScreen) => Promise<void>` | 异步 | desktop-hoc | no-op |

**关键数据流**（与 plan.md 契约的差异见 §6）：

- **打开**：`showOpenFilePicker()` → native picker → `__twOnOpenProject(base64, fileName)` → shim 缓存 `{id, name, base64}` → renderer 随后 `getFile(id)` 取数据 → `vm.loadProject(data)`。取消 → `__twOnOpenProjectError(msg)` → shim 抛 `AbortError`（sb-file-uploader-hoc 会忽略 AbortError）。
- **保存**：`showSaveFilePicker(suggestedName)` → renderer 创建 `WrappedFileWritable`，经 `window.postMessage({ipcStartWriteStream: id}, origin, [port])` 建立 MessageChannel 写流 → port 消息 `{write: Uint8Array, id}` / `{finish: true, id}` / `{abort: true, id}`。shim 监听 window message 捕获 port，累积 write 块，`finish` 时 base64 → `turbowarpNative.saveProject(base64, name, id)`（id 用于覆盖保存同文件）→ native 回调 `__twOnSaveProject('ok'|'cancel'|'error', msg)` → shim 在 port 回 `{response:{id, result}}` 或 `{error}`。**shim 必须实现该 MessageChannel 协议，这是保存链路的核心**。
- **初始文件/恢复**：desktop-hoc 启动时 `await getInitialFile()`；null → 默认项目。shim 将 native 的恢复决策注入此处（挂起 Promise），实现「异常退出后启动自动恢复」。

---

## 3. 写流协议（renderer → shim，保存链路）

```
renderer: window.postMessage({ ipcStartWriteStream: '<fileId>' }, window.origin, [port2])
shim:     监听 window 'message'，取 e.ports[0] 为 port；绑定 port.onmessage
port msg 入: { write: Uint8Array, id: <msgId> } | { finish: true, id } | { abort: true, id }
port 回包: { response: { id: <msgId>, result: <any> } } 或 { error: <string> }
```

`write` 消息须立即回包（背压由 renderer 的 drain 逻辑处理——本实现直接回包即可，数据已在内存）。
`finish` 时完成 base64 编码并调 native `saveProject`，**native 回调返回后再回包**（保证保存成功/失败结果上屏）。

---

## 4. 协议与 URL 约定（BundleInterceptService 映射依据）

上游自定义协议（`src-main/protocols.js`）：

| 上游协议 | 根目录 | brotli | 本移植映射 |
|---|---|---|---|
| `tw-editor://` | `dist-renderer-webpack/editor` | 否 | `https://turbowarp.local/*` → `rawfile/editor/*`（**gui 子目录回退**：`rawfile/editor/gui/*`） |
| `tw-library://` | `dist-library-files` | **是**（`<path>.br` 解压后按 MIME 返回） | 预解压后 `rawfile/editor/library-files/*`；对 `https://assets.scratch.mit.edu` / `https://cdn.assets.scratch.mit.edu` 的 `/internalapi/asset/<md5>.<ext>/get/` 与 `/<md5>.<ext>` 请求映射到该目录 |
| `tw-extensions://` | `dist-extensions` | **是** | 预解压后 `rawfile/editor/extensions/*`；对 `https://extensions.turbowarp.org/*`（列表 json、`<slug>.js`、`images/*`、文档页、`samples/*.sb3`）映射到该目录，响应头需 `Access-Control-Allow-Origin: *` |

**入口**：上游 `tw-editor://./gui/gui.html` ↔ 本移植 `https://turbowarp.local/gui.html`（gui.html 相对引用 `index.js`/分块/`static/`/`js/` 均解析到 origin 根 → 拦截回退到 `gui/` 子目录）。webpack publicPath 为空（相对），分块 URL 形如 `https://turbowarp.local/0.index.js`。

**MIME 表**：html/js/json/svg/png/jpg/gif/webp/ico/cur/woff/woff2/ttf/otf/mp3/wav/ogg/mp4/zip/xml/md/txt/hex → 见 `Constants.ets`（与上游 `protocols.js` MIME_TYPES 一致）。

---

## 5. `setLocale` 返回字符串（英文兜底，src-main/l10n/en.json 核对）

```json
{
  "prompt.ok": "OK",
  "prompt.cancel": "Cancel",
  "in-app-about.desktop-settings": "Desktop Settings",
  "in-app-about.privacy": "Privacy Policy",
  "in-app-about.about": "About",
  "in-app-about.source-code": "Source Code"
}
```

desktop-hoc 用 `prompt.ok/cancel` 渲染 prompt 按钮、`in-app-about.*` 渲染 About 菜单。

---

## 6. 与 plan.md 契约的偏差（T005 核对修正）

| plan.md 假设 | 核对结论 | 处理 |
|---|---|---|
| 入口 `index.html` | 实际入口为 `gui/gui.html`（webpack 产物） | 入口 URL `https://turbowarp.local/gui.html`（映射到 `rawfile/editor/gui/gui.html`），其余资源走 `gui/` 回退 |
| shim 定义 `window.desktop` | renderer 使用 `window.EditorPreload` + `window.PromptsPreload` | shim 定义这两个对象（保留 `window.desktop` 别名不必要，不做） |
| `openProject`/`saveProject` 直连桥接 | 上游经 File System Access 重实现（showOpenFilePicker/showSaveFilePicker/getFile + MessageChannel 写流） | shim 在 `EditorPreload` 层翻译；`turbowarpNative` 方法面不变（`saveProject` 增加可选 `id` 参数用于覆盖保存） |
| 恢复点由 shim 定时推送项目快照 | 上游 scratch-gui **已内置** IndexedDB 恢复点系统（`TW_RestorePoints`，默认 5 分钟，编辑器内 File → Restore points 管理） | 双轨：native 沙箱恢复点（本移植新增，启动原生提示）+ 上游 IndexedDB 恢复点（编辑器内菜单，随 ArkWeb 存储持久化）。shim 定时推送使用 `setExportForPackager` 回调取快照 |
| `__twOnRestoreData(base64)` 单回调 | 需要「无恢复」与「放弃」也通知 shim | 增加 `__twOnNoRestore()` 回调（文档化扩展） |
| 恢复提示由 native 弹窗 | 同上 | RestorePromptView（native）展示 native 沙箱恢复点；上游编辑器内恢复点由编辑器 UI 处理 |
| `tw-library`/`tw-extensions` 协议运行时 brotli 解压 | ArkTS 无 brotli 解码器；改在 **T004 拷贝期用 Node zlib 预解压** | `rawfile/editor/library-files|extensions/` 全部为明文文件（`.br` 后缀已剥离），拦截直接返回；体积 44.6MB→69.7MB |
| 素材库（library assets）离线 | 上游编辑器从 `https://assets.scratch.mit.edu` 拉取素材（库列表 JSON 内嵌 bundle） | 拦截 assets.scratch.mit.edu → `rawfile/editor/library-files/`（带 CORS 头），实现离线素材库（spec US1「素材库可用」） |

---

## 7. 遗留风险

- `new Worker('js/extension-worker/...')`：ArkWeb `onInterceptRequest` 对 Worker 脚本的拦截支持待运行时验证；不支持则依赖 Worker 的扩展降级。
- 扩展文档页/示例页为 `window.open` 外链：MVP 不做窗口拦截（记录，非阻断）。
- `https://projects.scratch.mit.edu`（在线项目）与自定义扩展 URL 保持网络访问（已声明 INTERNET 权限）。
- 大文件（>50MB）桥接 base64 传输为已知瓶颈，plan 已记录后备方案（沙箱文件 + 拦截 fetch）。

---

## 8. US6 交互核对结论（T030 静态核对）

- **键盘**：ArkWeb（Chromium 内核）物理按键事件按「获焦组件 → 输入法 → 快捷键」数据流派发；Web 组件获焦后按键直达页面（Scratch 舞台键盘监听为 window 级 keydown/keyup，Web 获焦即生效）。无需额外配置；运行时以「点击舞台后按键」为验收路径（Scratch 默认交互方式）。
- **WebGL**：ArkWeb 支持 WebGL1/WebGL2（Chromium 标准实现，scratch-render 仅需 WebGL1）。无配置项需调整；舞台渲染实测（帧率感知）归入 Phase 5 验证阶段。
- **静态缺口**：未发现需要代码规避的 ArkWeb 配置缺口；若真机实测出现键盘焦点丢失，最小规避为 Web 组件挂载后调用 `controller.focus()`（WebviewController API）强制聚焦。

## 9. US7 扩展离线核对结论（T031 静态核对）

- 扩展列表数据源 `https://extensions.turbowarp.org/generated-metadata/extensions-v0.json` 与扩展文件（`<slug>.js`、`images/*`、文档页、`samples/*.sb3`）**全部在 dist-extensions 中存在**（T004 已 brotli 预解压）。
- BundleInterceptService 已实现 `extensions.turbowarp.org` 全路径映射 + `Access-Control-Allow-Origin: *` 响应头（fetch 跨域需要）；目录索引（`/xxx/` → index.html）与文档页默认扩展名（无扩展名 → .html）与上游 tw-extensions 协议行为一致。
- Node 仿真 24 项 URL 映射用例全过；`editor/extensions/` 关键文件存在性抽查通过。
- 运行时验证（断网打开扩展列表 → 添加内置扩展 → 积木可用）归入 Phase 5 验证阶段。

## 10. 代码加固记录（2026-08-05 深度 code review 后）

P0 数据安全：
- 恢复点 id 白名单校验（`restore_<纯数字>.bin`，防路径穿越/任意文件删除）— RestorePointStore.read/delete
- 恢复点删除时序：确认恢复后**推送成功（runJavaScript 成功）且未超时才删除文件**；失败保留（下次启动可再恢复）
- shim getInitialFile 120s 超时 → `native.onRestoreDecisionTimeout()` → 超时后确认恢复不删文件（防数据丢失）
- 推送后决策复位为 NONE（防二次 onPageEnd 重推空数据）
- base64 桥接输入上限（Constants.MAX_BRIDGE_BASE64_LENGTH ≈150MB）
- readSync 循环读满（防大文件短读损坏）

安全加固：
- shim 全部 postMessage 入口校验来源：写流仅接受顶层自身（e.source===window 且同源）；tw-addons-close/tw-native-save 仅接受 addons iframe（e.source===frame.contentWindow 且同源）；tw-save-result 仅接受 window.parent
- onInterceptRequest 路径规范化：host 去端口；path decodeURIComponent + 拒绝 `..`/`\`（非法返回 /__invalid__ → 404）
- bundle/addons 加载失败回落 500 状态码（触发壳层 Error 态，不再静默半白屏）

并发/正确性：
- saveResponder 单槽 → **按 id 多槽分发**（`__twOnSaveProject(result, msg, id)`；写流 id / addons reqId 各自注册）——编辑器保存与 addons 导出并发不再互踩
- smart-save：首次保存成功后按 bridge id 注册 URI（Ctrl+S 复用同 id 静默覆盖，不再重复弹对话框）
- 多窗口：WindowProvider 按本窗口 context 注册/取回 Window 句柄（setFullScreen 不再 getLastWindow 错窗）
- 多窗口恢复提示仅进程首实例（liveInstances>1 跳过）；错误态不推送恢复决策；onRetry 重置 webReady/决策
- 设置校验：空串/非法忽略、interval clamp 1-3600、keep clamp 1-50；getSetting 未知键返回空串
- sanitizeFileName：trim/`.`/`..`/255 长度截断；openedUris 上限 32 防泄漏

工程卫生：README 验证状态如实标注、spec.md 状态更新、oh-package 元数据（GPL-3.0）、删除 startIcon.png/float.json 模板残留；删除自研 SettingsView（上游 Desktop Settings 页面取代）及其残留 stub（openDesktopSettings/setOpenSettingsHandler/pushSettingsChanged）。

权限适配（2026-08-05）：module.json5 声明 CAMERA/MICROPHONE（user_grant + reason + usedScene inuse）；Web `onPermissionRequest` 按需授权流转（verifyAccessTokenSync 校验 + requestPermissionsFromUser → grant/deny，非媒体权限拒绝；用户拒绝不影响其他功能）；**资源类型匹配使用 SDK 权威枚举值 `TYPE_VIDEO_CAPTURE`/`TYPE_AUDIO_CAPTURE`**（2026-08-05 修正，原误用 'cameras'/'microphones' 导致全部媒体请求被 deny）；shim `enumerateMediaDevices` 真实枚举、`getPreferredMediaDevices` 读取桌面设置偏好；外链统一唤起系统浏览器（shim 点击拦截 + onLoadIntercept 主 frame 兜底 + `openExternal` viewData）；About 版本号与 `app.json5` versionName 联动（bundleManager 读取）。**真机已验证**：视频侦测（turn video on 舞台显示摄像头画面）与录音均正常。

终审加固（2026-08-05 全面核查后）：
- **desktop_\* 设置往返修复**：getSetting 未知键直接返回存储的 JSON 字符串（原二次 JSON.stringify 导致双重编码、复选框状态反转）
- **保存失败语义**：FileService 按错误码 13900042 区分取消与真实失败（真实失败上报 error，不再伪装取消）；shim cancel 按 responder 类型分流（写流→失败上报、下载/导出→静默）
- **onErrorReceive 仅主资源**：子资源错误（字体/视频/addon）与 ERR_ABORTED(-3) 忽略，不再误翻错误页
- **读写健壮性**：RestorePointStore.read/write、FileService.readBase64/writeBase64 循环读写 + 大小上限；恢复点文件名带自增后缀（防同毫秒冲突）
- **离线边界闭合**：assets/extensions 域未知资源返回 404（不再回落真实网络）；parseHost 大小写归一
- **多窗口/生命周期**：恢复提示 120s 超时自动收起；onRetry 复位 restoreTimedOut；openChildFrame 开新页前清全部旧 frame；addons 搜索深链改 #fragment；saveResponders 300s 超时兜底
- **主题色统一**：#ff4d4d（THEME_COLOR）
- 死代码清理：ASSET_HOST/CDN/EXTENSION 常量、TextUtils.stringToBytes、hasRestorePoints、getDirPath、flushSync、__twSyncSettings（保留）、孤立注释等

分块传输重构（2026-08-06，阶段 1+2）：
- **读方向**（native→web）：openProject/文件关联/恢复点改分块拉取——`__twOnChunkBegin(fileId,name,totalBytes)` → shim 预分配 Uint8Array → 循环 `takeChunk(fileId,idx)`（4MB/块，lseek 偏移读，native 不预载全量）→ 拼接完成；`getFile` 直接返回 bytes（省二次解码）；`chunkApplied(fileId)` 确认后删除恢复点文件（拉取失败保留）
- **写方向**（web→native）：保存/导出/恢复点改分块写入——`saveChunkPrepare(id,name)`（覆盖已注册 uri 或弹框选路径）→ `__twOnSaveChunkReady/Failed` 全局按 id 分发 → 逐块 `saveChunkAppend` → `saveChunkEnd`（沙箱临时文件→copyFileSync 落定，中途失败不破坏原文件）/ `saveChunkAbort`；恢复点走 `restoreChunkBegin/Append/End/Abort`（临时文件→restore 目录→prune）
- **兼容降级**：所有分块通道有旧路径兜底（无分块桥时回退）
- **修复记录**：onLoadIntercept 非 http(s) 放行（原拦截导致 Web 内部导航中断、冷启动卡 loading）；pushDecision 独立 NONE 分支归位（原误嵌 RESTORE 块内导致 getInitialFile 永久挂起）+ fall-through 双推送修复（RESTORE 分支 return）；list() 恢复点 `_<seq>` 新格式解析；takeChunk 最后一块后清理 + failChunk 触发清理；分块写流 120s prepare/300s end 超时；零写 finish 发起 prepare；appendChunk 严格 `=== true` 判定；下载分块注册 saveResponders + chunkStreams 清理；rst_ 序号静态化；setSetting 后 `__twSyncSettings` 即时通知

已知限制（保持不变）：恢复点跨窗口共享目录（prune 互扰）、EntryBackupAbility 备份范围未排除 restore/、同步 fs 大文件阻塞（后续可异步化）。

- 扩展列表数据源 `https://extensions.turbowarp.org/generated-metadata/extensions-v0.json` 与扩展文件（`<slug>.js`、`images/*`、文档页、`samples/*.sb3`）**全部在 dist-extensions 中存在**（T004 已 brotli 预解压）。
- BundleInterceptService 已实现 `extensions.turbowarp.org` 全路径映射 + `Access-Control-Allow-Origin: *` 响应头（fetch 跨域需要）；目录索引（`/xxx/` → index.html）与文档页默认扩展名（无扩展名 → .html）与上游 tw-extensions 协议行为一致。
- Node 仿真 24 项 URL 映射用例全过；`editor/extensions/` 关键文件存在性抽查通过。
- 运行时验证（断网打开扩展列表 → 添加内置扩展 → 积木可用）归入 Phase 5 验证阶段。
