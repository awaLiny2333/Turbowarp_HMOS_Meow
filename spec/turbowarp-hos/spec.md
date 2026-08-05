# Feature Specification: TurboWarp HarmonyOS 移植（turbowarp-hos）

**Created**: 2026-08-05
**Status**: Implemented（实现完成；构建/启动/多窗口/全屏/addons/导出等经真机验证；打开/保存/设置/恢复点的完整真机往返验证待补）
**Input**: 用户描述：将 TurboWarp Desktop（Electron 应用，基于 https://github.com/TurboWarp/desktop）移植到 HarmonyOS，主要面向 PC 平台。参考社区 Electron→HarmonyOS 成功移植案例（ohos_electron_hap、bilibili-electron-HarmonyOS、electron-oh 等）。

## Overview

将 TurboWarp Desktop（基于 Electron 的 Scratch 3 增强版离线编辑器，GPLv3.0）移植为 HarmonyOS 原生应用，主要面向 OpenHarmony PC 平台。移植采用社区验证的「ArkTS 原生壳 + ArkWeb 托管编辑器前端 + JS 桥接层」方案：完整复用上游 webpack 构建的 TurboWarp 编辑器（编译器、暗色模式、addons、扩展库等全部保留），用 ArkTS 原生实现 Electron 主进程能力（文件打开/保存对话框、设置持久化、自动恢复点），并注入等价于上游 preload 的桥接 shim，保持完全离线可用。

## User Scenarios & Testing

### User Story 1 - 启动并进入 TurboWarp 编辑器（Priority: P1）

用户从桌面启动应用，看到原生启动壳（加载指示），随后进入完整 TurboWarp 编辑器界面（积木面板、舞台、角色区），全程无需网络。

**Why this priority**: 这是移植成功与否的第一验收点——编辑器能跑起来，其余功能才有载体。

**Independent Test**: 断网环境下启动应用，检查编辑器完整加载且内置素材库/扩展库可用。

**Acceptance Scenarios**:

1. **Given** 应用已安装且网络断开, **When** 用户启动应用, **Then** 显示原生加载页，并在数秒内进入完整 TurboWarp 编辑器界面（积木面板、舞台、角色区可见）
2. **Given** 编辑器已加载, **When** 用户点击绿旗/开始按钮运行默认项目, **Then** 舞台正常渲染与响应

---

### User Story 2 - 打开本地项目文件（Priority: P1）

用户通过「文件 → 从电脑打开」（或编辑器内对应入口）打开本地 `.sb3` / `.sb2` / `.sb` / `.turbo` 项目文件，项目载入编辑器。

**Why this priority**: 「离线编辑器」的核心价值就是编辑本地文件；打开文件是文件链路的入口。

**Independent Test**: 用任一有效 .sb3 文件执行打开操作，验证原生文件选择器出现且项目正确载入。

**Acceptance Scenarios**:

1. **Given** 编辑器中存在内容, **When** 用户选择「从电脑打开」并选中一个 .sb3 文件, **Then** 弹出原生文件选择对话框，选中后项目载入编辑器，舞台/积木正确显示
2. **Given** 用户打开包含扩展的 .turbo 项目, **When** 加载完成, **Then** 编辑器正常打开、无崩溃

---

### User Story 3 - 保存项目到本地（Priority: P1）

用户通过「文件 → 保存到电脑」将当前项目保存为 .sb3 文件到用户选择的目录。

**Why this priority**: 保存是与打开对称的闭环能力，构成文件链路的完整 MVP。

**Independent Test**: 编辑项目后执行保存，再用其他 TurboWarp 实例打开该文件验证有效性。

**Acceptance Scenarios**:

1. **Given** 编辑器中已有项目内容, **When** 用户选择「保存到电脑」, **Then** 弹出原生保存对话框，保存后生成有效的 .sb3 文件
2. **Given** 用户重启应用, **When** 用「从电脑打开」重新打开刚保存的文件, **Then** 项目内容与保存前一致

---

### User Story 4 - 桌面设置持久化（Priority: P2）

