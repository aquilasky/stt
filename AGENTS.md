# LectureCaption Agent Instructions

本文件适用于仓库根目录及其全部子目录。所有参与开发、审查、测试和发布的代理必须遵守。

## 1. 最高优先级规则

### 1.1 严格遵守开发计划

- `docs/DEVELOPMENT_PLAN_1.1.md`（1.1.0）、`docs/DEVELOPMENT_PLAN_1.1_X.md`（1.1.1–1.1.8）、`docs/DEVELOPMENT_PLAN_1.2.md`（1.2.0）以及 `docs/DEVELOPMENT_PLAN_FIX_AND_EVOLUTION.md`（1.1.9–1.3.2）均为已完成基线；后续新迭代必须先立项并更新权威开发计划后再实施。
- 严格按照权威开发计划中确定的 Feature 顺序推进；前一个 feature 未完成全部质量门禁并获得确认前，不得开始下一个 feature。
- 不得擅自合并、拆分、跳过、提前实现或扩大 feature 范围。发现计划与代码现状冲突时，先更新计划并向用户说明，再继续实现。
- `docs/MVP_DEVELOPMENT.md` 描述 1.0 基线架构；`docs/VERSION_CONTROL.md` 和 `docs/MANUAL_TEST_CHECKLIST.md` 分别是版本控制与手工测试的权威规范。
- 原文识别链路优先。翻译、导出、动画和界面状态不得阻塞或改变音频采集、STT 事件处理和 `TranscriptStabilizer` 的既有行为，除非当前 feature 明确要求改变它。

### 1.2 避免过度防御性编程

- 只实现当前 feature 的明确需求、已确认边界和可复现故障，不为假设性的未来场景堆叠分支、包装层或状态。
- 不添加未经计划要求的兼容层、数据迁移、自动修复、重试、回退 Provider、静默降级或兜底值。
- 对无效数据和不满足的前置条件应尽早、明确地失败并保留原始证据；不得吞掉错误后伪装成功。
- 不以大量 `try?`、空 `catch`、无差别默认值或重复 guard 隐藏程序错误。可恢复错误必须有明确恢复边界，不可恢复错误必须向用户呈现可操作信息。
- 不为只有一个实现或一次调用的代码预先设计复杂协议、工厂、注册表或通用框架。只有能减少当前真实复杂度、消除有意义重复或匹配现有架构时才增加抽象。
- 测试应覆盖真实合同、边界和回归风险，不为了覆盖率复制实现逻辑或锁死无关内部细节。
- 简单实现不等于忽略必要的资源清理、并发隔离、错误传播和数据一致性；这些属于功能正确性，而不是过度防御。

### 1.3 托管服务与费用控制

2026-09-28 用户授权更新（优先于本文件及旧计划中一律禁用 CI 的条款）：仓库已公开，允许且仅允许公开仓库的标准 GitHub-hosted runner 执行测试和构建。禁止 larger runner、付费 Marketplace、Actions 缓存/产物上传、自动部署和自动发布。工作流必须在 job 级检查仓库非私有，使用只读权限、超时与取消重复运行。仓库转私有时停止运行 CI。本地测试、手工验收、密钥扫描及发布产物检查仍必须保留；历史禁令继续适用于未获授权的其他托管服务。

- 禁止创建、触发、重跑、等待或依赖 GitHub Actions、GitHub-hosted runner、CI/CD 工作流、定时工作流或 workflow dispatch；质量门禁必须在本机执行并记录结果。
- 禁止使用 GitHub Codespaces、付费 Marketplace App、付费 GitHub 附加服务，或任何可能产生费用的第三方托管构建、测试、部署、监控或分析服务。
- 对计费状态不明确的 GitHub 或第三方能力，默认视为禁止；只有用户在当前请求中明确授权具体服务和操作时才能使用。
- 文档或维护提交必须避免触发工作流；若仓库曾配置工作流，应删除或保持禁用状态，且不得把远端 CI 检查设为合并前置条件。

