import AppKit
import SwiftUI

struct CaptionPreviewView: View {
    let segments: [CaptionSegment]
    let fontSize: CGFloat
    let sessionStartedAt: Date?
    let showsTimestamps: Bool
    var followsLiveCaptions = true
    var liveDrafts: [UUID: LiveTranslationDraft] = [:]
    var onRetryTranslation: ((UUID) -> Void)? = nil
    var scrollToSegmentID: UUID? = nil
    var highlightedSegmentID: UUID? = nil
    var onEditSegment: ((CaptionSegment) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var followState = CaptionFollowState()

    private var focusAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)
    }

    var body: some View {
        Group {
            if segments.isEmpty {
                ContentUnavailableView(
                    "等待字幕",
                    systemImage: "captions.bubble",
                    description: Text("开始会话后将在此显示已确认原文和译文。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    ScrollViewReader { scrollProxy in
                        ZStack(alignment: .bottom) {
                            ScrollView {
                                LazyVStack(spacing: 20) {
                                    let displayedSegments = CaptionFocusLevel.orderedSegments(segments)
                                    let focusedIndex = displayedSegments.lastIndex { $0.state != .provisional }
                                    ForEach(Array(displayedSegments.enumerated()), id: \.element.id) { index, segment in
                                        CaptionPreviewSegmentView(
                                            segment: segment,
                                            fontSize: fontSize,
                                            sessionStartedAt: sessionStartedAt,
                                            showsTimestamps: showsTimestamps,
                                            focusLevel: CaptionFocusLevel.forSegment(
                                                at: index,
                                                focusedIndex: focusedIndex,
                                                isProvisional: segment.state == .provisional
                                            ),
                                            liveDraft: followsLiveCaptions ? liveDrafts[segment.id] : nil,
                                            onRetryTranslation: effectiveRetryTranslation,
                                            isHighlighted: highlightedSegmentID == segment.id,
                                            onEditSegment: onEditSegment
                                        )
                                        .id(segment.id)
                                    }
                                }
                                .background {
                                    if followsLiveCaptions {
                                        CaptionLiveScrollObserver { isNearBottom in
                                            followState.userScrolled(at: .now, isNearBottom: isNearBottom)
                                        }
                                    }
                                }
                                // Keeps the active line near the visual center even at the start or end of a session.
                                .padding(.top, max(72, geometry.size.height * 0.5))
                                .padding(.bottom, max(72, geometry.size.height * 0.5))
                                .padding(.horizontal, 48)
                            }
                            .padding(24)

                            if followsLiveCaptions && !followState.isFollowing {
                                Button {
                                    followState.resume()
                                    scrollToFocusedSegment(using: scrollProxy, animated: true)
                                } label: {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 18, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .frame(width: 44, height: 44)
                                        .background(.regularMaterial, in: Circle())
                                        .overlay(Circle().strokeBorder(.primary.opacity(0.09)))
                                        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("回到最新")
                                .help("回到最新")
                                .padding(.bottom, 32)
                            }
                        }
                        .onAppear {
                            if let scrollToSegmentID {
                                scrollProxy.scrollTo(scrollToSegmentID, anchor: .center)
                            } else {
                                scrollToFocusedSegment(using: scrollProxy, animated: false)
                            }
                        }
                        .onChange(of: scrollToSegmentID) { _, targetID in
                            if let targetID {
                                scrollProxy.scrollTo(targetID, anchor: .center)
                            }
                        }
                        .onChange(of: focusAnchor(for: geometry.size)) {
                            if followsLiveCaptions && followState.isFollowing {
                                scrollToFocusedSegment(using: scrollProxy, animated: true)
                            }
                        }
                        .onChange(of: sessionStartedAt) {
                            followState.resume()
                            scrollToFocusedSegment(using: scrollProxy, animated: false)
                        }
                        .task(id: followState.browsingUntil) {
                            guard followState.browsingUntil != nil else { return }
                            do {
                                try await Task.sleep(for: .seconds(CaptionFollowState.inactivitySeconds))
                            } catch {
                                return
                            }
                            if followState.resumeIfDue(at: .now) {
                                scrollToFocusedSegment(using: scrollProxy, animated: true)
                            }
                        }
                    }
                }
            }
        }
        .background(.regularMaterial)
        .onChange(of: segments.isEmpty) { _, isEmpty in
            if isEmpty { followState.resume() }
        }
    }

    private func scrollToFocusedSegment(using scrollProxy: ScrollViewProxy, animated: Bool) {
        guard let scrollTargetSegmentID else { return }

        let scroll = {
            scrollProxy.scrollTo(scrollTargetSegmentID, anchor: .center)
        }

        if animated, let focusAnimation {
            withAnimation(focusAnimation, scroll)
        } else {
            scroll()
        }
    }

    private var scrollTargetSegmentID: UUID? {
        CaptionFocusAnchor(segments: segments, fontSize: fontSize, viewportSize: .zero).scrollTargetSegmentID
    }

    var effectiveRetryTranslation: ((UUID) -> Void)? {
        followsLiveCaptions ? onRetryTranslation : nil
    }

    private func focusAnchor(for viewportSize: CGSize) -> CaptionFocusAnchor {
        CaptionFocusAnchor(segments: segments, fontSize: fontSize, viewportSize: viewportSize)
    }
}

