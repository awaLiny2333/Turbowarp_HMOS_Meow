# TurboWarp HarmonyOS 移植（turbowarp-hos）

将 [TurboWarp Desktop](https://github.com/TurboWarp/desktop)（基于 Electron 的离线 Scratch 3 增强编辑器，GPL-3.0）移植为 OpenHarmony PC 原生应用。

技术路线：**ArkTS 原生壳 + ArkWeb 托管上游 webpack 构建的编辑器 bundle + JS 桥接层模拟 Electron preload**。完整复用上游编辑器（编译器、暗色模式、addons、扩展库等），完全离线运行。

## 架构

```
┌─────────────────────────────────────────────────────────┐
│ ArkTS 壳（entry/src/main/ets）                          │
│  pages/Index.ets          三态装配 + Web 组件            │
│  viewmodel/EditorViewModel 加载/就绪/错误三态 + 恢复决策  │
│  service/EditorBridge      javaScriptProxy 桥接对象      │
│  service/BundleInterceptService  onInterceptRequest 拦截 │
│  service/FileService       DocumentViewPicker 打开/保存  │
│  service/RestorePointService  恢复点快照/恢复编排         │
│  data/SettingsStore        preferences 设置持久化        │
│  data/RestorePointStore    沙箱 restore/ 目录管理        │
│  views/                    Loading/Error/Settings/      │
│                            RestorePrompt                 │
└──────────────┬──────────────────────────────────────────┘
               │ javaScriptProxy（window.turbowarpNative）
               │ runJavaScript（__twOn* 回调）
┌──────────────▼──────────────────────────────────────────┐
│ ArkWeb（Web 组件）                                       │
│  https://turbowarp.local/gui.html  ← 拦截 → rawfile      │
│   └─ shim.js（注入 </head>）：定义 window.EditorPreload  │
│      / window.PromptsPreload，转发 native 桥            │
│   └─ index.js + 分块 + static/（webpack 产物）          │
│  https://assets.scratch.mit.edu/*  ← 拦截 → library-files│
│  https://extensions.turbowarp.org/* ← 拦截 → extensions  │
└──────────────────────────────────────────────────────────┘
```

- 入口：`https://turbowarp.local/gui.html`（虚拟 origin，无网络请求；全部经 `onInterceptRequest` 映射到 `entry/src/main/resources/rawfile/editor/`）
- 桥接：`window.turbowarpNative`（openProject / saveProject / selectSavePath / getSetting / setSetting / saveRestorePoint / getRestorePoints / loadRestorePoint / deleteRestorePoint / getPlatformInfo / getUserDataPath / setFullScreen / openNewWindow / onRestoreDecisionTimeout / openExternal / takeChunk / chunkApplied / saveChunkPrepare / saveChunkAppend / saveChunkEnd / saveChunkAbort / restoreChunkBegin / restoreChunkAppend / restoreChunkEnd / restoreChunkAbort）
- **大文件分块传输**（2026-08-06）：打开/文件关联/恢复点走「分块拉取」（native 按需偏移读 → `takeChunk` 4MB/块 → shim 拼接，不预载全量）；保存/导出/恢复点走「分块写入」（写流块即时转发 → 沙箱临时文件 → 落定，内存峰值从 3-4× 降至 ~1.2×，上限 200MB）
- 子页面（iframe 内嵌，上游官方页面原样托管）：Addons 设置、Desktop Settings（含移植特有 Autosave 区段）、Privacy Policy、About
- 外部链接（应用内点击）统一唤起系统浏览器（shim 点击拦截 + onLoadIntercept 主 frame 兜底 + openExternal）
- **文件关联**：文件管理器以「打开方式」打开 .sb3/.sb2 等 → `viewData` 拉起应用新窗口并直接加载项目（module.json5 skills FileOpen；Ctrl+S 直接覆盖原文件）
- 品牌主题色：`Constants.THEME_COLOR = '#ff4d4d'`（对话框/原生按钮统一；上游页面自带 #ff4c4c）
- 接口定稿说明见 `spec/turbowarp-hos/shim-interface-notes.md`（T005 核对结论：上游 renderer 使用 `EditorPreload`/`PromptsPreload` 全局，非 `window.desktop`；保存链路为 MessageChannel 写流协议）

## 权限

- `ohos.permission.INTERNET`：扩展联网/在线项目（normal）
- `ohos.permission.CAMERA` / `ohos.permission.MICROPHONE`（user_grant，按需申请）：视频侦测、人脸侦测、录音、响度侦测等扩展；Web 页面 `getUserMedia` 触发时经 `onPermissionRequest` → 系统授权弹窗 → grant/deny，用户拒绝不影响其他功能（扩展按 web 侧逻辑降级）

## 目录结构

```
entry/src/main/
├── ets/                     ArkTS 源码（entryability/pages/views/viewmodel/service/data/model/common）
├── resources/
│   ├── base/                 应用资源
│   └── rawfile/editor/       上游构建产物（随包分发，见下）
│       ├── gui/              webpack 编辑器产物（gui.html/index.js/分块/static）
│       ├── addons/           addons 设置页（备用）
│       ├── library-files/    离线素材库（brotli 已解压）
│       ├── extensions/       离线扩展库（brotli 已解压）
│       ├── shim.js           桥接 shim（构建期编写，注入 gui.html）
│       └── LICENSE.turbowarp.txt  上游 LICENSE 随包保留
spec/turbowarp-hos/           spec.md / plan.md / tasks.md / shim-interface-notes.md
```

## 构建

前置：Node.js ≥ 18（构建上游 bundle 一次性使用）、DevEco Studio（目标 API 24，`compatibleSdkVersion/targetSdkVersion = 6.1.1(24)`）。

```powershell
# 1. 构建上游 bundle（一次性；需外网，可配置代理）
#    cd <temp>/turbowarp-upstream
#    git clone --recursive https://github.com/TurboWarp/desktop .
#    npm ci; npm run fetch; npm run webpack:prod
#    （dist-renderer-webpack / dist-library-files / dist-extensions 产物）

# 2. 拷贝产物入 rawfile（含 brotli 预解压，见 copy-bundle.js 逻辑）
#    产物目录结构与 rawfile/editor 对应；入口为 gui/gui.html

# 3. 使用 DevEco Studio 打开工程构建/运行；或命令行（DevEco 自带 hvigor）：
node "C:/Program Files/Huawei/DevEco Studio/tools/hvigor/bin/hvigorw.js" --mode project -p product=default assembleApp -p buildMode=debug

# 4. 部署到 PC 模拟器 / 真机（真机需要签名配置）
```

## 功能（MVP，对应 spec.md US1-US7）

| 用户故事 | 能力 | 状态 |
|---|---|---|
| US1 | 断网启动进入完整编辑器（LoadingView → Web 托管 bundle） | ✅ 真机验证（页面 200 + shim 就绪） |
| US2 | 原生选择器打开 .sb3/.sb2/.sb/.turbo | ✅ 静态/仿真；picker 窗口归属真机已验证；完整项目载入往返待补验 |
| US3 | 原生对话框保存 .sb3（含「保存到原文件」覆盖） | ✅ 静态/仿真；导出设置保存真机已验证；项目保存往返待补验 |
| US4 | 桌面设置持久化（自动保存开关/间隔/保留份数，重启生效） | ✅ 静态；真机全流程待补验 |
| US5 | 自动恢复点（默认 30s 快照、保留 5 份；异常退出启动提示恢复；正常退出自动清理） | ✅ 静态/仿真；真机全流程待补验 |
| US6 | PC 键盘/WebGL 舞台（Chromium 标准能力） | ✅（静态） |
| US7 | 内置扩展离线（扩展列表/文件/文档本地化，含 CORS） | ✅（静态） |

> 编辑器内另有上游自带的恢复点系统（IndexedDB，File → Restore points），与本移植的沙箱恢复点并存。

## GPL-3.0 合规

- 本项目基于 [TurboWarp/desktop](https://github.com/TurboWarp/desktop)（GPL-3.0，© TurboWarp 作者 GarboMuffin）的构建产物与源码接口移植。
- 工程根 `LICENSE` 为 GPL-3.0 全文；随包分发的上游产物内保留 `LICENSE.turbowarp.txt`。
- 分发本项目（含 HAP 内嵌上游构建产物）时须以 GPL-3.0 兼容方式提供完整源代码与署名。

### 组件级许可声明

- **编辑器 bundle**（`rawfile/editor/gui/`）：TurboWarp web 版构建产物（GPL-3.0），内含 Scratch 生态组件
  （scratch-gui/vm/render/blocks 等，BSD-3-Clause，© MIT Media Lab / Scratch Foundation）及第三方 npm 库
  （MIT/BSD/Apache/MPL，详见 `gui/index.js.LICENSE.txt` 随包保留的许可文本）。
- **素材库**（`rawfile/editor/library-files/`）：源自 scratch-gui 仓库素材（随仓库 BSD-3-Clause 分发）。
- **扩展库**（`rawfile/editor/extensions/`）：TurboWarp 扩展生态（turbo-warp/extensions），各扩展文件头自带
  各自许可证声明（MIT / MPL-2.0 等），分发时保留原样。
- **addons**（`rawfile/editor/addons/`）：源自 turbo-warp/addons（TurboWarp 生态，GPL-3.0）。
- **字体**：随 bundle 内嵌（SIL OFL 系字体，仅内嵌子集使用）。

## 已知限制（见 shim-interface-notes.md §7）

- 扩展 Worker（`js/extension-worker/`）经 onInterceptRequest 的加载待真机验证
- 大文件经**分块传输**处理（4MB/块，打开/保存/恢复点全覆盖）；上限 200MB（超出拒绝）；>500MB 文件在 web 侧有内存保护
- 在线项目（projects.scratch.mit.edu）、自定义扩展 URL 需联网（已声明 INTERNET 权限）