用户在设置入口修改桌面级设置（如自动保存开关、恢复点策略），应用重启后设置保持生效。

**Why this priority**: 桌面应用区别于纯网页的体验保障，但优先级低于文件链路。

**Independent Test**: 修改设置 → 完全退出应用 → 重新启动 → 检查设置仍生效。

**Acceptance Scenarios**:

1. **Given** 用户修改了桌面设置项, **When** 完全退出并重启应用, **Then** 修改后的设置保持生效

---

### User Story 5 - 自动保存与恢复点（Priority: P2）

应用定期将当前项目状态快照为恢复点（存入应用沙箱）；异常退出后再次启动时提示用户恢复。

**Why this priority**: 防止用户丢失工作成果，是桌面版的核心体验之一。

**Independent Test**: 编辑项目不手动保存，强制结束应用进程，重启后验证恢复提示与恢复结果。

**Acceptance Scenarios**:

1. **Given** 用户编辑项目但未手动保存, **When** 应用异常退出后重新启动, **Then** 出现恢复提示，选择恢复后项目状态与退出前一致
2. **Given** 用户正常保存并退出, **When** 再次启动, **Then** 无恢复提示（避免干扰）

---

### User Story 6 - 键盘/鼠标交互与舞台渲染（Priority: P2）

PC 平台上键盘（方向键、空格、游戏按键）与鼠标操作舞台和积木；舞台（WebGL）渲染流畅。

**Why this priority**: TurboWarp 是游戏创作工具，运行游戏的核心交互必须在 PC 上可用。

**Independent Test**: 运行一个使用键盘控制的示例项目，验证按键响应。

**Acceptance Scenarios**:

1. **Given** 项目运行中, **When** 用户按下键盘方向键/空格, **Then** 舞台中的角色正确响应
2. **Given** 运行图形密集项目, **When** 项目持续运行 1 分钟, **Then** 画面流畅、无明显卡顿（帧率感知正常）

---

### User Story 7 - 内置扩展库离线可用（Priority: P3）

编辑器内置扩展库（TurboWarp 扩展）在离线环境下可用，可从扩展列表添加。

**Why this priority**: 扩展是 TurboWarp 差异化价值，但 MVP 验收优先级低于核心链路。

**Independent Test**: 断网环境下打开扩展列表，添加一个内置扩展并使用其积木。

**Acceptance Scenarios**:

1. **Given** 断网环境, **When** 用户打开扩展列表并添加内置扩展, **Then** 扩展积木出现在积木面板且可正常使用

---

### Edge Cases

- 打开损坏或格式非法的项目文件 → 显示友好错误提示，应用不崩溃
- 打开超大项目（>50MB）→ 显示加载进度，UI 不阻塞
- 编辑器 bundle 加载失败（资源缺失）→ 显示明确错误页而非白屏
- 保存时磁盘空间不足或用户取消 → 优雅处理（取消则无副作用，失败则提示）
- 断网时依赖网络的扩展功能 → 优雅降级，不影响编辑器本体
- 恢复点数据损坏 → 跳过该恢复点并提示，不阻塞正常启动

## Requirements

### Functional Requirements

- **FR-001**: 应用启动后必须自动加载本地打包的 TurboWarp 编辑器 bundle（随应用发布的 rawfile 资源），无需网络
- **FR-002**: 用户必须能通过原生文件选择器打开 `.sb3` / `.sb2` / `.sb` / `.turbo` 项目文件并载入编辑器
- **FR-003**: 用户必须能将当前项目保存为 `.sb3` 文件到用户选择的本地目录
- **FR-004**: 系统必须提供 JS 桥接层（等价上游 preload 的 file-access 接口面），使编辑器前端能调用原生文件打开/保存能力
- **FR-005**: 桌面级设置（自动保存开关、恢复点保留策略等）必须持久化，应用重启后生效
- **FR-006**: 系统必须实现自动保存/恢复点机制：定期将项目状态快照写入应用沙箱，异常退出后启动时提供恢复提示
- **FR-007**: 编辑器功能（积木编辑、舞台运行、编译器、暗色模式、addons、声音/造型编辑器）必须与上游保持一致——通过复用上游构建产物保证，不得缺失或降级
- **FR-008**: 应用必须完全离线可用：内置素材库、扩展库、字体等本地资源随应用打包
- **FR-009**: 桥接层接口设计必须为后续特性预留扩展点（自定义 JS/CSS、自定义扩展从文件加载）——预留但不作为 MVP 验收范围
- **FR-010**: 应用必须声明所需权限（INTERNET 等），并在权限缺失或网络异常时优雅降级
- **FR-011**: 应用必须正确显示原生加载页/错误页，避免白屏

