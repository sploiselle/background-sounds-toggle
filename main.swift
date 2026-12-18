// Background Sounds Toggle — a one-click menu bar switch for macOS Background Sounds
// (System Settings › Accessibility › Audio › Background Sounds).
//
// Click the icon: turn Background Sounds on/off.
// Right-click (or Control/Option-click), or press it with VoiceOver/keyboard: options menu
// (on/off, sound, volume, Open at Login, quit).
//
// It drives the same settings object Control Center's Hearing module uses
// (HUComfortSoundsSettings in the private HearingUtilities framework), so the
// system's audio daemon picks up changes immediately. Every call into that private
// API is checked first, so a renamed method on another macOS version turns a feature
// off (or shows the warning icon) instead of crashing.

import AppKit
import ServiceManagement

// MARK: - Defensive access to private API

private extension NSObject {
    func has(_ selector: String) -> Bool { responds(to: NSSelectorFromString(selector)) }

    /// KVC read that returns nil instead of raising when the getter doesn't exist.
    func safeValue(_ key: String) -> Any? { has(key) ? value(forKey: key) : nil }

    /// KVC write that does nothing when the setter doesn't exist. Never pass nil for a scalar key.
    @discardableResult
    func safeSet(_ value: Any, _ key: String) -> Bool {
        guard has("set\(key.prefix(1).uppercased())\(key.dropFirst()):") else { return false }
        setValue(value, forKey: key)
        return true
    }
}

/// Returns a class method's implementation only if its Objective-C signature is what we expect:
/// returns an object, and each argument's type encoding is one of the allowed ones.
private func checkedClassMethod<T>(_ cls: AnyClass?, _ name: String, args: [Set<String>], as: T.Type) -> T? {
    guard let cls, let method = class_getClassMethod(cls, NSSelectorFromString(name)),
          method_getNumberOfArguments(method) == UInt32(2 + args.count) else { return nil }
    let ret = method_copyReturnType(method)
    defer { free(ret) }
    guard String(cString: ret) == "@" else { return nil }
    for (i, allowed) in args.enumerated() {
        guard let enc = method_copyArgumentType(method, UInt32(2 + i)) else { return nil }
        defer { free(enc) }
        guard allowed.contains(String(cString: enc)) else { return nil }
    }
    return unsafeBitCast(method_getImplementation(method), to: T.self)
}

private let objectArg: Set<String> = ["@"]
private let int64Arg: Set<String> = ["q", "Q"]

// MARK: - Background Sounds settings bridge

@MainActor
final class BackgroundSounds {
    /// A sound downloaded through System Settings: a folder of long tracks that the system shuffles.
    struct Sound {
        let group: Int
        let assetName: String   // e.g. "Rain", as the system stores it
        let title: String       // localized, for the menu
        let folder: URL
    }

    private typealias SoundWithPathFn = @convention(c) (AnyClass, Selector, NSString, NSURL, Int) -> AnyObject?
    private typealias DefaultSoundFn = @convention(c) (AnyClass, Selector, Int) -> AnyObject?

    private let settings: NSObject?
    private let soundClass: AnyClass?
    private let soundWithPath: SoundWithPathFn?
    private let defaultSound: DefaultSoundFn?

    init() {
        _ = dlopen("/System/Library/PrivateFrameworks/HearingUtilities.framework/HearingUtilities", RTLD_NOW)
        let sharedSel = NSSelectorFromString("sharedInstance")
        if let cls = NSClassFromString("HUComfortSoundsSettings") as? NSObject.Type,
           cls.responds(to: sharedSel),
           let s = cls.perform(sharedSel)?.takeUnretainedValue() as? NSObject,
           s.has("comfortSoundsEnabled"), s.has("setComfortSoundsEnabled:") {
            settings = s
        } else {
            settings = nil
        }
        soundClass = NSClassFromString("HUComfortSound")
        soundWithPath = checkedClassMethod(soundClass, "soundWithName:path:andGroup:",
                                           args: [objectArg, objectArg, int64Arg], as: SoundWithPathFn.self)
        defaultSound = checkedClassMethod(soundClass, "defaultComfortSoundForGroup:",
                                          args: [int64Arg], as: DefaultSoundFn.self)
    }

    /// False when the private API is missing, or macOS itself reports Background Sounds as unavailable.
    var isAvailable: Bool {
        guard let settings else { return false }
        return (settings.safeValue("comfortSoundsAvailable") as? NSNumber)?.boolValue ?? true
    }

