import AppKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

/// Renders the brand logo with two layered fallbacks:
///   1. The `WhisperPilotLogo` imageset from the asset catalog.
///   2. The raw `whisper-logo-nobg.png` file bundled directly (works even when
///      the asset catalog isn't compiled into the running binary).
///   3. The SF Symbol `waveform.circle.fill` as a last-ditch placeholder.
struct BrandLogo: View {
    var body: some View {
        if let nsImage = Self.loadBrandLogo() {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "waveform.circle.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.tint)
        }
    }

    /// Shared brand-logo loader. Used by `BrandLogo` for SwiftUI surfaces and by
    /// `MenuBarController` for the status item. Returns the best available image
    /// or `nil` if neither path resolved.
    static func loadBrandLogo() -> NSImage? {
        if let asset = NSImage(named: "WhisperPilotLogo") {
            return asset
        }
        // Asset catalog miss — happens when running outputs that don't compile
        // xcassets (e.g. `swift run` builds). Fall back to the raw PNG bundled
        // alongside the asset catalog via `Project.yml`'s `resources` list.
        if let url = Bundle.main.url(forResource: "whisper-logo-nobg", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return nil
    }
}

/// Owns the `.translationTask` modifier on macOS 15.0-25.x, where it is the
/// only way to obtain a `TranslationSession`.
///
/// The session is valid *only while the modifier's action closure is running*,
/// so the closure hands the session out and then parks until cancelled. SwiftUI
/// cancels it when the configuration changes or the view goes away, which is
/// exactly when the session should be released.
@available(macOS 15.0, *)
private struct SequoiaTranslationSessionHost: View {
    let pair: TranslationLanguagePair?
    let onSession: (AnyObject?) -> Void

    private var configuration: TranslationSession.Configuration? {
        guard let pair,
              let source = TranslationSupport.language(from: pair.source),
              let target = TranslationSupport.language(from: pair.target)
        else { return nil }
        return TranslationSession.Configuration(source: source, target: target)
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .translationTask(configuration) { session in
                onSession(session)
                // Park. Returning here would end the task and invalidate the
                // session the coordinator is still holding. Cancellation is the
                // intended exit, and `Task.sleep` throwing on cancel is what
                // breaks the loop.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                }
                onSession(nil)
            }
    }
}

struct OverlayView: View {
    @ObservedObject var state: OverlayState
    /// Observed so the in-session model picker reflects `activeModel` /
    /// available-vendor changes (e.g. user adds a Claude key in Settings
    /// while the overlay is open).
    @ObservedObject var settings: SettingsStore
    let actions: OverlayActions
    @ObservedObject private var logBuffer = LogBuffer.shared
    @FocusState private var composerFocused: Bool
    @State private var includeScreenshot: Bool = false
    @State private var showDebugPanel: Bool = false
    /// Fraction of the available split-pane height given to the AI/chat pane. The
    /// remainder goes to the transcript pane. Drag the divider to adjust; bounded
    /// to keep both panes at least `minPaneHeight` tall. Only used when both
    /// panes are expanded — collapse modes ignore it and use the lane's intrinsic
    /// header height for whichever pane is dropped.
    @State private var chatFraction: CGFloat = 0.5
    /// Fraction captured at the start of a drag gesture so we can compute the new
    /// fraction relative to the drag origin instead of accumulating per-frame deltas.
    @State private var dragStartFraction: CGFloat?
    /// Column split captured when a divider drag begins, so the new fraction is
    /// computed against the drag origin rather than accumulating per-frame
    /// deltas. Mirrors `dragStartFraction` for the horizontal pane split.
    @State private var columnDragStartFraction: Double?
    @State private var chatCollapsed: Bool = false
    @State private var transcriptCollapsed: Bool = false
    @State private var chatAutoScrollPaused = false
    @State private var chatHasUnseen = false
    @State private var transcriptAutoScrollPaused = false
    @State private var transcriptHasUnseen = false

