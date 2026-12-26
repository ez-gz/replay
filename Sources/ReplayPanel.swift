import AVKit
import SwiftUI

@MainActor
final class ReplayPanel: NSPanel {
    private let dismiss: () -> Void

    init(replay: PreparedReplay, output: @escaping () -> URL, dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        super.init(contentRect: NSRect(x: 0, y: 0, width: 520, height: 530),
                   styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        title = "Save Replay"
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        contentView = NSHostingView(rootView: ReplayEditor(replay: replay, output: output, dismiss: dismiss))
        let cursor = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main {
            let bounds = screen.visibleFrame
            setFrameOrigin(NSPoint(x: bounds.maxX - frame.width - 18, y: bounds.maxY - frame.height - 18))
        }
    }

    override var canBecomeKey: Bool { true }
}

@MainActor
private struct ReplayEditor: View {
    let replay: PreparedReplay
    let output: () -> URL
    let dismiss: () -> Void
    @State private var player: AVPlayer
    @State private var end: Double
    @State private var start = 0.0
    @State private var notes = ""
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var notesFocused: Bool

    init(replay: PreparedReplay, output: @escaping () -> URL, dismiss: @escaping () -> Void) {
        self.replay = replay
        self.output = output
        self.dismiss = dismiss
        _player = State(initialValue: AVPlayer(playerItem: AVPlayerItem(asset: replay.video)))
        _end = State(initialValue: replay.duration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PlayerSurface(player: player).frame(height: 250)
            trimSlider("Start", value: $start, range: 0...max(end - minimum, 0))
            trimSlider("End", value: $end, range: min(start + minimum, replay.duration)...replay.duration)
            Text("Notes").font(.headline)
            TextEditor(text: $notes)
                .focused($notesFocused)
                .accessibilityLabel("Replay notes")
                .border(.quaternary)
                .frame(minHeight: 50)
            if let failure {
                Text(failure).foregroundStyle(.red).font(.caption)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Discard", action: dismiss)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .frame(width: 520)
        .disabled(saving)
        .onAppear { notesFocused = true }
        .onDisappear { player.pause() }
    }

    private var minimum: Double { min(0.1, replay.duration) }

    private func trimSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 35, alignment: .leading)
            Slider(value: value, in: range).accessibilityLabel(title)
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(1))) + "s")
                .monospacedDigit().frame(width: 52, alignment: .trailing)
        }
        .onChange(of: value.wrappedValue) { _, position in
            player.pause()
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    private func save() {
        saving = true
        failure = nil
        player.pause()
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
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}