## 2. Feature 开发流程

每次只推进一个 feature，固定流程如下：

```text
确认范围、非目标、验收标准和测试方案
-> 从最新 main 创建 feature 分支和 Draft PR
-> 实现并补充测试
-> 调用独立子代理进行代码审查
-> 修复所有阻断问题
-> 本地自动化测试和 arm64 Debug 构建
-> 主代理完成可操作的手动测试
-> 补充用户手工测试清单
-> 用户完成必测项并确认
-> PR Ready / Squash Merge
-> 才能开始下一个 feature
```

- 自动化测试或手动测试失败时，返回实现阶段修复并重新验证。
- 修复涉及核心逻辑、并发或数据合同后，必须再次进行子代理代码审查。
- 用户未确认必测用例前，不得将 feature 标记完成、合并 PR 或开始下一项。
- 一个 feature 范围过大时，先在开发计划中明确拆分及顺序，不得在实现过程中暗自扩展多个独立功能。

### 2.1 Antigravity 专用约束：多智能体分工、并行协作与模型固定（总指挥 + Neon + Hydrogen）

> **适用范围说明**：本小节为 **Google Antigravity 环境专用约束**（适用于 `/swarm` 多智能体协作面板及 Antigravity 常驻子代理编排；非 Antigravity 环境继续按第 2 节常规流程执行）。注意仅在用户显式调用 `/swarm` 或当前会话已存在活跃 swarm 时使用 `swarm` 工具与面板 `@` 唤醒；常规会话下通过常驻子代理（`invoke_subagent` + `send_message`）执行同等角色隔离、模型遵循与休眠复用。

1. **角色职责与模型固定**：
   - **总指挥（`coordinator`，当前主会话）**：负责需求拆解、Issue 与开发计划（`docs/DEVELOPMENT_PLAN_*.md`）规划、跨模块接口与数据契约拍板、派发任务简报（Brief）、裁决审查分歧、把控 PR 合入顺序与向用户汇报。**总指挥不直接编写业务/测试代码，也不在主会话内亲自执行耗时 `xcodebuild` 编译、全量测试或 Release 打包校验**（仅做仓库基线初始化、Git 分支/合并复核与必要的轻量只读查阅）。
   - **独立编码代理（`coder` 或并行分片 `coder-<module>`，固定 Gemini 4 Neon）**：独立负责各自所领 Issue 边界内的 Swift 源码模块（`Sources/LectureCaption/Audio`、`Speech`、`Translation`、`Session`、`Usage`、`Export`、`Features`）、构建与安全脚本（`Scripts/*.sh`）、单元测试（`Tests/`）、PR 描述单及配套文档（`README.md`、`docs/`、`docs/MANUAL_TEST_CHECKLIST.md`）编写与返修。
   - **独立测试代理（常驻名 `tester`，固定 Gemini 4 Hydrogen）**：独立负责各 PR 分支的本地自动化测试（`git diff --check`、`swift test`、`arm64` macOS Debug/Release `xcodebuild`、本地 Gitleaks `Scripts/check-secrets.sh` 三模式扫描、Release 产物隐私检查 `Scripts/check-release-privacy.sh`）与可操作的手动端到端实测（启动隔离存储目录的编译产物 App、本地 Mock/Fixture 全链路识别与流式翻译回放、悬浮窗多模式与缩放拖拽实测、断网/超时/无效 JSON 原样保留反例校验；不主动调用产生真实费用的云端 API）。
   - **独立静态审查代理（常驻名 `reviewer`，固定 Gemini 4 Neon）**：使用只读视角独立负责各 PR 分支相对 `main` 的静态代码、Swift 6 并发隔离（`Actor` / `@MainActor`）、原文链路零阻塞与凭据/端点安全审查（严格执行第 1.2 节“避免过度防御性编程”与第 3 节“审查优先级”）。`reviewer` **严禁直接修改任何文件或运行带写副作用的命令**，只输出分级问题清单（阻断 / 非阻断，附精确文件路径与行号）并交回对应 `coder-*` 修复。
   - 未经用户许可或发生配额耗尽，不混用角色职责、不擅自切换模型家族；因配额或容量耗尽需切换模型时，必须先告知用户并说明原因。

