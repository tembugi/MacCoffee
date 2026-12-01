import SwiftUI
import Combine
import IOKit.pwr_mgt
import IOKit.ps
import ServiceManagement
import CoreWLAN
import Network
import ApplicationServices

@main
enum MacCoffeeMain {
    static func main() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarItem: MenuBarItem?
    private var terminateSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menuBarItem = MenuBarItem(model: AwakeModel.shared)
        StayOnline.shared.start()

        // `kill` skips applicationWillTerminate, so clean up on SIGTERM too.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            AwakeModel.shared.prepareForQuit()
            exit(0)
        }
        source.resume()
        terminateSignal = source
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Never leave the Mac unable to sleep after MacCoffee is gone (logout, restart, quit).
        AwakeModel.shared.prepareForQuit()
    }
}

// MARK: - Menu bar item

/// The menu bar icon and its panel, in plain AppKit.
@MainActor
final class MenuBarItem: NSObject {
    private let model: AwakeModel
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let steam = SteamView(frame: NSRect(origin: .zero, size: CupIcon.size))
    private let panel = MenuPanel()
    private var modelChanges: AnyCancellable?

    init(model: AwakeModel) {
        self.model = model
        super.init()
        if let button = item.button {
            if #available(macOS 27, *) {
                // The menu bar opens and closes the panel itself, highlights the icon while it's
                // open and lets it take part in menu bar keyboard navigation, like a menu.
                item.expandedInterfaceDelegate = self
            } else {
                button.target = self
                button.action = #selector(togglePanel)
                button.sendAction(on: [.leftMouseDown, .rightMouseDown]) // on press, like a menu
            }
            button.toolTip = "MacCoffee"
            // The steam sits exactly over the button's image, so it lines up with the cup.
            steam.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(steam)
            NSLayoutConstraint.activate([
                steam.centerXAnchor.constraint(equalTo: button.centerXAnchor),
                steam.centerYAnchor.constraint(equalTo: button.centerYAnchor),
                steam.widthAnchor.constraint(equalToConstant: CupIcon.size.width),
                steam.heightAnchor.constraint(equalToConstant: CupIcon.size.height),
            ])
        }
        panel.onClose = { [weak self] in
            guard let self else { return }
            if #available(macOS 27, *) {
                item.expandedInterfaceSession?.cancel() // closed by us: tell the menu bar
            } else {
                item.button?.highlight(false)
            }
        }

        // objectWillChange fires just before the new value is stored.
        modelChanges = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateIcon() }
        }
        // Tells us when the menu bar is hidden (full-screen app) or the display sleeps.
        NotificationCenter.default.addObserver(self, selector: #selector(updateIcon),
                                               name: NSWindow.didChangeOcclusionStateNotification,
                                               object: item.button?.window)
        updateIcon()
    }

    @objc private func updateIcon() {
        guard let button = item.button else { return }
        button.image = model.isActive ? CupIcon.filled : CupIcon.outline
        // The steam only moves while someone can see it: not with the lid shut, not while
        // the menu bar is hidden or the display is off.
        let visible = button.window?.occlusionState.contains(.visible) ?? false
        steam.show(model.lidClosedMode, moving: !model.lidClosed && visible)
    }

    /// Before macOS 27: the icon toggles the panel itself.
    @objc private func togglePanel() {
        guard let button = item.button else { return }
        if panel.isVisible {
            panel.close()
            return
        }
        // Clicking the icon to close the panel takes the focus away from it first, which
        // already closed it a moment ago: that click mustn't open it again.
        guard ProcessInfo.processInfo.systemUptime - panel.closedAt > 0.3 else { return }
        panel.show(MenuView(model: model, online: StayOnline.shared), below: button)
        // The click un-highlights the icon once it ends, so highlight it after that.
        DispatchQueue.main.async { [weak self] in
            guard let self, panel.isVisible else { return }
            button.highlight(true)
        }
    }
}

@available(macOS 27, *)
extension MenuBarItem: @preconcurrency NSStatusItemExpandedInterfaceDelegate {
    func statusItem(_ statusItem: NSStatusItem, didBegin session: NSStatusItemExpandedInterfaceSession) {
        // A click on the icon while the panel is open, or the one that just closed it, toggles
        // it shut instead of opening it again.
        if panel.isVisible {
            panel.close() // which cancels this session
            return
        }
        guard let button = statusItem.button, ProcessInfo.processInfo.systemUptime - panel.closedAt > 0.3 else {
            session.cancel()
            return
        }
        panel.show(MenuView(model: model, online: StayOnline.shared), below: button)
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        panel.close()
    }
}

/// The panel under the menu bar icon. Like a menu, it takes the keyboard without making
/// MacCoffee the active app, so its switches show as active, and it closes when you click
/// anywhere else or press Esc. (A popover can do neither: clicking a menu bar icon doesn't
/// activate its app.)
@MainActor
final class MenuPanel: NSPanel {
    var onClose: (() -> Void)?
    private var outsideClicks: Any?
    private var sizeChanges: NSObjectProtocol?
    private var closing = false
    /// When it last closed, in `systemUptime` seconds.
    private(set) var closedAt: TimeInterval = 0

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }

    func show(_ content: some View, below button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        let background = NSVisualEffectView()
        background.material = .menu
        background.state = .active
        background.maskImage = Self.roundedMask(radius: 10)
        let host = NSHostingView(rootView: content)
        host.sizingOptions = [.intrinsicContentSize] // the panel follows the content, not the other way round
        host.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: background.topAnchor),
            host.leadingAnchor.constraint(equalTo: background.leadingAnchor),
        ])
        contentView = background
        // Size the panel from the laid-out content: an estimate taken before layout depends on
        // the panel's previous size and came out too tall or too short every other time.
        background.layoutSubtreeIfNeeded()
        let size = host.frame.size

        // Just below the menu bar, left edge under the icon like a menu, kept on screen.
        let icon = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = (buttonWindow.screen ?? NSScreen.main)?.visibleFrame ?? icon
        let x = min(max(icon.minX, screen.minX + 6), screen.maxX - size.width - 6)
        let top = screen.maxY - 2
        setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: true)

        // When a line of text wraps or unwraps, grow or shrink downwards, keeping the top in place.
        host.postsFrameChangedNotifications = true
        sizeChanges = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                             object: host, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fit(to: host.frame.size) }
        }
        // Clicks in other apps, including any menu bar icon, close it like a menu. On macOS 27 the
        // menu bar belongs to another process (MenuBarAgent), so that includes our own icon.
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        makeKeyAndOrderFront(nil)
        invalidateShadow()
    }

    private func fit(to size: NSSize) {
        guard size != frame.size else { return }
        setFrame(NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height), display: true)
        invalidateShadow()
    }

    override func close() {
        guard isVisible, !closing else { return }
        closing = true
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        if let sizeChanges { NotificationCenter.default.removeObserver(sizeChanges) }
        outsideClicks = nil
        sizeChanges = nil
        orderOut(nil)
        contentView = nil // the panel's views only exist while it's open
        closing = false
        closedAt = ProcessInfo.processInfo.systemUptime
        onClose?()
    }

    // Focus moving to another window or app closes it too.
    override func resignKey() {
        super.resignKey()
        close()
    }

    override func cancelOperation(_ sender: Any?) {
        close()
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let mask = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        mask.resizingMode = .stretch
        return mask
    }
}