struct CaptionFollowState: Equatable {
    static let inactivitySeconds: TimeInterval = 3
    private(set) var browsingUntil: Date?

    var isFollowing: Bool { browsingUntil == nil }

    mutating func userScrolled(at time: Date, isNearBottom: Bool) {
        if isNearBottom {
            resume()
        } else {
            browsingUntil = time.addingTimeInterval(Self.inactivitySeconds)
        }
    }

    mutating func resume() {
        browsingUntil = nil
    }

    mutating func resumeIfDue(at time: Date) -> Bool {
        guard let browsingUntil, time >= browsingUntil else { return false }
        resume()
        return true
    }
}

private struct CaptionLiveScrollObserver: NSViewRepresentable {
    let onScroll: (Bool) -> Void

    func makeNSView(context: Context) -> CaptionLiveScrollView {
        let view = CaptionLiveScrollView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ view: CaptionLiveScrollView, context: Context) {
        view.onScroll = onScroll
        view.updateObservedScrollView()
    }
}

final class CaptionLiveScrollView: NSView {
    var onScroll: ((Bool) -> Void)?
    private weak var observedScrollView: NSScrollView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updateObservedScrollView()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateObservedScrollView()
    }

    func updateObservedScrollView() {
        let scrollView = enclosingScrollView
        guard scrollView !== observedScrollView else { return }
        NotificationCenter.default.removeObserver(self, name: NSScrollView.didLiveScrollNotification, object: observedScrollView)
        observedScrollView = scrollView
        if let scrollView {
            NotificationCenter.default.addObserver(self, selector: #selector(didLiveScroll), name: NSScrollView.didLiveScrollNotification, object: scrollView)
        }
    }

    @objc private func didLiveScroll(_ notification: Notification) {
        guard let observedScrollView else { return }
        onScroll?(CaptionScrollPosition.isNearBottom(in: observedScrollView))
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

@MainActor enum CaptionScrollPosition {
    static let bottomTolerance: CGFloat = 40

    static func isNearBottom(in scrollView: NSScrollView) -> Bool {
        guard let documentView = scrollView.documentView else { return true }
        let visible = scrollView.documentVisibleRect
        let document = documentView.bounds
        let distance = documentView.isFlipped
            ? document.maxY - visible.maxY
            : visible.minY - document.minY
        return distance <= bottomTolerance
    }
}

struct CaptionHeightLockState: Equatable, Sendable {
    private(set) var maxReachedHeight: CGFloat = 0

    static func isLocked(segment: CaptionSegment, liveDraft: LiveTranslationDraft?) -> Bool {
        if segment.translatedText != nil {
            return false
        }
        switch segment.state {
        case .provisional:
            return liveDraft != nil
        case .translating:
            return true
        case .committed, .completed, .translationFailed:
            return false
        }
    }

    mutating func update(measuredHeight: CGFloat, isLocked: Bool) {
        guard isLocked else {
            maxReachedHeight = 0
            return
        }
        if measuredHeight > maxReachedHeight {
            maxReachedHeight = measuredHeight
        }
    }

    mutating func resetIfUnlocked(isLocked: Bool) {
        if !isLocked {
            maxReachedHeight = 0
        }
    }
}

struct BreathingTranslationPlaceholder: View {
    let fontSize: CGFloat
    let alignment: Alignment
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDimmed = false

    private var lineHeight: CGFloat {
        ceil(fontSize * 1.4)
    }

    var body: some View {
        Text("…")
            .font(.system(size: fontSize, weight: .medium))
            .foregroundStyle(color)
            .opacity(reduceMotion ? 0.55 : (isDimmed ? 0.28 : 0.82))
            .frame(maxWidth: .infinity, minHeight: lineHeight, maxHeight: lineHeight, alignment: alignment)
            .textSelection(.disabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("正在翻译")
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    isDimmed = true
                }
            }
    }
}

struct SegmentContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct CaptionPreviewSegmentView: View {
    let segment: CaptionSegment
    let fontSize: CGFloat
    let sessionStartedAt: Date?
    let showsTimestamps: Bool
    let focusLevel: CaptionFocusLevel
    var liveDraft: LiveTranslationDraft? = nil
    let onRetryTranslation: ((UUID) -> Void)?
    var isHighlighted = false
    var onEditSegment: ((CaptionSegment) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var heightLock = CaptionHeightLockState()

    private var focusAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)
    }

    private var contentAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.16)
    }

    private var translationFontSize: CGFloat {
        max(13, fontSize - 1)
    }

    private var isHeightLocked: Bool {
        CaptionHeightLockState.isLocked(segment: segment, liveDraft: liveDraft)
    }

    var showsAwaitingPlaceholder: Bool {
        guard segment.translatedText == nil else { return false }
        if let liveDraft, !liveDraft.text.isEmpty {
            return false
        }
        return liveDraft?.isAwaitingFirstToken == true || segment.state == .translating
    }

    var showsLiveDraftText: Bool {
        segment.translatedText == nil && (liveDraft?.text.isEmpty == false)
    }

    var showsTranslationFailure: Bool {
        segment.translatedText == nil && segment.state == .translationFailed
    }

    var showsRetryButton: Bool {
        showsTranslationFailure && onRetryTranslation != nil
    }

    var canEditSegment: Bool {
        segment.isEditableByUser && onEditSegment != nil
    }

    var body: some View {
        VStack(spacing: 8) {
            if (showsTimestamps && sessionStartedAt != nil) || segment.userEdited || canEditSegment {
                HStack(spacing: 8) {
                    if showsTimestamps, let sessionStartedAt {
                        Text(CaptionTimestampFormatter.string(sessionStartedAt: sessionStartedAt, offset: segment.startedAt))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    if segment.userEdited {
                        Text("已校对")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                            .accessibilityIdentifier("caption.editedBadge.\(segment.id.uuidString)")
                    }
                    if canEditSegment, let onEditSegment {
                        Button("校对") {
                            onEditSegment(segment)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("双击或点击校对该句原文与译文")
                        .accessibilityLabel("校对字幕")
                        .accessibilityIdentifier("caption.editSegment.\(segment.id.uuidString)")
                    }
                }
            }
            if segment.state == .provisional {
                ProvisionalCaptionText(
                    sourceText: segment.sourceText,
                    font: .system(size: fontSize, weight: focusLevel.sourceWeight)
                )
                .textSelection(.enabled)
            } else {
                Text(segment.sourceText)
                    .font(.system(size: fontSize * focusLevel.sourceScale, weight: focusLevel.sourceWeight))
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }

            if let translation = segment.translatedText {
                Text(translation)
                    .font(.system(size: translationFontSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .textSelection(.enabled)
            } else if let draft = liveDraft, !draft.text.isEmpty {
                Text(draft.text)
                    .font(.system(size: translationFontSize, weight: .medium))
                    .foregroundStyle(.secondary.opacity(segment.state == .provisional ? 0.82 : 0.92))
                    .textSelection(.enabled)
            } else if showsAwaitingPlaceholder {
                BreathingTranslationPlaceholder(
                    fontSize: translationFontSize,
                    alignment: .center,
                    color: .secondary
                )
            } else if showsTranslationFailure {
                HStack(spacing: 8) {
                    Label("翻译失败", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let onRetryTranslation {
                        Button("重试") {
                            onRetryTranslation(segment.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .accessibilityLabel("重试翻译")
                        .accessibilityIdentifier("caption.retryTranslation.\(segment.id.uuidString)")
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 780)
        .frame(maxWidth: .infinity)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: SegmentContentHeightKey.self, value: proxy.size.height)
            }
        )
        .frame(minHeight: isHeightLocked && heightLock.maxReachedHeight > 0 ? heightLock.maxReachedHeight : nil, alignment: .top)
        .onPreferenceChange(SegmentContentHeightKey.self) { measuredHeight in
            heightLock.update(measuredHeight: measuredHeight, isLocked: isHeightLocked)
        }
        .onChange(of: isHeightLocked) { _, locked in
            heightLock.resetIfUnlocked(isLocked: locked)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, isHighlighted ? 12 : 0)
        .background(
            isHighlighted
                ? RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12))
                : nil
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard segment.isEditableByUser, let onEditSegment else { return }
            onEditSegment(segment)
        }
        .opacity(focusLevel.opacity)
        .scaleEffect(focusLevel == .focused ? 1 : 1)
        .animation(focusAnimation, value: focusLevel)
        .animation(contentAnimation, value: segment.translatedText)
        .animation(contentAnimation, value: segment.state)
    }
}

private struct ProvisionalCaptionText: View {
    let sourceText: String
    let font: Font
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var updateAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.2)
    }

    var body: some View {
        Text(sourceText)
            .font(font)
            .foregroundStyle(.secondary)
            .contentTransition(.interpolate)
            .animation(updateAnimation, value: sourceText)
    }
}