    private let dividerThickness: CGFloat = 6
    private let minPaneHeight: CGFloat = 80

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            if showDebugPanel {
                debugPanel
                Divider().opacity(0.4)
            }
            content
            Divider().opacity(0.4)
            composer
        }
        .frame(minWidth: 340, minHeight: 150)
        // Solid opaque base so the overlay stays readable over any window behind
        // it. The material frost on top honors the opacity setting for a subtle
        // tint, but the base color underneath is always fully opaque.
        .background {
            RoundedRectangle(cornerRadius: WP.Radius.xl, style: .continuous)
                .fill(Color(NSColor.windowBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: WP.Radius.xl, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .opacity(settings.overlayBackgroundOpacity)
                }
        }
        .overlay(
            RoundedRectangle(cornerRadius: WP.Radius.xl, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        .padding(WP.Space.sm)
        // Surface the user's chosen overlay text color + compact density to deep
        // child views (message bubbles, transcript rows) without each taking a
        // settings dependency.
        .environment(\.overlayTextColor, settings.overlayTextColor)
        .environment(\.overlayCompact, compact)
        .environment(\.translationDisplay, translationDisplay)
        .background(sequoiaTranslationHost)
    }

    /// Invisible host for the pre-macOS-26 translation session.
    ///
    /// Below 26 a `TranslationSession` can only be produced by SwiftUI's
    /// `.translationTask`, so something in the view tree has to own it. This is
    /// deliberately parked on the overlay's root: it must outlive every
    /// transcript row, and the overlay is the longest-lived view the feature
    /// has. Renders nothing and takes no space.
    ///
    /// On macOS 26+ the coordinator never publishes a pair, so this stays inert.
    @ViewBuilder
    private var sequoiaTranslationHost: some View {
        if #available(macOS 15.0, *) {
            SequoiaTranslationSessionHost(
                pair: state.sequoiaTranslationPair,
                onSession: actions.adoptTranslationSession
            )
            .id(state.sequoiaTranslationPair?.id)
        }
    }

    /// Whether to render the overlay chrome at its denser, smaller spacing.
    private var compact: Bool { settings.overlayCompactChrome }

    /// How translations should render, or nil to not render them at all.
    /// Turning the feature off hides the translated column but does not discard
    /// translations already computed — flipping it back on brings them straight
    /// back, since the text still lives on each segment.
    private var translationDisplay: TranslationDisplay? {
        guard settings.translationIsConfigured else { return nil }
        return TranslationDisplay(
            layout: settings.translationLayout,
            columnMode: settings.translationColumnMode,
            sourceFraction: CGFloat(settings.translationSourceWidthFraction),
            sourceLabel: Self.languageChipLabel(settings.localeIdentifier),
            targetLabel: Self.languageChipLabel(settings.translationTargetIdentifier)
        )
    }

    /// "en-US" → "EN", "pt-BR" → "PT". Just the language subtag: the header has
    /// room for two or three characters, and the region rarely disambiguates
    /// anything the user cares about at a glance.
    static func languageChipLabel(_ identifier: String) -> String {
        let base = identifier.split(separator: "-").first.map(String.init) ?? identifier
        return base.isEmpty ? "?" : base.uppercased()
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: WP.Space.sm) {
            Button(action: actions.goToSessions) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Back to Sessions (stops listening)")

            BrandLogo()
                .frame(width: 18, height: 18)

            HStack(spacing: 6) {
                StatusDot(status: state.status)
                VStack(alignment: .leading, spacing: 0) {
                    Text(state.status.label)
                        .font(WP.TextStyle.label)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    // Diagnostic counters are noise in compact layouts where every
                    // vertical point counts — drop the subtitle line entirely.
                    if state.status.isActive && !compact {
                        ActivityCountersReadout(counters: state.counters)
                    }
                }
            }
            // Gets the width before the spacer does, so the status and the
            // counters/CPU line aren't the first things squeezed when narrow.
            .layoutPriority(1)

            Spacer(minLength: WP.Space.sm)

            Button(action: actions.toggleListening) {
                if state.status == .starting {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.red)
                        .frame(width: 22, height: 22)
                } else {
                    Image(systemName: state.status.isActive ? "stop.circle.fill" : "play.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(state.status.isActive ? Color.red : Color.accentColor)
                        .frame(width: 22, height: 22)
                }
            }
            .buttonStyle(.plain)
            .help(playButtonHelp)

            SpokenLanguageToggle(
                localeIdentifier: SpokenLanguage.selectorLocale(
                    setting: settings.localeIdentifier,
                    transcribing: state.transcribingLocaleIdentifier,
                    isSwitching: state.isSwitchingSpokenLanguage
                ),
                isSwitching: state.isSwitchingSpokenLanguage,
                select: actions.selectSpokenLanguage
            )

            ChannelMuteButton(
                isMuted: state.isMicrophoneMuted,
                activeIcon: "mic.fill",
                mutedIcon: "mic.slash.fill",
                activeHelp: "Microphone is being transcribed. Click to mute (capture continues but isn't transcribed).",
                mutedHelp: "Microphone is muted — no transcription of your voice. Click to resume.",
                action: actions.toggleMicMute
            )

            ChannelMuteButton(
                isMuted: state.isSystemAudioMuted,
                activeIcon: "speaker.wave.2.fill",
                mutedIcon: "speaker.slash.fill",
                activeHelp: "System audio is being transcribed. Click to mute (capture continues but isn't transcribed).",
                mutedHelp: "System audio is muted — no transcription of meeting/video audio. Click to resume.",
                action: actions.toggleSystemAudioMute
            )

            Menu {
                Button(action: actions.exportTranscript) {
                    Label("Export transcript…", systemImage: "square.and.arrow.up")
                }
                .keyboardShortcut("e", modifiers: [.command])
                Divider()
                Button {
                    showDebugPanel.toggle()
                    if showDebugPanel { logBuffer.clearAlertBadge() }
                } label: {
                    Label(
                        showDebugPanel ? "Hide diagnostics" : "Show diagnostics",
                        systemImage: "ladybug"
                    )
                }
                Button(action: actions.openSettings) {
                    Label("Settings…", systemImage: "gearshape")
                }
                .keyboardShortcut(",", modifiers: [.command])
                Divider()
                Menu {
                    ForEach(OverlayLayoutMode.allCases) { mode in
                        Button {
                            actions.setLayoutMode(mode)
                        } label: {
                            // Checkmark the active mode so the current layout is
                            // obvious without opening Settings.
                            if settings.overlayLayoutMode == mode {
                                Label(mode.displayName, systemImage: "checkmark")
                            } else {
                                Text(mode.displayName)
                            }
                        }
                    }
                } label: {
                    Label("Layout: \(settings.overlayLayoutMode.displayName)", systemImage: settings.overlayLayoutMode.icon)
                }
                Divider()
                Button(action: actions.hideOverlay) {
                    Label("Hide overlay", systemImage: "eye.slash")
                }
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                    if logBuffer.unseenAlertCount > 0 {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(.background, lineWidth: 1))
                            .offset(x: 2, y: 1)
                    }
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(logBuffer.unseenAlertCount > 0
                  ? "More (\(logBuffer.unseenAlertCount) new diagnostic alert\(logBuffer.unseenAlertCount == 1 ? "" : "s"))"
                  : "More")
        }
        .padding(.horizontal, WP.Space.md)
        .padding(.vertical, compact ? 3 : 7)
        .background(.regularMaterial)
    }

    private var playButtonHelp: String {
        switch state.status {
        case .starting: return "Cancel startup"
        case .listening, .thinking, .streaming: return "Stop listening"
        default: return "Start listening"
        }
    }

    // MARK: - Debug panel

