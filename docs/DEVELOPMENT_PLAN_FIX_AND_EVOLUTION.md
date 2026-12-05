# LectureCaption 缺陷修复与架构演进开发计划（1.1.9 ～ 1.3.4）

> 文档状态：In Progress（`1.1.9` ～ `1.3.3` 已合并；`1.3.4` / [#110](https://github.com/aquilasky/stt/issues/110) 开发验证中）
> 制定日期：2026-12-05
> 完成基线：`1.3.3`（`#96` 自动化 E2E 基建 + `1.1.9` ～ `1.1.13` 缺陷清零 + `1.2.0` 实时流式翻译 + `1.3.0` ～ `1.3.3` 架构演进全部落地；`1.3.4` 升级为 100% 云端断句 + 稳定前缀子句/分块预译 + 零 `…` 不回缩平滑交接）
> 覆盖范围：`1.1.9` ～ `1.1.13`（缺陷清零）→ `1.2.0`（低延迟流式翻译）→ `1.3.0` ～ `1.3.4`（高可用、存储演进与云端断句 + 稳定前缀流式预译体验优化）
> 目标平台：macOS 14+ / Apple Silicon（`arm64`）

## 1. 背景与权威衔接关系

本文档基于 2026-12-05 的全库代码审查结果及对 [`anmonick/linguine-live-translate`](https://github.com/anmonick/linguine-live-translate) 的架构对标制定，作为 [1.1.x 开发计划](DEVELOPMENT_PLAN_1.1_X.md)（已完成至 1.1.8 及 #84，当前正在收尾 #86）与 [1.2.0 开发计划](DEVELOPMENT_PLAN_1.2.md) 之间的衔接及后续 `1.3.x` 演进蓝图。

### 1.1 为什么先完成 `1.1.9` ～ `1.1.13` 再进入 `1.2.0`

1. **守住“原文识别链路优先”底线**：审查发现主线程繁忙时 `AudioCaptureController` 会静默覆盖丢弃 40 ms PCM 语音块（#88），且重复术语表会触发 `Dictionary(uniqueKeysWithValues:)` 运行时致命崩溃（#89）。
2. **补齐 Qwen Audio 3.1 与字幕稳定器基础**：当前 3.1 协议未读取 `stash` 增量字段导致 partial 滞后，且 `TranscriptStabilizer` 在断连/暂停后会残留永久 `.provisional` 僵尸段（#89）。若不先修复，`1.2.0` 基于 partial 的流式翻译将直接放大草稿错乱与延迟。
3. **解决真实课堂间歇缺译与跨年计费失效**：用户已报告课堂长句间歇性无译文（#83），且 `UsagePriceSnapshot` 硬编码 `2026` 年将在 `2027-01-01` 导致计费估算全面失效（#90），必须在跨年前清零。
4. **根治持续低音量误触发自动待机（#53）**：吸收 `linguine-live-translate` 经过验证的语音频带能量比 + 滑动最小统计量（Minimum Statistics）方案，从根本上解决自动模式底噪自锁。

### 1.2 全局开发铁律（继承 `AGENTS.md`）

- **严格单 Feature 串行推进**：前一项未完成独立子代理审查、本地自动化测试、arm64 Debug 构建、主代理手动测试及用户必测项确认并 Squash Merge 前，**严禁开始下一项**。
- **原文链路绝对优先**：翻译、持久化、计费和动画不得阻塞或篡改音频采集、STT 事件流及原文权威状态。
- **拒绝过度防御性编程**：只解决真实复现缺陷与本计划明确边界；不引入无调用方的通用抽象、静默吞错兜底或未经计划要求的隐式数据迁移。
- **数据隔离与本地门禁**：Debug 与 Release 保持独立 Bundle ID 与存储目录；无效 `Sessions.json` / `APIUsage.json` 必须原样保留并报告完整路径；涉及凭据或发布构建时必须执行本地 Gitleaks 与发布隐私检查。

---

## 2. 全局排期与 GitHub Issue 映射总表

| 顺序 | 目标版本 | 阶段 | GitHub Issue / 已合并 PR | 建议分支名 | 核心交付结果 |
|---:|---|---|---|---|---|
| 0 | `1.1.8+` | 前置收尾 | [#86](https://github.com/aquilasky/stt/issues/86)（PR [#87](https://github.com/aquilasky/stt/pull/87) 已合并；路线图 PR [#95](https://github.com/aquilasky/stt/pull/95)） | `feature/86-listening-threshold` | 完成 MAN-114 真实麦克风验收并合并手动监听阈值 |
| 0.5 | `1.1.8+` | Priority-0 自动化 E2E 基建 | [#96](https://github.com/aquilasky/stt/issues/96)（PR [#100](https://github.com/aquilasky/stt/pull/100) 已合并） | `test/96-debug-e2e-audio-harness` | `#if DEBUG` 静音 `AVAudioFile` 注入、脚本化 Mock 云端传输、隔离存储/偏好与全链路自动化 E2E 测试 |
| 1 | `1.1.9` | 阶段一：缺陷清零 | [#88](https://github.com/aquilasky/stt/issues/88)（PR [#97](https://github.com/aquilasky/stt/pull/97) 已合并） | `fix/88-audio-delivery-coalescing` | 主线程繁忙时音频块保序合并零丢帧，排空尾帧并消除实时回调堆分配 |
| 2 | `1.1.10` | 阶段一：缺陷清零 | [#89](https://github.com/aquilasky/stt/issues/89)（PR [#99](https://github.com/aquilasky/stt/pull/99) 已合并） | `fix/89-qwen31-stash-and-stabilizer` | 修复重复术语崩溃，补全 Qwen Audio 3.1 `stash`/`heartbeat`，清理 `.provisional` 僵尸段 |
| 3 | `1.1.11` | 阶段一：缺陷清零 | [#83](https://github.com/aquilasky/stt/issues/83)（PR [#101](https://github.com/aquilasky/stt/pull/101) 已合并） | `fix/83-translation-timeout-and-drain` | 修复长句 8s 超时缺译、支持执行期动态上下文、失败态单句重试及停机优雅排空 |
| 4 | `1.1.12` | 阶段一：缺陷清零 | [#90](https://github.com/aquilasky/stt/issues/90)（PR [#98](https://github.com/aquilasky/stt/pull/98) 已合并） | `fix/90-usage-calendar-and-config` | 解除 2026 计费年份硬编码限制，连接配置即时持久化，支持应用内清除 DeepSeek Key |
| 5 | `1.1.13` | 阶段一：缺陷清零 | [#53](https://github.com/aquilasky/stt/issues/53)（PR [#102](https://github.com/aquilasky/stt/pull/102) 已合并） | `fix/53-vad-minimum-statistics` | 语音频带能量比 + 滑动最小统计量防底噪自锁，根治平稳低音量误待机 |
| 6 | `1.2.0` | 阶段二：实时流式翻译 | [#91](https://github.com/aquilasky/stt/issues/91)（PR [#103](https://github.com/aquilasky/stt/pull/103) 已合并） | `feature/91-live-streaming-translation` | partial 防抖流式翻译、单调 `revision` 淘汰、草稿提升与零跳动字幕渲染 |
| 7 | `1.3.0` | 阶段三：架构演进 | [#92](https://github.com/aquilasky/stt/issues/92)（PR [#106](https://github.com/aquilasky/stt/pull/106) 已合并） | `feature/92-ringbuffer-reconnect-replay` | 后台音频协调器下沉、弱网死链探测与动态攒批、采样环形缓冲重连补发及去重 |
| 8 | `1.3.1` | 阶段三：架构演进 | [#93](https://github.com/aquilasky/stt/issues/93)（PR [#104](https://github.com/aquilasky/stt/pull/104) 已合并） | `feature/93-adaptive-smart-segmenter` | 课堂超长从句软/硬上限自然边界切分与 1.5s 微短引子合并 |
| 9 | `1.3.2` | 阶段三：架构演进 | [#94](https://github.com/aquilasky/stt/issues/94)（PR [#105](https://github.com/aquilasky/stt/pull/105) 已合并） | `feature/94-sqlite-fts-and-proofreading` | 原生 SQLite WAL 增量落盘、FTS5 跨课堂全文检索、单句校对编辑与 Markdown 导出 |
| 10 | `1.3.3` | 阶段三：架构演进 | [#108](https://github.com/aquilasky/stt/issues/108)（PR [#109](https://github.com/aquilasky/stt/pull/109) 已合并） | `feature/108-commit-driven-streaming-translation` | 方案 B：区分 Qwen 3.1 `sentence.text`/`stash`、稳定句末自动切段与 320 ms 短停顿定稿、纯定稿驱动单次 SSE 流式翻译（零 `.provisional` 请求、零回退 `…`） |
| 11 | `1.3.4` | 阶段三：架构演进 | [#110](https://github.com/aquilasky/stt/issues/110) | `feature/110-cloud-segmentation-stable-pretranslate` | 100% 云端断句（移除本地切段）+ 稳定前缀子句/分块预译（`350ms` 防抖/`1.5s` 冷却/不掐断在途流/定稿一致零重复）+ 零 `…` 占位与不回缩平滑交接 |

> **暂缓与独立评估项（不混入上述序列）**：
> - [#82](https://github.com/aquilasky/stt/issues/82)（右上角按钮初始浅色外观问题）：低优先级 UI 外观项，待复现确认后独立处理。
> - [#36](https://github.com/aquilasky/stt/issues/36)（主窗口整体交互重构）、[#5](https://github.com/aquilasky/stt/issues/5)（MiMo 分块 ASR）及系统音频内录：均在 `1.3.2` 之后独立评估立项。

### 2.1 Step `0.5`（Priority-0）：全自动端到端测试基建（[#96](https://github.com/aquilasky/stt/issues/96)）

- **定位**：提升为最高优先级并在 `#88` 之前优先落地，为后续 `1.1.9` ～ `1.3.2` 全部 Feature 提供零外放、零麦克风权限弹窗、零云端费用且不污染本机数据的端到端自动验证基础（同时服务 `swift test` 与隔离 Debug `.app` GUI 实测）。
- **严格 `#if DEBUG` 边界**：全部调试注入逻辑收口于 `Sources/LectureCaption/App/DebugFixtureHarness.swift`（整文件 `#if DEBUG`），业务文件仅保留极简条件编译挂钩，Release 构建零代码与符号残留。
- **核心能力**：
  1. 隔离存储与偏好：`LECTURE_CAPTION_DEBUG_STORAGE_DIR` 与 `LECTURE_CAPTION_DEBUG_DEFAULTS_SUITE`；
  2. 静音本地音频文件注入：`FileAudioCapture` 通过 `LECTURE_CAPTION_DEBUG_AUDIO_FILE`、`LECTURE_CAPTION_DEBUG_AUDIO_SPEED` 与 `LECTURE_CAPTION_DEBUG_TRAILING_SILENCE_SEC` 按帧节拍喂入 `AudioPipeline`；
  3. 脚本化本地云端传输桩：`LECTURE_CAPTION_DEBUG_FIXTURE_SCRIPT` 驱动 `FixtureAliyunWebSocketTransport` 与 `FixtureDeepSeekHTTPTransport`，跑通生产级 `AliyunRealtimeSTTProvider`、`TranscriptStabilizer`、`TranslationQueue`、`DeepSeekTranslationProvider`、`LocalSessionHistoryStore` 与 `APIUsageStore`。

---

## 3. 阶段一：核心缺陷清零与稳定性加固（`1.1.9` ～ `1.1.13`）

### 3.1 Feature `1.1.9`：合并主线程待投递音频块并消除实时回调冗余分配（[#88](https://github.com/aquilasky/stt/issues/88)）

- **问题根因**：
  1. `AudioCaptureController.publish(_:generation:to:)` 在 `isDeliveryScheduled == true` 时用新 `PendingDelivery` 直接覆盖未消费旧值，未合并 `chunks` 数组，导致主线程繁忙或短 tap 周期（`< 40ms`）下发生静默语音帧丢包。
  2. Provider 发送 `finish-task` 前未调用 `AudioPipeline.flush()` 排空 `PCM16Chunker` 中不足 40 ms 的尾音。
  3. CoreAudio 实时 tap 锁内每帧执行 `samples.map { Float($0) / ... }` 堆分配、`Data(storage.suffix(capacity))` 切片重分配，且无条件复制整段 800 ms `preRoll.data`。
- **实现方案**：
  - 在 `PendingDelivery` 合并逻辑中将 `chunks` 改为保序追加（`existing.chunks + incoming.chunks`），仅覆盖最新 `levelDBFS`、`isInputActive`、`activityEvent` 与 `endedAt`。
  - 在手动暂停、自动待机和结束会话触发 `requestProviderFinish()` 前，排空 `AudioPipeline.flush()` 非空尾帧并入队发送。
  - `LocalActivityDetector` 改用预分配复用 `[Float]` 缓冲配合 `vDSP_vflt16` / `vDSP_vsdiv` / `vDSP_measqv` 计算电平；`PreRollAudioBuffer` 改为环形字节写入并仅在非活动态向活动态跃迁（或需要预滚）时导出快照。
- **非目标**：不修改自动/手动阈值算法，不改变 WebSocket 协议。
- **验收与测试重点**：
  - 单元测试模拟主线程挂起期间连续 `publish` 10 批含/不含 chunk 的更新，验证送达 `OutputHandler` 的总字节数与 `sequence` 严格连续无丢失；
  - 验证 `flush()` 尾帧在任务收尾时完整送达 Provider；
  - 手工验证连续说话同时高频开关配置弹窗与缩放主窗口，识别文本不漏词。
- **预计工期**：1 个开发日。

### 3.2 Feature `1.1.10`：修复术语表重复词崩溃并补全 Qwen Audio 3.1 `stash` 与稳定器收尾（[#89](https://github.com/aquilasky/stt/issues/89)）

- **问题根因**：
  1. `AliyunRealtimeProtocol.runTask` 使用 `Dictionary(uniqueKeysWithValues:)` 构建 `vocabulary`，当 `glossary` 存在重复 `source` 时直接触发运行时 Fatal Error 崩溃；且未过滤行内编辑产生的空 `source`。
  2. `qwen-audio-3.1-asr-flash-streaming` 流式结果包含 `stash`（未定稿增量词或定稿时的下一句预判对象）及 `sentence.heartbeat == true` 心跳帧，现有解析仅读 `sentence.text` 导致临时字幕滞后，且参数仍传 `semantic_punctuation_enabled: false`。
  3. `TranscriptStabilizer.beginProviderTask()` 只清空索引映射，遗留上一轮未定稿的 `.provisional` 字幕段永久驻留内存却在保存时被丢弃；空文本 `final` 提前返回同样残留 `.provisional` 段。
- **实现方案（吸收 `linguine-live-translate` `QwenDashScopeAdapter` 经验）**：
  - 协议层对 `glossary` 先执行 `trim`、过滤空 `source`，再按确定性顺序去重构建 `vocabulary`；`CourseConfigurationView` 对重复原文词给出拦截或去重更新。
  - `AliyunRealtimeProtocol` 对 Qwen Audio 3.1 传 `punctuation_prediction_enabled: true`（不传 `semantic_punctuation_enabled`）；解析 `result-generated` 时：
    - 若 `sentence.heartbeat == true` 直接忽略；
    - 兼容字符串与嵌套对象两种 `stash` 结构；
    - `sentence_end == false` 时输出 `text + stash` 作为低延迟 `.partial`；
    - `sentence_end == true` 时仅将非空 `text` 定稿为 `.final`，若 `stash` 为非空下一句对象则以对应新标识/时间派发下一句 `.partial`。
  - `TranscriptStabilizer` 增加明确的任务收尾方法（在 Provider 结束/异常断开/会话停止及 `beginProviderTask()` 前调用）：将非空未定稿 `.provisional` 段安全收口为 `.committed`（使其可被保存与翻译）并移除空段；`applyFinal` 遇到空文本时同步移除对应 `provisionalIndexes` 中的残留段。
- **非目标**：不引入本地断句器或断网音频回放。
- **验收与测试重点**：
  - 重复/空白术语表不崩溃且输出预期词表；
  - 覆盖 `heartbeat`、字符串 `stash`、对象型下一句 `stash` 的协议解析测试；
  - 模拟 partial 后断连重开任务、partial 后空 final、partial 后直接结束会话，确认无孤儿 `.provisional` 段且屏幕可见文本不丢失。
- **预计工期**：1～1.5 个开发日。

### 3.3 Feature `1.1.11`：修复长句翻译超时缺失、支持动态上下文与停机优雅排空（[#83](https://github.com/aquilasky/stt/issues/83)）

- **问题根因**：
  1. 非流式请求 `timeout = 8s` 对 25～30 秒长课堂句子过短，高峰期极易超时导致整句缺译。
  2. `.translationFailed` 在主界面与浮窗均无视觉提示、无重试入口，且续录时 `translatedSegmentIDs` 封死了历史失败/未完段的补译。
  3. `stopSession()` 立即取消 `translationQueue` 并置 `nil`，导致在途段及 `finish-task` 补发尾句以悬空的 `.translating` 状态永久写入 `Sessions.json`。
  4. `recentContext` 在入队时静态快照，连续讲话时前句尚在途中导致后句请求丢失前句译文上下文。
- **实现方案（吸收 `linguine-live-translate` `DefaultTranslationEngine` 设计）**：
  - **执行期动态拉取上下文**：`TranslationQueue` 仅排队轻量 `segmentID`（及 `revision`），worker 真正准备发送 HTTP 请求时再向主状态读取最近 6 条已完成确认句的源文与最新译文快照。
  - **合理超时与受控重试**：将非流式请求超时调整至 `20s`；对单次网络超时/`429`/`5xx` 允许最多 1 次短暂退避重试，避免偶发抖动直接丢译文。
  - **失败可见与单句手动重试**：主界面对 `.translationFailed` 显示简洁状态提示与单句“重试”按钮；续录加载历史时仅将已有译文（`.completed`）的段落标记为已译，允许对历史 `.translationFailed` / 遗留 `.translating` 手动重试。
  - **严格停机排空顺序**：`stopSession()` 依次执行：停止麦克风 → 等待 ASR `finish-task` 排空尾句（带上限超时保护，如 `2.5s`）→ 将尾句送入 `TranslationQueue` 并等待在途翻译排空（带上限超时保护，如 `4s`）→ 超时仍未完成的段落统一收敛为 `.translationFailed` 后再最终 flush `Sessions.json`，确保磁盘文件中永不出现悬空的 `.translating`。
- **非目标**：不在本步开启 DeepSeek SSE 流式与 partial 预翻译（留给 `1.2.0`）。
- **验收与测试重点**：
  - 验证第 1 句慢返回、第 2 句紧跟入队时，第 2 句实际发出的 HTTP 请求包含第 1 句译文；
  - 验证翻译失败 UI 展示与点击单句重试成功后持久化更新；
  - 验证 `stopSession()` 在正常排空与超时边界下均不落盘 `.translating` 状态。
- **预计工期**：1.5～2 个开发日。

### 5.5 Feature `1.3.4`：100% 云端断句 + 稳定前缀子句/分块预译 + 零 `…` 不回缩平滑交接（[#110](https://github.com/aquilasky/stt/issues/110)）

- **问题根因（基于 `1.3.3` 实测反馈）**：
  1. 本地自动切句与 `SmartSegmenter` 在复杂讲课语境下仍可能打碎云端原本完整的语义句；回到严格 1:1 云端断句最忠实于 ASR 语义边界。
  2. 在纯定稿驱动模式下，讲者连续说长句时若直到云端 `sentence_end == true` 才首次翻译，首译等待过长；而首字前的 `…` 呼吸占位在视觉上造成干扰。
- **核心机制**：
  - **100% 云端原生断句（移除本地切段）**：
    - `TranscriptStabilizer` 恢复严格 1:1 云端断句（1 个云端 `providerSentenceID` == 1 个 `CaptionSegment`），仅在云端 `.final`（`sentence_end == true`）或任务边界 `finalizeProviderTask()` 定稿。
    - 移除 `SmartSegmenter.swift`（及 `SmartSegmenterTests.swift`）以及 `AppState` 中的 `pendingMicroIntroTask` / `pendingPunctuatedCommitTask`。
    - 保留 `TranscriptEvent.partial(..., stablePrefixText:)`，UI 原文实时展示完整 `sentence.text + stash`（0ms 延迟），同时在 `TranscriptStabilizer.stabilizedTextBySegmentID` 仅追踪已稳定前缀（纯 `stash` 不入表）。
  - **稳定前缀子句/分块预译（`LiveTranslationCoordinator`）**：
    - `.provisional` 阶段完全忽略预测 `stash`（稳定前缀为空时 0 请求）；仅当稳定前缀跨过有意义子句/分块门限时调度预译：
      - 首轮预译：稳定前缀以子句/句末标点结尾且达 `>= 3` 西文词或 `>= 5` CJK 字，或达到 `latinWords/6 + cjkChars/10 >= 1.0`；
      - 后续轮次：相对上次派发的稳定前缀净增量在标点处达 `>= 4` 西文词或 `>= 6` CJK 字，或达到 `deltaLatin/7 + deltaCJK/12 >= 1.0`；
    - 调度等待 `max(350ms 防抖, 距上次预译启动的 1.5s 剩余冷却)`，且仅预测 `stash` 变化不重置稳定前缀防抖计时器；
    - **绝不中途掐断在途 partial SSE 流**：已有在途预译流时让其完整跑完并上屏（保留已计费 Token），完成后按最新稳定前缀重新评估是否调度下一轮；
    - **定稿三分支无损收敛**：
      1. 已完成预译与 `final` 原文完全一致 → 0 额外请求、0ms 直接提升为正式译文；
      2. 在途预译原文与 `final` 完全一致 → 原地收编（`adoptedFinalRevision`），完成后直接定稿，0 重复请求（失败时自动 1 次权威回退）；
      3. `final` 新增尾词或尚未预译 → 取消被替代的预译流并入队 1 次权威 `final` SSE 流。
  - **零 `…` 占位 + 不回缩平滑交接**：
    - 彻底移除 `BreathingTranslationPlaceholder` 与 `showsAwaitingPlaceholder`；首字到达前译文区保持干净空白，悬浮窗“仅译文”模式仅展示已有正式译文或非空草稿的段落。
    - 永不发射 `text == ""` 的 `LiveTranslationDraft`；任何流式更新期间若 `partialText.count < latestDisplayedDraftText.count`，暂不覆盖屏幕已有译文，待新流长度追平后再平滑续写；partial 完成时一次落定结果，partial 失败时保留已有可见草稿不闪白。
- **预计工期**：1.5～2 个开发日。

### 3.4 Feature `1.1.12`：更新跨年计费日历规则并完善 API 配置即时持久化与清理（[#90](https://github.com/aquilasky/stt/issues/90)）

- **问题根因**：
  1. `UsagePriceSnapshot.isDeepSeekPeak` 硬编码 `year == 2026`，2027-01-01 起所有翻译费用估算将全部失效。
  2. `aliyunWorkspaceID`、`aliyunRegion` 仅在首次说话触发连接时保存，`autoPauseInterval` 未持久化；配置页缺少清除已保存 DeepSeek Key 的入口。
  3. `KeychainStore.swift` 为无引用死代码，`keychainBacked` 命名与实际明文 `LocalCredentialsStore` 不符。
- **实现方案**：
  - 实施时核对 DeepSeek 与阿里云百炼官方最新计价页面：更新价格快照版本与跨年规则（如最新全天候统一定价或补齐 2026～2027 节假日表；若百炼 3.1 响应提供明确权威计费指标则按实接入，否则保持时长统计与明确说明，绝不猜测换算比例）；旧记录继续使用其落盘时的历史 `UsagePriceSnapshot`。
  - 将 `aliyunWorkspaceID`、`aliyunRegion`、`autoPauseInterval` 统一绑定到与当前配置目录隔离对应的 `UserDefaults` 域并即时保存。
  - 在 `APIConfigurationView` 显示阿里云/DeepSeek Key“已配置 / 未配置”状态标识（严禁回显密钥字符），增加“清除已保存 DeepSeek Key”按钮。
  - 删除 `KeychainStore.swift`，将 `AliyunRealtimeSTTProvider.keychainBacked` 重命名为 `localCredentialsBacked`。
- **非目标**：不迁移凭据至系统 Keychain，不接入远端账单查询接口。
- **验收与测试重点**：
  - 覆盖 `2026-12-31` 至 `2027-01-05` 跨年时间点计价测试与旧快照不变性测试；
  - 验证未开始说话直接修改配置并重启应用后设置完整保留；
  - 执行 `Scripts/check-secrets.sh` 三种模式扫描确保无凭据泄漏。
- **预计工期**：1 个开发日。

### 3.5 Feature `1.1.13`：本地 VAD 语音频带联合检测与滑动最小统计量防自锁（[#53](https://github.com/aquilasky/stt/issues/53)）

- **问题根因**：`LocalActivityDetector` 在 `isActive == true` 时把 `<= -35 dBFS` 的平稳人声/网课外放当作稳态噪声拉高 `noiseFloorDBFS`，导致释放后阈值抬升至语音电平上方 `12 dB` 而永久锁死在自动待机。
- **实现方案（吸收 `linguine-live-translate` `LocalVadAndDenoiseProcessor` 设计）**：
  - **移除活跃期底噪上推**：在 `isActive == true` 期间，仅当瞬时帧电平低于当前 `noiseFloorDBFS`（音节波谷）时允许缓慢向下修正，严禁向上追随语音电平。
  - **300～3400 Hz 语音频带能量比 + ZCR 联合门限**：使用轻量二阶 Biquad 带通滤波器提取语音频带 RMS（`speechBandDBFS`）与带死区过零率（`ZCR`），对语音频带集中度达标或清辅音特征明显的低音量人声放宽绝对门限，抑制纯低频空调/风扇误触发。
  - **滑动最小统计量（Minimum Statistics）破锁**：维护约 `1.3～1.5s` 帧电平滑动窗口最小值 `rollingMinDBFS`。仅当窗口填满且 `rollingMinDBFS > noiseFloorDBFS + 3.5 dB`（说明连音节间隙都未跌回旧底噪，即真实环境稳态本底整体升高）时，才平滑上调 `noiseFloorDBFS`。
  - 手动阈值模式（#86）继续原样生效，互不干扰。
- **非目标**：不在本步叠加 FFT 维纳谱减降噪（避免改变送往云端 ASR 模型的原始声学特征）。
- **验收与测试重点**：
  - 合成 `-40 dBFS` 与 `-30 dBFS` 持续平稳语音特征信号连续运行 60s，验证全程保持 `isActive == true`、不误入 `autoPaused`；
  - 合成稳态宽带底噪从 `-60 dBFS` 阶跃至 `-42 dBFS`，验证 Minimum Statistics 在约 `1.5～3s` 内更新底噪并正常释放回到非活动态；
  - 用户真实低音量网课外放 / 远距轻声讲话手工验收。
- **预计工期**：1.5～2 个开发日。

### 5.5 Feature `1.3.4`：100% 云端断句 + 稳定前缀子句/分块预译 + 零 `…` 不回缩平滑交接（[#110](https://github.com/aquilasky/stt/issues/110)）

- **问题根因（基于 `1.3.3` 实测反馈）**：
  1. 本地自动切句与 `SmartSegmenter` 在复杂讲课语境下仍可能打碎云端原本完整的语义句；回到严格 1:1 云端断句最忠实于 ASR 语义边界。
  2. 在纯定稿驱动模式下，讲者连续说长句时若直到云端 `sentence_end == true` 才首次翻译，首译等待过长；而首字前的 `…` 呼吸占位在视觉上造成干扰。
- **核心机制**：
  - **100% 云端原生断句（移除本地切段）**：
    - `TranscriptStabilizer` 恢复严格 1:1 云端断句（1 个云端 `providerSentenceID` == 1 个 `CaptionSegment`），仅在云端 `.final`（`sentence_end == true`）或任务边界 `finalizeProviderTask()` 定稿。
    - 移除 `SmartSegmenter.swift`（及 `SmartSegmenterTests.swift`）以及 `AppState` 中的 `pendingMicroIntroTask` / `pendingPunctuatedCommitTask`。
    - 保留 `TranscriptEvent.partial(..., stablePrefixText:)`，UI 原文实时展示完整 `sentence.text + stash`（0ms 延迟），同时在 `TranscriptStabilizer.stabilizedTextBySegmentID` 仅追踪已稳定前缀（纯 `stash` 不入表）。
  - **稳定前缀子句/分块预译（`LiveTranslationCoordinator`）**：
    - `.provisional` 阶段完全忽略预测 `stash`（稳定前缀为空时 0 请求）；仅当稳定前缀跨过有意义子句/分块门限时调度预译：
      - 首轮预译：稳定前缀以子句/句末标点结尾且达 `>= 3` 西文词或 `>= 5` CJK 字，或达到 `latinWords/6 + cjkChars/10 >= 1.0`；
      - 后续轮次：相对上次派发的稳定前缀净增量在标点处达 `>= 4` 西文词或 `>= 6` CJK 字，或达到 `deltaLatin/7 + deltaCJK/12 >= 1.0`；
    - 调度等待 `max(350ms 防抖, 距上次预译启动的 1.5s 剩余冷却)`，且仅预测 `stash` 变化不重置稳定前缀防抖计时器；
    - **绝不中途掐断在途 partial SSE 流**：已有在途预译流时让其完整跑完并上屏（保留已计费 Token），完成后按最新稳定前缀重新评估是否调度下一轮；
    - **定稿三分支无损收敛**：
      1. 已完成预译与 `final` 原文完全一致 → 0 额外请求、0ms 直接提升为正式译文；
      2. 在途预译原文与 `final` 完全一致 → 原地收编（`adoptedFinalRevision`），完成后直接定稿，0 重复请求（失败时自动 1 次权威回退）；
      3. `final` 新增尾词或尚未预译 → 取消被替代的预译流并入队 1 次权威 `final` SSE 流。
  - **零 `…` 占位 + 不回缩平滑交接**：
    - 彻底移除 `BreathingTranslationPlaceholder` 与 `showsAwaitingPlaceholder`；首字到达前译文区保持干净空白，悬浮窗“仅译文”模式仅展示已有正式译文或非空草稿的段落。
    - 永不发射 `text == ""` 的 `LiveTranslationDraft`；任何流式更新期间若 `partialText.count < latestDisplayedDraftText.count`，暂不覆盖屏幕已有译文，待新流长度追平后再平滑续写；partial 完成时一次落定结果，partial 失败时保留已有可见草稿不闪白。
- **预计工期**：1.5～2 个开发日。

---

## 4. 阶段二：低延迟实时流式翻译（`1.2.0` / [#91](https://github.com/aquilasky/stt/issues/91)）

在 `1.1.9` ～ `1.1.13` 全部合并（建议汇总发布 `1.1.9` 稳定补丁版）后，启动 [LectureCaption 1.2.0 开发计划](DEVELOPMENT_PLAN_1.2.md) 的唯一 Feature，并结合本次审查吸收以下两项关键工程细节：

1. **协调器与单调 `revision` 架构（保持 `DEVELOPMENT_PLAN_1.2.md` 合同不变）**：
   - `TranscriptStabilizer` 继续作为原文唯一权威写入口；
   - `LiveTranslationCoordinator` 对稳定满 `200～250 ms` 的 `partial` 启动 DeepSeek SSE 流式请求（`stream: true`, `thinking.type: "disabled"`, `stream_options.include_usage: true`），可见 UI 刷新节流至 `80～120 ms`；
   - 每个 `segmentID` 维护单调递增 `revision`，文本变化立即取消旧流并丢弃旧 `revision` 响应；
   - `final` 原文与已译 `partial` 原文完全一致时直接提升草稿为正式译文并落盘；不一致时丢弃草稿并立即发起 `final` 流式请求。
2. **零布局跳动（Zero-Jump）字幕渲染增强（借鉴 `linguine-live-translate` `ZeroJumpSubtitleStream`）**：
   - **活跃段最大高度锁**：对正在显示 `partial` 草稿或流式增长译文的活跃字幕段，在视图层记录其当前已达到的最大高度作为临时 `minHeight`；待 `final` 译文完成定稿后释放高度锁，彻底消除 `partial` 修订重译瞬间因高度短暂归零/收缩造成的视口上下弹跳。
   - **首 Token 前单行呼吸占位**：当段已进入翻译中但首个译文字符尚未到达时，预留固定单行行高的柔和 `…` 占位区，避免首行译文插入时把焦点行突然顶起。

- **预计工期**：3～4 个开发日，完成后按规范发布 `1.2.0`。

---

## 5. 阶段三：借鉴 `linguine-live-translate` 的架构演进（`1.3.0` ～ `1.3.4`）

`1.2.0` 正式发布并稳定运行后，按单 Feature 顺序推进以下三项核心演进：

### 5.1 Feature `1.3.0`：弱网 WebSocket 韧性、后台会话协调器与环形缓冲重放去重（[#92](https://github.com/aquilasky/stt/issues/92)）

- **核心机制**：
  - **后台会话协调器（脱离 `@MainActor`）**：将 WebSocket 连接生命周期（显式状态机：`idle` / `connecting` / `streaming` / `draining` / `reconnecting`）与实时音频发送队列从 `AppState` 抽离到独立的后台 `SpeechSessionCoordinator` Actor，避免主线程 UI 布局卡顿阻塞音频上行；`@MainActor` 仅接收节流后的音量分贝（15～20 Hz）、阶段状态与字幕事件。
  - **弱网死链快速探测（Watchdog）**：改用独立的 `URLSessionConfiguration.ephemeral` 替代共享默认会话；为 `run-task -> task-started` 握手设置 `6s` 超时、单次 `send` 设置 `8s` 超时，并在连接存续期间每 `12s` 执行 `URLSessionWebSocketTask.sendPing`，一旦超时立即主动掐断半开黑洞并转入重连，消除默认 60s 假死等待。
  - **发送侧自适应攒批合并（Adaptive Coalescing）**：无积压时保持 `40ms`（1.28 KB）单帧低延迟发送；当待发队列积压 `> 3` 帧（`> 120ms`）时，自动将连续多帧合并为 `160～200ms`（5.1～6.4 KB）单次二进制帧发出，降低弱网恢复期的系统调用与帧头开销。
  - **采样环形缓冲与阶梯退避 + `NWPathMonitor` 0ms 唤醒**：
    - 维护固定容量内存 `SampleRingBuffer`（如 45s @ 16kHz PCM16，默认不落盘），追踪全局采样偏移与 `committedUpToSample`（静音 `>= 2s` 且无未提交草稿时自动推进安全水位并保留 `1s` 起音前导）；
    - 非致命网络闪断或服务端 `1000` 正常关闭执行 `300ms -> 1s -> 2.5s -> 5s -> 12s` 阶梯退避重连，连续稳定运行满 `15s` 归零退避计数；接入 macOS `Network.NWPathMonitor`，Wi-Fi 重连或切换热点就绪瞬间 `0ms` 打断退避立即重连；鉴权/非法参数/欠费等致命错误立即熔断报错；
    - 重连 `task-started` 后从 `committedUpToSample - 300ms` 处按 **~4x 实时速率（间隔 15～35 ms）平滑节流补发**未确认音频，追平至 `<= 400ms` 切回实时推流。
  - **重放边界后缀-前缀去重（`TranscriptDeduplicator`）**：对补发后首 1～2 句识别文本与最近 2 句已提交末尾做归一化词/CJK 字级后缀-前缀编辑距离对齐（相似度 `>= 0.85` 裁除重复前缀，整句重复则跳过）。
- **预计工期**：3～4 个开发日。

### 5.2 Feature `1.3.1`：面向课堂长难句与微短引子的自适应断句优化（[#93](https://github.com/aquilasky/stt/issues/93)）

- **核心机制**：
  - 在 `TranscriptStabilizer` 层引入跨语种长度计量（西文按词、CJK 按字）与排除缩写/小数点（`Prof.`, `Dr.`, `Fig.`, `e.g.`, `3.14`）的真句末识别。
  - 当单句持续超软上限（`10s` 或英文 `> 28` 词 / CJK `> 45` 字）遇从句停顿，或达硬上限（`18s` 或英文 `>= 52` 词 / CJK `>= 76` 字）时，在最近自然标点/空格边界先行切出前半句定稿，并通过归一化有效字符前缀重映射（`remapConsumedPrefixIndex`）容忍底层 ASR 后续对前半句微调标点/大小写，严防重复提交。
  - 对不足 `4` 词 / `8` 字且无问号感叹号的微短引子设置 `1.5s` 合并窗口，紧接后续语音时平滑拼接，超时自动独立定稿。
- **预计工期**：2.5～3 个开发日。

### 5.3 Feature `1.3.2`：增量式本地课堂记录存储、全文检索与单句校对编辑（[#94](https://github.com/aquilasky/stt/issues/94)）

- **核心机制**：
  - 使用 macOS 原生 `SQLite3`（开启 `WAL` 模式 + `FTS5` 全文索引，零第三方依赖）替代每次整表重写 `Sessions.json` 的持久化方式，实现单段常数时间幂等 `UPSERT`。
  - 首次启动若检测到既有有效 `Sessions.json`，执行显式一次性只读导入并原样保留 `Sessions.json` 备份；若 `Sessions.json` 格式损坏仍按既有规则保留原文件并明确报错。
  - 支持跨课堂课程名、主题、原文、译文全文 + 安全转义子串检索，点击直达对应段落。
  - 支持对已定稿字幕段双击校对原文/译文，标记 `userEdited = true` 与递增 `revision`，保护手改内容不被任何晚到异步结果覆盖；同时补齐双语 Markdown 导出。
- **预计工期**：3～4 个开发日。

### 5.4 Feature `1.3.3`：定稿驱动单次 SSE 流式翻译与稳定句末自动切段（方案 B，[#108](https://github.com/aquilasky/stt/issues/108)）

- **问题根因（基于 `1.2.0` 实测反馈与历史方案 B 教训）**：
  1. `1.2.0` 的 `220ms` `.provisional` 草稿预译在讲者持续吐词或换气时会反复掐断旧流并重发完整 Prompt，导致单句重复消耗 6～7 倍 Token，且每轮重译重置为 `isAwaitingFirstToken: true`（`…`）造成已读译文反复消失重刷。
  2. 历史方案 B（`4480ad6` / `bd4b92c`）使用脆弱的 `hasPrefix` 切前缀、单 `sentence_id` 仅允许切一次，且未区分 Qwen Audio 3.1 的稳定前缀 `sentence.text` 与预测尾巴 `stash`，导致标点/大小写微调即重复上屏或按 `stash` 临时句号误切。
- **核心机制**：
  - **分离 Qwen 3.1 稳定前缀与预测尾巴**：`TranscriptEvent.partial` 增加默认兼容参数 `stablePrefixText: String? = nil`；`AliyunRealtimeProtocol` 在存在非空 `stash` 时将 `sentence.text` 作为 `stablePrefixText`、将 `sentence_end == true` 附带的下一句 `stash` 标记为 `stablePrefixText: ""`，UI `.provisional` 继续零延迟展示完整 `sentence.text + stash`，`SpeechSessionCoordinator` 在重放去重裁切后同步收敛 `stablePrefixText`。
  - **稳定句末自动切段（规则 A1）与 `320ms` 句末短停顿自动定稿（规则 A2）**：
    - `ActiveUtterance` 追踪 `rawStableUtterance` 并复用单趟 `O(k²)` `SmartSegmenter.remapConsumedPrefixIndex`，支持同一 `sentence_id` 无限次切句并容忍已消费前缀的标点/大小写修订，彻底杜绝重复。
    - 规则 A1：在 `stableUnconsumed` 区间内扫描真句末标点（排除 `Prof.`、`Dr.`、`Fig.`、`et al.`、`e.g.`、`3.14` 与跨 `sentence.text`/`stash` 的小数点），前半句达实质句长（含 `? ! ？ ！` 或 `>= 3` 西文词 / `>= 5` CJK 字）且后续已有真实续词（稳定区 `>= 1` 词/字，或总未消费区 `>= 2` 西文词 / `>= 3` CJK 字）时，立即原地定稿前半句。
    - 规则 A2：当活跃句零未决 `stash`（`stableUnconsumed == unconsumedRaw`）、以真句末标点结尾且达实质句长时，经 `AppState` 维护的 `320ms` 稳定停顿计时器自动定稿（快于服务端 `1300ms` `maxSentenceSilence`），通过 `O(1)` `saveUpdatedSegment` 增量落盘并送入翻译；后续相同或微调 `.final` 经前缀重映射自动去重。
    - 规则 B：既有 `10s`/`28w`/`45c` 软上限与 `18s`/`52w`/`76c` 硬上限切分优先在 `stableUnconsumed` 内落刀，避免提前定稿预测尾巴。
  - **纯定稿驱动单次 SSE 流式翻译**：
    - `LiveTranslationCoordinator` 完全移除 `.provisional` 防抖与预译流（`.provisional` 阶段严格 **0 次** LLM 请求）。
    - 每条 `.committed` 段立即进入 `.translating` 并发起 **1 次**权威 `provider.streamTranslate` SSE 流（`100ms` UI 节流、6 句动态上下文、最多 1 次瞬时退避重试）。
    - 严禁将已有非空草稿覆盖回 `""` / `…`：`isAwaitingFirstToken: true` 仅在首次等待首包且 `existingText.isEmpty` 时发射一次，随后译文单向平滑生长至 `.completed`。
- **预计工期**：1.5～2 个开发日。

### 5.5 Feature `1.3.4`：100% 云端断句 + 稳定前缀子句/分块预译 + 零 `…` 不回缩平滑交接（[#110](https://github.com/aquilasky/stt/issues/110)）

- **问题根因（基于 `1.3.3` 实测反馈）**：
  1. 本地自动切句与 `SmartSegmenter` 在复杂讲课语境下仍可能打碎云端原本完整的语义句；回到严格 1:1 云端断句最忠实于 ASR 语义边界。
  2. 在纯定稿驱动模式下，讲者连续说长句时若直到云端 `sentence_end == true` 才首次翻译，首译等待过长；而首字前的 `…` 呼吸占位在视觉上造成干扰。
- **核心机制**：
  - **100% 云端原生断句（移除本地切段）**：
    - `TranscriptStabilizer` 恢复严格 1:1 云端断句（1 个云端 `providerSentenceID` == 1 个 `CaptionSegment`），仅在云端 `.final`（`sentence_end == true`）或任务边界 `finalizeProviderTask()` 定稿。
    - 移除 `SmartSegmenter.swift`（及 `SmartSegmenterTests.swift`）以及 `AppState` 中的 `pendingMicroIntroTask` / `pendingPunctuatedCommitTask`。
    - 保留 `TranscriptEvent.partial(..., stablePrefixText:)`，UI 原文实时展示完整 `sentence.text + stash`（0ms 延迟），同时在 `TranscriptStabilizer.stabilizedTextBySegmentID` 仅追踪已稳定前缀（纯 `stash` 不入表）。
  - **稳定前缀子句/分块预译（`LiveTranslationCoordinator`）**：
    - `.provisional` 阶段完全忽略预测 `stash`（稳定前缀为空时 0 请求）；仅当稳定前缀跨过有意义子句/分块门限时调度预译：
      - 首轮预译：稳定前缀以子句/句末标点结尾且达 `>= 3` 西文词或 `>= 5` CJK 字，或达到 `latinWords/6 + cjkChars/10 >= 1.0`；
      - 后续轮次：相对上次派发的稳定前缀净增量在标点处达 `>= 4` 西文词或 `>= 6` CJK 字，或达到 `deltaLatin/7 + deltaCJK/12 >= 1.0`；
    - 调度等待 `max(350ms 防抖, 距上次预译启动的 1.5s 剩余冷却)`，且仅预测 `stash` 变化不重置稳定前缀防抖计时器；
    - **绝不中途掐断在途 partial SSE 流**：已有在途预译流时让其完整跑完并上屏（保留已计费 Token），完成后按最新稳定前缀重新评估是否调度下一轮；
    - **定稿三分支无损收敛**：
      1. 已完成预译与 `final` 原文完全一致 → 0 额外请求、0ms 直接提升为正式译文；
      2. 在途预译原文与 `final` 完全一致 → 原地收编（`adoptedFinalRevision`），完成后直接定稿，0 重复请求（失败时自动 1 次权威回退）；
      3. `final` 新增尾词或尚未预译 → 取消被替代的预译流并入队 1 次权威 `final` SSE 流。
  - **零 `…` 占位 + 不回缩平滑交接**：
    - 彻底移除 `BreathingTranslationPlaceholder` 与 `showsAwaitingPlaceholder`；首字到达前译文区保持干净空白，悬浮窗“仅译文”模式仅展示已有正式译文或非空草稿的段落。
    - 永不发射 `text == ""` 的 `LiveTranslationDraft`；任何流式更新期间若 `partialText.count < latestDisplayedDraftText.count`，暂不覆盖屏幕已有译文，待新流长度追平后再平滑续写；partial 完成时一次落定结果，partial 失败时保留已有可见草稿不闪白。
- **预计工期**：1.5～2 个开发日。

---

## 6. 对 `linguine-live-translate` 设计的取舍对照（防过度工程化边界）

依据 `AGENTS.md` 第 1.2 节“避免过度防御性编程”，明确以下取舍边界：

| `linguine-live-translate` 中的设计 | 本项目决策 | 原因说明 |
|---|---|---|
| 语音频带比 + ZCR + Minimum Statistics 防底噪锁死 | **采纳**（`1.1.13` / #53） | 直接根治已复现的持续低音量误待机缺陷，计算开销极低 |
| Qwen Audio 3.1 `stash` / `heartbeat` 分流解析 | **采纳**（`1.1.10` / #89） | 当前默认模型即为 3.1，属于真实协议合同缺口 |
| 执行期动态读取滑动双语窗口 + `revision` + 停机排空闭环 | **采纳**（`1.1.11` / #83 & `1.2.0` / #91） | 直接解决上下文空译文、停机卡 `.translating` 与流式竞态 |
| 活跃段 `maxReachedHeight` 锁 + 首字前单行等高占位 | **演进**（`1.2.0` / #91 → `1.3.4` / #110） | `1.2.0` 引入高度锁与 `…` 占位；`1.3.4` 保留高度锁并彻底移除 `…` 占位、改用不回缩平滑交接 |
| 采样环形缓冲 + ~4x 节流回放 + 后缀-前缀去重 | **采纳**（`1.3.0` / #92） | 解决长时课堂偶发断网丢句痛点，音频仍仅驻留内存不落盘 |
| 专用 WebSocket 超时 + 周期 `Ping` 看门狗 + 网络恢复 0ms 唤醒 + 动态攒批 | **采纳**（`1.3.0` / #92） | 快速掐断校园网半开黑洞（6～12s 内感知）并加速积压排空，且音频上行脱离 `@MainActor` |
| `SmartSegmenter` 软/硬上限切分与微短引子合并 | **已于 `1.3.4` 移除**（`1.3.1` / #93 → `1.3.4` / #110） | `1.3.4` 回归 100% 云端原生断句 + 稳定前缀子句/分块预译，避免本地切段打碎完整语义句 |
| SQLite WAL 单段增量存储 + FTS 检索 + `userEdited` 校对 | **采纳**（`1.3.2` / #94） | 消除全量重写 `Sessions.json` 写放大并满足课后复习检索需求 |
| 多供应商通用协议网关 + NewAPI HTTP WAV 二级自动降级 | **不采纳** | 违反 `AGENTS.md`“不为单实现预设计复杂工厂/静默回退 Provider”原则 |
| 本地 512 点 FFT 维纳谱减强降噪（`STRONG_RNNOISE`） | **暂不采纳** | 易引入语音失真并改变云端大模型 ASR 预期的声学分布 |
| 端到端单模型语音同传（`SINGLE_MODEL_REALTIME`）与语种漂移重建 | **暂不采纳** | 违背当前“原文只能来自 STT 事件、保持原始事实”架构基线 |

---

## 7. 质量门禁与验收流程

本计划中的每一个 Issue / Feature 均须严格走完以下闭环后方可进入下一项：

1. 从最新 `main` 拉取对应短生命周期分支并尽早建立 Draft PR（关联 `Closes #<issue>`）。
2. 完成代码实现与对应边界测试，不夹带无关格式化或跨 Feature 改动。
3. 执行本机强制门禁：
   ```bash
   git diff --check
   swift test
   xcodebuild -project LectureCaption.xcodeproj \
     -scheme LectureCaption \
     -configuration Debug \
     -sdk macosx \
     -arch arm64 \
     -derivedDataPath .build/xcode-debug \
     build
   ```
   涉及配置、凭据或发布脚本时，额外通过 `bash Scripts/check-secrets.sh staged` / `worktree` / `history`（及 Release 时的 `Scripts/check-release-privacy.sh`）。
4. 调用独立子代理完成代码审查并修复全部阻断项。
5. 主代理启动真实编译产物完成可操作的界面与本地 fixture 手动验证。
   > **Antigravity 环境专用约束**：在 Google Antigravity（尤其 `/swarm` 协作模式）下，严格执行 [`AGENTS.md` 第 2.1 节](../AGENTS.md) 的多智能体模型固定与常驻协作分工——总指挥（`coordinator`）负责契约拍板与合入编排，不直接写业务代码或跑重构建；`coder-<module>`（固定 **Gemini 4 Neon**）在独立工作区编码与返修；常驻 `tester`（固定 **Gemini 4 Hydrogen**）执行本机自动化门禁与隔离 App 实测；常驻只读 `reviewer`（固定 **Gemini 4 Neon**）执行静态与安全审查；各代理保持 `waiting` 休眠并通过唤醒交接连续承接返修，正交契约冻结模块可并行开发、按序验收合入。
6. 更新 [`docs/MANUAL_TEST_CHECKLIST.md`](MANUAL_TEST_CHECKLIST.md) 对应必测项，等待用户完成真实麦克风 / 真实 API 验收并明确确认后，再执行 Squash Merge。
