// Background Sounds Toggle — a one-click menu bar switch for macOS Background Sounds
// (System Settings › Accessibility › Audio › Background Sounds).
//
// Left-click the icon: turn Background Sounds on/off.
// Right-click (or Control/Option-click): choose a sound, set the volume, open at login, quit.
//
// It drives the same settings object Control Center's Hearing module uses
// (HUComfortSoundsSettings in the private HearingUtilities framework), so the
// system's audio daemon picks up changes immediately.

import AppKit
import ServiceManagement

// MARK: - Background Sounds settings bridge

@MainActor
final class BackgroundSounds {
    struct Sound { let group: Int; let name: String }

    private let settings: NSObject?
    private let soundClass: AnyClass?

    init() {
        _ = dlopen("/System/Library/PrivateFrameworks/HearingUtilities.framework/HearingUtilities", RTLD_NOW)
        let sharedSel = NSSelectorFromString("sharedInstance")
        if let cls = NSClassFromString("HUComfortSoundsSettings") as? NSObject.Type,
           cls.responds(to: sharedSel),
           let s = cls.perform(sharedSel)?.takeUnretainedValue() as? NSObject,
           s.responds(to: NSSelectorFromString("setComfortSoundsEnabled:")) {
            settings = s
        } else {
            settings = nil
        }
        soundClass = NSClassFromString("HUComfortSound")
    }

    var isAvailable: Bool { settings != nil }

    var isEnabled: Bool {
        get { (settings?.value(forKey: "comfortSoundsEnabled") as? Bool) ?? false }
        set { settings?.setValue(newValue, forKey: "comfortSoundsEnabled") }
    }

    /// 0.0 – 1.0, the "Volume" slider in Settings.
    var volume: Double {
        get { (settings?.value(forKey: "relativeVolume") as? Double) ?? 0.5 }
        set { settings?.setValue(newValue, forKey: "relativeVolume") }
    }

    var selectedGroup: Int? {
        (settings?.value(forKey: "selectedComfortSound") as? NSObject)?.value(forKey: "soundGroup") as? Int
    }

    private func defaultSound(group: Int) -> NSObject? {
        let sel = NSSelectorFromString("defaultComfortSoundForGroup:")
        guard let cls = soundClass, let method = class_getClassMethod(cls, sel) else { return nil }
        typealias Fn = @convention(c) (AnyClass, Selector, Int) -> AnyObject?
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        return fn(cls, sel, group) as? NSObject
    }

    lazy var sounds: [Sound] = {
        (0..<64).compactMap { g in
            guard let s = defaultSound(group: g),
                  let name = (s.value(forKey: "localizedName") ?? s.value(forKey: "name")) as? String
            else { return nil }
            return Sound(group: g, name: name)
        }
    }()

    func select(group: Int) {
        guard group != selectedGroup, let s = defaultSound(group: group) else { return }
        settings?.setValue(s, forKey: "selectedComfortSound")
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
            statusItem.button?.image = symbol("exclamationmark.triangle", fallback: nil, label: "Unavailable")
            statusItem.button?.toolTip = "Background Sounds isn't available on this version of macOS."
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
        let wantsMenu = event?.type == .rightMouseUp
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
        statusItem.menu = nil  // so the next left-click toggles instead of opening the menu
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        if sounds.isAvailable {
            let on = sounds.isEnabled
            let toggleItem = NSMenuItem(title: "Background Sounds", action: #selector(toggle), keyEquivalent: "")
            toggleItem.state = on ? .on : .off
            toggleItem.target = self
            menu.addItem(toggleItem)
            menu.addItem(.separator())

            let soundMenu = NSMenu()
            let current = sounds.selectedGroup
            for s in sounds.sounds {
                let it = NSMenuItem(title: s.name, action: #selector(chooseSound(_:)), keyEquivalent: "")
                it.tag = s.group
                it.target = self
                it.state = s.group == current ? .on : .off
                soundMenu.addItem(it)
            }
            let soundItem = NSMenuItem(title: "Sound", action: nil, keyEquivalent: "")
            soundItem.submenu = soundMenu
            menu.addItem(soundItem)

            let volumeLabel = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
            volumeLabel.isEnabled = false
            menu.addItem(volumeLabel)
            menu.addItem(volumeSliderItem())
            menu.addItem(.separator())
        }

        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleOpenAtLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let settingsItem = NSMenuItem(title: "Accessibility Settings…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    private func volumeSliderItem() -> NSMenuItem {
        let slider = NSSlider(value: sounds.volume, minValue: 0, maxValue: 1,
                              target: self, action: #selector(volumeChanged(_:)))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.frame = NSRect(x: 20, y: 4, width: 190, height: 20)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: 28))
        container.addSubview(slider)
        let item = NSMenuItem()
        item.view = container
        return item
    }

    @objc private func chooseSound(_ sender: NSMenuItem) {
        sounds.select(group: sender.tag)
        if !sounds.isEnabled { sounds.isEnabled = true }  // picking a sound means you want to hear it
        refreshIcon(force: true)
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        sounds.volume = sender.doubleValue
    }

    @objc private func toggleOpenAtLogin(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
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
}

// MARK: - Entry point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