2. **并行开发与常驻代理连续性原则**：
   - **可并行尽并行**：在 Antigravity 多智能体模式下，凡目录边界正交且跨模块数据契约已提前冻结的独立子模块任务（如互不冲突的 `Audio`、`Speech`、`Usage`、`Session` 独立 Issue，不并发争抢同一核心状态文件），可拆分为独立 Issue 并派发给并行 `coder-<module>`（Neon）在各自独立的隔离工作区（Git Worktree / `workspace: "share"`）中同时推进；存在强前置依赖或共享同一核心文件的任务仍保持串行，且每个 PR 仍须独立通过全部质量门禁与用户必测确认后按计划顺序 Squash Merge。
   - **单线返修连续性**：同一 PR 的后续测试缺陷修复与审查返修，一律由原负责该 PR 的 `coder-<module>` 连续承接；自动化/手动测试与静态审查分别由常驻 `tester`（Hydrogen）与常驻 `reviewer`（Neon）连续执行。
   - **常驻休眠与唤醒交接**：各代理完成当轮工作后保持 `waiting` / 空闲休眠状态，在 `/swarm` 面板通过 `@coder-*` / `@tester` / `@reviewer` 唤醒交接（常规子代理模式下通过 `send_message` 复用原会话 ID），**禁止每完成一个小步骤就 `kill` 销毁并重建代理**（仅在该代理负责的任务已合入落地、工作彻底结束后再清理）。

## 3. 审查优先级

- 功能正确性和用户请求是当前个人 MVP 的首要目标。
- 重点检查：核心行为回归、数据丢失或重复、并发与资源生命周期、错误处理、测试缺口，以及 API Key 是否泄漏。
- 会阻断主要流程、破坏原文链路、损坏记录或导致崩溃的问题必须在当前 feature 修复。
- 对主要功能无影响或影响极低的问题可以记录在 PR 中并暂缓，不得因此无限扩大当前 feature。
- 安全性问题可以按个人本地应用的实际风险降低优先级，但 API Key 不得进入 Git、日志、课堂记录或导出文件。
- 用户输入可改变携带 API Key、术语或音频的目标主机时，属于凭据与原始音频外传风险，必须阻断发布，不得按一般低风险安全问题暂缓。

## 4. 测试规范

每个 feature 至少执行：

```bash
git diff --check
swift test
```

并完成 arm64 macOS Debug 构建以及与变更范围匹配的单元测试、集成测试和手动测试。

- 网络、持久化、导出、并发或 UI 变更必须增加针对该范围的测试。
- 安全、凭据或 Release 构建变更必须执行权威计划要求的本地密钥扫描和产物隐私检查；不得用未运行、被跳过或仅扫描当前 diff 的结果代替要求的范围。
- 主代理应实际运行应用并完成其能够操作的手动验证，不能仅依赖单元测试或静态分析。
- 无法由代理可靠完成的麦克风、系统权限、真实 API、息屏、多个桌面、全屏或长时间运行操作，必须写入 `docs/MANUAL_TEST_CHECKLIST.md` 交由用户执行。
- 每个用户测试用例必须包含：前置条件、明确步骤、输入、预期输出和需要记录的结果。
- 所有标记为“必测”的用例通过后，feature 才能完成。

## 5. Git 与 Pull Request

- `main` 必须保持可构建；禁止直接在 `main` 上开发或推送业务变更。
- 每个 feature 通常对应一个 Issue、短生命周期分支和 PR。
- 分支命名使用：
  - `feature/<issue>-<slug>`
  - `fix/<issue>-<slug>`
  - `chore/<issue>-release-x.y.z`