// MARK: - Model

@MainActor
final class AwakeModel: ObservableObject {
    static let shared = AwakeModel()

    // Everything starts off on every launch; only the safety setting is remembered.
    // These four only apply while the lid is open.
    @Published var preventSleep = false { didSet { applyAssertions() } }
    @Published var keepDisplayOn = false { didSet { applyAssertions() } }
    @Published var preventLock = false { didSet { applyAssertions() } }
    @Published var keepKeyboardLight = false { didSet { applyAssertions() } }
    /// In lid-closed mode: keep the screen on at minimum brightness instead of turning it off.
    @Published var keepScreenOnWhenClosed = false { didSet { applyAssertions() } }
    @Published var lowBatteryCutoff: Bool { didSet { UserDefaults.standard.set(lowBatteryCutoff, forKey: "lowBatteryCutoff") } }
    @Published private(set) var lidClosedMode = false { didSet { applyAssertions() } }
    @Published private(set) var lidClosed = false

    /// Minutes until everything turns off; 0 means no timer.
    @Published var timerMinutes = 0 {
        didSet { offAt = timerMinutes > 0 ? Date().addingTimeInterval(Double(timerMinutes) * 60) : nil }
    }
    @Published private(set) var offAt: Date? { didSet { scheduleOffTimer() } }

    static let timerChoices = [15, 30, 60, 120, 180, 240, 360, 480, 720]
    static let lowBatteryLevel = 10

    var isActive: Bool {
        preventSleep || keepDisplayOn || preventLock || keepKeyboardLight || lidClosedMode || keepScreenOnWhenClosed
    }

    private var systemAssertion = IOPMAssertionID(0)
    private var displayAssertion = IOPMAssertionID(0)
    private var activityAssertion = IOPMAssertionID(0)
    private var activityTimer: Timer?
    private var offTimer: Timer?
    private var keyboardLightHeld = false

