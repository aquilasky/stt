import SwiftUI

enum ConfigurationDestination: String, CaseIterable, Identifiable {
    case course
    case api

    var id: Self { self }
    var title: String { self == .course ? "课程配置" : "API 配置" }
    var symbolName: String { self == .course ? "book.closed" : "key" }
}

private struct ConfigurationSheet<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: dismiss.callAsFunction) {
                    Image(systemName: "chevron.left")
                }
                .help("返回实时字幕")
                .accessibilityLabel("返回实时字幕")
                Text(title)
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(.bar)
            Divider()
            content
                .formStyle(.grouped)
                .padding(.horizontal, 12)
        }
        .frame(width: 500, height: 680)
    }
}

struct APIConfigurationView: View {
    @Bindable var appState: AppState

    var body: some View {
        ConfigurationSheet(title: ConfigurationDestination.api.title) {
            Form {
                Section("会话") {
                    Picker("识别", selection: $appState.speechProvider) {
                        ForEach(SpeechProviderKind.allCases) { provider in
                            Text(provider.title).tag(provider)
                        }
                    }

                    Picker("自动待机", selection: Binding(
                        get: { AutoPauseOption.option(for: appState.autoPauseInterval) },
                        set: { appState.autoPauseInterval = $0.interval }
                    )) {
                        ForEach(AutoPauseOption.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                }

                Section("本地监听") {
                    Toggle("手动监听阈值", isOn: $appState.usesManualListeningThreshold)
                    if appState.usesManualListeningThreshold {
                        LabeledContent("触发阈值", value: String(format: "%.0f dBFS", appState.listeningThresholdDBFS))
                        Slider(value: $appState.listeningThresholdDBFS, in: -75 ... -20, step: 1) {
                            Text("监听阈值")
                        }
                        Text("越低（越负）越灵敏。可先试 -55 dBFS；环境声也可能触发，增加用量。运行中立即生效。")
                            .font(.caption)
                    } else {
                        Text("自动根据背景噪声调整，保持原有监听行为。")
                            .font(.caption)
                    }
                    Text(String(format: "当前输入：%.0f dBFS", appState.inputLevelDBFS))
                        .font(.caption).monospacedDigit()
                }

                Section("阿里云识别") {
                    TextField("Workspace ID", text: $appState.aliyunWorkspaceID)
                    Picker("地域", selection: $appState.aliyunRegion) {
                        ForEach(AliyunRealtimeSettings.Region.allCases, id: \.self) { region in
                            Text(region.displayName).tag(region)
                        }
                    }
                    LabeledContent("API Key 状态") {
                        Text(appState.hasSavedDashScopeAPIKey ? "已保存" : "未配置")
                            .foregroundStyle(appState.hasSavedDashScopeAPIKey ? Color.secondary : Color.orange)
                    }
                    SecureField("API Key（仅在填写或替换时输入）", text: $appState.aliyunAPIKey)
                }

                Section("DeepSeek 翻译") {
                    LabeledContent("API Key 状态") {
                        Text(appState.hasSavedDeepSeekAPIKey ? "已保存" : "未配置")
                            .foregroundStyle(.secondary)
                    }
                    SecureField("API Key（留空则仅显示原文）", text: $appState.deepSeekAPIKey)
                    if appState.canClearDeepSeekAPIKey {
                        Button("清除已保存 Key（仅显示原文）", role: .destructive) {
                            appState.clearSavedDeepSeekAPIKey()
                        }
                        .accessibilityIdentifier("clear-deepseek-api-key")
                    }
                }
                APIUsageView(appState: appState)
            }
        }
    }
}

struct CourseConfigurationView: View {
    @Bindable var appState: AppState
    @State private var newTerm = ""
    @State private var newTranslation = ""

    var body: some View {
        ConfigurationSheet(title: ConfigurationDestination.course.title) {
            Form {
                Section("课程") {
                    TextField("课程名称", text: $appState.courseName)
                    TextField("本节主题", text: $appState.topic)

                    Picker("原文语言", selection: $appState.sourceLanguage) {
                        ForEach(RecognitionLanguage.allCases) { language in
                            Text(language.title).tag(language)
                        }
                    }

                    Picker("译文语言", selection: $appState.targetLanguage) {
                        ForEach(TargetLanguage.allCases) { language in
                            Text(language.title).tag(language)
                        }
                    }
                }

                Section("术语表") {
                    ForEach($appState.glossary) { $entry in
                        HStack {
                            TextField("原文", text: $entry.source)
                            TextField("译文", text: $entry.target)
                            Button("删除", systemImage: "minus.circle") {
                                appState.removeGlossaryEntry(id: entry.id)
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                        }
                    }

                    HStack {
                        TextField("原文", text: $newTerm)
                        TextField("译文", text: $newTranslation)
                        Button("添加", systemImage: "plus") {
                            guard Self.appendGlossaryEntry(
                                source: newTerm,
                                target: newTranslation,
                                to: &appState.glossary
                            ) else { return }
                            newTerm = ""
                            newTranslation = ""
                        }
                        .labelStyle(.iconOnly)
                        .help("添加术语")
                        .accessibilityLabel("添加术语")
                        .accessibilityIdentifier("glossary-add-button")
                        .disabled(trimmedNewTerm.isEmpty || trimmedNewTranslation.isEmpty || isDuplicateNewTerm)
                    }

                    if isDuplicateNewTerm {
                        Text("该原文术语已存在，请直接修改上方词条。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var trimmedNewTerm: String {
        newTerm.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedNewTranslation: String {
        newTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDuplicateNewTerm: Bool {
        Self.containsDuplicateSource(trimmedNewTerm, in: appState.glossary)
    }

    static func containsDuplicateSource(_ source: String, in glossary: [GlossaryEntry]) -> Bool {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return glossary.contains {
            $0.source.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        }
    }

    @discardableResult
    static func appendGlossaryEntry(
        source: String,
        target: String,
        to glossary: inout [GlossaryEntry]
    ) -> Bool {
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSource.isEmpty,
              !trimmedTarget.isEmpty,
              !containsDuplicateSource(trimmedSource, in: glossary) else {
            return false
        }
        glossary.append(GlossaryEntry(source: trimmedSource, target: trimmedTarget))
        return true
    }
}