    private var debugPanel: some View {
        VStack(alignment: .leading, spacing: WP.Space.xs) {
            HStack(spacing: WP.Space.sm) {
                Image(systemName: "ladybug.fill")
                    .font(.caption)
                    .foregroundStyle(.tint)
                Text("Diagnostics")
                    .font(WP.TextStyle.sectionHeader)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Mic Test") { actions.runMicTest() }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("Records 3s from your microphone and reports RMS energy. Proves whether the mic captures real audio (independent of the recognizer).")
                Button("Audio Test") { actions.runAudioTest() }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("Captures 3s of system audio via Process Tap and reports RMS energy. Proves whether your audio routing is going through the macOS mixdown we read from.")
                Button("Self-Test") { actions.runSelfTest() }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("Synthesizes speech and feeds it to the recognizer. Proves whether the recognition pipeline works in isolation from audio capture.")
                Button("Clear") { logBuffer.clearAll() }
                    .controlSize(.small)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, WP.Space.md)
            .padding(.top, WP.Space.sm)

            resourceReadout
                .padding(.horizontal, WP.Space.md)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let recent = logBuffer.entries.suffix(60)
                    if recent.isEmpty {
                        Text("No log entries yet — start listening to see audio and AI events appear here.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, WP.Space.md)
                            .padding(.vertical, WP.Space.xs)
                    } else {
                        ForEach(recent) { entry in
                            LogRow(entry: entry)
                        }
                    }
                }
                .padding(.horizontal, WP.Space.md)
                .padding(.bottom, WP.Space.sm)
            }
            .frame(maxHeight: 160)
        }
        .background(.quinary)
    }

    /// Live CPU / memory / thermal readout sourced from the safety-valve sampler
    /// snapshot (`state.resourceSample`). Updates while listening; shows "—" when idle
    /// because the monitor only samples during a session.
    private var resourceReadout: some View {
        HStack(spacing: WP.Space.md) {
            if let sample = state.resourceSample {
                resourceStat("cpu", "CPU", "\(Int(sample.cpuPercent.rounded()))%", iconTint: .secondary, valueTint: .primary)
                resourceStat("memorychip", "Memory", "\(sample.memoryBytes / 1_000_000) MB", iconTint: .secondary, valueTint: .primary)
                let thermalTint = Self.thermalColor(sample.thermalState)
                resourceStat(
                    "thermometer.medium",
                    "Thermal",
                    Self.thermalLabel(sample.thermalState),
                    iconTint: thermalTint,
                    valueTint: thermalTint
                )
            } else {
                Text("Resource monitor inactive — start listening to see live CPU / memory / thermal.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func resourceStat(_ symbol: String, _ label: String, _ value: String, iconTint: Color, valueTint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption2)
                .foregroundStyle(iconTint)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(valueTint)
        }
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    private static func thermalColor(_ state: ProcessInfo.ThermalState) -> Color {
        switch state {
        case .nominal: return .secondary
        case .fair: return .yellow
        case .serious: return .orange
        case .critical: return .red
        @unknown default: return .secondary
        }
    }

    // MARK: - Content

    /// The body content area. Banner + general notes live above the split because
    /// they're brief and important — the user always wants them visible. The two
    /// lanes (AI chat / live transcript) each get their own scroll view inside a
    /// resizable split so a long conversation in one doesn't push the other out of
    /// view. Dragging the divider rebalances how much space each lane gets.
    private var content: some View {
        VStack(spacing: 0) {
            if hasTopNotices {
                topNotices
                Divider().opacity(0.4)
            }
            bodyPanes
                // GeometryReader inside is flexible by nature; be explicit so the
                // outer VStack always gives this region the remaining vertical space
                // rather than collapsing it under one of the fixed-height neighbors.
                .frame(maxHeight: .infinity)
        }
    }

    /// Layout switches on which panes are collapsed:
    /// - Both expanded → GeometryReader split with a draggable divider.
    /// - One collapsed → the collapsed pane takes its intrinsic header height,
    ///   the expanded one fills the rest, divider becomes a static separator.
    /// - Both collapsed → both header bars stack at the top, rest is empty.
    /// We branch the whole layout rather than baking the modes into one
    /// GeometryReader because intrinsic-height children inside a constrained
    /// VStack get tricky to size predictably across collapse transitions.
    @ViewBuilder
    private var bodyPanes: some View {
        if !settings.overlayShowTranscript {
            // Interview / Compact have one job: keep the live answer readable.
            // With no second pane, collapsing AI only creates dead space, so the
            // sole pane stays expanded and drops the redundant Hide control.
            chatPane(allowsCollapse: false)
                .frame(maxHeight: .infinity)
        } else {
            splitPanes
        }
    }

    @ViewBuilder
    private var splitPanes: some View {
        switch (chatCollapsed, transcriptCollapsed) {
        case (false, false):
            GeometryReader { geo in
                let available = max(geo.size.height - dividerThickness, 1)
                let fraction = clampFraction(chatFraction, available: available)
                let chatHeight = available * fraction
                VStack(spacing: 0) {
                    chatPane()
                        .frame(height: chatHeight)
                    splitDivider(available: available, draggable: true)
                    transcriptPane
                        .frame(maxHeight: .infinity)
                }
            }
        case (true, false):
            VStack(spacing: 0) {
                chatPane()
                splitDivider(available: 0, draggable: false)
                transcriptPane
                    .frame(maxHeight: .infinity)
            }
        case (false, true):
            VStack(spacing: 0) {
                chatPane()
                    .frame(maxHeight: .infinity)
                splitDivider(available: 0, draggable: false)
                transcriptPane
            }
        case (true, true):
            VStack(spacing: 0) {
                chatPane()
                splitDivider(available: 0, draggable: false)
                transcriptPane
                Spacer(minLength: 0)
            }
        }
    }

    private var hasTopNotices: Bool {
        bannerSpec != nil || !generalNotes.isEmpty
    }

    private var topNotices: some View {
        VStack(alignment: .leading, spacing: WP.Space.sm) {
            if let banner = bannerSpec {
                BannerView(spec: banner)
            }
            ForEach(generalNotes) { note in
                MessageBubble(message: note, onDismiss: { actions.dismissMessage(note.id) }, onRunAction: actions.runChatAction)
            }
        }
        .padding(.horizontal, WP.Space.md)
        .padding(.vertical, WP.Space.sm)
    }

    /// Top pane: AI chat. Own `ScrollView` (when expanded) so transcript growth
    /// never pushes new AI messages out of view. Unless paused, keeps the start
    /// of the newest answer in view (see `ChatScroll`) as it streams. When collapsed, renders only the
    /// header — no ScrollView, so a single-row pane doesn't show empty space
    /// with scroll indicators.
    @ViewBuilder
    private func chatPane(allowsCollapse: Bool = true) -> some View {
        let isCollapsed = allowsCollapse && chatCollapsed
        let collapseAction: (() -> Void)? = allowsCollapse ? { chatCollapsed.toggle() } : nil
        if isCollapsed {
            ChatLane(
                messages: aiMessages,
                isAIPaused: state.isAIPaused,
                onToggleAI: actions.toggleAIPaused,
                onDismissMessage: actions.dismissMessage,
                onRunAction: actions.runChatAction,
                sessionContext: $state.sessionContext,
                sessionContextOwner: { state.sessionContextOwner },
                activeModel: settings.activeModel,
                availableVendors: settings.availableVendors,
                onSelectModel: actions.selectModel,
                isCollapsed: true,
                onToggleCollapse: collapseAction
            )
            .padding(compact ? WP.Space.sm : WP.Space.md)
        } else {
            VStack(spacing: 0) {
                ChatLane(
                    messages: aiMessages,
                    isAIPaused: state.isAIPaused,
                    onToggleAI: actions.toggleAIPaused,
                    onDismissMessage: actions.dismissMessage,
                    onRunAction: actions.runChatAction,
                    sessionContext: $state.sessionContext,
                    sessionContextOwner: { state.sessionContextOwner },
                    activeModel: settings.activeModel,
                    availableVendors: settings.availableVendors,
                    onSelectModel: actions.selectModel,
                    isCollapsed: false,
                    showContent: false,
                    onToggleCollapse: collapseAction
                )
                .padding(compact ? WP.Space.sm : WP.Space.md)
                .background(Color(NSColor.windowBackgroundColor))
                ScrollViewReader { proxy in
                    ScrollView {
                        ChatLane(
                            messages: aiMessages,
                            isAIPaused: state.isAIPaused,
                            onToggleAI: actions.toggleAIPaused,
                            onDismissMessage: actions.dismissMessage,
                            onRunAction: actions.runChatAction,
                            sessionContext: $state.sessionContext,
                            sessionContextOwner: { state.sessionContextOwner },
                            activeModel: settings.activeModel,
                            availableVendors: settings.availableVendors,
                            onSelectModel: actions.selectModel,
                            isCollapsed: false,
                            showHeader: false,
                            onToggleCollapse: nil
                        )
                        .padding(compact ? WP.Space.sm : WP.Space.md)
                        .padding(.bottom, Self.autoScrollToggleClearance)
                    }
                    // Re-run on every streamed chunk: while the answer is shorter than
                    // the pane, a top anchor clamps to the end of the content, so this
                    // follows the text down until the question reaches the top, then
                    // holds it there.
                    .onChange(of: aiMessages.last?.id) { _, _ in
                        followChat(proxy, animated: true)
                    }
                    .onChange(of: aiMessages.last?.text) { _, _ in
                        followChat(proxy, animated: false)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        AutoScrollToggle(isPaused: chatAutoScrollPaused, hasUnseen: chatHasUnseen) {
                            chatAutoScrollPaused.toggle()
                            chatHasUnseen = false
                            if !chatAutoScrollPaused { followChat(proxy, animated: true) }
                        }
                        .padding(WP.Space.sm)
                    }
                }
            }
        }
    }

    /// Bottom pane: live transcript + transcript-related system notes (audio /
    /// recognition watchdogs). Own `ScrollView` (when expanded) so the latest
    /// transcript line is always visible regardless of how long the AI
    /// conversation has grown. Collapses to header-only like the chat pane.
    @ViewBuilder
    private var transcriptPane: some View {
        if transcriptCollapsed {
            TranscriptLane(
                segments: state.transcript,
                history: state.transcriptHistory,
                isCollapsed: true,
                onToggleCollapse: { transcriptCollapsed.toggle() }
            )
            .padding(compact ? WP.Space.sm : WP.Space.md)
        } else {
            VStack(spacing: 0) {
                TranscriptLane(
                    segments: state.transcript,
                    history: state.transcriptHistory,
                    isCollapsed: false,
                    showContent: false,
                    onToggleCollapse: { transcriptCollapsed.toggle() },
                    onSetColumnMode: { settings.translationColumnMode = $0 }
                )
                .padding(compact ? WP.Space.sm : WP.Space.md)
                .background(Color(NSColor.windowBackgroundColor))
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: WP.Space.md) {
                            TranscriptLane(
                                segments: state.transcript,
                                history: state.transcriptHistory,
                                isCollapsed: false,
                                showHeader: false,
                                onToggleCollapse: nil
                            )
                            ForEach(transcriptNotes) { note in
                                MessageBubble(message: note, onDismiss: { actions.dismissMessage(note.id) }, onRunAction: actions.runChatAction)
                                    .id(note.id)
                            }
                        }
                        .padding(compact ? WP.Space.sm : WP.Space.md)
                        .padding(.bottom, Self.autoScrollToggleClearance)
                    }
                    // Column divider rides on top of the scroll view rather
                    // than inside it, so it stays put while transcript lines
                    // scroll under it — the way a real column separator reads.
                    // Rows still size themselves individually; this only edits
                    // the shared fraction they all read.
                    .overlay(alignment: .topLeading) { translationColumnDivider }
                    // Keyed on the whole segment (not just its id) so the pane
                    // also follows a growing in-progress hypothesis: a long
                    // sentence wraps to more lines under the same id, and
                    // id-only tracking would leave its tail below the fold.
                    .onChange(of: state.transcript.last) { old, new in
                        followTranscript(proxy, animated: old?.id != new?.id)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        AutoScrollToggle(isPaused: transcriptAutoScrollPaused, hasUnseen: transcriptHasUnseen) {
                            transcriptAutoScrollPaused.toggle()
                            transcriptHasUnseen = false
                            if !transcriptAutoScrollPaused { followTranscript(proxy, animated: true) }
                        }
                        .padding(WP.Space.sm)
                    }
                }
            }
        }
    }

    /// Room under the last line so the floating auto-scroll button never covers it.
    private static let autoScrollToggleClearance: CGFloat = 28

    private func followChat(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !chatAutoScrollPaused else {
            chatHasUnseen = true
            return
        }
        guard let target = ChatScroll.target(in: aiMessages) else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(target, anchor: .top) }
        } else {
            proxy.scrollTo(target, anchor: .top)
        }
    }

    private func followTranscript(_ proxy: ScrollViewProxy, animated: Bool) {
        guard !transcriptAutoScrollPaused else {
            transcriptHasUnseen = true
            return
        }
        guard let last = (state.transcript.last ?? state.transcriptHistory.last)?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.15)) {
                proxy.scrollTo(last, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(last, anchor: .bottom)
        }
    }

    /// Draggable seam between the original and translated columns.
    ///
    /// The columns aren't real columns — every transcript row splits its own
    /// width independently, which is what keeps a line and its translation
    /// vertically aligned even when they wrap to different heights. So this
    /// divider is a single full-height rule floating over the scroll view,
    /// positioned from the same numbers the rows use, and dragging it only
    /// edits the shared fraction they all read.
    ///
    /// Shoving it past either edge collapses to one language rather than
    /// leaving a column too narrow to read; a double-click restores the
    /// default split.
    @ViewBuilder
    private var translationColumnDivider: some View {
        if let display = translationDisplay {
            GeometryReader { geo in
                let pad = compact ? WP.Space.sm : WP.Space.md
                let textWidth = max(0, geo.size.width - pad * 2 - TranscriptLane.chipGutter)
                if display.showsDivider(forTextWidth: textWidth) {
                    // Centre of the inter-column gap: past the chip gutter, past
                    // the source column, then half the spacing between them.
                    let seam = pad + TranscriptLane.chipGutter
                        + textWidth * display.sourceFraction + WP.Space.sm / 2
                    Rectangle()
                        .fill(Color.clear)
                        .frame(width: 11)
                        .overlay(Rectangle().fill(.separator.opacity(0.55)).frame(width: 1))
                        .contentShape(Rectangle())
                        // Same AppKit conflict the pane divider hits: without
                        // this the window starts moving under the drag.
                        .background(WindowDragBlocker())
                        .onHover { hovering in
                            if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                        }
                        .gesture(
                            DragGesture()
                                .onChanged { value in
                                    guard textWidth > 0 else { return }
                                    if columnDragStartFraction == nil {
                                        columnDragStartFraction = settings.translationSourceWidthFraction
                                    }
                                    guard let start = columnDragStartFraction else { return }
                                    let proposed = start + Double(value.translation.width / textWidth)
                                    settings.translationSourceWidthFraction =
                                        SettingsStore.clampSourceFraction(proposed)
                                }
                                .onEnded { value in
                                    defer { columnDragStartFraction = nil }
                                    guard textWidth > 0, let start = columnDragStartFraction else { return }
                                    // Decide collapse from the *unclamped*
                                    // position: the clamp stops the divider at
                                    // 0.2/0.8, so asking whether it crossed a
                                    // threshold has to look at where the user
                                    // actually dragged to.
                                    let proposed = start + Double(value.translation.width / textWidth)
                                    if proposed < Double(TranslationLayout.collapseToTranslationThreshold) {
                                        settings.translationColumnMode = .translationOnly
                                    } else if proposed > Double(TranslationLayout.collapseToSourceThreshold) {
                                        settings.translationColumnMode = .sourceOnly
                                    }
                                }
                        )
                        .onTapGesture(count: 2) {
                            settings.translationSourceWidthFraction =
                                Double(TranslationLayout.defaultSourceWidthFraction)
                        }
                        .offset(x: seam - 5.5)
                        .help("Drag to resize the two languages · drag to an edge to show one · double-click to reset")
                }
            }
        }
    }

    /// Divider between the two panes. When `draggable` is true (both expanded)
    /// the hover cursor flips to the resize indicator and a vertical drag
    /// rebalances `chatFraction`. When one pane is collapsed, the divider is a
    /// static separator with no interactive behavior — there's nothing
    /// meaningful to resize while the other pane is at a fixed intrinsic height.
    @ViewBuilder
    private func splitDivider(available: CGFloat, draggable: Bool) -> some View {
        let base = Rectangle()
            .fill(Color.clear)
            .frame(height: dividerThickness)
            .overlay(
                Rectangle()
                    .fill(.separator.opacity(0.6))
                    .frame(height: 1)
            )
        if draggable {
            base
                .contentShape(Rectangle())
                // The overlay window has `isMovableByWindowBackground = true`,
                // so without this AppKit starts a window move on the same
                // mouse-down our DragGesture is tracking — the two fight and
                // the whole window jitters along with the resize. The blocker
                // is the NSView AppKit hit-tests here, and it opts out of
                // background-drag for exactly this strip.
                .background(WindowDragBlocker())
                .onHover { hovering in
                    if hovering {
                        NSCursor.resizeUpDown.push()
                    } else {
                        NSCursor.pop()
                    }
                }
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            if dragStartFraction == nil { dragStartFraction = chatFraction }
                            guard let start = dragStartFraction else { return }
                            let delta = value.translation.height / available
                            chatFraction = clampFraction(start + delta, available: available)
                        }
                        .onEnded { _ in
                            dragStartFraction = nil
                        }
                )
                .help("Drag to resize the AI / transcript split")
        } else {
            base
        }
    }

    /// Opts the view it backs out of `isMovableByWindowBackground`. AppKit asks
    /// the hit-tested NSView for `mouseDownCanMoveWindow` before starting a
    /// background window drag; SwiftUI views have no NSView of their own, so we
    /// plant one that answers "no". Gestures keep working — the blocker doesn't
    /// consume events, it only vetoes the window-move interpretation.
    private struct WindowDragBlocker: NSViewRepresentable {
        private final class BlockerView: NSView {
            override var mouseDownCanMoveWindow: Bool { false }
        }
        func makeNSView(context: Context) -> NSView { BlockerView() }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    /// Keep each pane at least `minPaneHeight` tall. If the window is too short to
    /// honor that for both panes, fall back to a 50/50 split — the content will
    /// scroll inside whichever pane runs short.
    private func clampFraction(_ raw: CGFloat, available: CGFloat) -> CGFloat {
        guard available > 2 * minPaneHeight else { return 0.5 }
        let minF = minPaneHeight / available
        let maxF = 1 - minF
        return max(minF, min(maxF, raw))
    }

    private var generalNotes: [ChatMessage] {
        state.messages.filter { $0.category == .general }
    }

    private var aiMessages: [ChatMessage] {
        state.messages.filter { $0.category == .ai }
    }

    private var transcriptNotes: [ChatMessage] {
        state.messages.filter { $0.category == .transcript }
    }

    // MARK: - Composer

    private var composer: some View {
        VStack(alignment: .leading, spacing: compact ? WP.Space.xs : WP.Space.sm) {
            HStack(alignment: .bottom, spacing: WP.Space.sm) {
                TextField(compact ? "Ask AI…" : "Ask the AI — uses live transcript and chat history as context", text: $state.composerText, axis: .vertical)
                    .lineLimit(1...(compact ? 2 : 4))
                    .textFieldStyle(.plain)
                    .font(WP.TextStyle.body)
                    .focused($composerFocused)
                    .onSubmit { submit() }
                    .padding(.horizontal, WP.Space.sm + 2)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: WP.Radius.md, style: .continuous)
                            .fill(.quinary)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: WP.Radius.md, style: .continuous)
                            .strokeBorder(composerFocused ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: 0.75)
                    )

                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(isComposerEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(isComposerEmpty)
                .help("Send to AI (⌘⏎)")
            }

            HStack(spacing: WP.Space.sm) {
                Button(action: { includeScreenshot.toggle() }) {
                    HStack(spacing: WP.Space.xs) {
                        Image(systemName: includeScreenshot ? "eye.fill" : "eye")
                            .font(.system(size: 10))
                        if !compact {
                            Text("See my screen")
                                .font(WP.TextStyle.micro)
                        }
                        if includeScreenshot && !compact {
                            Text("· attached")
                                .font(WP.TextStyle.tag)
                        }
                    }
                    .chip(includeScreenshot ? .accent : .neutral)
                }
                .buttonStyle(.plain)
                .help("When on, the AI receives a screenshot of your current display along with this message.")

                // Manual fallback when the question detector misses a question — the AI
                // gets the same full context but is told to *find* the unanswered question
                // itself, then answer it. Green to read as "go / help me now" against the
                // accent-blue submit affordance.
                Button(action: { actions.requestHelpAI() }) {
                    HStack(spacing: WP.Space.xs) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Help AI")
                            .font(WP.TextStyle.micro)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(Color.green.opacity(0.18))
                    )
                    .overlay(
                        Capsule().strokeBorder(Color.green.opacity(0.45), lineWidth: 0.75)
                    )
                    .foregroundStyle(Color.green)
                }
                .buttonStyle(.plain)
                .help("Ask the AI to find any unanswered question in the recent transcript and answer it, using full context.")

                // Summary + Action items are the "extra" meeting actions. The layout
                // setting can hide them (Interview / Compact modes) to keep the
                // composer row minimal — Help AI and the screenshot/send controls
                // always stay.
                if settings.overlayShowExtraActions {
                    // Summary: recap the whole meeting on demand. Blue so the row reads
                    // green / blue / orange = ask / inform / track.
                    Button(action: { actions.requestSummary() }) {
                        HStack(spacing: WP.Space.xs) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Summary")
                                .font(WP.TextStyle.micro)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.blue.opacity(0.18))
                        )
                        .overlay(
                            Capsule().strokeBorder(Color.blue.opacity(0.45), lineWidth: 0.75)
                        )
                        .foregroundStyle(Color.blue)
                    }
                    .buttonStyle(.plain)
                    .help("Ask the AI for a recap of the meeting so far — covers what was discussed, decisions made, and open questions.")

                    // Action items: extract commitments. Orange = todo / pending.
                    Button(action: { actions.requestActionItems() }) {
                        HStack(spacing: WP.Space.xs) {
                            Image(systemName: "checklist")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Actions")
                                .font(WP.TextStyle.micro)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.orange.opacity(0.18))
                        )
                        .overlay(
                            Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75)
                        )
                        .foregroundStyle(Color.orange)
                    }
                    .buttonStyle(.plain)
                    .help("Ask the AI to pull action items / commitments from the meeting. If none are found, it'll say so explicitly.")
                }

                // On-demand coaching on the user's own lines, once the session has ended.
                if !state.status.isActive {
                    Menu {
                        Button("Feedback on my performance") { actions.requestPerformanceFeedback(false) }
                        Button("Regenerate feedback") { actions.requestPerformanceFeedback(true) }
                    } label: {
                        HStack(spacing: WP.Space.xs) {
                            Image(systemName: "person.wave.2")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Feedback")
                                .font(WP.TextStyle.micro)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.purple.opacity(0.18)))
                        .overlay(Capsule().strokeBorder(Color.purple.opacity(0.45), lineWidth: 0.75))
                        .foregroundStyle(Color.purple)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Ask the AI for feedback on how you did in this session. The result is saved with the session.")
                }

                Spacer(minLength: 0)

                // Unobtrusive contribute link in the composer row. Compact form
                // because the row already holds two pill-buttons and an arrow
                // submit — adding a full label here would crowd the layout.
                if !compact {
                    SupportLink(style: .compact)
                }
            }
        }
        .padding(.horizontal, WP.Space.md)
        .padding(.vertical, compact ? WP.Space.xs : WP.Space.sm + 2)
    }

    private var isComposerEmpty: Bool {
        state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        let text = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        actions.sendUserPrompt(text, includeScreenshot)
        state.composerText = ""
        includeScreenshot = false
    }

    // MARK: - Banner

    private var bannerSpec: BannerSpec? {
        switch state.status {
        case .needsAPIKey:
            return BannerSpec(
                message: "Add an API key for the selected model in Settings to start receiving suggestions.",
                button: BannerButton(title: "Open Settings", action: actions.openSettings)
            )
        case .needsPermission(.microphone):
            return BannerSpec(
                message: "Microphone access isn't allowed. Open Setup to allow it, or turn off microphone capture in Settings → Capture.",
                button: BannerButton(title: "Open Setup", action: actions.openSetup)
            )
        case .needsPermission(.speechRecognition):
            return BannerSpec(
                message: "Speech Recognition isn't allowed. It turns audio into text on this Mac. Open Setup to allow it.",
                button: BannerButton(title: "Open Setup", action: actions.openSetup)
            )
        case .needsPermission(.systemAudio):
            return BannerSpec(
                message: "System audio isn't allowed. It's how Whisper Pilot hears the other side of the call. Open Setup to allow it.",
                button: BannerButton(title: "Open Setup", action: actions.openSetup)
            )
        case .needsPermission(.screenRecording):
            return BannerSpec(
                message: "Screen Recording isn't allowed. It's needed to hear system audio on this Mac (no video is saved). Open Setup to allow it, or open Privacy Settings if you already chose Don't Allow.",
                button: BannerButton(title: "Open Setup", action: actions.openSetup)
            )
        case .error(let message):
            if message.contains("-3801") || message.contains("declined TCCs") {
                return BannerSpec(
                    message: "macOS denied screen recording. Open Privacy Settings, remove any 'Whisper Pilot' entries, then run again.",
                    button: BannerButton(title: "Open Privacy Settings", action: actions.openScreenRecordingPrivacy)
                )
            }
            return BannerSpec(message: message, button: nil)
        default:
            return nil
        }
    }
}