    var isEnabled: Bool {
        get { (settings?.safeValue("comfortSoundsEnabled") as? NSNumber)?.boolValue ?? false }
        set { settings?.safeSet(newValue, "comfortSoundsEnabled") }
    }

    var canSetVolume: Bool { settings?.has("relativeVolume") == true && settings?.has("setRelativeVolume:") == true }

    /// 0.0 – 1.0, the "Volume" slider in Settings.
    var volume: Double {
        get { (settings?.safeValue("relativeVolume") as? NSNumber)?.doubleValue ?? 0.5 }
        set { settings?.safeSet(newValue, "relativeVolume") }
    }

    var canPickSounds: Bool {
        soundWithPath != nil && settings?.has("selectedComfortSound") == true && settings?.has("setSelectedComfortSound:") == true
    }

    private var selectedSound: NSObject? { settings?.safeValue("selectedComfortSound") as? NSObject }

    var selectedGroup: Int? { (selectedSound?.safeValue("soundGroup") as? NSNumber)?.intValue }

    /// True when the selection is one of the 10–20 s preview clips macOS ships inside the framework
    /// (version 1.0 of this app selected those by mistake). They loop audibly.
    private var selectedIsPreviewClip: Bool {
        let path = selectedSound?.safeValue("path")
        let str = (path as? URL)?.path ?? (path as? String) ?? ""
        return str.contains("HearingUtilities.framework")
    }

    /// Sounds downloaded through System Settings, newest copy of each. Each is around 30 minutes of
    /// audio split across many tracks. Sounds that aren't downloaded are left out on purpose: the only
    /// local copy of those is the short preview clip.
    func downloadedSounds() -> [Sound] {
        let root = URL(fileURLWithPath: "/System/Library/AssetsV2/com_apple_MobileAsset_ComfortSoundsAssets", isDirectory: true)
        let fm = FileManager.default
        guard let assets = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return []
        }
        var newest: [Int: (sound: Sound, date: Date)] = [:]
        for asset in assets where asset.pathExtension == "asset" {
            guard let info = NSDictionary(contentsOf: asset.appendingPathComponent("Info.plist")),
                  let props = info["MobileAssetProperties"] as? [String: Any],
                  let group = (props["SoundGroup"] as? NSNumber)?.intValue,
                  let assetName = props["SoundName"] as? String else { continue }
            let folder = asset.appendingPathComponent("AssetData", isDirectory: true)
            let tracks = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            guard tracks.contains(where: { $0.hasSuffix(".m4a") || $0.hasSuffix(".caf") }) else { continue }
            let date = (try? asset.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if let existing = newest[group], existing.date >= date { continue }
            let sound = Sound(group: group, assetName: assetName, title: localizedTitle(group: group) ?? assetName, folder: folder)
            newest[group] = (sound, date)
        }
        return newest.values.map(\.sound).sorted { $0.group < $1.group }
    }

    private func localizedTitle(group: Int) -> String? {
        guard let defaultSound, let cls = soundClass,
              let s = defaultSound(cls, NSSelectorFromString("defaultComfortSoundForGroup:"), group) as? NSObject else { return nil }
        return (s.safeValue("localizedName") ?? s.safeValue("name")) as? String
    }

    func select(_ sound: Sound) {
        guard canPickSounds, let cls = soundClass, let soundWithPath else { return }
        // Keep a selection System Settings made for this sound; replace it only if it's the preview clip.
        if sound.group == selectedGroup, !selectedIsPreviewClip { return }
        guard let s = soundWithPath(cls, NSSelectorFromString("soundWithName:path:andGroup:"),
                                    sound.assetName as NSString, sound.folder as NSURL, sound.group) as? NSObject else { return }
        settings?.safeSet(s, "selectedComfortSound")
    }
}

