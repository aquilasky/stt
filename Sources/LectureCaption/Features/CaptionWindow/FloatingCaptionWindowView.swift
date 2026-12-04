import AppKit
import SwiftUI

struct FloatingCaptionWindowView: View {
    @Bindable var appState: AppState
    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            captionContent
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: captionAlignment)
                .padding(.horizontal, 28)
                // Keep text below the hover controls at every font size and panel width.
                .padding(.top, 68)
                .padding(.bottom, 32)

            if isHovering {
                controls
                    .padding(14)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background(Color.black.opacity(appState.floatingCaptionBackgroundOpacity))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(6)
        .onHover { isHovering = $0 }
    }

    private var captionContent: some View {
        return Group {
            if displayedSegments.isEmpty {
                Label("等待字幕", systemImage: "captions.bubble")
                    .font(.system(size: appState.floatingCaptionFontSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
            } else {
                GeometryReader { geometry in
                    ScrollViewReader { scrollProxy in
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: 16) {
                                ForEach(displayedSegments) { segment in
                                    FloatingCaptionSegmentView(
                                        segment: segment,
                                        liveDraft: appState.liveTranslationDrafts[segment.id],
                                        mode: appState.floatingCaptionDisplayMode,
                                        fontSize: appState.floatingCaptionFontSize,
                                        sessionStartedAt: appState.activeSession?.startedAt,
                                        showsTimestamps: appState.isCaptionTimestampVisible
                                    )
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .scrollIndicators(.automatic)
                        .onAppear {
                            scrollToLatest(using: scrollProxy, viewportSize: geometry.size)
                        }
                        .onChange(of: scrollRequest(viewportSize: geometry.size)) { _, request in
                            guard let request else { return }
                            scrollProxy.scrollTo(request.anchor, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    private func scrollToLatest(using scrollProxy: ScrollViewProxy, viewportSize: CGSize) {
        guard let request = scrollRequest(viewportSize: viewportSize) else { return }
        scrollProxy.scrollTo(request.anchor, anchor: .bottom)
    }

    private func scrollRequest(viewportSize: CGSize) -> FloatingCaptionScrollRequest? {
        FloatingCaptionScrollRequest(
            segments: displayedSegments,
            liveDrafts: appState.liveTranslationDrafts,
            mode: appState.floatingCaptionDisplayMode,
            fontSize: appState.floatingCaptionFontSize,
            viewportSize: viewportSize,
            showsTimestamps: appState.isCaptionTimestampVisible
        )
    }

    private var captionAlignment: Alignment {
        displayedSegments.isEmpty ? .center : .topLeading
    }

    private var displayedSegments: [CaptionSegment] {
        appState.floatingCaptionDisplayMode.visibleSegments(
            from: appState.captionSegments,
            liveDrafts: appState.liveTranslationDrafts
        )
    }

    private var controls: some View {
        HStack(spacing: 6) {
            Button(action: appState.decreaseFloatingCaptionFontSize) {
                Image(systemName: "textformat.size.smaller")
            }
            .help("减小字幕字号")
            .disabled(appState.floatingCaptionFontSize <= 14)

            Button(action: appState.increaseFloatingCaptionFontSize) {
                Image(systemName: "textformat.size.larger")
            }
            .help("增大字幕字号")
            .disabled(appState.floatingCaptionFontSize >= 30)

            ForEach(FloatingCaptionDisplayMode.allCases) { mode in
                Button {
                    appState.floatingCaptionDisplayMode = mode
                } label: {
                    Image(systemName: mode.symbolName)
                }
                .help(mode.title)
                .tint(appState.floatingCaptionDisplayMode == mode ? .accentColor : .secondary)
            }

            Button(action: appState.decreaseFloatingCaptionBackgroundOpacity) {
                Image(systemName: "circle.lefthalf.filled")
            }
            .help("降低背景不透明度")
            .disabled(!appState.canDecreaseFloatingCaptionBackgroundOpacity)

            Button(action: appState.increaseFloatingCaptionBackgroundOpacity) {
                Image(systemName: "circle.fill")
            }
            .help("提高背景不透明度")
            .disabled(!appState.canIncreaseFloatingCaptionBackgroundOpacity)

            Button {
                appState.isFloatingCaptionVisible = false
            } label: {
                Image(systemName: "xmark")
            }
            .help("隐藏悬浮字幕")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(6)
        .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .background(FloatingCaptionControlsRegion())
    }
}

private struct FloatingCaptionControlsRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> FloatingCaptionControlsView {
        FloatingCaptionControlsView()
    }

    func updateNSView(_ nsView: FloatingCaptionControlsView, context: Context) {}
}

/// Geometry only: SwiftUI buttons keep receiving their own mouse events.
final class FloatingCaptionControlsView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct FloatingCaptionSegmentView: View {
    let segment: CaptionSegment
    var liveDraft: LiveTranslationDraft? = nil
    let mode: FloatingCaptionDisplayMode
    let fontSize: CGFloat
    let sessionStartedAt: Date?
    let showsTimestamps: Bool
    @State private var heightLock = CaptionHeightLockState()

    private var translationFontSize: CGFloat {
        max(13, fontSize - 3)
    }

    private var isHeightLocked: Bool {
        mode != .sourceOnly && CaptionHeightLockState.isLocked(segment: segment, liveDraft: liveDraft)
    }

    private var showsAwaitingPlaceholder: Bool {
        guard segment.translatedText == nil else { return false }
        if let liveDraft, !liveDraft.text.isEmpty {
            return false
        }
        return liveDraft?.isAwaitingFirstToken == true || segment.state == .translating
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showsTimestamps, let sessionStartedAt {
                Text(CaptionTimestampFormatter.string(sessionStartedAt: sessionStartedAt, offset: segment.startedAt))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.58))
            }
            if mode != .translationOnly {
                Text(segment.sourceText)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(segment.state == .provisional ? .white.opacity(0.58) : .white)
                    .fixedSize(horizontal: false, vertical: true)
                Color.clear.frame(height: 1).id(FloatingCaptionTextAnchor.source(segment.id))
            }

            if mode != .sourceOnly {
                if let translation = segment.translatedText {
                    Text(translation)
                        .font(.system(size: translationFontSize, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)
                    Color.clear.frame(height: 1).id(FloatingCaptionTextAnchor.translation(segment.id))
                } else if let draft = liveDraft, !draft.text.isEmpty {
                    Text(draft.text)
                        .font(.system(size: translationFontSize, weight: .medium))
                        .foregroundStyle(.white.opacity(segment.state == .provisional ? 0.68 : 0.80))
                        .fixedSize(horizontal: false, vertical: true)
                    Color.clear.frame(height: 1).id(FloatingCaptionTextAnchor.translation(segment.id))
                } else if showsAwaitingPlaceholder {
                    BreathingTranslationPlaceholder(
                        fontSize: translationFontSize,
                        alignment: .leading,
                        color: .white.opacity(0.66)
                    )
                    Color.clear.frame(height: 1).id(FloatingCaptionTextAnchor.translation(segment.id))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: SegmentContentHeightKey.self, value: proxy.size.height)
            }
        )
        .frame(minHeight: isHeightLocked && heightLock.maxReachedHeight > 0 ? heightLock.maxReachedHeight : nil, alignment: .topLeading)
        .onPreferenceChange(SegmentContentHeightKey.self) { measuredHeight in
            heightLock.update(measuredHeight: measuredHeight, isLocked: isHeightLocked)
        }
        .onChange(of: isHeightLocked) { _, locked in
            heightLock.resetIfUnlocked(isLocked: locked)
        }
    }
}

enum FloatingCaptionTextAnchor: Hashable {
    case source(UUID)
    case translation(UUID)
}

struct FloatingCaptionScrollRequest: Equatable {
    let anchor: FloatingCaptionTextAnchor
    let mode: FloatingCaptionDisplayMode
    let visibleText: [String]
    let fontSize: CGFloat
    let viewportSize: CGSize
    let showsTimestamps: Bool

    init?(
        segments: [CaptionSegment],
        liveDrafts: [UUID: LiveTranslationDraft] = [:],
        mode: FloatingCaptionDisplayMode,
        fontSize: CGFloat,
        viewportSize: CGSize,
        showsTimestamps: Bool = false
    ) {
        guard let latest = segments.last else { return nil }
        self.mode = mode
        self.fontSize = fontSize
        self.viewportSize = viewportSize
        self.showsTimestamps = showsTimestamps
        switch mode {
        case .sourceOnly:
            anchor = .source(latest.id)
            visibleText = segments.map(\.sourceText)
        case .bilingual:
            anchor = .source(latest.id)
            visibleText = segments.flatMap { segment in
                let displayTranslation = segment.translatedText ?? liveDrafts[segment.id]?.text ?? ""
                return [segment.sourceText, displayTranslation]
            }
        case .translationOnly:
            anchor = .translation(latest.id)
            visibleText = segments.map { segment in
                segment.translatedText ?? liveDrafts[segment.id]?.text ?? ""
            }
        }
    }
}