struct BannerSpec {
    let message: String
    let button: BannerButton?
}

struct BannerButton {
    let title: String
    let action: () -> Void
}

private struct BannerView: View {
    let spec: BannerSpec

    var body: some View {
        HStack(alignment: .top, spacing: WP.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.callout)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: WP.Space.sm - 2) {
                Text(spec.message)
                    .font(WP.TextStyle.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let button = spec.button {
                    Button(button.title, action: button.action)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(WP.Space.md - 2)
        .background(
            RoundedRectangle(cornerRadius: WP.Radius.lg, style: .continuous)
                .fill(Color.orange.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: WP.Radius.lg, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.25), lineWidth: 0.5)
        )
    }
}

private struct ChannelMuteButton: View {
    let isMuted: Bool
    let activeIcon: String
    let mutedIcon: String
    let activeHelp: String
    let mutedHelp: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? mutedIcon : activeIcon)
                .font(.system(size: 13))
                .foregroundStyle(isMuted ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isMuted ? mutedHelp : activeHelp)
    }
}

private struct StatusDot: View {
    let status: OverlayStatus
    @State private var pulsing: Bool = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .opacity(shouldPulse ? (pulsing ? 0.35 : 1.0) : 1.0)
            .onAppear { restartPulse() }
            .onChange(of: shouldPulse) { _, _ in restartPulse() }
    }

    private func restartPulse() {
        // Two-stage animation: snap pulsing back to false then animate to true with
        // repeatForever-autoreverse so the dot actually oscillates. Without the snap,
        // SwiftUI sees no value change and the animation never starts.
        pulsing = false
        if shouldPulse {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }

    private var color: Color {
        switch status {
        case .idle: return .gray
        case .starting: return .blue
        case .listening: return .green
        case .thinking: return .yellow
        case .streaming: return .blue
        case .needsPermission, .needsAPIKey: return .orange
        case .error: return .red
        }
    }

    private var shouldPulse: Bool {
        switch status {
        // Not while listening: that state lasts the whole meeting, and a forever
        // animation keeps the app redrawing 60 times a second.
        case .starting, .thinking, .streaming: return true
        default: return false
        }
    }
}

