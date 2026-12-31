import AVFoundation
import AppKit
import SwiftUI

struct TimelineClip: Identifiable, Equatable {
    let id: UUID
    var start: Double
    var end: Double
    var isCut: Bool = false

    init(id: UUID = UUID(), start: Double, end: Double, isCut: Bool = false) {
        self.id = id
        self.start = start
        self.end = end
        self.isCut = isCut
    }

    var duration: Double { max(0, end - start) }
}

@MainActor
final class ReplayPanel: NSPanel {
    private let dismiss: () -> Void

    init(replay: PreparedReplay, output: @escaping () -> URL, dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        let width: CGFloat = 620
        let height: CGFloat = 600
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        appearance = NSAppearance(named: .darkAqua)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        minSize = NSSize(width: 480, height: 480)
        maxSize = NSSize(width: 1280, height: 980)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let rootView = ReplayEditor(replay: replay, output: output, dismiss: dismiss)
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hosting

        let cursor = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main {
            let bounds = screen.visibleFrame
            setFrameOrigin(NSPoint(x: bounds.maxX - width - 24, y: bounds.maxY - height - 24))
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        dismiss()
    }
}

@MainActor
private struct ReplayEditor: View {
    let replay: PreparedReplay
    let output: () -> URL
    let dismiss: () -> Void

    @State private var player: AVPlayer
    @State private var clips: [TimelineClip]
    @State private var selectedClipID: UUID?
    @State private var history: [[TimelineClip]] = []
    @State private var currentTime: Double = 0
    @State private var isPlaying = false
    @State private var hoveringVideo = false
    @State private var hoveringClose = false
    @State private var thumbnails: [NSImage] = []
    @State private var notes = ""
    @State private var saving = false
    @State private var failure: String?
    @State private var timeObserver: Any?
    @FocusState private var notesFocused: Bool

    init(replay: PreparedReplay, output: @escaping () -> URL, dismiss: @escaping () -> Void) {
        self.replay = replay
        self.output = output
        self.dismiss = dismiss
        let item = AVPlayerItem(asset: replay.video)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        _player = State(initialValue: player)
        let initialClip = TimelineClip(start: 0, end: replay.duration)
        _clips = State(initialValue: [initialClip])
        _selectedClipID = State(initialValue: initialClip.id)
    }

    private var minimumClipDuration: Double { min(0.3, replay.duration) }
    private var keptClips: [TimelineClip] { clips.filter { !$0.isCut } }
    private var cutCount: Int { clips.filter(\.isCut).count }
    private var stitchedDuration: Double { keptClips.reduce(0) { $0 + $1.duration } }

    private var activeClip: TimelineClip? {
        if let selectedClipID, let match = clips.first(where: { $0.id == selectedClipID }) {
            return match
        }
        return clip(at: currentTime) ?? keptClips.first
    }

    private var canSplitAtPlayhead: Bool {
        guard let target = clip(at: currentTime), !target.isCut else { return false }
        return (currentTime - target.start) >= minimumClipDuration &&
               (target.end - currentTime) >= minimumClipDuration
    }

    private var canToggleCutOnActive: Bool {
        guard let active = activeClip else { return false }
        if active.isCut { return true }
        return keptClips.count > 1
    }

    private var stitchedCurrentTime: Double {
        var elapsed = 0.0
        for clip in keptClips {
            if currentTime < clip.start {
                return elapsed
            }
            if currentTime <= clip.end {
                return elapsed + (currentTime - clip.start)
            }
            elapsed += clip.duration
        }
        return elapsed
    }