- 首次推送后尽早创建 Draft PR，并持续记录范围、测试结果、手工验证和已暂缓问题。
- 默认使用 Squash Merge。合并后删除本地和远程 feature 分支。
- 只允许在个人 feature 分支使用 `git push --force-with-lease`；禁止普通 `--force`，禁止改写 `main` 历史。
- 使用 Conventional Commits：`<type>(<scope>): <imperative summary>`。允许的 type 包括 `feat`、`fix`、`test`、`docs`、`refactor`、`chore`、`build` 和 `ci`。
- 不修改、删除、清理或提交无关的用户文件。未跟踪的 `Release/` 必须保留且不得加入普通功能 PR。

## 6. 数据与配置约束

- Debug 与 Release 必须继续使用独立的 Bundle ID、应用配置目录、API Key 和课堂记录。
- API Key 允许存放在本机明文配置文件中，但配置文件必须被 Git 忽略，并且不得写入日志、课堂记录或导出文件。
- `Release/`、`Sessions.json`、`Sessions.sqlite`、`Sessions.sqlite-wal`、`Sessions.sqlite-shm`、`APIUsage.json`、`LocalCredentials.json` 和私钥/证书材料必须保持 Git 忽略；扫描发现疑似凭据时明确失败，不得自动删除证据或改写历史。
- 无效的 `Sessions.json` 必须保持原样并报告包含完整路径的明确错误。
- 不得自动迁移、重命名、隔离、删除、覆盖、修复或替换无效的 `Sessions.json`。
- 不为旧记录自动回填新字段，也不添加开发计划未要求的隐式格式兼容。
- 音频默认不落盘。

## 7. 发布规范

- 使用语义化版本 `MAJOR.MINOR.PATCH`。
- 发布前必须完成对应版本开发计划、全部 feature 门禁、回归测试、Release 构建和产物验证。
- 每次 GitHub Release 必须同时包含：
  - `LectureCaption.app`
  - `LectureCaption.zip`
  - `LectureCaption.dmg`
- 发布资产文件名不附带版本号；版本由 Git tag 和 GitHub Release 表示。
- Release 构建不得意外携带 Debug 配置、Debug 历史记录、开发机 API Key 或其他本机状态。
- Release 主可执行文件不得包含 coverage/profile runtime、`.profraw` 标记或开发机绝对源码路径；APP、ZIP 和 DMG 均须在本机通过产物检查。

## 8. 已完成版本基线与演进顺序

1. `1.1.1` ～ `1.1.8`（已完成）：阿里云端点校验、敏感文件防护、Release 隐私清理、浮窗/主界面跟随、会话按钮、配置分离、本地 API 用量与手动监听阈值（#86）。
2. `1.1.9` ～ `1.1.13`（已完成）：音频保序合并零丢帧（#88）、Qwen 3.1 `stash`/`heartbeat` 与稳定器收尾（#89）、动态上下文与停机排空（#83）、2027 计费日历与配置即时持久化/清理（#90）、语音频带 VAD 与滑动最小统计量（#53），以及 Priority-0 自动化 E2E 基建（#96）。
3. `1.2.0`（已完成）：不改变原文链路的低延迟实时 SSE 流式翻译与零跳动字幕渲染（#91）。
4. `1.3.0`（已完成）：后台 `SpeechSessionCoordinator`、弱网 WebSocket 看门狗、45s 内存 `SampleRingBuffer` 重连补发与边界去重（#92）。
5. `1.3.1`（已完成）：面向课堂长难句的自适应 `SmartSegmenter` 软/硬上限切分与 1.5s 微短引子合并（#93）。
6. `1.3.2`（已完成）：原生 `SQLite3` WAL 增量存储（`Sessions.sqlite`）、FTS5 跨课堂全文检索、单句校对编辑与双语 Markdown 导出（#94）。

MiMo ASR、系统音频采集和其他未列入当前计划的能力不得暗自混入维护提交，需在后续计划中独立评估立项。
