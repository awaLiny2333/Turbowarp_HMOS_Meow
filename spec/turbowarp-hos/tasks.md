# Tasks: TurboWarp HarmonyOS 移植（turbowarp-hos）

**Input**: Design documents from `spec/turbowarp-hos/`（spec.md + plan.md）
**Prerequisites**: plan.md ✅、spec.md ✅
**Tests**: 本特性未要求单元测试任务（spec.md 未请求 TDD），验证依赖 Phase 5 构建/部署。
**Organization**: 任务按用户故事分组，每个故事可独立实现与验证（对应 spec.md US1-US7）。

## Format: `[ID] [P?] [Story] Description`

- **[P]**: 可并行（不同文件、无未完成任务依赖）
- **[Story]**: 所属用户故事（US1-US7）
- 描述含精确文件路径（工程根：`E:\linys\Harmony_Projects\Turbowarpeow\`）

## 路径约定

- HarmonyOS 工程源码位于 `entry/src/main/ets/`，资源位于 `entry/src/main/resources/`
- 上游构建目录（一次性、不入库）：`C:\Users\meowDUO\AppData\Local\Temp\deveco\turbowarp-upstream`
- 特性文档：`spec/turbowarp-hos/`

---

## Phase 1: Setup（工程初始化）

**Purpose**: 创建 HarmonyOS 工程骨架与应用元信息

- [X] T001 加载 deveco-create-project skill，在当前工作目录 `E:\linys\Harmony_Projects\Turbowarpeow` 初始化 HarmonyOS 工程（Empty Ability 模板，API 12+；若脚手架报 PROJECT_EXISTS 冲突则按 skill 指引让用户选择）
- [X] T002 配置应用元信息与权限：在 `entry/src/main/module.json5` 声明 `ohos.permission.INTERNET` 权限；确认应用名称/图标（AppScope/resources/base/、entry/src/main/resources/base/）

---

## Phase 2: Foundational（阻塞性前置，任何用户故事前必须完成）

**Purpose**: 上游 bundle 构建入包、shim 接口面定稿、基础服务层（拦截/存储/文件），完成后所有 US 才能开工

**⚠️ CRITICAL**: 本阶段未完成前不得开始任何 US 任务

- [X] T003 在 `C:\Users\meowDUO\AppData\Local\Temp\deveco\turbowarp-upstream` 克隆 TurboWarp/desktop（`git clone --recursive`）并执行 `npm ci` + `npm run fetch` + `npm run webpack:prod` 构建编辑器 bundle（网络耗时任务，失败重试）
- [X] T004 将上游构建产物 `dist-renderer-webpack/`、`dist-library-files/`、`dist-extensions/` 完整拷贝至 `entry/src/main/resources/rawfile/editor/`（静态资源/素材/扩展随包分发）
- [X] T005 核对上游 `src-preload/*.js`（editor.js/file-access.js/desktop-settings.js 等）与 `src-renderer-webpack/editor` 中对 desktop API 的调用点，产出 shim 接口面定稿说明并记录于 `spec/turbowarp-hos/shim-interface-notes.md`
- [X] T006 依据 T005 定稿编写 shim.js（定义 `window.EditorPreload`/`window.PromptsPreload` 等价接口并转发 `window.turbowarpNative`、含降级容错与定时恢复点推送）至 `entry/src/main/resources/rawfile/editor/shim.js`
- [X] T007 [P] 创建模型与常量：`DesktopSettings.ets`（键/默认值）、`BridgeProtocol.ets`（桥接消息与回调类型）、`Constants.ets`（桥名、虚拟 origin、rawfile 路径、扩展名/MIME 表）于 `entry/src/main/ets/model/`、`entry/src/main/ets/common/`
- [X] T008 [P] 实现 SettingsStore（preferences 封装：get/set/flush/ValueType 转换）于 `entry/src/main/ets/data/SettingsStore.ets`
- [X] T009 实现 BundleInterceptService（onInterceptRequest 拦截 `https://turbowarp.local/*` → rawfile 响应 + 扩展名 MIME 表 + gui.html 在 `</head>` 前注入 shim 引用）于 `entry/src/main/ets/service/BundleInterceptService.ets`
- [X] T010 [P] 实现 RestorePointStore（沙箱 `restore/` 目录：写入/列举/读取/按保留数清理）于 `entry/src/main/ets/data/RestorePointStore.ets`
- [X] T011 实现 RestorePointService（快照/列举/恢复编排，依赖 T010）于 `entry/src/main/ets/service/RestorePointService.ets`
- [X] T012 [P] 实现 FileService（DocumentViewPicker 打开/保存对话框 + fileIo 读写 + base64 编解码）于 `entry/src/main/ets/service/FileService.ets`

**Checkpoint**: 基础层就绪（bundle 入包、拦截可用、存储/文件服务完成），US 实现可开始

---

## Phase 3: User Story 1 - 启动并进入编辑器（Priority: P1）🎯 MVP

**Goal**: 断网启动进入完整 TurboWarp 编辑器（LoadingView → Web 托管 bundle → 编辑器界面）

**Independent Test**: 断网启动应用，编辑器完整加载且无白屏

- [X] T013 实现 EditorBridge 骨架（javaScriptProxy 注入对象 `turbowarpNative`：getPlatformInfo/getSetting/setSetting/恢复点方法 + runJavaScript 回调封装，方法面对齐 T005 定稿）于 `entry/src/main/ets/service/EditorBridge.ets`
- [X] T014 实现 EditorViewModel（V2 状态：loading/ready/error + Web 生命周期编排 + 桥接注册/注销与防泄漏）于 `entry/src/main/ets/viewmodel/EditorViewModel.ets`
- [X] T015 [P] 实现 LoadingView 与 ErrorView（启动加载指示、bundle 加载失败错误页）于 `entry/src/main/ets/views/LoadingView.ets`、`entry/src/main/ets/views/ErrorView.ets`
- [X] T016 [US1] 实现 Index.ets 主页面（装配三态视图 + Web 组件：src=`https://turbowarp.local/gui.html`、javaScriptAccess/domStorageAccess/javaScriptProxy 属性注入、onInterceptRequest 接 T009、onPageEnd 就绪回调）于 `entry/src/main/ets/pages/Index.ets`

**Checkpoint**: US1 完成 —— 应用启动即可进入编辑器（本故事独立可验证）

---

## Phase 4: User Story 2 - 打开本地项目文件（Priority: P1）

**Goal**: 「从电脑打开」经原生文件选择器加载 .sb3/.sb2/.sb/.turbo 入编辑器

**Independent Test**: 用有效 .sb3 文件执行打开，项目正确载入

- [X] T017 [US2] 在 EditorBridge 实现 openProject 完整流程（FileService.select → 读取 → base64 → runJavaScript 回调 `__twOnOpenProject` / `__twOnOpenProjectError`，含取消/失败处理）
- [X] T018 [US2] 在 shim.js 实现打开回调转交（`__twOnOpenProject` → 按 T005 定稿的上游接口面传递 base64/文件名）与错误提示
- [X] T019 [US2] 集成自查：静态自查完成（arkts_check + hvigor 构建通过 + shim 协议 Node 仿真 21 项全过，含取消无副作用路径）；真机打开 .sb3 全流程验证归入 Phase 5 验证阶段（当前环境无可用模拟器/真机）

**Checkpoint**: US1+US2 均可独立工作

---

## Phase 5: User Story 3 - 保存项目到本地（Priority: P1）

**Goal**: 「保存到电脑」经原生保存对话框输出有效 .sb3

**Independent Test**: 保存后用其他 TurboWarp 实例重开验证有效性

- [X] T020 [US3] 在 EditorBridge 实现 saveProject 流程（接收 base64+suggestedName → FileService.save → 回调 `__twOnSaveProject`('ok'/'cancel'/'error')）
- [X] T021 [US3] 在 shim.js 实现保存调用（按 T005 定稿截获上游保存意图 → 调 `turbowarpNative.saveProject`，保存结果回显编辑器）
- [X] T022 [US3] 集成自查：静态自查完成（shim 写流协议 Node 仿真验证多块拼接/取消 AbortError 静默/覆盖保存 id 回传；构建通过）；真机保存重开一致性验证归入 Phase 5 验证阶段

**Checkpoint**: US1-US3（P1 文件链路）全部闭环

---

## Phase 6: User Story 4 - 桌面设置持久化（Priority: P2）

**Goal**: 桌面设置（自动保存开关/间隔/保留数）修改后重启生效

**Independent Test**: 改设置 → 完全退出 → 重启 → 设置保持

- [X] T023 [US4] 实现原生设置视图 SettingsView（自动保存开关、恢复间隔、保留份数表单，ArkTS 原生 UI）于 `entry/src/main/ets/views/SettingsView.ets`
- [X] T024 [US4] 打通设置读写闭环：EditorBridge getSetting/setSetting ↔ SettingsStore ↔ SettingsView 与 shim 侧同步（保存后 `__twSyncSettings` 即时生效 + shim 30s 轮询兜底）
- [X] T025 [US4] 集成自查：静态自查完成（preferences 持久化链路构建通过）；重启生效验证归入 Phase 5 验证阶段

**Checkpoint**: 设置持久化闭环可用

---

## Phase 7: User Story 5 - 自动保存与恢复点（Priority: P2）

**Goal**: 定时快照项目状态，异常退出后启动提示恢复

**Independent Test**: 编辑不保存 → 强杀进程 → 重启 → 恢复提示与数据一致

- [X] T026 [US5] 在 shim.js 实现定时恢复点推送（按设置间隔调用 `turbowarpNative.saveRestorePoint`，快照经 `setExportForPackager` 回调取 VM 级数据，容错降级；Node 仿真验证推送数据正确）
- [X] T027 [US5] 实现 RestorePromptView（恢复点列表/时间戳展示，确认恢复或放弃清理）于 `entry/src/main/ets/views/RestorePromptView.ets`
- [X] T028 [US5] 实现启动恢复流程：EditorViewModel 启动时经 RestorePointService 检查 → 有恢复点则展示 T027 → 确认后 loadRestorePoint + 就绪后 runJavaScript 推送 `__twOnRestoreData` → shim 经 getInitialFile 转交上游（无恢复点推 `__twOnNoRestore`；shim 120s 兜底）
- [X] T029 [US5] 集成自查：静态自查完成（shim 恢复初始文件流仿真通过：决策前挂起/恢复数据/放弃/迟到忽略）；异常退出恢复与正常退出清理归入 Phase 5 验证阶段

**Checkpoint**: 恢复点闭环可用

---

## Phase 8: User Story 6 - 键盘/鼠标交互与舞台渲染（Priority: P2）

**Goal**: PC 键盘/鼠标操作与 WebGL 舞台渲染流畅

**Independent Test**: 运行键盘控制示例项目验证按键响应与渲染

- [X] T030 [US6] 核对并配置 Web 组件交互能力（静态核对完成：键盘事件获焦即达页面、WebGL1/2 Chromium 标准支持，无配置缺口；舞台实测归入 Phase 5 验证阶段，结论记录于 shim-interface-notes.md §8）

**Checkpoint**: 舞台交互可用

---

## Phase 9: User Story 7 - 内置扩展库离线可用（Priority: P3）

**Goal**: 断网环境添加并使用内置扩展

**Independent Test**: 断网打开扩展列表添加内置扩展并使用其积木

- [X] T031 [US7] 核对扩展离线加载（确认 dist-extensions 已随包生效；扩展列表在线地址已通过 BundleInterceptService 拦截本地化修正，含 CORS 头；Node 仿真 24 项映射用例全过，结论记录于 shim-interface-notes.md §9）

**Checkpoint**: 扩展离线可用

---

## Phase 10: Polish（收尾）

- [X] T032 编写项目 README（构建说明、架构说明、GPL-3.0 合规：根 LICENSE=GPL-3.0、rawfile 内 LICENSE.turbowarp.txt 随包保留、README 注明上游署名）与 `spec/turbowarp-hos/` 文档核对（shim-interface-notes.md 定稿）
- [X] T033 清理：删除临时上游构建目录残留（`C:\Users\meowDUO\AppData\Local\Temp\deveco\turbowarp-upstream` 已删除）、移除调试代码与敏感日志（代码无敏感信息，仅标准 hilog）

---

## Phase 11: Verification

<!-- verification_scope: build-only -->

**Purpose**: 构建 + 部署验证（用户选择 build-only，不含 UI 验证任务）

- [X] T034 构建工程并修复全部编译错误（调用 build_project，迭代修复直到成功）——✅ 1 次构建即成功（BUILD SUCCESSFUL）
- [X] T035 部署应用到 PC 模拟器（调用 start_app，确认安装并启动）——✅ 已部署到用户 PC 模拟器（127.0.0.1:5555，API 24）：安装成功、EntryAbility 首帧绘制、ArkWeb 渲染进程就绪、编辑器页面加载 200、shim.js 正常执行（构建时工程已调整为 compatibleSdkVersion 6.1.1(24)）

---

## 📊 Dependency Graph

```mermaid
graph TD
    T001[T001 工程脚手架] --> T002[T002 权限/元信息]
    T003[T003 上游 clone+npm ci+webpack:prod] --> T004[T004 拷贝 bundle 入 rawfile]
    T004 --> T009[T009 BundleInterceptService]
    T005[T005 核对上游 desktop API 面] --> T006[T006 编写 shim.js]
    T005 --> T013[T013 EditorBridge 骨架]
    T006 --> T018[T018 shim 打开转交]
    T006 --> T021[T021 shim 保存调用]
    T006 --> T026[T026 shim 恢复点推送]
    T007[T007 模型/常量] --> T009
    T007 --> T013
    T008[T008 SettingsStore] --> T024[T024 设置读写闭环]
    T008 --> T013
    T010[T010 RestorePointStore] --> T011[T011 RestorePointService]
    T011 --> T028[T028 启动恢复流程]
    T012[T012 FileService] --> T017[T017 openProject 流程]
    T012 --> T020[T020 saveProject 流程]
    T009 --> T016[T016 Index 主页面]
    T013 --> T014[T014 EditorViewModel]
    T014 --> T016
    T016 --> T017
    T017 --> T019[T019 US2 集成自查]
    T020 --> T022[T022 US3 集成自查]
    T017 --> T020
    T023[T023 SettingsView] --> T024
    T024 --> T025[T025 US4 集成自查]
    T026 --> T028
    T027[T027 RestorePromptView] --> T028
    T028 --> T029[T029 US5 集成自查]
    T016 --> T030[T030 US6 交互核对]
    T004 --> T031[T031 US7 扩展离线核对]
    T034[T034 build_project 修错] --> T035[T035 start_app 部署]
```

## ⚡ Parallel Execution Guide

| Phase | Tasks | Required Files | Execution Notes |
|---|---|---|---|
| Setup | T001→T002 | 工程骨架 | 顺序执行（脚手架先行） |
| Foundational | T003→T004（顺序） | rawfile/editor/ | 网络长耗时任务，单独执行 |
| Foundational | T005→T006（顺序） | shim.js + 定稿说明 | 依赖上游源码核对 |
| Foundational | T007、T008、T010、T012 | model/common、data、service | **[P] 四路并行**（互不依赖） |
| Foundational | T009（依赖 T004/T007）、T011（依赖 T010） | service/ | 分别与并行组对齐 |
| US1 | T013→T014→T016（顺序）+ T015 [P] | service/viewmodel/pages/views | T015 与 T013/T014 并行 |
| US2 | T017→T018→T019 | service/EditorBridge、shim.js | 依赖 T012/T005/T006 |
| US3 | T020→T021→T022 | service/EditorBridge、shim.js | 依赖 T017（US2 之后） |
| US4 | T023 [P] ∥ T024 | views/SettingsView、data | T023 与 T024 可并行 |
| US5 | T026 [P] ∥ T027→T028→T029 | shim.js、views、viewmodel | T026 与 T027 并行，T028 依赖两者 |
| US6/US7 | T030 ∥ T031 | pages、rawfile | 互不依赖，可并行 |
| Polish | T032 ∥ T033 | README、清理 | 并行 |
| Verification | T034→T035 | 全工程 | 顺序执行 |

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: 无依赖，最先执行
- **Foundational (Phase 2)**: 依赖 Setup；**阻塞所有用户故事**（bundle 入包、拦截、服务层就绪前 US 无法开工）
- **User Stories (Phase 3-9)**: 全部依赖 Foundational；故事间仅 US3 依赖 US2（保存回调与打开共用桥接通道），其余可按优先级顺序（P1→P2→P3）或并行执行
- **Polish (Phase 10)**: 依赖所有目标 US 完成
- **Verification (Phase 11)**: 依赖全部实现完成

### User Story Dependencies

- **US1 (P1)**: Foundational 后即可开始（T013→T014→T016 顺序）
- **US2 (P1)**: 依赖 US1 的 EditorBridge 骨架与 FileService（T012）；shim 转交依赖 T005/T006
- **US3 (P1)**: 依赖 US2（T017 的桥接通道）
- **US4 (P2)**: 依赖 SettingsStore（T008）与 EditorBridge（T013）
- **US5 (P2)**: 依赖 RestorePointService（T011）与 EditorViewModel（T014）
- **US6 (P2)**: 依赖 Index 页面（T016）—— 无其他故事依赖
- **US7 (P3)**: 依赖 bundle 入包（T004）—— 无其他故事依赖

### Within Each User Story

- 桥接方法先于视图（EditorBridge → ViewModel → 视图装配）
- 服务层先于页面集成（FileService/RestorePointService 先于 EditorBridge 流程）
- 集成自查（构建+部署+手动验证）作为故事完成判定

### Parallel Opportunities

- Foundational：T007/T008/T010/T012 四路并行（不同文件）
- US1：T015（视图）与 T013/T014（桥接/编排）并行
- US4：T023（视图）与 T024（读写闭环）并行
- US5：T026（shim 推送）与 T027（提示视图）并行
- US6/US7、Polish 各任务并行

## Parallel Example: Foundational

```text
# 四路并行（互不依赖，不同文件）：
Task: "T007 模型与常量 model/ + common/"
Task: "T008 SettingsStore data/SettingsStore.ets"
Task: "T010 RestorePointStore data/RestorePointStore.ets"
Task: "T012 FileService service/FileService.ets"
```

## Implementation Strategy

### MVP First（US1-US3，P1 文件链路）

1. 完成 Phase 1-2（Setup + Foundational，含上游 bundle 构建入包）
2. 完成 Phase 3：US1（启动进入编辑器）→ **STOP and VALIDATE**（断网启动无白屏）
3. 完成 Phase 4：US2（打开项目）→ **STOP and VALIDATE**（.sb3 正确载入）
4. 完成 Phase 5：US3（保存项目）→ **STOP and VALIDATE**（.sb3 可重开）
5. 至此 MVP 可演示/交付

### Incremental Delivery

1. Setup + Foundational → 基础就绪
2. US1 → 验证 →（MVP 起点：编辑器可用）
3. US2 → 验证 → 打开链路
4. US3 → 验证 → 文件闭环
5. US4 → 验证 → 设置持久化
6. US5 → 验证 → 恢复点
7. US6 → 验证 → 交互
8. US7 → 验证 → 扩展离线
9. 每个故事独立验证，不破坏既有功能

### Sequential Default

单执行线程（本工程实际执行方式）：按 T001→T035 顺序执行；[P] 标记任务在单线程下仍按 ID 顺序完成即可（并行标记用于多线程/多代理调度场景）。

## Notes

- [P] 任务 = 不同文件、无未完成依赖
- [Story] 标签将任务映射到 spec.md 的 US1-US7，保证可追踪性
- 每个故事结束后执行集成自查（构建+部署+手动验证）作为检查点
- T003 网络长耗时任务：npm ci 与 fetch 需外网，若失败重试；产物入包后应用完全离线
- T005 的定稿说明（shim-interface-notes.md）是 T006/T013/T018/T021/T026 的契约依据，定稿前不得实现相关 shim 逻辑
- 避免：模糊任务、同文件并发冲突、破坏故事独立性的跨故事依赖

## Summary Report

- **任务总数**: 35（T001-T035）
  - Setup: 2 · Foundational: 10 · US1: 4 · US2: 3 · US3: 3 · US4: 3 · US5: 4 · US6: 1 · US7: 1 · Polish: 2 · Verification: 2
- **并行机会**: Foundational 4 路并行（T007/T008/T010/T012）、T015、T023∥T024、T026∥T027、T030∥T031、T032∥T033
- **独立测试标准**: 每个 US 有独立测试点（见各 Phase 的 Independent Test / 集成自查）
- **建议 MVP 范围**: US1-US3（P1 文件链路闭环，T001-T022）→ 交付首个可演示版本；US4-US7 为 P2/P3 增量
- **格式校验**: 全部任务 `- [ ]` + 唯一顺序 ID + US 标签仅出现在 US 阶段 ✅