    var body: some View {
        ZStack {
            VisualEffectBackdrop(material: .hudWindow, blendingMode: .behindWindow)
            LinearGradient(
                colors: [
                    Color(white: 0.11).opacity(0.76),
                    Color(white: 0.06).opacity(0.84)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 14) {
                header
                videoStage
                editorToolbar
                timelineSection
                notesComposer
                if let failure {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                        Text(failure)
                            .font(.system(size: 11.5))
                            .lineLimit(2)
                    }
                    .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.42))
                }
                footer
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.white.opacity(0.08),
                            Color.white.opacity(0.04)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .overlay(alignment: .bottomTrailing) {
            ResizeCornerGrip()
                .padding(7)
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
        .disabled(saving)
        .onAppear {
            attachTimeObserver()
            notesFocused = true
        }
        .onDisappear {
            detachTimeObserver()
            player.pause()
        }
        .task(id: replay.duration) {
            await loadThumbnails()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(red: 1.0, green: 0.27, blue: 0.23))
                    .frame(width: 8, height: 8)
                    .shadow(color: Color(red: 1.0, green: 0.27, blue: 0.23).opacity(0.65), radius: 5)
                Text("Replay")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
            }

            if let sourceApp = replay.frozen.sourceApp, !sourceApp.isEmpty {
                Text(sourceApp)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.09), in: Capsule())
            }

            Spacer()

