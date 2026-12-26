import AppKit
import Carbon.HIToolbox
import SwiftUI

enum AppIdentity {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        ?? ProcessInfo.processInfo.processName
    static let identifier = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
}

enum Resolution: String, CaseIterable, Identifiable {
    case hd = "720p", fullHD = "1080p", ultraHD = "4K"

    var id: Self { self }
    var height: Int {
        switch self {
        case .hd: return 720
        case .fullHD: return 1080
        case .ultraHD: return 2160
        }
    }

    func dimensions(width: Int, height sourceHeight: Int) -> (Int, Int) {
        let scale = min(1, Double(height * 16 / 9) / Double(width), Double(height) / Double(sourceHeight))
        return (max(2, Int(Double(width) * scale) & ~1), max(2, Int(Double(sourceHeight) * scale) & ~1))
    }

    var bitrate: Int {
        switch self {
        case .hd: return 4_000_000
        case .fullHD: return 8_000_000
        case .ultraHD: return 24_000_000
        }
    }
}

struct Shortcut: Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    static let standard = Self(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey | cmdKey))
    static let keyNames: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z", kVK_ANSI_0: "0", kVK_ANSI_1: "1",
        kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4", kVK_ANSI_5: "5",
        kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5",
        kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12"
    ]

    var label: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .compactMap { modifiers & UInt32($0.0) != 0 ? $0.1 : nil }.joined()
            + (Self.keyNames[Int(keyCode)] ?? "?")
    }

    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    init?(event: NSEvent) {
        guard Self.keyNames[Int(event.keyCode)] != nil else { return nil }
        var mask: Int = 0
        if event.modifierFlags.contains(.control) { mask |= controlKey }
        if event.modifierFlags.contains(.option) { mask |= optionKey }
        if event.modifierFlags.contains(.shift) { mask |= shiftKey }
        if event.modifierFlags.contains(.command) { mask |= cmdKey }
        guard mask & (controlKey | optionKey | cmdKey) != 0 else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: UInt32(mask))
    }
}

final class Preferences: ObservableObject {
    @Published var resolution = Resolution.fullHD { didSet { defaults.set(resolution.rawValue, forKey: "resolution") } }
    @Published var fps = 30 { didSet { defaults.set(fps, forKey: "fps") } }
    @Published var minutes = 2 { didSet { defaults.set(minutes, forKey: "minutes") } }
    @Published var displayID: UInt32 = 0 { didSet { defaults.set(Int(displayID), forKey: "displayID") } }
    @Published var output = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Replays", isDirectory: true) {
        didSet { defaults.set(output.path, forKey: "output") }
    }
    @Published var shortcut = Shortcut.standard {
        didSet {
            defaults.set(Int(shortcut.keyCode), forKey: "hotkeyCode")
            defaults.set(Int(shortcut.modifiers), forKey: "hotkeyModifiers")
        }
    }

    private let defaults = UserDefaults.standard

    init() {
        resolution = defaults.string(forKey: "resolution").flatMap(Resolution.init(rawValue:)) ?? .fullHD
        let storedFPS = defaults.integer(forKey: "fps")
        if [15, 24, 30, 60].contains(storedFPS) { fps = storedFPS }
        let storedMinutes = defaults.integer(forKey: "minutes")
        if (1...10).contains(storedMinutes) { minutes = storedMinutes }
        displayID = UInt32(clamping: defaults.integer(forKey: "displayID"))
        if let path = defaults.string(forKey: "output") { output = URL(fileURLWithPath: path, isDirectory: true) }
        if let code = defaults.object(forKey: "hotkeyCode") as? Int,
           Shortcut.keyNames[code] != nil, let modifiers = defaults.object(forKey: "hotkeyModifiers") as? Int {
            shortcut = Shortcut(keyCode: UInt32(clamping: code), modifiers: UInt32(clamping: modifiers))
        }
    }
}

struct DisplayChoice: Identifiable {
    let id: UInt32
    let name: String

    static var connected: [Self] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return Self(id: id.uint32Value, name: screen.localizedName)
        }
    }
}
