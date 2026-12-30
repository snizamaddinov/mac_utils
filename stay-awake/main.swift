import AppKit
import IOKit.pwr_mgt
import ServiceManagement

private enum Settings {
    static let enabledKey = "enabled"
    static let dimMinutesKey = "dimMinutes"
    static let lockWhenIdleKey = "lockWhenIdle"
    static let dimMinutesChoices: [Double] = [1, 2, 3, 5, 10, 15, 30]
    static let defaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "com.stayawake.settings")!
        defaults.register(defaults: [enabledKey: false, dimMinutesKey: 3, lockWhenIdleKey: false])
        return defaults
    }()

    static var enabled: Bool {
        get { defaults.bool(forKey: enabledKey) }
        set { defaults.set(newValue, forKey: enabledKey) }
    }

    static var dimMinutes: Double {
        get { defaults.double(forKey: dimMinutesKey) }
        set { defaults.set(newValue, forKey: dimMinutesKey) }
    }

    static var lockWhenIdle: Bool {
        get { defaults.bool(forKey: lockWhenIdleKey) }
        set { defaults.set(newValue, forKey: lockWhenIdleKey) }
    }
}

private enum PowerAssertions {
    static let name = "StayAwake is keeping this Mac awake"

    static var stayAwakeIsActive: Bool {
        displayAssertionNames.contains(name)
    }

    static var otherAppKeepsDisplayOn: Bool {
        displayAssertionNames.contains { $0 != name }
    }

    private static var displayAssertionNames: [String] {
        var assertionsByProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertionsByProcess) == kIOReturnSuccess,
              let processes = assertionsByProcess?.takeRetainedValue() as? [Int: [[String: Any]]]
        else { return [] }

        return processes.values.joined()
            .filter { assertion in
                let type = assertion["AssertionTrueType"] ?? assertion[kIOPMAssertionTypeKey]
                let level = assertion[kIOPMAssertionLevelKey] as? Int
                return type as? String == kIOPMAssertPreventUserIdleDisplaySleep && level != Int(kIOPMAssertionLevelOff)
            }
            .map { $0[kIOPMAssertionNameKey] as? String ?? "" }
    }
}

private enum ScreenLock {
    private typealias LockScreen = @convention(c) () -> Int32

    // macOS has no public call for locking the screen, so the symbol is looked up at runtime and may be missing.
    private static let lockScreen: LockScreen? = {
        let framework = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY)
        return dlsym(framework, "SACLockScreenImmediate").map { unsafeBitCast($0, to: LockScreen.self) }
    }()

    static var isAvailable: Bool { lockScreen != nil }

    static func lock() {
        guard !isLocked else { return }
        _ = lockScreen?()
    }

    private static var isLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

private final class DisplayDimmer {
    private typealias GetBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let getBrightness: GetBrightness?
    private let setBrightness: SetBrightness?
    private var originalBrightness: [CGDirectDisplayID: Float] = [:]

    var isDimmed: Bool { !originalBrightness.isEmpty }

    init() {
        // macOS has no public brightness API, so the symbols are looked up at runtime and may be missing.
        let framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        getBrightness = dlsym(framework, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightness.self) }
        setBrightness = dlsym(framework, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightness.self) }
    }

    func dim() {
        guard let getBrightness, let setBrightness else { return }
        for display in onlineDisplays {
            var brightness: Float = 0
            guard getBrightness(display, &brightness) == 0, brightness > 0, setBrightness(display, 0) == 0 else { continue }
            originalBrightness[display] = originalBrightness[display] ?? brightness
        }
    }

    func restore() {
        guard isDimmed, let setBrightness else { return }
        let displays = onlineDisplays
        originalBrightness = originalBrightness.filter { display, brightness in
            displays.contains(display) && setBrightness(display, brightness) != 0
        }
    }

    private var onlineDisplays: [CGDirectDisplayID] {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return [] }
        return Array(displays.prefix(Int(count)))
    }
}

private final class AwakeSession {
    private let inputPollInterval: TimeInterval = 0.5
    private let dimRetryInterval: TimeInterval = 30
    private let dimmer = DisplayDimmer()
    private var activity: NSObjectProtocol?
    private var timer: Timer?

    private var dimDelay: TimeInterval { max(Settings.dimMinutes * 60, 1) }

    private var idleTime: TimeInterval {
        let anyInput = CGEventType(rawValue: ~0)!
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
    }

