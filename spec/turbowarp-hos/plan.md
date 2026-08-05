# Implementation Plan: TurboWarp HarmonyOS 移植（turbowarp-hos）

**Input**: Feature specification from `spec/turbowarp-hos/spec.md`

## Summary

将 TurboWarp Desktop（Electron 离线编辑器，GPL-3.0）移植为 OpenHarmony PC 原生应用。技术路线（用户已确认）：**ArkTS 原生壳 + ArkWeb（Web 组件）托管上游 webpack 构建的编辑器 bundle + JS 桥接层模拟 Electron preload**。上游编辑器 bundle 通过本地克隆 TurboWarp/desktop 仓库执行 `npm ci` + `npm run fetch` + `webpack:prod` 构建后随应用打包进 rawfile，完全离线运行。ArkTS 侧实现主进程等价能力：原生文件选择器（打开/保存 .sb3/.sb2/.sb/.turbo）、preferences 设置持久化、沙箱恢复点。MVP 范围按 spec.md（不含自定义 JS/CSS、打包器、多窗口等）。

## Technical Context

**Language/Version**: ArkTS（API 12+，HarmonyOS SDK 5.x/6.x，DevEco Studio + hvigor）
**Primary Dependencies**:
- 运行时：`@kit.ArkWeb`（Web 组件/WebviewController）、`@kit.CoreFileKit`（DocumentViewPicker、fileIo/fs）、`@kit.ArkData`（preferences）、`@kit.AbilityKit`（UIAbility/common）
- 构建期（宿主机 Node v24 + git）：TurboWarp/desktop 上游工具链（npm ci + webpack 4 + fetch 脚本），用于产出生编辑器 bundle（dist-renderer-webpack / dist-library-files / dist-extensions）
- 无第三方 ArkTS 依赖
**State Management**: 新项目（0-to-1），采用 **State Management V2**（`@ObservedV2`/`@ComponentV2`/`@Local` 等）
**Storage**: preferences（键值设置，`@kit.ArkData`）+ 应用沙箱文件（恢复点快照、打开项目缓存），沙箱目录等价于 Electron userData
**Testing**: 无单测框架；验证依赖 Phase 5 的构建（build_project）+ PC 模拟器部署 + UI 验证（spec-verify 子代理）
**Target Platform**: OpenHarmony PC 模拟器（x86_64，API 12+）；真机兼容不在首版验收范围
**Project Type**: desktop-app（HarmonyOS 原生壳 + 嵌入式 Web 前端）
**Performance Goals**: 断网启动进入编辑器 ≤10s；打开 ≤20MB .sb3 加载完成 ≤5s；舞台渲染流畅（60fps 目标，依赖 Web 组件 WebGL 支持）
**Constraints**: 完全离线（编辑器核心 100% 本地资源）；HAP 体积数百 MB（bundle 原样打包，压缩优化留待后续）；Web 组件能力边界（WebGL/WebAudio/Worker 需实测确认）
**Scale/Scope**: 单窗口单页面应用；MVP 范围严格按 spec.md（US1-US7，P1-P3）

## Project Structure

### Documentation (this feature)

```text
spec/turbowarp-hos/
├── spec.md              # 特性规格（Phase 1 产物）
└── plan.md              # 本文件（Phase 2 产物）
```

### Source Code (repository root)