### Key Entities

- **项目文件（Project File）**: `.sb3`/`.sb2`/`.sb`/`.turbo` 格式的 Scratch 项目归档（含 project.json 与资源），是打开/保存链路的核心数据载体
- **桌面设置（Desktop Settings）**: 键值型偏好项（自动保存开关、恢复点策略），持久化于应用沙箱
- **恢复点（Restore Point）**: 定期快照的项目状态数据，用于异常退出后的会话恢复
- **编辑器 Bundle（Editor Bundle）**: 上游 `webpack:prod` 构建的静态前端产物（HTML/JS/CSS/素材/扩展），随应用打包并由 ArkWeb 托管

## Success Criteria

### Measurable Outcomes

- **SC-001**: 断网环境下首次启动到进入编辑器界面 ≤ 10 秒（PC 模拟器，release 构建）
- **SC-002**: 打开 ≤ 20MB 的有效 .sb3 文件成功率 100%，且加载完成 ≤ 5 秒
- **SC-003**: 保存操作 100% 生成可被其他 TurboWarp 实例再次打开的有效 .sb3 文件
- **SC-004**: 完全离线（无网络）环境下编辑器核心功能 100% 可用
- **SC-005**: 桌面设置修改后重启 100% 保持生效
- **SC-006**: 连续 30 分钟编辑器操作（打开/保存/运行项目/积木编辑）0 崩溃
- **SC-007**: 异常退出后恢复点恢复成功率 ≥ 90%

## Assumptions

- 目标平台为 OpenHarmony PC（x86_64）模拟器（DevEco，API 12+）；真机兼容性不在首版验收范围
- 编辑器 bundle 通过本地克隆 TurboWarp/desktop 仓库（master 分支）执行 `npm ci` + `npm run fetch` + `npm run webpack:prod` 构建，将 `dist-renderer-webpack`、`dist-library-files`、`dist-extensions` 产物随应用打包（本机已具备 Node v24 工具链）
- 上游 TurboWarp Desktop 为 GPL-3.0 许可：本移植项目（含随包分发的上游构建产物）需以 GPL-3.0 兼容方式开源并保留上游署名与 LICENSE
- 首版（MVP）明确不在范围内：自定义 JS/CSS（userscript.js/userstyle.css）、自定义扩展从文件加载、打包器、多窗口、云变量同步、更新检查
- 编辑器前端通过桥接层注入的 JS 代理对象与原生侧通信；上游 renderer 对 desktop 专用接口的调用在桥接不可用时需优雅降级（不阻塞编辑器本体）
- 应用沙箱目录（el2/base/files 等）作为 Electron userData 目录的等价物
- Web 组件（ArkWeb）在 PC 模拟器上支持 WebGL1/WebGL2 与 Web Audio（TurboWarp 舞台渲染依赖），如实现阶段实测不支持，需启用降级方案并同步更新本规格

## Open Questions

- ~~上游 renderer 对 preload 接口（file-access/desktop-settings/editor 等）的调用点与降级行为~~ —— ✅ 已解决（T005 核对，定稿见 shim-interface-notes.md：EditorPreload 19 方法 + PromptsPreload + AddonsPreload）
- ~~PC 模拟器 Web 组件对 WebGL/Web Audio 的实际支持度~~ —— ✅ 已实测确认（ArkWeb Chromium 内核支持 WebGL1/2 与 Web Audio；舞台渲染正常）
- ~~恢复点触发频率与保留数量默认值~~ —— ✅ 已定（30s 快照、保留 5 份，可在设置面板调整）