    private init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: ["lowBatteryCutoff": true])
        lowBatteryCutoff = defaults.bool(forKey: "lowBatteryCutoff")

        // Everything starts off. The one exception: relaunching with the lid shut must not
        // put a Mac to sleep that lid-closed mode is deliberately keeping awake.
        lidClosed = Lid.isClosed
        if lidClosed { lidClosedMode = LidSleep.isDisabled } else { restoreNormalSleep(askForPassword: false) }
        KeyboardLight.keepOn(false) // in case MacCoffee didn't get to undo it last time

        // No polling: macOS tells us about the lid, the battery and waking up.
        Lid.observe { MainActor.assumeIsolated { AwakeModel.shared.updateLidState() } }
        Battery.observe { MainActor.assumeIsolated { AwakeModel.shared.checkBattery() } }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { _ in
            // Timers don't run while the Mac sleeps, so catch up after waking.
            MainActor.assumeIsolated {
                let model = AwakeModel.shared
                model.updateLidState()
                model.checkOffTime()
                model.checkBattery()
            }
        }
    }

    /// Lid-closed mode needs root (`pmset disablesleep`), so the switch flips right away
    /// and the real state is read back once the change has gone through.
    var lidClosedSetting: Bool {
        get { lidClosedMode }
        set {
            lidClosedMode = newValue
            DispatchQueue.main.async { [self] in
                LidSleep.set(disabled: newValue, askForPassword: true)
                lidClosedMode = LidSleep.isDisabled
            }
        }
    }

    var openAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("MacCoffee: open at login failed: \(error)")
            }
            objectWillChange.send()
        }
    }

    /// Picks up changes made outside the app, e.g. `sudo pmset -a disablesleep 0` in Terminal.
    func refresh() {
        lidClosedMode = LidSleep.isDisabled
        objectWillChange.send()
    }

    func turnEverythingOn() {
        preventSleep = true
        keepDisplayOn = true
        preventLock = true
        keepKeyboardLight = true
        keepScreenOnWhenClosed = true
        if !lidClosedMode { lidClosedSetting = true }
    }

    func turnEverythingOff(askForPassword: Bool) {
        preventSleep = false
        keepDisplayOn = false
        preventLock = false
        keepKeyboardLight = false
        keepScreenOnWhenClosed = false
        timerMinutes = 0
        restoreNormalSleep(askForPassword: askForPassword)
    }

    func restoreNormalSleep(askForPassword: Bool) {
        if LidSleep.isDisabled { LidSleep.set(disabled: false, askForPassword: askForPassword) }
        lidClosedMode = LidSleep.isDisabled
    }

    func prepareForQuit() {
        KeyboardLight.keepOn(false)
        ScreenBrightness.restoreAfterLidOpened()
        restoreNormalSleep(askForPassword: false)
    }

    private func scheduleOffTimer() {
        offTimer?.invalidate()
        offTimer = nil
        guard let offAt else { return }
        let timer = Timer(fire: offAt, interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { AwakeModel.shared.checkOffTime() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        offTimer = timer
    }

    private func checkOffTime() {
        if let offAt, Date() >= offAt { turnEverythingOff(askForPassword: false) }
    }

    private func checkBattery() {
        guard lowBatteryCutoff, isActive,
              let level = Battery.levelIfDischarging, level <= Self.lowBatteryLevel else { return }
        turnEverythingOff(askForPassword: false)
    }

    private func updateLidState() {
        let closed = Lid.isClosed
        guard closed != lidClosed else { return }
        lidClosed = closed
        applyAssertions()
        if !closed {
            KeyboardLight.restoreAfterLidOpened()
            ScreenBrightness.restoreAfterLidOpened()
        } else if lidClosedMode {
            // Nothing needs the keyboard light with the lid shut, and the screen only when asked
            // for, so save the battery.
            KeyboardLight.turnOffForClosedLid()
            if keepScreenOnWhenClosed {
                ScreenBrightness.dimForClosedLid()
            } else {
                run("/usr/bin/pmset", "displaysleepnow")
            }
        }
    }

    // MARK: Power assertions

    private func applyAssertions() {
        let lidOpen = !lidClosed
        let screenOnBehindLid = lidClosed && lidClosedMode && keepScreenOnWhenClosed
        hold(&systemAssertion, type: "PreventUserIdleSystemSleep", name: "MacCoffee: Prevent Sleep",
             on: preventSleep && lidOpen)
        hold(&displayAssertion, type: "PreventUserIdleDisplaySleep", name: "MacCoffee: Keep Display On",
             on: ((keepDisplayOn || preventLock) && lidOpen) || screenOnBehindLid)

        // The screen locks when the screen saver starts or the display sleeps, and macOS turns
        // the screen off soon after the lid closes, so keep telling it the user is active.
        let declareActivity = (preventLock && lidOpen) || screenOnBehindLid
        if declareActivity, activityTimer == nil {
            declareUserActivity()
            let timer = Timer(timeInterval: 30, repeats: true) { _ in
                MainActor.assumeIsolated { AwakeModel.shared.declareUserActivity() }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            activityTimer = timer
        } else if !declareActivity, let timer = activityTimer {
            timer.invalidate()
            activityTimer = nil
            IOPMAssertionRelease(activityAssertion)
            activityAssertion = 0
        }

        let keyboardOn = keepKeyboardLight && lidOpen
        if keyboardOn != keyboardLightHeld {
            KeyboardLight.keepOn(keyboardOn)
            keyboardLightHeld = keyboardOn
        }
    }

    private func hold(_ id: inout IOPMAssertionID, type: String, name: String, on: Bool) {
        if on, id == 0 {
            IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
        } else if !on, id != 0 {
            IOPMAssertionRelease(id)
            id = 0
        }
    }

    private func declareUserActivity() {
        IOPMAssertionDeclareUserActivity("MacCoffee: Prevent Screen Lock" as CFString, kIOPMUserActiveLocal, &activityAssertion)
    }
}

// MARK: - Lid

enum Lid {
    private static let clamshellStateChange: UInt32 = 0xE0034100 // kIOPMMessageClamshellStateChange
    private static var onChange: (() -> Void)?
    private static var notifier: io_object_t = 0

    static var isClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool ?? false
    }

    /// Calls `handler` on the main queue when the lid opens or closes.
    static func observe(_ handler: @escaping () -> Void) {
        onChange = handler
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { _, _, messageType, _ in
            if messageType == Lid.clamshellStateChange { Lid.onChange?() }
        }, nil, &notifier)
    }
}

// MARK: - Keyboard backlight

/// The built-in keyboard backlight, through CoreBrightness's KeyboardBrightnessClient
/// (a private framework; it's what Control Center uses).
@MainActor
enum KeyboardLight {
    private static let client: NSObject? = {
        dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)
        return (NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type)?.init()
    }()
    private static let keyboardID: UInt64? = {
        let ids = client?.perform(NSSelectorFromString("copyKeyboardBacklightIDs"))?.takeUnretainedValue() as? [NSNumber]
        return ids?.first?.uint64Value
    }()
    private static var levelBeforeLidClosed: Float?

    /// Stops the light from turning off after inactivity. This setting is system-wide and
    /// outlives the app, so MacCoffee always undoes it when quitting.
    static func keepOn(_ on: Bool) {
        typealias Fn = @convention(c) (AnyObject, Selector, Bool, UInt64) -> Bool
        guard let m = method("suspendIdleDimming:forKeyboard:", as: Fn.self) else { return }
        _ = m.fn(m.client, m.sel, on, m.id)
    }

    /// macOS normally darkens the keyboard by itself when the lid closes; this makes sure of it.
    static func turnOffForClosedLid() {
        typealias GetBool = @convention(c) (AnyObject, Selector, UInt64) -> Bool
        typealias GetFloat = @convention(c) (AnyObject, Selector, UInt64) -> Float
        guard let suppressed = method("isBacklightSuppressedOnKeyboard:", as: GetBool.self),
              let brightness = method("brightnessForKeyboard:", as: GetFloat.self),
              !suppressed.fn(suppressed.client, suppressed.sel, suppressed.id) else { return }
        let level = brightness.fn(brightness.client, brightness.sel, brightness.id)
        guard level > 0 else { return }
        levelBeforeLidClosed = level
        setBrightness(0)
    }

    static func restoreAfterLidOpened() {
        guard let level = levelBeforeLidClosed else { return }
        levelBeforeLidClosed = nil
        setBrightness(level)
    }

    private static func setBrightness(_ level: Float) {
        typealias Fn = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool
        guard let m = method("setBrightness:forKeyboard:", as: Fn.self) else { return }
        _ = m.fn(m.client, m.sel, level, m.id)
    }

    private static func method<F>(_ name: String, as type: F.Type) -> (client: NSObject, id: UInt64, sel: Selector, fn: F)? {
        let sel = NSSelectorFromString(name)
        guard let client, let keyboardID, client.responds(to: sel) else { return nil }
        return (client, keyboardID, sel, unsafeBitCast(client.method(for: sel), to: type))
    }
}

// MARK: - Screen brightness

