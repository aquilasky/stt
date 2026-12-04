import SwiftUI

struct SessionHistoryView: View {
    @Bindable var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSessionIDs: Set<UUID> = []
    @State private var searchQuery = ""
    @State private var searchHits: [SessionSearchHit] = []

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                historyHeader
                Divider()
                searchBar
                Divider()

                Group {
                    if !trimmedSearchQuery.isEmpty {
                        searchResultsView
                    } else if appState.savedSessions.isEmpty {
                        ContentUnavailableView(
                            "暂无本地记录",
                            systemImage: "clock.arrow.circlepath",
                            description: Text("结束课堂或点击保存记录后，会在这里保留完整双语字幕。")
                        )
                    } else {
                        List {
                            ForEach(appState.savedSessions) { record in
                                HStack(spacing: 10) {
                                    Toggle(isOn: selectionBinding(for: record.id)) {
                                        EmptyView()
                                    }
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                    .accessibilityLabel("选择课堂记录")

                                    NavigationLink {
                                        SavedSessionDetailView(
                                            appState: appState,
                                            sessionID: record.id,
                                            targetSegmentID: nil,
                                            fontSize: appState.captionFontSize,
                                            showsTimestamps: appState.isCaptionTimestampVisible
                                        )
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(LocalSessionRecordName.string(for: record))
                                                .font(.headline)
                                            Text(record.session.context.courseName.isEmpty ? "未填写课程名称" : record.session.context.courseName)
                                                .foregroundStyle(.secondary)
                                            Text(record.session.context.topic.isEmpty ? "未填写主题" : record.session.context.topic)
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                            .onDelete { offsets in
                                let ids = offsets.map { appState.savedSessions[$0].id }
                                selectedSessionIDs.subtract(ids)
                                ids.forEach(appState.removeSavedSession)
                            }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 620, minHeight: 500)
        .onChange(of: searchQuery) { _, newValue in
            refreshSearchHits(for: newValue)
        }
        .onChange(of: savedSessionsChangeToken) {
            if !trimmedSearchQuery.isEmpty {
                refreshSearchHits(for: searchQuery)
            }
        }
    }

    private var savedSessionsChangeToken: Int {
        var hasher = Hasher()
        hasher.combine(appState.savedSessions.count)
        for record in appState.savedSessions {
            hasher.combine(record.id)
            hasher.combine(record.segments.count)
            for segment in record.segments {
                hasher.combine(segment.id)
                hasher.combine(segment.revision)
            }
        }
        return hasher.finalize()
    }

    private var historyHeader: some View {
        HStack(spacing: 12) {
            Button(action: dismiss.callAsFunction) {
                Image(systemName: "chevron.left")
            }
            .help("返回实时字幕")
            .accessibilityLabel("返回实时字幕")

            Text("本地课堂记录")
                .font(.headline)

            Spacer()

            Button {
                appState.prepareContinuation(from: selectedSessionIDs)
                dismiss()
            } label: {
                Label("续录", systemImage: "play.fill")
            }
            .disabled(selectedSessionIDs.isEmpty)
            .help("从所选记录创建新的续录课堂")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索课程名、主题、原文或译文", text: $searchQuery)
                .textFieldStyle(.plain)
                .accessibilityIdentifier("history.searchField")
            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                    searchHits = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.background)
    }

    @ViewBuilder
    private var searchResultsView: some View {
        if searchHits.isEmpty {
            ContentUnavailableView(
                "未找到匹配内容",
                systemImage: "magnifyingglass",
                description: Text("换一个课程名、术语或原文/译文关键词试试。")
            )
        } else {
            List(searchHits) { hit in
                NavigationLink {
                    SavedSessionDetailView(
                        appState: appState,
                        sessionID: hit.sessionID,
                        targetSegmentID: hit.segmentID,
                        fontSize: appState.captionFontSize,
                        showsTimestamps: appState.isCaptionTimestampVisible
                    )
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(hit.sessionTitle)
                                .font(.headline)
                            if !hit.courseName.isEmpty {
                                Text("· \(hit.courseName)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !hit.topic.isEmpty {
                            Text(hit.topic)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        if !hit.snippet.isEmpty {
                            Text(hit.snippet)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("history.searchHit.\(hit.id)")
            }
            .onAppear {
                if !trimmedSearchQuery.isEmpty {
                    refreshSearchHits(for: searchQuery)
                }
            }
        }
    }

    private func refreshSearchHits(for query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchHits = []
            return
        }
        searchHits = appState.searchSavedSessions(query: trimmed)
    }

    private func selectionBinding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { selectedSessionIDs.contains(id) },
            set: { isSelected in
                if isSelected {
                    selectedSessionIDs.insert(id)
                } else {
                    selectedSessionIDs.remove(id)
                }
            }
        )
    }
}

private struct SavedSessionDetailView: View {
    @Bindable var appState: AppState
    let sessionID: UUID
    let targetSegmentID: UUID?
    let fontSize: CGFloat
    let showsTimestamps: Bool
    @State private var exportFormat: SavedSessionExportFormat = .text
    @State private var includesTimestamps = true
    @State private var exportDocument: SessionExportDocument?
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var editingSegment: CaptionSegment?

    private var record: SavedLectureSession? {
        appState.savedSessions.first(where: { $0.id == sessionID })
    }

    var body: some View {
        Group {
            if let record {
                VStack(spacing: 0) {
                    exportControls(for: record)
                    Divider()
                    CaptionPreviewView(
                        segments: record.segments,
                        fontSize: fontSize,
                        sessionStartedAt: record.session.startedAt,
                        showsTimestamps: showsTimestamps,
                        followsLiveCaptions: false,
                        scrollToSegmentID: targetSegmentID,
                        highlightedSegmentID: targetSegmentID,
                        onEditSegment: { segment in
                            guard segment.isEditableByUser else { return }
                            editingSegment = segment
                        }
                    )
                }
                .navigationTitle(LocalSessionRecordName.string(for: record))
                .fileExporter(
                    isPresented: $isExporting,
                    document: exportDocument,
                    contentType: exportFormat.contentType,
                    defaultFilename: SavedSessionExporter.defaultFilename(for: record)
                ) { result in
                    if case let .failure(error) = result {
                        exportError = "无法导出课堂记录。\n\(error.localizedDescription)"
                    }
                }
                .sheet(item: $editingSegment) { segment in
                    SegmentProofreadSheet(segment: segment) { newSource, newTranslation in
                        _ = appState.editSegment(
                            sessionID: record.id,
                            segmentID: segment.id,
                            sourceText: newSource,
                            translatedText: newTranslation
                        )
                    }
                }
            } else {
                ContentUnavailableView(
                    "记录不可用",
                    systemImage: "doc.questionmark",
                    description: Text("该课堂记录可能已被删除。")
                )
            }
        }
        .alert(
            "导出失败",
            isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )
        ) {
            Button("好", role: .cancel) {
                exportError = nil
            }
        } message: {
            Text(exportError ?? "")
        }
    }

    private func exportControls(for record: SavedLectureSession) -> some View {
        HStack(spacing: 12) {
            Picker("导出格式", selection: $exportFormat) {
                ForEach(SavedSessionExportFormat.allCases) { format in
                    Text(format.title).tag(format)
                }
            }
            .pickerStyle(.menu)
            .frame(width: 128)

            Toggle(isOn: $includesTimestamps) {
                Image(systemName: "clock")
            }
            .toggleStyle(.button)
            .help(includesTimestamps ? "导出时包含时间戳" : "导出时不包含时间戳")
            .accessibilityLabel("导出时包含时间戳")

            Button {
                prepareExport(for: record)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .help("导出\(exportFormat.title) 记录")
            .accessibilityLabel("导出课堂记录")

            Spacer()

            Text("双击或点击“校对”可编辑已定稿字幕")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func prepareExport(for record: SavedLectureSession) {
        do {
            exportDocument = try SavedSessionExporter.document(
                for: record,
                format: exportFormat,
                includesTimestamps: includesTimestamps
            )
            isExporting = true
        } catch {
            exportError = "无法准备导出内容。\n\(error.localizedDescription)"
        }
    }
}

private struct SegmentProofreadSheet: View {
    let segment: CaptionSegment
    let onSave: (String, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sourceText: String
    @State private var translatedText: String

    init(segment: CaptionSegment, onSave: @escaping (String, String?) -> Void) {
        self.segment = segment
        self.onSave = onSave
        _sourceText = State(initialValue: segment.sourceText)
        _translatedText = State(initialValue: segment.translatedText ?? "")
    }

    private var canSave: Bool {
        !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("校对字幕")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("原文")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $sourceText)
                    .font(.body)
                    .frame(minHeight: 72)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                    .accessibilityIdentifier("proofread.sourceField")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("译文（可留空）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $translatedText)
                    .font(.body)
                    .frame(minHeight: 72)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                    .accessibilityIdentifier("proofread.translationField")
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) {
                    dismiss()
                }
                Button("保存") {
                    let trimmedTranslation = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    onSave(sourceText, trimmedTranslation.isEmpty ? nil : trimmedTranslation)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
                .accessibilityIdentifier("proofread.saveButton")
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