```text
E:\linys\Harmony_Projects\Turbowarpeow\
├── build-profile.json5          # 工程构建配置（脚手架生成）
├── hvigorfile.ts                # 构建脚本（脚手架生成）
├── oh-package.json5             # 依赖配置（脚手架生成）
├── AppScope/                    # 应用级配置（脚手架生成）
└── entry/
    ├── build-profile.json5
    ├── oh-package.json5
    └── src/main/
        ├── module.json5         # 模块配置（权限：INTERNET 等）
        ├── ets/
        │   ├── entryability/EntryAbility.ets   # UIAbility 入口
        │   ├── pages/Index.ets                 # 页面装配：加载态/错误态/Web 编辑器容器
        │   ├── views/
        │   │   ├── LoadingView.ets             # 启动加载指示
        │   │   ├── ErrorView.ets               # bundle 加载失败错误页
        │   │   └── RestorePromptView.ets       # 恢复点提示面板
        │   ├── viewmodel/EditorViewModel.ets   # 页面状态与桥接编排（V2 状态）
        │   ├── service/
        │   │   ├── EditorBridge.ets            # javaScriptProxy 注入对象（桥接方法后端）
        │   │   ├── BundleInterceptService.ets  # onInterceptRequest 拦截映射 rawfile + index.html 注入 shim
        │   │   ├── FileService.ets             # DocumentViewPicker 打开/保存 + fs 读写
        │   │   └── RestorePointService.ets     # 恢复点快照/列举/恢复逻辑
        │   ├── data/
        │   │   ├── SettingsStore.ets           # preferences 封装（get/set/flush）
        │   │   └── RestorePointStore.ets       # 恢复点文件管理（沙箱 fs）
        │   ├── model/
        │   │   ├── DesktopSettings.ets         # 设置模型（键定义与默认值）
        │   │   └── BridgeProtocol.ets          # 桥接消息/回调协议类型
        │   └── common/Constants.ets            # 常量：桥名、虚拟 origin、rawfile 路径、扩展名
        └── resources/
            ├── base/                           # 图标、颜色、字符串（脚手架生成）
            └── rawfile/
                └── editor/                     # 上游 bundle 产物（构建期拷贝）
                    ├── index.html              # webpack 产物入口
                    ├── static/                 # js/css 等产物
                    ├── library-files/          # dist-library-files 素材（音频/字体/精灵）
                    ├── extensions/             # dist-extensions 离线扩展
                    └── shim.js                 # 桥接 shim（注入 window.desktop 等价接口）
```

**Structure Decision**: 这是全新 HarmonyOS 工程（当前工作目录为空），选择 **MVVM 轻量分层**：特性含持久化（设置/恢复点）、业务服务（文件、桥接、拦截、恢复点）与跨状态编排，满足 MVVM 触发条件。分层遵循 `pages/ + views/ + viewmodel/ + service/ + data/ + model/ + common/` 责任边界，但文件数最小化（约 13 个 ArkTS 文件）：桥接对象（EditorBridge）、资源拦截（BundleInterceptService）、文件服务、恢复点服务/存储、设置存储各自独立，因为它们分属不同能力域（Web 桥接 / 系统能力 / 持久化），页面（Index + ViewModel）不直接持有算法与持久化逻辑。State Management V2 用于页面加载/错误/就绪三态与恢复提示的 UI 状态。资源一律置于 `entry/src/main/resources/`（rawfile 承载编辑器 bundle）。

## Complexity Tracking

> Constitution Check 无违规项，本表留空。

## Research & Decisions

- **Decision**: 采用「ArkTS 壳 + ArkWeb 托管编辑器 + 桥接」路线（用户确认）
  - **Rationale**: 社区 Electron→鸿蒙成功案例（ohos_electron_hap、bilibili-electron-HarmonyOS、electron-oh 生态）均验证此模式；纯 ArkTS + 系统组件，PC 模拟器可构建验证，无第三方预编译 Chromium 二进制依赖（GB 级、x86_64 支持未知）
  - **Alternatives considered**: electron-oh 运行时路线（最大复用但第三方二进制风险高）、原生重写 scratch 运行时（不可行）
- **Decision**: 编辑器 bundle 本地克隆构建（用户确认），产物随 HAP 打包进 `rawfile/editor/`
  - **Rationale**: 与上游桌面版完全一致、完全离线；本机具备 Node v24/git
  - **Alternatives considered**: 下载预构建 release（版本固定、依赖外部可用性）；在线引用（破坏离线定位）
- **Decision**: 资源承载用 **rawfile + `$rawfile()` Resource 响应**（onInterceptRequest 返回 `WebResourceResponse.setResponseData($rawfile(path))`）
  - **Rationale**: Web 内核直接消费 Resource 句柄，不经过 ArkTS 内存拷贝，对数百 MB 的 bundle 内存友好；官方推荐的本地 Web 包承载方式
  - **Alternatives considered**: resfile + fs 流式（需额外安装期拷贝逻辑）；一次性读入内存字符串（大文件有 OOM 风险）