            HStack(spacing: 6) {
                if cutCount > 0 {
                    Label("\(keptClips.count) stitched", systemImage: "film.stack")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(red: 0.98, green: 0.80, blue: 0.18))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color(red: 0.98, green: 0.80, blue: 0.18).opacity(0.14), in: Capsule())
                }

                Text(formatDuration(stitchedDuration))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.88))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(Color.white.opacity(0.1), in: Capsule())
            }

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(hoveringClose ? .white : .white.opacity(0.65))
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(Color.white.opacity(hoveringClose ? 0.18 : 0.09))
                    )
            }
            .buttonStyle(.plain)
            .onHover { hoveringClose = $0 }
            .accessibilityLabel("Close")
        }
        .background(WindowDragHandle())
    }

    private var videoStage: some View {
        ZStack {
            Color.black

            PlayerLayerSurface(player: player)
                .contentShape(Rectangle())
                .onTapGesture { togglePlayback() }

            if !isPlaying || hoveringVideo {
                Button(action: togglePlayback) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: isPlaying ? 0 : 1.5)
                        .frame(width: 52, height: 52)
                        .background(
                            ZStack {
                                Circle().fill(.ultraThinMaterial)
                                Circle().fill(Color.black.opacity(0.32))
                            }
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.85)
                        )
                        .shadow(color: .black.opacity(0.45), radius: 14, y: 5)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                .accessibilityLabel(isPlaying ? "Pause" : "Play")
            }

            VStack {
                Spacer()
                HStack {
                    if let active = clip(at: currentTime), active.isCut {
                        Label("Cut section", systemImage: "scissors")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                            .padding(10)
                    }
                    Spacer()
                    Text("\(formatTimestamp(stitchedCurrentTime)) / \(formatTimestamp(stitchedDuration))")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(Color.black.opacity(0.55))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                        )
                        .padding(10)
                }
            }
            .allowsHitTesting(false)
        }
        .frame(minHeight: 200, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) { hoveringVideo = hovering }
        }
    }

    private var editorToolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                ToolbarPillButton(
                    icon: isPlaying ? "pause.fill" : "play.fill",
                    label: isPlaying ? "Pause" : "Preview",
                    shortcut: nil,
                    tint: .white,
                    isDisabled: false,
                    action: togglePlayback
                )

                Divider()
                    .frame(height: 14)
                    .background(Color.white.opacity(0.16))
                    .padding(.horizontal, 2)

                ToolbarPillButton(
                    icon: "scissors",
                    label: "Split",
                    shortcut: "⌘B",
                    tint: Color(red: 0.98, green: 0.80, blue: 0.18),
                    isDisabled: !canSplitAtPlayhead,
                    action: splitAtPlayhead
                )
                .keyboardShortcut("b", modifiers: .command)

                let isSelectedCut = activeClip?.isCut ?? false
                ToolbarPillButton(
                    icon: isSelectedCut ? "arrow.uturn.backward" : "trash",
                    label: isSelectedCut ? "Restore" : "Cut Clip",
                    shortcut: "⌘⌫",
                    tint: isSelectedCut ? Color(red: 0.35, green: 0.85, blue: 0.55) : Color(red: 1.0, green: 0.42, blue: 0.42),
                    isDisabled: !canToggleCutOnActive,
                    action: toggleCutOnActiveClip
                )
                .keyboardShortcut(.delete, modifiers: .command)

                if !history.isEmpty {
                    Divider()
                        .frame(height: 14)
                        .background(Color.white.opacity(0.16))
                        .padding(.horizontal, 2)

                    ToolbarPillButton(
                        icon: "arrow.uturn.backward.circle",
                        label: "Undo",
                        shortcut: nil,
                        tint: .white.opacity(0.85),
                        isDisabled: false,
                        action: undoEdit
                    )
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.08))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75))
            )

            Spacer()

            Text(clips.count > 1 ? "Click a clip to trim or cut" : "Split to cut out the middle")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
        }
    }

    private var timelineSection: some View {
        VStack(spacing: 6) {
            MultiClipFilmstrip(
                duration: replay.duration,
                minimumClipDuration: minimumClipDuration,
                thumbnails: thumbnails,
                clips: $clips,
                selectedClipID: $selectedClipID,
                currentTime: $currentTime,
                onBeginEdit: { pushHistory() },
                onScrub: { target in
                    pausePlayback()
                    seek(to: target)
                },
                onToggleCut: { clipID in
                    toggleCut(clipID: clipID)
                }
            )
            .frame(height: 60)

            HStack {
                if let first = keptClips.first {
                    Text("In \(formatTimestamp(first.start))")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                if cutCount > 0 {
                    Text("\(cutCount) \(cutCount == 1 ? "cut" : "cuts") removed · instant stitch")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color(red: 0.98, green: 0.80, blue: 0.18).opacity(0.85))
                } else {
                    Text("Playhead \(formatTimestamp(currentTime))")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer()
                if let last = keptClips.last {
                    Text("Out \(formatTimestamp(last.end))")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            .padding(.horizontal, 3)
        }
    }

    private var notesComposer: some View {
        ZStack(alignment: .topLeading) {
            if notes.isEmpty {
                Text("Describe the bug or friction…")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.32))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .allowsHitTesting(false)
            }

            TextEditor(text: $notes)
                .focused($notesFocused)
                .font(.system(size: 13))
                .foregroundStyle(.white)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .accessibilityLabel("Replay notes")
        }
        .frame(height: 58)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color.white.opacity(0.065))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(
                    notesFocused ? Color(red: 0.25, green: 0.62, blue: 1.0).opacity(0.75) : Color.white.opacity(0.11),
                    lineWidth: notesFocused ? 1.25 : 0.75
                )
        )
    }

    private var footer: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "folder")
                    .font(.system(size: 11))
                Text(abbreviatedPath(output()))
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(.white.opacity(0.55))

            Spacer()

            if saving {
                ProgressView()
                    .controlSize(.small)
            }

            Button(action: dismiss) {
                HStack(spacing: 5) {
                    Text("Discard")
                        .font(.system(size: 12.5, weight: .medium))
                    Text("Esc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .foregroundStyle(.white.opacity(0.88))
                .padding(.horizontal, 13)
                .padding(.vertical, 6.5)
                .background(
                    Capsule()
                        .fill(Color.white.opacity(0.1))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75))
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            Button(action: save) {
                HStack(spacing: 6) {
                    Text("Save")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("⌘↩")
                        .font(.system(size: 10.5, weight: .medium))
                        .opacity(0.82)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 15)
                .padding(.vertical, 6.5)
                .background(
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.16, green: 0.56, blue: 1.0),
                                    Color(red: 0.06, green: 0.44, blue: 0.96)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75))
                )
                .shadow(color: Color(red: 0.1, green: 0.5, blue: 1.0).opacity(0.35), radius: 8, y: 2)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
        }
    }

    // MARK: - Editing Actions

    private func pushHistory() {
        history.append(clips)
        if history.count > 30 {
            history.removeFirst()
        }
    }

    private func undoEdit() {
        guard let previous = history.popLast() else { return }
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            clips = previous
            if let selectedClipID, !clips.contains(where: { $0.id == selectedClipID }) {
                self.selectedClipID = clips.first(where: { !$0.isCut })?.id
            }
        }
    }

    private func splitAtPlayhead() {
        guard let index = clips.firstIndex(where: { !$0.isCut && currentTime >= $0.start + minimumClipDuration && currentTime <= $0.end - minimumClipDuration }) else {
            return
        }
        pushHistory()
        let original = clips[index]
        let left = TimelineClip(start: original.start, end: currentTime, isCut: false)
        let right = TimelineClip(start: currentTime, end: original.end, isCut: false)
        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
            clips.replaceSubrange(index...index, with: [left, right])
            selectedClipID = right.id
        }
    }

    private func toggleCutOnActiveClip() {
        guard let active = activeClip else { return }
        toggleCut(clipID: active.id)
    }

    private func toggleCut(clipID: UUID) {
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { return }
        if !clips[index].isCut && keptClips.count <= 1 {
            return
        }
        pushHistory()
        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
            clips[index].isCut.toggle()
            selectedClipID = clips[index].id
        }
        // If playhead is now inside a cut segment, snap smoothly to the next kept clip
        if clips[index].isCut && currentTime >= clips[index].start && currentTime <= clips[index].end {
            if let nextKept = keptClips.first(where: { $0.start >= clips[index].end - 0.001 }) ?? keptClips.first {
                selectedClipID = nextKept.id
                seek(to: nextKept.start)
            }
        }
    }

    private func clip(at time: Double) -> TimelineClip? {
        keptClips.first(where: { time >= $0.start - 0.001 && time <= $0.end + 0.001 })
            ?? clips.first(where: { time >= $0.start - 0.001 && time <= $0.end + 0.001 })
    }

    // MARK: - Playback & Instant-Stitch Skipping

    private func togglePlayback() {
        if isPlaying {
            pausePlayback()
        } else {
            guard !keptClips.isEmpty else { return }
            let inKept = keptClips.contains(where: { currentTime >= $0.start && currentTime < $0.end - 0.05 })
            if !inKept {
                let target = keptClips.first(where: { $0.start > currentTime })?.start ?? keptClips[0].start
                seek(to: target)
            }
            player.play()
            withAnimation(.easeInOut(duration: 0.15)) { isPlaying = true }
        }
    }

    private func pausePlayback() {
        player.pause()
        if isPlaying {
            withAnimation(.easeInOut(duration: 0.15)) { isPlaying = false }
        }
    }

    private func seek(to seconds: Double) {
        let clamped = min(max(0, seconds), replay.duration)
        currentTime = clamped
        player.seek(
            to: CMTime(seconds: clamped, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func attachTimeObserver() {
        detachTimeObserver()
        let interval = CMTime(seconds: 1.0 / 60.0, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            MainActor.assumeIsolated {
                guard isPlaying else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                let kept = keptClips
                guard !kept.isEmpty else {
                    pausePlayback()
                    return
                }

                // If currently inside a kept clip, keep playing smoothly
                if let currentKept = kept.first(where: { seconds >= $0.start - 0.03 && seconds < $0.end - 0.02 }) {
                    currentTime = min(max(seconds, currentKept.start), currentKept.end)
                    return
                }

                // Otherwise instantly stitch-jump to the next kept clip (or loop to first)
                if let nextKept = kept.first(where: { $0.start >= seconds - 0.03 }) {
                    seek(to: nextKept.start)
                    player.play()
                } else {
                    seek(to: kept[0].start)
                    player.play()
                }
            }
        }
    }

    private func detachTimeObserver() {
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    private func loadThumbnails() async {
        let duration = replay.duration
        guard duration > 0 else { return }
        let count = 14
        let generator = AVAssetImageGenerator(asset: replay.video)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 180, height: 112)
        let tolerance = CMTime(seconds: min(0.5, duration / Double(count)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let times: [CMTime] = (0..<count).map { index in
            let fraction = (Double(index) + 0.5) / Double(count)
            return CMTime(seconds: duration * fraction, preferredTimescale: 600)
        }

        var loaded: [NSImage] = []
        loaded.reserveCapacity(count)
        for await result in generator.images(for: times) {
            if case .success(_, let cgImage, _) = result {
                loaded.append(NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)))
            }
        }
        guard !Task.isCancelled else { return }
        withAnimation(.easeIn(duration: 0.18)) {
            thumbnails = loaded
        }
    }

    private func save() {
        let ranges = keptClips.map { $0.start...$0.end }
        guard !ranges.isEmpty else {
            failure = "Keep at least one clip segment before saving."
            return
        }
        saving = true
        failure = nil
        pausePlayback()
        Task {
            do {
                let folder = try await replay.save(ranges: ranges, notes: notes, root: output())
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(folder.path, forType: .string)
                NSWorkspace.shared.activateFileViewerSelecting([folder])
                dismiss()
            } catch {
                saving = false
                failure = error.localizedDescription
            }
        }
    }

    private func formatTimestamp(_ seconds: Double) -> String {
        let safe = max(0, seconds)
        let mins = Int(safe) / 60
        let secs = safe - Double(mins * 60)
        return String(format: "%d:%04.1f", mins, secs)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let safe = max(0, seconds)
        if safe >= 60 {
            let mins = Int(safe) / 60
            let rem = safe - Double(mins * 60)
            return String(format: "%dm %04.1fs", mins, rem)
        }
        return String(format: "%.1fs", safe)
    }

    private func abbreviatedPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path(percentEncoded: false)
        let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        let trimmedPath = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        if trimmedPath == trimmedHome { return "~" }
        if trimmedPath.hasPrefix(trimmedHome + "/") {
            return "~" + trimmedPath.dropFirst(trimmedHome.count)
        }
        return trimmedPath
    }
}

private struct ToolbarPillButton: View {
    let icon: String
    let label: String
    let shortcut: String?
    let tint: Color
    let isDisabled: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isDisabled ? .white.opacity(0.28) : tint)
                Text(label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isDisabled ? .white.opacity(0.28) : .white.opacity(0.92))
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(isDisabled ? 0.18 : 0.42))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(hovering && !isDisabled ? Color.white.opacity(0.12) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering = $0 }
    }
}