private struct ChatLane: View {
    let messages: [ChatMessage]
    let isAIPaused: Bool
    let onToggleAI: () -> Void
    let onDismissMessage: (UUID) -> Void
    let onRunAction: (ChatMessageAction) -> Void
    /// Two-way binding to the session's user-supplied context (notes + attached
    /// files). Edits flow through `OverlayState.sessionContext`; the coordinator
    /// debounces saves to disk.
    @Binding var sessionContext: SessionContext
    let sessionContextOwner: () -> SessionID?
    /// Currently-active model id. Drives the picker's selection.
    let activeModel: String
    /// Vendors whose key is configured right now. Used to disable picker rows
    /// that the user can't actually use yet so they get an obvious "you need
    /// to add a key" cue instead of a silent failure on the next prompt.
    let availableVendors: Set<AIVendor>
    let onSelectModel: (String) -> Void
    /// When true, only the header is rendered. Owner manages the state and
    /// passes a toggle closure so the lane can fire when its chevron is tapped.
    var isCollapsed: Bool = false
    /// When false, suppresses the header row so only message content renders.
    var showHeader: Bool = true
    /// When false, suppresses message content so only the header row renders.
    var showContent: Bool = true
    var onToggleCollapse: (() -> Void)? = nil
    @Environment(\.overlayCompact) private var overlayCompact
    @State private var showSessionOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: WP.Space.sm) {
            if showHeader {
                HStack(spacing: WP.Space.sm) {
                    // The title itself is a click target for collapse/expand —
                    // bigger and more discoverable than the pill alone. Only the
                    // icon + label; the model picker next to it keeps its own tap.
                    HStack(spacing: WP.Space.sm) {
                        Image(systemName: "sparkles")
                            .font(.caption)
                            .foregroundStyle(.blue)
                        Text("AI")
                            .font(WP.TextStyle.sectionHeader)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { onToggleCollapse?() }
                    if !overlayCompact {
                        ModelSelector(
                            activeModel: activeModel,
                            availableVendors: availableVendors,
                            onSelect: onSelectModel
                        )
                    }
                    Spacer()
                    AIToggleButton(isPaused: isAIPaused, compact: overlayCompact, action: onToggleAI)
                    if overlayCompact {
                        Button {
                            showSessionOptions.toggle()
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 22)
                                if !sessionContext.isEmpty {
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Session options")
                        .popover(isPresented: $showSessionOptions, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: WP.Space.md) {
                                Text("Session options")
                                    .font(.headline)
                                HStack {
                                    Text("AI model")
                                        .font(WP.TextStyle.bodyEmphasized)
                                    Spacer()
                                    ModelSelector(
                                        activeModel: activeModel,
                                        availableVendors: availableVendors,
                                        onSelect: onSelectModel
                                    )
                                }
                                ContextDropdown(context: $sessionContext, title: "Session context", currentOwner: sessionContextOwner)
                            }
                            .padding(WP.Space.lg)
                            .frame(width: 340)
                        }
                    }
                    if let onToggleCollapse {
                        CollapseToggle(isCollapsed: isCollapsed, action: onToggleCollapse)
                            .help(isCollapsed ? "Show AI conversation" : "Hide AI conversation")
                    }
                }
            }

            if !isCollapsed && showContent {
                if !overlayCompact {
                    ContextDropdown(context: $sessionContext, currentOwner: sessionContextOwner)
                }

                if messages.isEmpty {
                    EmptyStatePill(
                        icon: isAIPaused ? "pause.circle" : "sparkles",
                        text: emptyStateText
                    )
                } else {
                    LazyVStack(alignment: .leading, spacing: WP.Space.sm) {
                        ForEach(messages) { message in
                            MessageBubble(
                                message: message,
                                onDismiss: { onDismissMessage(message.id) },
                                onRunAction: onRunAction
                            )
                            .id(message.id)
                        }
                    }
                }
            }
        }
    }

    private var emptyStateText: String {
        if isAIPaused {
            return "AI is paused — manual prompts still go through."
        }
        return "Detected questions and AI suggestions appear here."
    }
}