- **Decision**: 桥接对象注入用 **Web 组件 `javaScriptProxy` 属性**（初始化时注入单一对象 `window.turbowarpNative`）
  - **Rationale**: `javaScriptProxy` 属性在页面加载前生效，无 `registerJavaScriptProxy` 需 `refresh()` 的时序问题；官方支持在组件初始化时注入（API 12+）；仅需注入一个对象
  - **Alternatives considered**: `registerJavaScriptProxy`（需 refresh 重新加载，增加启动时序复杂度，仅当需注入多对象时必要）
- **Decision**: 上游兼容 shim 通过**拦截 index.html 并在 `</head>` 前插入 `<script src="shim.js">`** 注入（shim.js 也经拦截从 rawfile 提供）
  - **Rationale**: 不修改上游 bundle 任何文件（保持与上游同步能力）；shim 在页面业务脚本执行前加载，定义 `window.desktop` 等上游 preload 等价接口并转发到 `window.turbowarpNative`
  - **Alternatives considered**: 修改上游 webpack 源码（失去同步性，不可取）；onPageEnd 后 runJavaScript 注入（时序晚于页面脚本，上游早期调用会失败）
- **Decision**: 打开/保存大文件数据经**桥接 base64 字符串**传递（openProject 结果与 saveProject 输入）
  - **Rationale**: 实现最简单、时序可控；MVP 项目文件通常 <50MB（base64 后 ~67MB 字符串，ArkWeb 桥接实测可承受）
  - **Alternatives considered**: 沙箱文件 + 拦截 fetch（可扩展性更好但协议复杂，作为 >50MB 场景的后备方案记录，不进入 MVP）
- **Decision**: 恢复点由 web 侧 shim 定时推送项目快照（默认 30s，preferences 可配），native 写入沙箱 `restore/` 目录保留最近 5 份；启动时 native 检测到恢复点则弹原生提示
  - **Rationale**: 与桌面版行为对齐（异常退出可恢复），数据源头在 web 侧 VM，推送模式避免 native 侧轮询
  - **Alternatives considered**: native 定时 runJavaScript 拉取（需要 web 侧暴露存储读取，协议更重）
- **Decision**: 上游 preload 接口面以 **Phase 4 首步核对构建产物/源码**为准（editor.js、file-access.js、desktop-settings.js 的实际暴露全局与调用方）
  - **Rationale**: 上游 renderer 对 desktop API 的调用点必须逐一核对（已列为 spec Open Question）；shim 的最终方法面以核对结果为准，本 plan 给出的协议为基线设计
  - **Alternatives considered**: 凭 README 推断接口（有偏差风险）
- **Risk - WebGL/WebAudio/Worker**: scratch-render 依赖 WebGL1、scratch-audio 依赖 Web Audio、部分扩展依赖 Worker；ArkWeb 在 PC 模拟器上预期支持（实测确认项，列入实现任务；如不支持需降级方案并回写 spec）
- **Risk - HAP 体积**: bundle 原样打包（数百 MB），hvigor rawfile 编译与 HAP 安装耗时长；release 构建可后续压缩优化（非 MVP）
- **Risk - 上游构建网络依赖**: `npm ci`（含 electron 二进制下载）与 `npm run fetch` 需外网且耗时较长；一次性构建期成本，构建产物拷入工程后应用完全离线
- **Risk - 扩展联网/CORS**: 部分扩展运行时访问外部站点；声明 `ohos.permission.INTERNET`，MVP 不做 CORS 代理（WebSchemeHandler 作为后续增强项）

## Data Model

### DesktopSettings（偏好设置，preferences 持久化，键-值）
| 键 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| autosave_enabled | boolean | true | 自动保存/恢复点总开关 |
| restore_interval_sec | number | 30 | 恢复点快照间隔（秒） |
| restore_keep_count | number | 5 | 恢复点保留份数 |
| last_save_dir | string | '' | 上次保存目录提示（尽力而为，PC 权限允许时） |