private struct MultiClipFilmstrip: View {
    let duration: Double
    let minimumClipDuration: Double
    let thumbnails: [NSImage]
    @Binding var clips: [TimelineClip]
    @Binding var selectedClipID: UUID?
    @Binding var currentTime: Double
    let onBeginEdit: () -> Void
    let onScrub: (Double) -> Void
    let onToggleCut: (UUID) -> Void

    private let handleWidth: CGFloat = 13
    private let railThickness: CGFloat = 3
    private let accentColor = Color(red: 0.98, green: 0.80, blue: 0.18)

    @State private var dragMode: DragMode?
    @State private var didCommitDragHistory = false

    private enum DragMode {
        case leftHandle(UUID)
        case rightHandle(UUID)
        case playhead
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(geo.size.width, 1)
            let trackWidth = max(totalWidth - handleWidth * 2, 1)
            let safeDuration = max(duration, 0.001)
            let stripHeight = geo.size.height - 8
            let playheadRatio = CGFloat(min(max(currentTime / safeDuration, 0), 1))
            let playheadX = handleWidth + playheadRatio * trackWidth

            ZStack(alignment: .leading) {
                // Base filmstrip thumbnail track
                ZStack {
                    Color.black.opacity(0.55)
                    if !thumbnails.isEmpty {
                        HStack(spacing: 0) {
                            ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, image in
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: totalWidth / CGFloat(thumbnails.count), height: stripHeight)
                                    .clipped()
                            }
                        }
                    }
                }
                .frame(width: totalWidth, height: stripHeight)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                )

                // Darken the whole strip slightly so active clips pop cleanly
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.black.opacity(0.58))
                    .frame(width: totalWidth, height: stripHeight)

                // Render each clip segment on top of the filmstrip
                ForEach(clips) { clip in
                    let isSelected = clip.id == selectedClipID
                    let startX = handleWidth + CGFloat(clip.start / safeDuration) * trackWidth
                    let endX = handleWidth + CGFloat(clip.end / safeDuration) * trackWidth
                    let clipWidth = max(endX - startX, 2)
                    let gap: CGFloat = clips.count > 1 ? 2 : 0

                    if clip.isCut {
                        // Cut-out segment: dark translucent with subtle red tint & restore pill
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(red: 0.16, green: 0.05, blue: 0.06).opacity(0.84))
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    Color(red: 1.0, green: 0.40, blue: 0.40).opacity(isSelected ? 0.75 : 0.35),
                                    style: StrokeStyle(lineWidth: isSelected ? 1.5 : 1, dash: [4, 3])
                                )
                            if clipWidth >= 34 {
                                HStack(spacing: 3) {
                                    Image(systemName: "plus.circle.fill")
                                        .font(.system(size: 10, weight: .semibold))
                                    if clipWidth >= 64 {
                                        Text("Cut")
                                            .font(.system(size: 10, weight: .semibold))
                                    }
                                }
                                .foregroundStyle(Color(red: 1.0, green: 0.52, blue: 0.52))
                            }
                        }
                        .frame(width: max(clipWidth - gap, 2), height: stripHeight)
                        .offset(x: startX + gap / 2)
                    } else {
                        // Kept segment: crystal-clear thumbnails revealed + golden iOS trim chrome
                        let innerX = startX + gap / 2
                        let innerW = max(clipWidth - gap, 2)

                        // Reveal bright thumbnails inside kept segment
                        ZStack {
                            if !thumbnails.isEmpty {
                                HStack(spacing: 0) {
                                    ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, image in
                                        Image(nsImage: image)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(width: totalWidth / CGFloat(thumbnails.count), height: stripHeight)
                                            .clipped()
                                    }
                                }
                                .frame(width: totalWidth, height: stripHeight)
                                .offset(x: -innerX + (totalWidth - innerW) / 2)
                            }
                        }
                        .frame(width: innerW, height: stripHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    isSelected ? accentColor : accentColor.opacity(0.6),
                                    lineWidth: isSelected ? railThickness : 1.5
                                )
                        )
                        .offset(x: innerX)

                        // Tactile golden trim handles on the selected kept clip
                        if isSelected {
                            let leftHandleX = max(0, startX - handleWidth)
                            let rightHandleX = min(totalWidth - handleWidth, endX)

                            // Left handle
                            TrimHandleView(accentColor: accentColor, isLeft: true)
                                .frame(width: handleWidth, height: stripHeight)
                                .offset(x: leftHandleX)

                            // Right handle
                            TrimHandleView(accentColor: accentColor, isLeft: false)
                                .frame(width: handleWidth, height: stripHeight)
                                .offset(x: rightHandleX)
                        }
                    }
                }

                // Glowing pure-white iOS playhead
                VStack(spacing: 0) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 7, height: 7)
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 2.5, height: geo.size.height - 7)
                }
                .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
                .offset(x: playheadX - 3.5)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let x = value.location.x
                        if dragMode == nil {
                            didCommitDragHistory = false
                            if let selectedID = selectedClipID,
                               let selected = clips.first(where: { $0.id == selectedID && !$0.isCut }) {
                                let startX = handleWidth + CGFloat(selected.start / safeDuration) * trackWidth
                                let endX = handleWidth + CGFloat(selected.end / safeDuration) * trackWidth
                                let leftHandleX = max(0, startX - handleWidth)
                                let rightHandleX = min(totalWidth - handleWidth, endX)
                                let hitSlop: CGFloat = 2
                                let inLeft = x >= leftHandleX - hitSlop && x <= leftHandleX + handleWidth + hitSlop
                                let inRight = x >= rightHandleX - hitSlop && x <= rightHandleX + handleWidth + hitSlop

                                if inLeft && (!inRight || abs(x - (leftHandleX + handleWidth / 2)) <= abs(x - (rightHandleX + handleWidth / 2))) {
                                    dragMode = .leftHandle(selectedID)
                                } else if inRight {
                                    dragMode = .rightHandle(selectedID)
                                } else {
                                    dragMode = .playhead
                                }
                            } else {
                                dragMode = .playhead
                            }
                        }

                        let normalized = Double(min(max((x - handleWidth) / trackWidth, 0), 1))
                        let time = normalized * duration

                        switch dragMode {
                        case .leftHandle(let id):
                            guard didCommitDragHistory || abs(value.translation.width) >= 2 else { return }
                            guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
                            if !didCommitDragHistory {
                                onBeginEdit()
                                didCommitDragHistory = true
                            }
                            let lowerBound = idx > 0 ? clips[idx - 1].end : 0
                            let upperBound = clips[idx].end - minimumClipDuration
                            let clamped = min(max(time, lowerBound), upperBound)
                            clips[idx].start = clamped
                            onScrub(clamped)
                        case .rightHandle(let id):
                            guard didCommitDragHistory || abs(value.translation.width) >= 2 else { return }
                            guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
                            if !didCommitDragHistory {
                                onBeginEdit()
                                didCommitDragHistory = true
                            }
                            let lowerBound = clips[idx].start + minimumClipDuration
                            let upperBound = idx + 1 < clips.count ? clips[idx + 1].start : duration
                            let clamped = min(max(time, lowerBound), upperBound)
                            clips[idx].end = clamped
                            onScrub(clamped)
                        case .playhead, .none:
                            if let tapped = clips.first(where: { time >= $0.start && time <= $0.end }) {
                                selectedClipID = tapped.id
                            }
                            onScrub(time)
                        }
                    }
                    .onEnded { value in
                        let wasClick = abs(value.translation.width) < 3 && abs(value.translation.height) < 3
                        if wasClick, case .playhead = dragMode {
                            let normalized = Double(min(max((value.location.x - handleWidth) / trackWidth, 0), 1))
                            let time = normalized * duration
                            if let tapped = clips.first(where: { time >= $0.start && time <= $0.end }), tapped.isCut {
                                onToggleCut(tapped.id)
                            }
                        }
                        dragMode = nil
                        didCommitDragHistory = false
                    }
            )
        }
    }
}

private struct TrimHandleView: View {
    let accentColor: Color
    let isLeft: Bool

    var body: some View {
        ZStack {
            UnevenRoundedRectangle(
                topLeadingRadius: isLeft ? 8 : 0,
                bottomLeadingRadius: isLeft ? 8 : 0,
                bottomTrailingRadius: isLeft ? 0 : 8,
                topTrailingRadius: isLeft ? 0 : 8,
                style: .continuous
            )
            .fill(accentColor)

            Capsule()
                .fill(Color.black.opacity(0.65))
                .frame(width: 2.5, height: 18)
        }
        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
    }
}

private struct ResizeCornerGrip: View {
    var body: some View {
        Canvas { context, size in
            let stroke = Color.white.opacity(0.28)
            for offset: CGFloat in [4, 8] {
                var path = Path()
                path.move(to: CGPoint(x: size.width - offset, y: size.height))
                path.addLine(to: CGPoint(x: size.width, y: size.height - offset))
                context.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            }
        }
        .frame(width: 11, height: 11)
    }
}

private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

private struct PlayerLayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }

    final class PlayerLayerView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = CALayer()
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(playerLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

private struct VisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
    }
}