private struct EmptyStatePill: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: WP.Space.sm) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(WP.TextStyle.body)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, WP.Space.md - 2)
        .padding(.vertical, WP.Space.sm)
        .background(
            RoundedRectangle(cornerRadius: WP.Radius.lg, style: .continuous)
                .fill(.quinary)
        )
    }
}

/// Compact in-overlay model picker. Shows the active model's display name
/// next to a chevron and opens a vendor-grouped menu when tapped. Disabled
/// rows (vendor missing its API key) carry a "⚠ no <vendor> API key" suffix
/// so the user can see the option but isn't surprised by a silent failure
/// when picking it.
///
/// Lives in the overlay rather than only in Settings because the user picked
/// "per-session" — switching mid-conversation should be a one-click action
/// from the place they're already looking at.
private struct ModelSelector: View {
    @ObservedObject private var catalog = AIModelCatalog.shared
    let activeModel: String
    let availableVendors: Set<AIVendor>
    let onSelect: (String) -> Void

    var body: some View {
        Menu {
            ForEach(AIVendor.allCases, id: \.self) { vendor in
                let models = AIModelRegistry.models(for: vendor)
                let _ = catalog.revision
                if !models.isEmpty {
                    Section(vendor.displayName) {
                        ForEach(models) { model in
                            Button {
                                onSelect(model.id)
                            } label: {
                                HStack {
                                    Text(rowLabel(for: model))
                                    if model.id == activeModel {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                            .disabled(!availableVendors.contains(vendor))
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(activeModelDisplayName)
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule().fill(chipColor.opacity(0.15))
            )
            .overlay(
                Capsule().strokeBorder(chipColor.opacity(0.45), lineWidth: 0.5)
            )
            .foregroundStyle(chipColor)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch the AI model for this session. The choice is saved per session and restored on resume.")
    }

    private var activeModelDisplayName: String {
        AIModelRegistry.model(for: activeModel)?.displayName ?? activeModel
    }

    /// Tint the chip with the active vendor's accent color so the user can
    /// recognize "I'm on Claude right now" at a glance. Falls back to red
    /// when the active model's vendor doesn't have a key configured — the
    /// AI can't actually run in that state, so the chip's color is the most
    /// visible cue to "click here and pick a different model, or add a key".
    private var chipColor: Color {
        guard let model = AIModelRegistry.model(for: activeModel) else {
            return .secondary
        }
        if !availableVendors.contains(model.vendor) {
            return .red
        }
        return model.vendor.accentColor
    }

    private func rowLabel(for model: AIModel) -> String {
        if availableVendors.contains(model.vendor) {
            if let tagline = model.tagline { return "\(model.displayName) — \(tagline)" }
            return model.displayName
        }
        return "\(model.displayName) — ⚠ no \(model.vendor.displayName) API key"
    }
}

private struct AIToggleButton: View {
    let isPaused: Bool
    var compact: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: WP.Space.xs + 1) {
                Image(systemName: isPaused ? "pause.fill" : "play.fill")
                    .font(.system(size: 9, weight: .bold))
                if !compact {
                    Text(isPaused ? "Paused" : "Active")
                        .font(WP.TextStyle.tag)
                }
            }
            .chip(
                isPaused ? .warning : .success,
                horizontalPadding: compact ? 6 : 7,
                verticalPadding: compact ? 4 : 3
            )
        }
        .buttonStyle(.plain)
        .help(isPaused
              ? "AI is paused. Click to resume — detected questions and auto-send will fire again."
              : "AI is active. Click to pause auto-calls. Manual composer prompts always go through.")
    }
}

private struct MessageBubble: View {
    let message: ChatMessage
    var onDismiss: (() -> Void)? = nil
    /// Dispatcher for inline action buttons embedded in system notes — e.g.
    /// the no-transcripts watchdog's "Enable ScreenCaptureKit & retry" button.
    /// Nil = the message has no actionable button (most cases).
    var onRunAction: ((ChatMessageAction) -> Void)? = nil
    /// User-chosen overlay text color (nil = system default). Threaded via the
    /// environment from `OverlayView`.
    @Environment(\.overlayTextColor) private var overlayTextColor
    /// Compact-chrome density flag, threaded from `OverlayView`.
    @Environment(\.overlayCompact) private var overlayCompact

    var body: some View {
        VStack(alignment: .leading, spacing: overlayCompact ? WP.Space.xs : WP.Space.xs + 2) {
            HStack(spacing: WP.Space.sm) {
                Image(systemName: roleIcon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(roleColor)
                Text(roleLabel)
                    .font(WP.TextStyle.tag)
                    .foregroundStyle(roleColor)
                if let originBadge {
                    Text(originBadge)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                if message.isStreaming {
                    TypingIndicator()
                }
                Spacer(minLength: 0)
                // System notes are informational — the user should be able to clear them
                // when they've read them. Other roles persist (chat history is meaningful).
                if message.role == .system, let onDismiss {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
            }
            if message.role == .assistant, !message.text.isEmpty {
                // Assistant replies render as block-level markdown so fenced code
                // blocks, headings, and lists display correctly instead of leaking
                // raw `#` / `-` / triple-backtick characters. User messages and
                // system notes stay plain (see `renderedText`) so we never
                // re-interpret what the user actually typed.
                MarkdownMessageView(text: message.text)
                    .foregroundStyle(overlayTextColor ?? .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Forces the content to use its full intrinsic vertical size.
                    // Without this, long assistant replies (notably the Summary /
                    // Action items outputs which can be paragraphs long) get
                    // clipped inside the chat ScrollView when SwiftUI proposes a
                    // constrained height.
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(renderedText)
                    .font(WP.TextStyle.body)
                    .foregroundStyle(message.role == .system ? AnyShapeStyle(.secondary) : AnyShapeStyle(overlayTextColor ?? .primary))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .tint(.accentColor)
            }
            // Inline action button — currently only used by the watchdog to
            // offer "Enable ScreenCaptureKit & retry" when system audio is
            // captured but silent. Rendered below the message text so it's
            // visually grouped with the explanation it acts on.
            if let label = message.actionLabel,
               let actionKind = message.actionKind,
               let onRunAction {
                Button(label) {
                    onRunAction(actionKind)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(overlayCompact ? WP.Space.sm - 1 : WP.Space.md - 2)
        .background(
            RoundedRectangle(cornerRadius: WP.Radius.lg, style: .continuous)
                .fill(bubbleBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: WP.Radius.lg, style: .continuous)
                .strokeBorder(bubbleStroke, lineWidth: 0.5)
        )
    }

    /// Fallback plain-text renderer for user messages and system notes (and the
    /// empty-assistant placeholder). Non-empty assistant replies render through
    /// `MarkdownMessageView` instead — see the body. User/system text stays plain
    /// so we never re-interpret what the user actually typed.
    private var renderedText: AttributedString {
        let raw = message.text
        if raw.isEmpty { return AttributedString("…") }
        return AttributedString(raw)
    }

    /// User-role messages double as auto-trigger preambles when their origin is
    /// `.detectedQuestion` or `.helpAI`. Those preambles need their own icon /
    /// label / color so the user can tell at a glance which subsystem fired the
    /// AI call, instead of seeing every chat row labeled "You".
    private var isAutoDetectedQuestion: Bool {
        message.role == .user && message.origin == .detectedQuestion
    }

    private var isHelpAIPreamble: Bool {
        message.role == .user && message.origin == .helpAI
    }

    private var isSummaryPreamble: Bool {
        message.role == .user && message.origin == .summary
    }

    private var isActionItemsPreamble: Bool {
        message.role == .user && message.origin == .actionItems
    }

    private var isAnswerScreenPreamble: Bool {
        message.role == .user && message.origin == .answerScreen
    }

    private var roleIcon: String {
        if isAutoDetectedQuestion { return "questionmark.bubble.fill" }
        if isHelpAIPreamble       { return "sparkles" }
        if isSummaryPreamble      { return "doc.text" }
        if isActionItemsPreamble  { return "checklist" }
        if isAnswerScreenPreamble { return "text.viewfinder" }
        switch message.role {
        case .user: return "person.fill"
        case .assistant: return "sparkles"
        case .system: return "info.circle.fill"
        }
    }

    private var roleLabel: String {
        if isAutoDetectedQuestion { return "Auto-detected question" }
        if isHelpAIPreamble       { return "Help AI" }
        if isSummaryPreamble      { return "Summary" }
        if isActionItemsPreamble  { return "Action items" }
        if isAnswerScreenPreamble { return "Answer screen" }
        switch message.role {
        case .user: return "You"
        case .assistant: return "Assistant"
        case .system: return "System"
        }
    }

    private var roleColor: Color {
        if isAutoDetectedQuestion { return .orange }
        if isHelpAIPreamble       { return .green }
        if isSummaryPreamble      { return .blue }
        if isActionItemsPreamble  { return .orange }
        if isAnswerScreenPreamble { return .indigo }
        switch message.role {
        case .user: return .purple
        case .assistant: return .blue
        case .system: return .secondary
        }
    }

    /// Suppress the trailing origin badge on the preamble bubbles — the role label
    /// itself already says "Auto-detected question" / "Help AI", so a redundant tag
    /// would just be visual noise. We still show it on the assistant's reply so the
    /// user can correlate reply ↔ trigger.
    private var originBadge: String? {
        if isAutoDetectedQuestion || isHelpAIPreamble || isSummaryPreamble || isActionItemsPreamble || isAnswerScreenPreamble {
            return nil
        }
        switch message.origin {
        case .detectedQuestion: return "· detected question"
        case .helpAI: return "· help AI"
        case .summary: return "· summary"
        case .actionItems: return "· action items"
        case .answerScreen: return "· answer screen"
        case .performanceFeedback: return "· my performance"
        case .userPrompt, .system: return nil
        }
    }

    private var bubbleBackground: AnyShapeStyle {
        if isAutoDetectedQuestion { return AnyShapeStyle(Color.orange.opacity(0.08)) }
        if isHelpAIPreamble       { return AnyShapeStyle(Color.green.opacity(0.10)) }
        switch message.role {
        case .user: return AnyShapeStyle(Color.purple.opacity(0.08))
        case .assistant: return AnyShapeStyle(Color.blue.opacity(0.07))
        case .system: return AnyShapeStyle(.quinary)
        }
    }

    private var bubbleStroke: Color {
        if isAutoDetectedQuestion { return Color.orange.opacity(0.20) }
        if isHelpAIPreamble       { return Color.green.opacity(0.25) }
        switch message.role {
        case .user: return Color.purple.opacity(0.18)
        case .assistant: return Color.blue.opacity(0.18)
        case .system: return Color.primary.opacity(0.08)
        }
    }
}

private struct LogRow: View {
    let entry: LogEntry

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(timeString)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 56, alignment: .leading)
            Text(symbol)
                .font(.system(size: 10))
                .foregroundStyle(color)
                .frame(width: 12)
            Text(entry.message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(textColor)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
    }

    private var timeString: String {
        Self.timeFormatter.string(from: entry.timestamp)
    }

    private var symbol: String {
        switch entry.level {
        case .info: return "•"
        case .warn: return "⚠"
        case .error: return "✘"
        }
    }

    private var color: Color {
        switch entry.level {
        case .info: return .secondary
        case .warn: return .orange
        case .error: return .red
        }
    }

    private var textColor: Color {
        switch entry.level {
        case .info: return .primary
        case .warn: return .orange
        case .error: return .red
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// Observes the counters itself so their updates redraw this one line instead of
/// the whole overlay. The optional whole-Mac CPU reading rides on the same line,
/// so it adds no height and its ~2 s updates stay just as contained.
private struct ActivityCountersReadout: View {
    @ObservedObject var counters: ActivityCounters

    var body: some View {
        let countersText = ActivityCounters.countersText(
            audioFrames: counters.audioFrameCount,
            transcripts: counters.transcriptCount
        )
        Group {
            if let percent = counters.systemCPUPercent, let cpu = ActivityCounters.cpuSuffix(percent) {
                // Counters + CPU when both fit; otherwise the CPU value alone, so
                // a narrow header drops the counters first and nothing is ever
                // drawn past this column (over the ▶ button). The last option
                // isn't fixed-size, so at worst it truncates instead.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        Text(countersText).lineLimit(1).fixedSize()
                        Text(cpu).lineLimit(1).fixedSize()
                    }
                    Text("CPU \(percent)%").lineLimit(1)
                }
            } else {
                Text(countersText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .font(.system(size: 9))
        .foregroundStyle(.tertiary)
        .monospacedDigit()
        .help(counters.systemCPUPercent == nil
              ? "Audio buffers received and transcript updates this session."
              : "Audio buffers received and transcript updates this session. CPU is the whole Mac's usage across all cores (every app, like Activity Monitor), not just Whisper Pilot.")
    }
}

/// Compact "PT | EN" switch for the language spoken in the meeting. Highlights
/// the current language; for any other locale neither half is lit and either can
/// be picked. Same 22 pt height as the other header buttons.
private struct SpokenLanguageToggle: View {
    let localeIdentifier: String
    let isSwitching: Bool
    let select: (SpokenLanguage) -> Void

    private static let help = "Meeting language: click to switch between Portuguese and English"

    var body: some View {
        let current = SpokenLanguage(localeIdentifier: localeIdentifier)
        HStack(spacing: 1) {
            segment(.portuguese, selected: current == .portuguese)
            segment(.english, selected: current == .english)
        }
        .padding(2)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
        .opacity(isSwitching ? 0.55 : 1)
        .help(isSwitching ? "Switching the meeting language…" : Self.help)
    }

    private func segment(_ language: SpokenLanguage, selected: Bool) -> some View {
        Button { select(language) } label: {
            Text(language.shortLabel)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(selected ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(selected ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Self.help)
        .accessibilityLabel(selected
                            ? "Meeting language: \(language.displayName) (current)"
                            : "Switch meeting language to \(language.displayName)")
    }
}

private struct TypingIndicator: View {
    // A fixed start date keeps the schedule identical across parent redraws, so
    // streaming text can't restart the tick and freeze the dots.
    private static let start = Date()
    private static let step: TimeInterval = 0.35

    var body: some View {
        TimelineView(.periodic(from: Self.start, by: Self.step)) { context in
            let phase = Int((context.date.timeIntervalSince(Self.start) / Self.step).rounded()) % 3
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .frame(width: 4, height: 4)
                        .opacity(phase == i ? 1.0 : 0.3)
                }
            }
            .foregroundStyle(.secondary)
        }
    }
}
