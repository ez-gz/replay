import AVFoundation
import AppKit
import SwiftUI

@MainActor
final class ReplayPanel: NSPanel {
    private let dismiss: () -> Void

    init(replay: PreparedReplay, output: @escaping () -> URL, dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        let width: CGFloat = 540
        let height: CGFloat = 548
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let rootView = ReplayEditor(replay: replay, output: output, dismiss: dismiss)
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = hosting

        let cursor = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main {
            let bounds = screen.visibleFrame
            setFrameOrigin(NSPoint(x: bounds.maxX - width - 20, y: bounds.maxY - height - 20))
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
    @State private var start: Double = 0
    @State private var end: Double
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
        _end = State(initialValue: replay.duration)
    }

    private var minimumSelection: Double { min(0.25, replay.duration) }
    private var selectedDuration: Double { max(0, end - start) }

    var body: some View {
        ZStack {
            VisualEffectBackdrop(material: .hudWindow, blendingMode: .behindWindow)
            Color(nsColor: .windowBackgroundColor).opacity(0.42)

            VStack(alignment: .leading, spacing: 13) {
                header
                videoStage
                trimSection
                notesComposer
                if let failure {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                        Text(failure)
                            .font(.system(size: 11.5))
                            .lineLimit(2)
                    }
                    .foregroundStyle(.red)
                }
                footer
            }
            .padding(16)
        }
        .frame(width: 540, height: 548)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.5), Color.primary.opacity(0.14)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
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
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
                    .shadow(color: .red.opacity(0.45), radius: 3)
                Text("Save Replay")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            if let sourceApp = replay.frozen.sourceApp, !sourceApp.isEmpty {
                Text(sourceApp)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.065), in: Capsule())
            }

            Spacer()

            Text(formatDuration(selectedDuration))
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.055), in: Capsule())

            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(hoveringClose ? .primary : .secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(hoveringClose ? 0.12 : 0.06))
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
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: isPlaying ? 0 : 1.5)
                        .frame(width: 46, height: 46)
                        .background(
                            ZStack {
                                Circle().fill(.ultraThinMaterial)
                                Circle().fill(Color.black.opacity(0.38))
                            }
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.3), lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
                }
                .buttonStyle(.plain)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                .accessibilityLabel(isPlaying ? "Pause" : "Play")
            }

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Text("\(formatTimestamp(currentTime)) / \(formatTimestamp(replay.duration))")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color.black.opacity(0.58), in: Capsule())
                        .padding(10)
                }
            }
            .allowsHitTesting(false)
        }
        .frame(height: 276)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) { hoveringVideo = hovering }
        }
    }

    private var trimSection: some View {
        VStack(spacing: 6) {
            FilmstripTrimmer(
                duration: replay.duration,
                minimumSelection: minimumSelection,
                thumbnails: thumbnails,
                start: $start,
                end: $end,
                currentTime: $currentTime,
                onScrub: { target in
                    pausePlayback()
                    seek(to: target)
                }
            )
            .frame(height: 46)

            HStack {
                Text("In \(formatTimestamp(start))")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)

                Spacer()

                Button(action: togglePlayback) {
                    HStack(spacing: 4) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(isPlaying ? "Playing" : "Preview")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                Text("Out \(formatTimestamp(end))")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
        }
    }

    private var notesComposer: some View {
        ZStack(alignment: .topLeading) {
            if notes.isEmpty {
                Text("Add a note about what happened…")
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .allowsHitTesting(false)
            }

            TextEditor(text: $notes)
                .focused($notesFocused)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .accessibilityLabel("Replay notes")
        }
        .frame(height: 68)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    notesFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1),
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
            .foregroundStyle(.secondary)

            Spacer()

            if saving {
                ProgressView()
                    .controlSize(.small)
            }

            Button(action: dismiss) {
                HStack(spacing: 5) {
                    Text("Discard")
                    Text("Esc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.regular)

            Button(action: save) {
                HStack(spacing: 5) {
                    Text("Save")
                        .fontWeight(.medium)
                    Text("⌘↩")
                        .font(.system(size: 10.5, weight: .medium))
                        .opacity(0.85)
                }
                .padding(.horizontal, 6)
            }
            .keyboardShortcut(.return, modifiers: .command)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.regular)
        }
    }

    private func togglePlayback() {
        if isPlaying {
            pausePlayback()
        } else {
            if currentTime < start || currentTime >= end - 0.05 {
                currentTime = start
                seek(to: start)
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
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            MainActor.assumeIsolated {
                guard isPlaying else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                if seconds >= end {
                    seek(to: start)
                    player.play()
                } else {
                    currentTime = seconds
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
        let count = 12
        let generator = AVAssetImageGenerator(asset: replay.video)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 100)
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
        saving = true
        failure = nil
        pausePlayback()
        Task {
            do {
                let folder = try await replay.save(start: start, end: end, notes: notes, root: output())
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

private struct FilmstripTrimmer: View {
    let duration: Double
    let minimumSelection: Double
    let thumbnails: [NSImage]
    @Binding var start: Double
    @Binding var end: Double
    @Binding var currentTime: Double
    let onScrub: (Double) -> Void

    private let handleWidth: CGFloat = 13
    private let railThickness: CGFloat = 3
    private let accentColor = Color(red: 0.96, green: 0.76, blue: 0.12)

    @State private var dragMode: DragMode?

    private enum DragMode {
        case leftHandle
        case rightHandle
        case playhead
    }

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(geo.size.width, 1)
            let trackWidth = max(totalWidth - handleWidth * 2, 1)
            let safeDuration = max(duration, 0.001)

            let startRatio = CGFloat(min(max(start / safeDuration, 0), 1))
            let endRatio = CGFloat(min(max(end / safeDuration, 0), 1))
            let playheadRatio = CGFloat(min(max(currentTime / safeDuration, 0), 1))

            let leftX = startRatio * trackWidth
            let rightX = handleWidth + endRatio * trackWidth
            let selectionWidth = max(rightX - (leftX + handleWidth), 0)
            let playheadX = handleWidth + playheadRatio * trackWidth

            ZStack(alignment: .leading) {
                // Filmstrip thumbnail track
                ZStack {
                    Color.black.opacity(0.28)
                    if !thumbnails.isEmpty {
                        HStack(spacing: 0) {
                            ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, image in
                                Image(nsImage: image)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: totalWidth / CGFloat(thumbnails.count), height: geo.size.height - 6)
                                    .clipped()
                            }
                        }
                    }
                }
                .frame(width: totalWidth, height: geo.size.height - 6)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                )

                // Dimmed excluded regions
                HStack(spacing: 0) {
                    Color.black.opacity(0.56)
                        .frame(width: leftX + handleWidth * 0.5)
                    Spacer(minLength: 0)
                    Color.black.opacity(0.56)
                        .frame(width: max(0, totalWidth - (rightX + handleWidth * 0.5)))
                }
                .frame(width: totalWidth, height: geo.size.height - 6)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .allowsHitTesting(false)

                // Top & bottom trim rails
                VStack(spacing: 0) {
                    Rectangle().fill(accentColor).frame(height: railThickness)
                    Spacer()
                    Rectangle().fill(accentColor).frame(height: railThickness)
                }
                .frame(width: selectionWidth + handleWidth, height: geo.size.height - 6)
                .offset(x: leftX + handleWidth * 0.5)
                .allowsHitTesting(false)

                // Left trim handle
                TrimHandle(isLeading: true, color: accentColor)
                    .frame(width: handleWidth, height: geo.size.height - 6)
                    .offset(x: leftX)
                    .accessibilityLabel("Trim start")

                // Right trim handle
                TrimHandle(isLeading: false, color: accentColor)
                    .frame(width: handleWidth, height: geo.size.height - 6)
                    .offset(x: rightX)
                    .accessibilityLabel("Trim end")

                // Playhead needle
                Capsule()
                    .fill(Color.white)
                    .frame(width: 3, height: geo.size.height)
                    .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                    .offset(x: playheadX - 1.5)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let x = value.location.x
                        if dragMode == nil {
                            let distLeft = abs(x - (leftX + handleWidth / 2))
                            let distRight = abs(x - (rightX + handleWidth / 2))
                            let hitRadius: CGFloat = 18
                            if distLeft <= hitRadius && distLeft <= distRight {
                                dragMode = .leftHandle
                            } else if distRight <= hitRadius {
                                dragMode = .rightHandle
                            } else {
                                dragMode = .playhead
                            }
                        }

                        let normalized = Double(min(max((x - handleWidth) / trackWidth, 0), 1))
                        let time = normalized * safeDuration

                        switch dragMode {
                        case .leftHandle:
                            let clamped = min(max(0, time), max(0, end - minimumSelection))
                            start = clamped
                            onScrub(clamped)
                        case .rightHandle:
                            let clamped = max(min(duration, time), min(duration, start + minimumSelection))
                            end = clamped
                            onScrub(clamped)
                        case .playhead, .none:
                            let clamped = min(max(time, start), end)
                            onScrub(clamped)
                        }
                    }
                    .onEnded { _ in
                        dragMode = nil
                    }
            )
        }
    }
}

private struct TrimHandle: View {
    let isLeading: Bool
    let color: Color

    var body: some View {
        ZStack {
            UnevenRoundedRectangle(
                topLeadingRadius: isLeading ? 7 : 0,
                bottomLeadingRadius: isLeading ? 7 : 0,
                bottomTrailingRadius: isLeading ? 0 : 7,
                topTrailingRadius: isLeading ? 0 : 7,
                style: .continuous
            )
            .fill(color)

            Capsule()
                .fill(Color.black.opacity(0.55))
                .frame(width: 2.5, height: 15)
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

private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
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