/// The built-in screen's brightness, through DisplayServices: a private framework, as macOS has
/// no public brightness API for Apple silicon (it's what the brightness keys use).
///
/// Brightness is set on the linear scale, which goes around auto-brightness. Setting it like the
/// brightness keys do would teach auto-brightness that the user wants the screen that bright in
/// that light: dimming behind the closed lid, and restoring while the light sensor still reads the
/// dark, would leave the screen brighter than before. Auto-brightness can't be turned off and on
/// again around it either, as turning it on resets everything it has learned.
@MainActor
enum ScreenBrightness {
    /// The lowest step of the brightness keys: as dim as it gets while surely staying lit.
    static let minimum: Float = 0
    /// DisplayServices' brightness type for the linear scale.
    static let linear: Int32 = 5

    private typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetFn = @convention(c) (CGDirectDisplayID, Int32, Float) -> Int32
    private static let framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let get = dlsym(framework, "DisplayServicesGetLinearBrightness").map { unsafeBitCast($0, to: GetFn.self) }
    private static let set = dlsym(framework, "DisplayServicesSetBrightnessWithType").map { unsafeBitCast($0, to: SetFn.self) }
    private static var levelBeforeLidClosed: Float?

    static func dimForClosedLid() {
        guard let display = builtInDisplay, let get, let set else { return }
        var level: Float = 0
        guard get(display, &level) == 0, level > minimum else { return }
        levelBeforeLidClosed = level
        _ = set(display, linear, minimum)
        // Auto-brightness reads the light sensor for a moment after the lid closes and may undo
        // the dimming, so dim again once it has gone quiet.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            MainActor.assumeIsolated {
                guard levelBeforeLidClosed != nil, let display = builtInDisplay else { return }
                _ = set(display, linear, minimum)
            }
        }
    }

    /// Auto-brightness, if on, then takes over from here as the light sensor sees the room.
    static func restoreAfterLidOpened() {
        guard let level = levelBeforeLidClosed, let display = builtInDisplay, let set else { return }
        levelBeforeLidClosed = nil
        _ = set(display, linear, level)
    }

    private static var builtInDisplay: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
}

// MARK: - Lid closed (pmset disablesleep)

enum LidSleep {
    static let sudoersFile = "/etc/sudoers.d/maccoffee"

    static var isDisabled: Bool {
        run("/usr/bin/pmset", "-g").output.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.count >= 2 && parts[0] == "SleepDisabled" && parts[1] == "1"
        }
    }

    /// Tries without a password first. If that isn't allowed yet, asks for the admin password once
    /// and installs a sudoers rule that permits exactly `pmset -a disablesleep 0|1`, nothing else.
    @discardableResult
    static func set(disabled: Bool, askForPassword: Bool) -> Bool {
        let value = disabled ? "1" : "0"
        if run("/usr/bin/sudo", "-n", "/usr/bin/pmset", "-a", "disablesleep", value).status == 0 { return true }
        guard askForPassword else { return false }

        var error: NSDictionary?
        NSAppleScript(source: adminAppleScript(value: value))?.executeAndReturnError(&error)
        return error == nil
    }

    static func adminAppleScript(value: String) -> String {
        var script = "/usr/bin/pmset -a disablesleep \(value)"
        let user = NSUserName()
        if user.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil {
            let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
            script = "f=$(/usr/bin/mktemp) && echo '\(rule)' > \"$f\" && /usr/sbin/visudo -c -q -f \"$f\""
                + " && /usr/bin/install -m 0440 -o root -g wheel \"$f\" \(sudoersFile); /bin/rm -f \"$f\"; " + script
        }
        let prompt = "MacCoffee wants to change a power setting so your Mac stays awake with the lid closed. You'll only be asked once."
        return "do shell script \"\(escaped(script))\" with prompt \"\(escaped(prompt))\" with administrator privileges"
    }

    private static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

@discardableResult
private func run(_ path: String, _ args: String...) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return (-1, "") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

// MARK: - Battery

enum Battery {
    private static var onChange: (() -> Void)?

    /// Charge in percent while running on battery; nil when plugged in.
    static var levelIfDischarging: Int? {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  desc[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return current * 100 / max
        }
        return nil
    }

    /// Calls `handler` on the main thread whenever the charge or the power source changes.
    static func observe(_ handler: @escaping () -> Void) {
        onChange = handler
        guard let source = IOPSNotificationCreateRunLoopSource({ _ in Battery.onChange?() }, nil)?
            .takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
}

// MARK: - Stay Online

/// Keeps the Mac online while you move between your home Wi-Fi and your phone's hotspot: joins
/// the hotspot as soon as home Wi-Fi drops or fades, and goes back home once it's clearly in reach.
/// macOS waits minutes before trying the hotspot, and never leaves one you picked yourself.
@MainActor
final class StayOnline: ObservableObject {
    static let shared = StayOnline()

    @Published var isOn: Bool {
        didSet {
            UserDefaults.standard.set(isOn, forKey: "stayOnline")
            if isOn { askForAccessibility() }
            restart()
        }
    }
    @Published var homeNetwork: String {
        didSet { UserDefaults.standard.set(homeNetwork, forKey: "homeNetwork"); restart() }
    }
    @Published var hotspotNetwork: String {
        didSet { UserDefaults.standard.set(hotspotNetwork, forKey: "hotspotNetwork"); restart() }
    }
    @Published private(set) var status = Status.off
    /// The Wi-Fi networks this Mac remembers, to choose from.
    @Published private(set) var savedNetworks: [String] = []
    /// Whether it may pick a network in the Wi-Fi menu (Accessibility permission).
    @Published private(set) var canUseWiFiMenu = AXIsProcessTrusted()

    enum Status: Equatable {
        case off, notSetUp, wifiOff, otherConnection, onWiFi, onHotspot, offline
        case joining(String), couldNotJoin(String)
    }

    private var policy = StayOnlinePolicy()
    private let events = WiFiEvents()
    private var pathMonitor: NWPathMonitor?
    private var path: NWPath?
    private var checkTimer: Timer?
    private var busy = false // a scan or a join is under way
    private var lastFailure: String?
    private var generation = 0 // turning it off or changing a network forgets work in flight
    private let queue = DispatchQueue(label: "MacCoffee.StayOnline")