    func start() {
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleDisplaySleepDisabled],
                reason: PowerAssertions.name
            )
        }
        evaluate()
    }

    func stop() {
        timer?.invalidate()
        dimmer.restore()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil
    }

    func userDidReturn() {
        guard activity != nil else { return }
        dimmer.restore()
        scheduleEvaluation(after: dimDelay)
    }

    private func evaluate() {
        let timeUntilDim = dimDelay - idleTime
        if timeUntilDim > 0 {
            dimmer.restore()
            scheduleEvaluation(after: dimmer.isDimmed ? inputPollInterval : timeUntilDim)
            return
        }
        if dimmer.isDimmed {
            dimmer.dim()
        } else if !PowerAssertions.otherAppKeepsDisplayOn {
            if Settings.lockWhenIdle {
                ScreenLock.lock()
            }
            dimmer.dim()
        }
        scheduleEvaluation(after: dimmer.isDimmed ? inputPollInterval : dimRetryInterval)
    }

    private func scheduleEvaluation(after delay: TimeInterval) {
        timer?.invalidate()
        let nextTimer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in self?.evaluate() }
        nextTimer.tolerance = delay * 0.1
        RunLoop.main.add(nextTimer, forMode: .common)
        timer = nextTimer
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let session = AwakeSession()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        for key in [Settings.enabledKey, Settings.dimMinutesKey] {
            Settings.defaults.addObserver(self, forKeyPath: key, options: [], context: nil)
        }
        for wakeNotification in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(userDidReturn), name: wakeNotification, object: nil
            )
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(userDidReturn), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil
        )
        applySettings()
    }

    func applicationWillTerminate(_ notification: Notification) {
        session.stop()
    }

    override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        DispatchQueue.main.async { self.applySettings() }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let state = NSMenuItem(title: Settings.enabled ? "StayAwake Is On" : "StayAwake Is Off", action: nil, keyEquivalent: "")
        menu.addItem(state)
        menu.addItem(makeItem(Settings.enabled ? "Disable" : "Enable", #selector(toggleEnabled)))
        menu.addItem(.separator())

        let dimMenu = NSMenu()
        for minutes in Settings.dimMinutesChoices {
            let item = makeItem(minutes == 1 ? "1 minute" : "\(Int(minutes)) minutes", #selector(selectDimMinutes(_:)))
            item.representedObject = minutes
            item.state = minutes == Settings.dimMinutes ? .on : .off
            dimMenu.addItem(item)
        }
        let dimItem = NSMenuItem(title: "Dim Screen After", action: nil, keyEquivalent: "")
        dimItem.submenu = dimMenu
        menu.addItem(dimItem)

        let lockItem = makeItem("Lock When Idle", #selector(toggleLockWhenIdle))
        lockItem.state = Settings.lockWhenIdle ? .on : .off
        if !ScreenLock.isAvailable {
            lockItem.action = nil
        }
        menu.addItem(lockItem)

        let loginItem = makeItem("Start at Login", #selector(toggleStartAtLogin))
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit StayAwake", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func applySettings() {
        let enabled = Settings.enabled
        statusItem.button?.image = NSImage(
            systemSymbolName: enabled ? "cup.and.saucer.fill" : "cup.and.saucer",
            accessibilityDescription: enabled ? "StayAwake is on" : "StayAwake is off"
        )
        if enabled {
            session.start()
        } else {
            session.stop()
        }
    }

    @objc private func userDidReturn() {
        session.userDidReturn()
    }

    @objc private func toggleEnabled() {
        Settings.enabled.toggle()
    }

    @objc private func selectDimMinutes(_ sender: NSMenuItem) {
        guard let minutes = sender.representedObject as? Double else { return }
        Settings.dimMinutes = minutes
    }

    @objc private func toggleLockWhenIdle() {
        Settings.lockWhenIdle.toggle()
    }

    @objc private func toggleStartAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
    }
}

private enum CommandLineTool {
    static let name = "stayawake"
    private static let applicationIdentifier = "com.stayawake.MenuBar"

    static func run(_ arguments: [String]) -> Int32 {
        switch arguments {
        case ["status"]:
            print(PowerAssertions.stayAwakeIsActive ? "enabled" : "disabled")
            return 0
        case ["enable"]:
            Settings.enabled = true
            guard openApplication() else { return fail("could not open StayAwake.app") }
            return confirm(active: true)
        case ["disable"]:
            Settings.enabled = false
            return confirm(active: false)
        default:
            return fail("usage: \(name) status|enable|disable")
        }
    }

    private static func openApplication() -> Bool {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", "-b", applicationIdentifier]
        guard (try? open.run()) != nil else { return false }
        open.waitUntilExit()
        return open.terminationStatus == 0
    }

    private static func confirm(active: Bool) -> Int32 {
        let deadline = Date(timeIntervalSinceNow: 5)
        while PowerAssertions.stayAwakeIsActive != active {
            guard Date() < deadline else { return fail("StayAwake.app did not respond") }
            Thread.sleep(forTimeInterval: 0.05)
        }
        print(active ? "enabled" : "disabled")
        return 0
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("\(name): \(message)\n".utf8))
        return 1
    }
}

if URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == CommandLineTool.name {
    exit(CommandLineTool.run(Array(CommandLine.arguments.dropFirst())))
}

private let application = NSApplication.shared
private let applicationDelegate = AppDelegate()
application.setActivationPolicy(.accessory)
application.delegate = applicationDelegate
application.run()