### RestorePoint（恢复点，沙箱文件 `restore/restore_<ts>.bin`）
| 字段 | 类型 | 说明 |
|---|---|---|
| 文件内容 | string | project 数据 base64（web 推送） |
| 文件名时间戳 | number | 快照时间（排序与清理依据） |

### ProjectFile（项目文件，打开/保存瞬时实体）
| 字段 | 类型 | 说明 |
|---|---|---|
| uri | string | picker 返回的文档 URI |
| name | string | 文件名（含扩展名） |
| dataBase64 | string | 文件内容 base64（桥接传输格式） |

## Contracts & Interfaces

### URL 与拦截约定（BundleInterceptService）
- 入口 URL：`https://turbowarp.local/index.html`（自定义虚拟 origin，无实际网络请求）
- `onInterceptRequest` 拦截所有 `https://turbowarp.local/*` 请求：
  - `index.html` → 返回 rawfile 内容 + 在 `</head>` 前注入 `<script src="https://turbowarp.local/shim.js"></script>`
  - `shim.js` → rawfile/editor/shim.js
  - 其余路径 → 映射 `rawfile/editor/<path>`，按扩展名设置 MIME（html/js/css/json/svg/png/jpg/gif/webp/ico/woff/woff2/ttf/mp3/ogg/wav 等）
  - `rawfile/editor/library-files/`、`rawfile/editor/extensions/` 随上述映射一并覆盖（上游产物原样拷贝）

### Web → Native 桥接（`window.turbowarpNative`，javaScriptProxy 注入）
| 方法 | 参数 | 返回 | 说明 |
|---|---|---|---|
| openProject | - | void | 触发原生文件选择（.sb3/.sb2/.sb/.turbo），完成后经回调返回 |
| saveProject | base64: string, suggestedName: string | void | 弹原生保存对话框，写入解码后的 .sb3 |
| getSetting | key: string | string | 读偏好（JSON 字符串） |
| setSetting | key: string, value: string | void | 写偏好并 flush |
| saveRestorePoint | dataBase64: string | void | 推送恢复点快照 |
| getRestorePoints | - | string | 返回恢复点列表 JSON（id/时间戳） |
| loadRestorePoint | id: string | string | 返回指定恢复点 base64 |
| deleteRestorePoint | id: string | void | 删除指定恢复点 |
| getPlatformInfo | - | string | 返回 `{"platform":"ohos","desktop":true}` 供 renderer 识别桌面环境 |

### Native → Web 回调（runJavaScript 调用 web 侧全局函数）
| 回调 | 参数 | 说明 |
|---|---|---|
| window.__twOnOpenProject | base64, fileName | 打开成功（shim 转交上游接口面） |
| window.__twOnOpenProjectError | message | 打开失败/取消 |
| window.__twOnSaveProject | result('ok'/'cancel'/'error'), message | 保存结果 |
| window.__twOnRestoreData | base64 | 用户确认恢复后推送数据 |

### shim（rawfile/editor/shim.js）
- 在业务脚本前定义 `window.desktop`（等价上游 preload 暴露面，**Phase 4 首步按上游源码核对后定稿**），内部转发至 `window.turbowarpNative`，并按上游调用约定转换数据格式
- 定时（restore_interval_sec）调用 `saveRestorePoint` 推送项目快照（快照数据来源按上游接口约定获取）
- 兼容设计：上游接口缺失时降级（不抛异常），保证编辑器本体可用

### 权限（module.json5）
- `ohos.permission.INTERNET`（扩展联网、fetch 脚本所需）

### 构建期流程（Phase 4 执行，一次性）
1. 临时目录克隆 `TurboWarp/desktop`（`--recursive`），`npm ci`、`npm run fetch`、`npm run webpack:prod`
2. 拷贝 `dist-renderer-webpack/`、`dist-library-files/`、`dist-extensions/` → `entry/src/main/resources/rawfile/editor/`
3. 编写 `shim.js` 放入 `rawfile/editor/`
4. 核对上游 `src-preload/*.js` 与 `src-renderer-webpack/editor` 中 desktop API 调用点，定稿 shim 接口面