    private init() {
        let defaults = UserDefaults.standard
        isOn = defaults.bool(forKey: "stayOnline")
        homeNetwork = defaults.string(forKey: "homeNetwork") ?? ""
        hotspotNetwork = defaults.string(forKey: "hotspotNetwork") ?? ""
    }

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                // macOS rejoins by itself after waking up: give it a moment first.
                let online = StayOnline.shared
                online.policy.wokeUp(at: Date())
                online.evaluate()
            }
        }
        restart()
    }

    /// When the panel opens.
    func refresh() {
        canUseWiFiMenu = AXIsProcessTrusted()
        DispatchQueue.global().async {
            let names = WiFi.savedNetworks()
            DispatchQueue.main.async { MainActor.assumeIsolated { StayOnline.shared.savedNetworks = names } }
        }
    }

    func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    fileprivate func wifiChanged() { evaluate() }

    private func askForAccessibility() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        canUseWiFiMenu = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    private func restart() {
        generation += 1
        busy = false
        lastFailure = nil
        policy = StayOnlinePolicy()
        if isOn { watch() } else { stopWatching() }
        evaluate()
    }

    // No polling: macOS tells us when the Wi-Fi joins, drops, changes signal or turns off.
    private func watch() {
        guard pathMonitor == nil else { return }
        let client = CWWiFiClient.shared()
        client.delegate = events
        for event in [CWEventType.linkDidChange, .linkQualityDidChange, .powerDidChange] {
            try? client.startMonitoringEvent(with: event)
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            MainActor.assumeIsolated {
                StayOnline.shared.path = path
                StayOnline.shared.evaluate()
            }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
    }

    private func stopWatching() {
        try? CWWiFiClient.shared().stopMonitoringAllEvents()
        pathMonitor?.cancel()
        pathMonitor = nil
        path = nil
        checkTimer?.invalidate()
        checkTimer = nil
    }

    /// The Wi-Fi as it is right now. macOS hides network names from apps without Location
    /// permission, so this never reads them: a phone hotspot shows as a metered connection.
    private func snapshot() -> StayOnlinePolicy.WiFi {
        let interface = WiFi.interface
        let signal = interface?.rssiValue() ?? 0
        let viaWiFi = path?.usesInterfaceType(.wifi) ?? false
        return StayOnlinePolicy.WiFi(powerOn: interface?.powerOn() ?? false,
                                     linked: signal != 0 && interface?.wlanChannel() != nil,
                                     onHotspot: viaWiFi && path?.isExpensive == true,
                                     signal: signal,
                                     otherConnection: path?.status == .satisfied && !viaWiFi)
    }

    private func evaluate() {
        checkTimer?.invalidate()
        checkTimer = nil
        guard isOn else { status = .off; return }
        guard !homeNetwork.isEmpty, !hotspotNetwork.isEmpty else { status = .notSetUp; return }
        guard !busy else { return }
        let wifi = snapshot()
        if wifi.linked { lastFailure = nil }
        let current: Status = !wifi.powerOn ? .wifiOff
            : wifi.otherConnection ? .otherConnection
            : lastFailure.map { .couldNotJoin($0) }
            ?? (!wifi.linked ? .offline : wifi.onHotspot ? .onHotspot : .onWiFi)
        if current != status { status = current } // the signal changes every few seconds; the status rarely
        act(policy.decide(wifi, now: Date()))
    }

    private func act(_ action: StayOnlinePolicy.Action) {
        switch action {
        case .wait: scheduleCheck()
        case .checkHome: checkHome()
        case .joinHome: join(home: true)
        case .joinHotspot: join(home: false)
        }
    }

    private func scheduleCheck() {
        guard let date = policy.nextCheck else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { StayOnline.shared.evaluate() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer
    }

    private func checkHome() {
        busy = true
        let name = homeNetwork, run = generation
        Task {
            let signal = await background { WiFi.signal(of: name) }
            guard generation == run else { return }
            busy = false
            act(policy.homeChecked(signal: signal, wifi: snapshot(), now: Date()))
        }
    }

    private func join(home: Bool) {
        busy = true
        let name = home ? homeNetwork : hotspotNetwork, run = generation
        status = .joining(name)
        Task {
            let joined = await connect(to: name, home: home)
            guard generation == run else { return }
            busy = false
            if !joined {
                policy.joinFailed(home: home, at: Date())
                lastFailure = name
            }
            evaluate()
        }
    }

    private func connect(to name: String, home: Bool) async -> Bool {
        // The Wi-Fi menu is the sure way onto an iPhone's hotspot: it wakes the hotspot even
        // when it isn't broadcasting. Home Wi-Fi always broadcasts, so a plain join does, unseen.
        let menuFirst = !home && AXIsProcessTrusted()
        if menuFirst, await pickInMenu(name, home: home) { return true }
        let inRange = home ? true : await background { WiFi.signal(of: name) } != nil
        if inRange {
            _ = await background { WiFi.join(name) }
            if await isConnected(home: home, within: 10) { return true }
        }
        return menuFirst ? false : await pickInMenu(name, home: home)
    }

    private func pickInMenu(_ name: String, home: Bool) async -> Bool {
        guard await background({ WiFiMenu.pick(name) }) else { return false }
        return await isConnected(home: home, within: 20)
    }

    private func isConnected(home: Bool, within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            let wifi = snapshot()
            if wifi.linked, wifi.onHotspot != home { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        } while Date() < deadline
        return false
    }

    /// Scans and joins take seconds, so they run away from the main thread.
    private func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

/// Stay Online's decisions, apart from the Wi-Fi itself so they can be tested.
struct StayOnlinePolicy {
    struct WiFi: Equatable {
        var powerOn = true
        var linked = true
        var onHotspot = false
        /// The current network's signal in dBm; 0 when not joined to one.
        var signal = -50
        /// A cable or another network is in use instead of Wi-Fi.
        var otherConnection = false
    }

    enum Action: Equatable { case wait, checkHome, joinHome, joinHotspot }

    static let weakSignal = -80 // dBm: around here a connection is about to drop
    static let leavingSignal = -75 // dBm: Wi-Fi that drops after this weak was left behind
    static let weakFor: TimeInterval = 10
    static let goodHomeSignal = -72 // dBm: clearly good enough to go back home
    static let offlineGrace: TimeInterval = 3 // macOS rejoins by itself after a blip
    static let wakeGrace: TimeInterval = 10 // and after waking up
    static let homeCheckInterval: TimeInterval = 30
    static let homeRecheckInterval: TimeInterval = 10 // to confirm a first good sighting
    static let offlineCheckInterval: TimeInterval = 5
    static let homeRetryAfterFailure: TimeInterval = 300
    static let hotspotRetryAfterFailure: TimeInterval = 20

    /// When to decide again even if nothing changes; nil when only a change matters.
    private(set) var nextCheck: Date?
    private var quietUntil: Date?
    private var offlineSince: Date?
    private var weakSince: Date?
    private var lastSignal = 0 // of home Wi-Fi (or another one) before it dropped
    private var homeCheckedAt: Date?
    private var homeSightings = 0 // good home signals in a row while on the hotspot
    private var homeFailedAt: Date?
    private var hotspotFailedAt: Date?

    mutating func wokeUp(at now: Date) {
        quietUntil = now + Self.wakeGrace
        offlineSince = nil
        weakSince = nil
    }

    mutating func joinFailed(home: Bool, at now: Date) {
        if home { homeFailedAt = now } else { hotspotFailedAt = now }
    }

    mutating func decide(_ wifi: WiFi, now: Date) -> Action {
        nextCheck = nil
        guard wifi.powerOn, !wifi.otherConnection else {
            offlineSince = nil
            weakSince = nil
            homeSightings = 0
            return .wait
        }
        if let quietUntil, now < quietUntil { return wait(until: quietUntil) }

        if !wifi.linked {
            weakSince = nil
            homeSightings = 0
            let since = offlineSince ?? now
            offlineSince = since
            // Walked away from it: straight to the hotspot, without looking for home first.
            if lastSignal != 0, lastSignal <= Self.leavingSignal,
               now >= retryTime(hotspotFailedAt, Self.hotspotRetryAfterFailure) {
                guard now >= since + Self.offlineGrace else { return wait(until: since + Self.offlineGrace) }
                lastSignal = 0
                return .joinHotspot
            }
            // Otherwise look for home first: it's preferred, and if it's not there, the hotspot it is.
            let ready = max(since + Self.offlineGrace, (homeCheckedAt ?? .distantPast) + Self.offlineCheckInterval)
            return now < ready ? wait(until: ready) : .checkHome
        }
        offlineSince = nil

        if wifi.onHotspot {
            weakSince = nil
            lastSignal = 0
            let interval = homeSightings > 0 ? Self.homeRecheckInterval : Self.homeCheckInterval
            let due = (homeCheckedAt ?? .distantPast) + interval
            return now < due ? wait(until: due) : .checkHome
        }

        // On home Wi-Fi (or another one): leave it for the hotspot before it drops.
        homeSightings = 0
        lastSignal = wifi.signal
        guard wifi.signal <= Self.weakSignal else {
            weakSince = nil
            return .wait
        }
        let since = weakSince ?? now
        weakSince = since
        let ready = max(since + Self.weakFor, retryTime(hotspotFailedAt, Self.hotspotRetryAfterFailure))
        return now < ready ? wait(until: ready) : .joinHotspot
    }

    /// What to do once a scan found the home network at `signal` dBm, or didn't find it (nil).
    mutating func homeChecked(signal: Int?, wifi: WiFi, now: Date) -> Action {
        homeCheckedAt = now
        nextCheck = nil
        guard wifi.powerOn, !wifi.otherConnection else { return .wait }
        let good = (signal ?? Int.min) >= Self.goodHomeSignal
        let homeAllowed = now >= retryTime(homeFailedAt, Self.homeRetryAfterFailure)
        let hotspotAllowed = now >= retryTime(hotspotFailedAt, Self.hotspotRetryAfterFailure)

        if !wifi.linked {
            if good, homeAllowed { return .joinHome }
            if hotspotAllowed { return .joinHotspot }
            if signal != nil, homeAllowed { return .joinHome } // a weak home beats nothing
            return wait(until: max(retryTime(hotspotFailedAt, Self.hotspotRetryAfterFailure),
                                   now + Self.offlineCheckInterval))
        }
        guard wifi.onHotspot else { return .wait } // back on Wi-Fi in the meantime
        homeSightings = good ? homeSightings + 1 : 0
        if homeSightings >= 2, homeAllowed {
            homeSightings = 0
            return .joinHome
        }
        return wait(until: now + (homeSightings > 0 ? Self.homeRecheckInterval : Self.homeCheckInterval))
    }

    private mutating func wait(until date: Date) -> Action {
        nextCheck = date
        return .wait
    }

    private func retryTime(_ failedAt: Date?, _ wait: TimeInterval) -> Date {
        failedAt.map { $0 + wait } ?? .distantPast
    }
}

/// Hands CoreWLAN's Wi-Fi events, which arrive on its own queue, to Stay Online.
final class WiFiEvents: NSObject, CWEventDelegate {
    func linkDidChangeForWiFiInterface(withName interfaceName: String) { changed() }
    func linkQualityDidChangeForWiFiInterface(withName interfaceName: String, rssi: Int, transmitRate: Double) { changed() }
    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) { changed() }

    private func changed() {
        DispatchQueue.main.async { MainActor.assumeIsolated { StayOnline.shared.wifiChanged() } }
    }
}

/// The Wi-Fi, through CoreWLAN and `networksetup`. Without Location permission macOS hides
/// network names from apps, so this never reads them: it asks for a network by its name instead.
enum WiFi {
    static var interface: CWInterface? { CWWiFiClient.shared().interface() }

    /// The best signal of `name` in dBm if it's in range, from a fresh scan (takes a second or two).
    static func signal(of name: String) -> Int? {
        guard let found = try? interface?.scanForNetworks(withName: name, includeHidden: true) else { return nil }
        return found.map(\.rssiValue).max()
    }

    /// Joins a remembered network, with the password macOS keeps for it.
    @discardableResult
    static func join(_ name: String) -> Bool {
        guard let device = interface?.interfaceName else { return false }
        let result = run("/usr/sbin/networksetup", "-setairportnetwork", device, name)
        return result.status == 0 && result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func savedNetworks() -> [String] {
        guard let device = interface?.interfaceName else { return [] }
        return run("/usr/sbin/networksetup", "-listpreferredwirelessnetworks", device).output
            .split(separator: "\n").dropFirst() // "Preferred networks on en0:"
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

/// Picks a network in the Wi-Fi menu, as you would. For an iPhone that isn't broadcasting its
/// hotspot, that's the only way in: the menu wakes the hotspot over Bluetooth, which only Apple's
/// own apps may do. Needs Accessibility permission.
enum WiFiMenu {
    /// True once the network is picked, or already ticked; false if it can't be found.
    static func pick(_ name: String) -> Bool {
        guard AXIsProcessTrusted(), let icon = wifiIcon(), let menu = application("com.apple.controlcenter"),
              press(icon) else { return false }
        defer { if isOpen(menu) { _ = press(icon) } } // picking a network can close it already
        // The menu fills in as it finds networks: a nearby iPhone can take a few seconds.
        let deadline = Date().addingTimeInterval(8)
        repeat {
            if let item = windows(of: menu).lazy.compactMap({ find(in: $0, identifier: "wifi-network-" + name) }).first {
                // A ticked network is already joined: pressing it again would disconnect it.
                return attribute(item, "AXValue") as? Int == 1 || press(item)
            }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    /// The Wi-Fi icon in the menu bar: MenuBarAgent's from macOS 27, Control Center's before.
    private static func wifiIcon() -> AXUIElement? {
        for app in ["com.apple.MenuBarAgent", "com.apple.controlcenter"].compactMap(application) {
            if let bar = attribute(app, "AXExtrasMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID(),
               let icon = find(in: bar as! AXUIElement, identifier: "com.apple.menuextra.wifi") {
                return icon
            }
        }
        return nil
    }

    private static func isOpen(_ menu: AXUIElement) -> Bool {
        windows(of: menu).contains { find(in: $0, identifier: "wifi-header") != nil }
    }

    private static func application(_ bundleID: String) -> AXUIElement? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        return app
    }

    private static func windows(of app: AXUIElement) -> [AXUIElement] {
        attribute(app, "AXWindows") as? [AXUIElement] ?? []
    }

    private static func find(in element: AXUIElement, identifier: String, depth: Int = 0) -> AXUIElement? {
        if attribute(element, "AXIdentifier") as? String == identifier { return element }
        guard depth < 12 else { return nil }
        for child in attribute(element, "AXChildren") as? [AXUIElement] ?? [] {
            if let found = find(in: child, identifier: identifier, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }
}

// MARK: - Icons

/// The steam over the cup in lid-closed mode. Core Animation flips through the ready-made
/// frames by itself, so MacCoffee doesn't wake up at all while the steam moves.
final class SteamView: NSView {
    private let steam = CALayer()
    private var shown = false
    private var moving = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer() // layer-hosting: AppKit never draws over the frames
        wantsLayer = true
        steam.frame = bounds
        layer?.addSublayer(steam)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil } // clicks go to the button

    // The menu bar turns light or dark with the wallpaper.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply()
    }

    func show(_ shown: Bool, moving: Bool) {
        guard shown != self.shown || moving != self.moving else { return }
        self.shown = shown
        self.moving = moving
        apply()
    }

    private func apply() {
        let dark = [.darkAqua, .vibrantDark].contains(
            effectiveAppearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]))
        let frames = dark ? CupIcon.darkSteam : CupIcon.lightSteam
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        steam.removeAnimation(forKey: "steam")
        steam.contents = shown ? frames.first : nil
        if shown, moving, !frames.isEmpty {
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = frames
            animation.keyTimes = (0...frames.count).map { NSNumber(value: Double($0) / Double(frames.count)) }
            animation.calculationMode = .discrete
            animation.duration = 0.15 * Double(frames.count)
            animation.repeatCount = .infinity
            steam.add(animation, forKey: "steam")
        }
        CATransaction.commit()
    }
}

/// The menu bar icons, drawn once at launch. Every version shares one canvas with the cup in
/// the same place, and the steam is only ever added above it: the cup never moves or resizes.
enum CupIcon {
    static let size = NSSize(width: 18, height: 22)
    static let outline = template(drawingCup("cup.and.saucer"))
    static let filled = template(drawingCup("cup.and.saucer.fill"))
    /// Steam frames to lay over `filled`: white for a dark menu bar, black for a light one.
    static let darkSteam = steamFrames(color: .white)
    static let lightSteam = steamFrames(color: .black)

    private static func symbol(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
    }

    /// Where a plain 13 pt symbol sits when centered in the menu bar.
    private static func cupRect(_ cup: NSImage) -> NSRect {
        NSRect(x: (size.width - cup.size.width) / 2, y: (size.height - cup.size.height) / 2,
               width: cup.size.width, height: cup.size.height)
    }

    private static func drawingCup(_ name: String) -> NSBitmapImageRep {
        render {
            if let cup = symbol(name) { cup.draw(in: cupRect(cup)) }
        }
    }

    private static func template(_ rep: NSBitmapImageRep) -> NSImage {
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        image.isTemplate = true
        return image
    }

    private static func steamFrames(color: NSColor) -> [CGImage] {
        guard let cup = symbol("cup.and.saucer.fill") else { return [] }
        let rect = cupRect(cup)
        let cupTop = rect.minY + cup.alignmentRect.maxY
        let centerX = rect.minX + cup.alignmentRect.width * 0.42 // over the cup, not the handle
        return (0..<12).compactMap { frame in
            render {
                // Three wisps, each rising and fading in turn.
                for wisp in 0..<3 {
                    let p = (Double(frame) / 12 + Double(wisp) / 3).truncatingRemainder(dividingBy: 1)
                    let bottom = cupTop + 0.9 + p * 1.5
                    let length = 4.2 - p * 0.9
                    let path = NSBezierPath()
                    for step in 0...20 {
                        let t = Double(step) / 20
                        let x = centerX + Double(wisp - 1) * 3.6 + 0.6 * sin(2 * .pi * (t * 0.6 + p * 0.5))
                        let point = NSPoint(x: x, y: bottom + t * length)
                        if step == 0 { path.move(to: point) } else { path.line(to: point) }
                    }
                    path.lineWidth = 1.2
                    path.lineCapStyle = .round
                    path.lineJoinStyle = .round
                    color.withAlphaComponent(sin(p * .pi)).setStroke()
                    path.stroke()
                }
            }.cgImage
        }
    }

    /// Draws straight into a Retina bitmap, so showing an icon later runs no drawing code.
    private static func render(_ draw: () -> Void) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }
}

// MARK: - UI

struct MenuView: View {
    @ObservedObject var model: AwakeModel
    @ObservedObject var online: StayOnline

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("MacCoffee").font(.system(size: 13, weight: .semibold))
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .font(.system(size: 11)).foregroundStyle(.tertiary)
                Spacer()
                Text(model.isActive ? "On" : "Off").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)

            // Never greyed out: next to a greyed one, the other button looks like the current state.
            HStack(spacing: 8) {
                Button { model.turnEverythingOn() } label: {
                    Text("Turn All On").frame(maxWidth: .infinity)
                }
                Button { model.turnEverythingOff(askForPassword: true) } label: {
                    Text("Turn All Off").frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 4)

            SectionHeader(title: "While the Lid Is Open")
            SettingRow(icon: "moon.zzz.fill", title: "Prevent Sleep",
                       detail: "Mac stays awake when idle", isOn: $model.preventSleep)
            SettingRow(icon: "sun.max.fill", title: "Keep Display On",
                       detail: "Screen won't dim or turn off", isOn: $model.keepDisplayOn)
            SettingRow(icon: "lock.open.fill", title: "Prevent Screen Lock",
                       detail: "No screen saver or idle lock", isOn: $model.preventLock)
            SettingRow(icon: "keyboard", title: "Keep Keyboard Light On",
                       detail: "Backlight won't turn off when idle", isOn: $model.keepKeyboardLight)

            Divider().padding(.vertical, 6)

            SectionHeader(title: "While the Lid Is Closed")
            SettingRow(icon: "laptopcomputer", title: "Stay Awake",
                       detail: "Keeps running. Keyboard light turns off to save battery.",
                       isOn: $model.lidClosedSetting)
            SettingRow(icon: "sun.min.fill", title: "Keep Screen On",
                       detail: model.keepScreenOnWhenClosed ? "Stays on at minimum brightness" : "Turns off to save battery",
                       isOn: $model.keepScreenOnWhenClosed)

            Divider().padding(.vertical, 6)

            SectionHeader(title: "On the Move")
            SettingRow(icon: "wifi", title: "Stay Online", detail: stayOnlineDetail, isOn: $online.isOn)
            if online.isOn {
                SettingRow(icon: "house.fill", title: "Home Wi-Fi", detail: "Always preferred", highlighted: false) {
                    networkPicker("Home Wi-Fi", selection: $online.homeNetwork)
                }
                SettingRow(icon: "personalhotspot", title: "Hotspot", detail: "When away from home", highlighted: false) {
                    networkPicker("Hotspot", selection: $online.hotspotNetwork)
                }
                if !online.canUseWiFiMenu {
                    SettingRow(icon: "hand.raised.fill", title: "Accessibility",
                               detail: "Lets MacCoffee pick your hotspot in the Wi-Fi menu", highlighted: false) {
                        Button("Allow…") { online.openAccessibilitySettings() }
                            .controlSize(.small)
                    }
                }
            }

            Divider().padding(.vertical, 6)

            SettingRow(icon: "timer", title: "Turn Off After",
                       detail: model.offAt.map { "All off at \($0.formatted(date: .omitted, time: .shortened))" }
                           ?? "Stays on until you turn it off",
                       highlighted: model.offAt != nil) {
                Picker("Turn Off After", selection: $model.timerMinutes) {
                    Text("Never").tag(0)
                    Divider()
                    ForEach(AwakeModel.timerChoices, id: \.self) { Text(durationLabel($0)).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
            }
            SettingRow(icon: "battery.25", title: "Low Battery Safety",
                       detail: "Turns everything off at \(AwakeModel.lowBatteryLevel)%", isOn: $model.lowBatteryCutoff)

            Divider().padding(.vertical, 6)

            HStack {
                Toggle("Open at Login", isOn: $model.openAtLogin)
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Quit") {
                    model.restoreNormalSleep(askForPassword: true)
                    NSApp.terminate(nil)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 6)
        }
        .padding(10)
        .frame(width: 320)
        .onAppear {
            model.refresh()
            online.refresh()
        }
    }

    private var stayOnlineDetail: String {
        let home = online.homeNetwork, hotspot = online.hotspotNetwork
        switch online.status {
        case .off: return "Switches to your hotspot when home Wi-Fi drops, and back"
        case .notSetUp: return "Choose your home Wi-Fi and hotspot"
        case .wifiOff: return "Wi-Fi is off"
        case .otherConnection: return "Using a cable or another connection"
        case .onWiFi: return "On Wi-Fi. \(hotspot) takes over if it drops."
        case .onHotspot: return "On \(hotspot). Back to \(home) when it's in reach."
        case .offline: return "Looking for \(home) or \(hotspot)…"
        case .joining(let name): return "Joining \(name)…"
        case .couldNotJoin(let name): return "Couldn't join \(name). Trying again soon."
        }
    }

    /// The remembered networks, plus the chosen one even if macOS has forgotten it.
    private func networkPicker(_ title: String, selection: Binding<String>) -> some View {
        let names = online.savedNetworks.contains(selection.wrappedValue) || selection.wrappedValue.isEmpty
            ? online.savedNetworks : [selection.wrappedValue] + online.savedNetworks
        return Picker(title, selection: selection) {
            Text("Choose…").tag("")
            Divider()
            ForEach(names, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .frame(width: 120)
    }

    private func durationLabel(_ minutes: Int) -> String {
        if minutes < 60 { return "\(minutes) minutes" }
        let hours = minutes / 60
        return hours == 1 ? "1 hour" : "\(hours) hours"
    }
}

struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
    }
}

struct SettingRow<Accessory: View>: View {
    let icon: String
    let title: String
    let detail: String
    let highlighted: Bool
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(highlighted ? Color.white : Color.primary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(highlighted ? Color.accentColor : Color.primary.opacity(0.1)))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            accessory
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }
}

extension SettingRow where Accessory == SwitchToggle {
    init(icon: String, title: String, detail: String, isOn: Binding<Bool>) {
        self.init(icon: icon, title: title, detail: detail, highlighted: isOn.wrappedValue) {
            SwitchToggle(title: title, isOn: isOn)
        }
    }
}

struct SwitchToggle: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(title, isOn: $isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}