// MARK: - Menu bar item

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let sounds = BackgroundSounds()
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var shownState: Bool?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        guard sounds.isAvailable else {
            statusItem.button?.image = symbol("exclamationmark.triangle", fallback: nil, label: "Background Sounds unavailable")
            statusItem.button?.toolTip = "Background Sounds isn't available on this Mac or macOS version."
            return
        }

        refreshIcon()
        // Keep the icon in sync when Background Sounds is changed elsewhere
        // (Control Center, System Settings, the sleep timer, locking the screen…).
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { [weak self] in self?.refreshIcon() }
        }
        timer?.tolerance = 1
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        // VoiceOver and keyboard activation arrive without a mouse event: give them the full menu
        // (its first item toggles), since they have no right-click to reach the options.
        let isMouseClick = event?.type == .leftMouseUp || event?.type == .rightMouseUp
        let wantsMenu = !isMouseClick
            || event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
            || event?.modifierFlags.contains(.option) == true
        if wantsMenu || !sounds.isAvailable {
            showMenu()
        } else {
            toggle()
        }
    }

    @objc private func toggle() {
        sounds.isEnabled.toggle()
        refreshIcon(force: true)
    }

    private func refreshIcon(force: Bool = false) {
        let on = sounds.isEnabled
        guard force || on != shownState, let button = statusItem.button else { return }
        shownState = on
        button.image = on
            ? symbol("water.waves", fallback: "waveform", label: "Background Sounds on")
            : symbol("water.waves.slash", fallback: "waveform.slash", label: "Background Sounds off")
        button.appearsDisabled = !on
        button.toolTip = "Background Sounds: \(on ? "On" : "Off")\nClick to turn \(on ? "off" : "on") · Right-click for options"
    }

    private func symbol(_ name: String, fallback: String?, label: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: label)
            ?? fallback.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: label) }
        img?.isTemplate = true
        return img
    }

    // MARK: Options menu

    private func showMenu() {
        statusItem.menu = buildMenu()
        statusItem.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        statusItem.menu = nil  // so the next click toggles instead of opening the menu
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        if sounds.isAvailable {
            let toggleItem = NSMenuItem(title: "Background Sounds", action: #selector(toggle), keyEquivalent: "")
            toggleItem.state = sounds.isEnabled ? .on : .off
            toggleItem.target = self
            menu.addItem(toggleItem)
            menu.addItem(.separator())

            if sounds.canPickSounds {
                let soundItem = NSMenuItem(title: "Sound", action: nil, keyEquivalent: "")
                soundItem.submenu = soundMenu()
                menu.addItem(soundItem)
            }
            if sounds.canSetVolume {
                let volumeLabel = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
                volumeLabel.isEnabled = false
                menu.addItem(volumeLabel)
                menu.addItem(volumeSliderItem())
            }
            if sounds.canPickSounds || sounds.canSetVolume { menu.addItem(.separator()) }
        } else {
            let info = NSMenuItem(title: "Background Sounds isn't available on this Mac", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
            menu.addItem(.separator())
        }

        menu.addItem(openAtLoginItem())

        let settingsItem = NSMenuItem(title: "Accessibility Settings…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    private func soundMenu() -> NSMenu {
        let menu = NSMenu()
        let available = sounds.downloadedSounds()
        let current = sounds.selectedGroup
        for s in available {
            let it = NSMenuItem(title: s.title, action: #selector(chooseSound(_:)), keyEquivalent: "")
            it.representedObject = s
            it.target = self
            it.state = s.group == current ? .on : .off
            menu.addItem(it)
        }
        if available.isEmpty {
            let none = NSMenuItem(title: "No sounds downloaded yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        menu.addItem(.separator())
        let more = NSMenuItem(title: "Download More Sounds in Settings…", action: #selector(openSettings), keyEquivalent: "")
        more.target = self
        menu.addItem(more)
        return menu
    }

    private func volumeSliderItem() -> NSMenuItem {
        let slider = NSSlider(value: sounds.volume, minValue: 0, maxValue: 1,
                              target: self, action: #selector(volumeChanged(_:)))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.frame = NSRect(x: 20, y: 4, width: 190, height: 20)
        slider.setAccessibilityLabel("Background Sounds volume")
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 28))
        container.addSubview(slider)
        let item = NSMenuItem()
        item.view = container
        return item
    }

    private func openAtLoginItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Open at Login", action: #selector(toggleOpenAtLogin(_:)), keyEquivalent: "")
        item.target = self
        switch SMAppService.mainApp.status {
        case .enabled:
            item.state = .on
        case .requiresApproval:
            // Registered, but switched off in System Settings › General › Login Items.
            item.title = "Open at Login (Allow in Settings…)"
            item.state = .mixed
        default:
            item.state = .off
        }
        return item
    }

    @objc private func chooseSound(_ sender: NSMenuItem) {
        guard let sound = sender.representedObject as? BackgroundSounds.Sound else { return }
        sounds.select(sound)
        if !sounds.isEnabled { sounds.isEnabled = true }  // picking a sound means you want to hear it
        refreshIcon(force: true)
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        sounds.volume = sender.doubleValue
    }

    @objc private func toggleOpenAtLogin(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch {
            activateApp()
            let alert = NSAlert(error: error)
            alert.messageText = "Couldn't change Open at Login"
            alert.runModal()
        }
    }

    @objc private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Menu bar apps aren't active, so bring this one forward before showing an alert.
    private func activateApp() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - Entry point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
