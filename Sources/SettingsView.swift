import ServiceManagement
import SwiftUI
import Carbon.HIToolbox

@MainActor
struct SettingsView: View {
    @ObservedObject var preferences: Preferences
    let register: (Shortcut) throws -> Void
    @State private var displays: [DisplayChoice] = []
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var shortcutError: String?
    @State private var recordingShortcut = false

    var body: some View {
        Form {
            Section("Capture") {
                Picker("Display", selection: $preferences.displayID) {
                    Text("Under the cursor when recording starts").tag(UInt32(0))
                    ForEach(displays) { Text($0.name).tag($0.id) }
                    if preferences.displayID != 0, !displays.contains(where: { $0.id == preferences.displayID }) {
                        Text("Selected display disconnected").tag(preferences.displayID)
                    }
                }
                Picker("Resolution", selection: $preferences.resolution) {
                    ForEach(Resolution.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Frame rate", selection: $preferences.fps) {
                    ForEach([15, 24, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Replay length", selection: $preferences.minutes) {
                    ForEach(1...10, id: \.self) { Text("\($0) min").tag($0) }
                }
                Text("Changing capture settings clears the current buffer. No audio is recorded.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Saving") {
                LabeledContent("Replay shortcut") {
                    Text(preferences.shortcut.label).monospaced()
                    Button(recordingShortcut ? "Cancel" : "Change…") {
                        shortcutError = nil
                        recordingShortcut.toggle()
                    }
                }
                if recordingShortcut {
                    Text("Press a chord with Control, Option, or Command and a letter, number, or F-key. Esc cancels.")
                        .font(.caption).foregroundStyle(.secondary)
                    ShortcutCapture { event in
                        if event.keyCode == kVK_Escape {
                            recordingShortcut = false
                        } else if let shortcut = Shortcut(event: event) {
                            do {
                                try register(shortcut)
                                recordingShortcut = false
                                shortcutError = nil
                            } catch { shortcutError = error.localizedDescription }
                        } else {
                            shortcutError = "Choose a chord with Control, Option, or Command."
                        }
                    }
                    .frame(width: 0, height: 0)
                }
                if let shortcutError { Text(shortcutError).font(.caption).foregroundStyle(.red) }
                LabeledContent("Output folder") {
                    Text(preferences.output.path(percentEncoded: false)).lineLimit(1).truncationMode(.middle)
                    Button("Choose…", action: chooseFolder)
                }
            }
            Section("Startup") {
                Toggle("Launch at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { setLaunchAtLogin($0) }
                ))
                if loginStatus == .requiresApproval {
                    Button("Approve in System Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 495, height: 480)
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = DisplayChoice.connected
        }
    }

    private func refresh() {
        loginStatus = SMAppService.mainApp.status
        displays = DisplayChoice.connected
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = preferences.output
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { preferences.output = url }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }
}

private struct ShortcutCapture: NSViewRepresentable {
    let handle: (NSEvent) -> Void

    func makeNSView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.handle = handle
        return view
    }

    func updateNSView(_ view: CaptureView, context: Context) { view.handle = handle }

    final class CaptureView: NSView {
        var handle: ((NSEvent) -> Void)?
        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.makeFirstResponder(self)
        }

        override func keyDown(with event: NSEvent) { handle?(event) }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            handle?(event)
            return true
        }
    }
}
