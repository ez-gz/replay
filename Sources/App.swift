import AppKit
import Combine
import SwiftUI

@main
enum MenuBarApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let controller = AppController()
        app.delegate = controller
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(controller) { app.run() }
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let preferences = Preferences()
    private var statusItem: NSStatusItem!
    private var stateItem: NSMenuItem!
    private var toggleItem: NSMenuItem!
    private var saveItem: NSMenuItem!
    private var capture: ScreenCapture?
    private var configurationChange: AnyCancellable?
    private var appActivation: AnyCancellable?
    private var lastSourceApp: String?
    private var hotkey: GlobalHotkey?
    private var settings: NSWindow?
    private var panel: ReplayPanel?
    private var transitioning = false
    private var wantsCapture = true
    private var preparing = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["REPLAY_PIPELINE_TESTS"] == nil else { return }
        CacheDirectory.clearStaleRuns()
        makeMenu()
        rememberSourceApp(NSWorkspace.shared.frontmostApplication)
        appActivation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] notice in
                self?.rememberSourceApp(notice.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            }
        do {
            let hotkey = try GlobalHotkey { [weak self] in
                MainActor.assumeIsolated { self?.saveReplay() }
            }
            self.hotkey = hotkey
            try hotkey.register(preferences.shortcut)
        } catch {
            showMessage(error.localizedDescription)
        }

        configurationChange = Publishers.Merge4(preferences.$resolution.dropFirst().map { _ in () },
            preferences.$fps.dropFirst().map { _ in () }, preferences.$minutes.dropFirst().map { _ in () },
            preferences.$displayID.dropFirst().map { _ in () })
            .debounce(for: .milliseconds(350), scheduler: RunLoop.main)
            .sink { [weak self] in self?.restartCapture() }
        restartCapture()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openSettings() }
        return true
    }

    private func makeMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.autoenablesItems = false
        stateItem = NSMenuItem(title: "Starting…", action: nil, keyEquivalent: "")
        stateItem.isEnabled = false
        menu.addItem(stateItem)
        saveItem = makeItem("Save Replay…", #selector(saveReplay))
        menu.addItem(saveItem)
        toggleItem = makeItem("Pause Recording", #selector(toggleCapture))
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        menu.addItem(makeItem("Settings…", #selector(openSettings), key: ","))
        menu.addItem(makeItem("Quit \(AppIdentity.name)", #selector(quit), key: "q"))
        statusItem.menu = menu
        setStatus("Starting…", recording: false)
    }

    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func setStatus(_ status: String, recording: Bool) {
        stateItem.title = status
        saveItem.title = "Save Replay…  \(preferences.shortcut.label)"
        saveItem.isEnabled = recording && !preparing
        toggleItem.title = recording ? "Pause Recording" : "Start Recording"
        toggleItem.isEnabled = !transitioning
        statusItem.button?.image = NSImage(systemSymbolName: recording ? "record.circle.fill" : "record.circle",
                                            accessibilityDescription: AppIdentity.name)
        statusItem.button?.toolTip = "\(AppIdentity.name): \(status)"
    }

    @objc private func toggleCapture() {
        guard !transitioning else { return }
        if capture != nil {
            wantsCapture = false
            restartCapture()
        } else {
            wantsCapture = true
            if !CGPreflightScreenCaptureAccess(), !CGRequestScreenCaptureAccess() {
                setStatus("Screen Recording permission needed", recording: false)
                showPermissionHelp()
            } else {
                restartCapture()
            }
        }
    }

    private func restartCapture() {
        guard !transitioning else { return }
        transitioning = true
        setStatus(wantsCapture ? "Starting…" : "Pausing…", recording: false)
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) }) ?? NSScreen.main
        let id = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let configuration = ScreenCapture.Configuration(resolution: preferences.resolution, fps: preferences.fps,
            minutes: preferences.minutes, displayID: preferences.displayID, fallbackDisplay: id ?? CGMainDisplayID(),
            names: Dictionary(DisplayChoice.connected.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }))

        Task {
            if let capture { await capture.stop() }
            capture = nil
            guard wantsCapture else {
                transitioning = false
                setStatus("Paused and buffer cleared", recording: false)
                return
            }
            let recorder = ScreenCapture()
            do {
                try await recorder.start(configuration) { [weak self, weak recorder] error in
                    DispatchQueue.main.async {
                        guard let self, let recorder, self.capture === recorder else { return }
                        self.capture = nil
                        self.setStatus("Recording stopped: \(error.localizedDescription)", recording: false)
                        Task { await recorder.stop() }
                    }
                }
                capture = recorder
                transitioning = false
                setStatus("Recording \(recorder.displayName)", recording: true)
            } catch {
                await recorder.stop()
                transitioning = false
                setStatus(CGPreflightScreenCaptureAccess() ? error.localizedDescription : "Screen Recording permission needed",
                          recording: false)
            }
            if configuration.resolution != preferences.resolution || configuration.fps != preferences.fps
                || configuration.minutes != preferences.minutes || configuration.displayID != preferences.displayID {
                restartCapture()
            }
        }
    }

    @objc private func saveReplay() {
        if let panel {
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
            return
        }
        guard !preparing else { return }
        guard let capture, !transitioning else {
            showMessage("Start screen recording from the menu bar before saving a replay.")
            return
        }

        preparing = true
        setStatus("Preparing replay…", recording: true)
        rememberSourceApp(NSWorkspace.shared.frontmostApplication)
        capture.freeze(sourceApp: lastSourceApp) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                do {
                    let replay = try await PreparedReplay.prepare(result.get())
                    let panel = ReplayPanel(replay: replay, output: { [preferences = self.preferences] in preferences.output }) { [weak self] in
                        self?.panel?.close()
                        self?.panel = nil
                    }
                    self.panel = panel
                    NSApp.activate()
                    panel.makeKeyAndOrderFront(nil)
                } catch {
                    self.showMessage(error.localizedDescription)
                }
                self.preparing = false
                if let capture = self.capture, !self.transitioning {
                    self.setStatus("Recording \(capture.displayName)", recording: true)
                }
            }
        }
    }

    private func rememberSourceApp(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        lastSourceApp = app.localizedName
    }

    @objc private func openSettings() {
        if settings == nil {
            let view = SettingsView(preferences: preferences) { [weak self] shortcut in
                guard let self, let hotkey = self.hotkey else { throw ReplayFailure("The shortcut handler is unavailable.") }
                try hotkey.register(shortcut)
                self.preferences.shortcut = shortcut
                self.saveItem.title = "Save Replay…  \(shortcut.label)"
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "\(AppIdentity.name) Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settings = window
        }
        NSApp.activate()
        settings?.makeKeyAndOrderFront(nil)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func showPermissionHelp() {
        let alert = NSAlert()
        alert.messageText = "Allow Screen Recording"
        alert.informativeText = "Enable \(AppIdentity.name) under Privacy & Security → Screen & System Audio Recording, then reopen the app if macOS asks. \(AppIdentity.name) records video only."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showMessage(_ message: String) {
        let alert = NSAlert()
        alert.messageText = AppIdentity.name
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }
}
