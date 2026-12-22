import AppKit
import ApplicationServices
import Observation

/// A menu bar icon that has been tucked away and lives in Bubble's slide-out wing.
struct ShelfItem: Identifiable {
    let id: String
    let name: String
    /// Nil for a bare executable, which only has the generic document icon.
    let icon: NSImage?
    fileprivate let element: AXUIElement
    let pid: pid_t
}

/// Tucks menu bar icons away and opens them from the notch.
///
/// macOS has no API for hiding another app's icon. What it does allow is a status item of our
/// own, a divider, that grows wide enough to push everything on its left off the screen.
/// Icons are chosen the normal macOS way: ⌘-drag them to the left of the divider.
///
/// A tucked icon's menu would open off screen with it, so opening one shrinks the divider,
/// presses the real icon through Accessibility, and tucks it back once its menu has closed.
@MainActor
@Observable
final class MenuBarShelf {
    static let shared = MenuBarShelf()

    private static let dividerName = "BubbleDivider"
    private static let positionKey = "NSStatusItem Preferred Position BubbleDivider"
    private static let placedKey = "menuBarDividerPlaced"
    private static let tuckedLength: CGFloat = 10_000
    private static let dividerLength: CGFloat = 12
    private static let arrangeTime: TimeInterval = 30

    private(set) var items: [ShelfItem] = []
    private(set) var isTrusted = AXIsProcessTrusted()
    private(set) var isArranging = false
    /// Where the front app's menus end, and where the icons still in the menu bar begin, in
    /// screen coordinates: the room the collapsed notch has on either side.
    @ObservationIgnored private(set) var menusEnd: CGFloat?
    @ObservationIgnored private(set) var iconsStart: CGFloat?

    @ObservationIgnored private var divider: NSStatusItem?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var trustTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var arrangeTask: Task<Void, Never>?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var crowdTask: Task<Void, Never>?
    @ObservationIgnored private var isEnabled = false

    private init() {}

    // MARK: On and off

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        enabled ? start() : stop()
    }

    /// Shows the system's Accessibility prompt (only the first time; afterwards it's a no-op).
    func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        isTrusted = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    private func start() {
        isTrusted = AXIsProcessTrusted()
        guard isTrusted else {
            // macOS doesn't announce the grant, so look for it until it arrives.
            trustTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard let self, !Task.isCancelled else { return }
                    if AXIsProcessTrusted() {
                        self.start()
                        return
                    }
                }
            }
            return
        }

        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { MenuBarShelf.shared.scheduleScan(after: 1.5) }
            })
        }
        observers.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MenuBarShelf.shared.checkCrowding() }
        })

        scanTask = Task { [weak self] in
            guard let self else { return }
            if UserDefaults.standard.bool(forKey: Self.placedKey) {
                self.installDivider()
            } else {
                await self.placeDivider()
                guard !Task.isCancelled else { return }
                UserDefaults.standard.set(true, forKey: Self.placedKey)
            }
            self.divider?.length = Self.tuckedLength
            await self.scan(after: 0.6)
        }
    }

    private func stop() {
        for task in [trustTask, scanTask, arrangeTask, openTask, crowdTask] { task?.cancel() }
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        removeDivider()
        items = []
        isArranging = false
        menusEnd = nil
        iconsStart = nil
    }

    // MARK: Divider

    private func installDivider() {
        let item = NSStatusBar.system.statusItem(withLength: Self.dividerLength)
        item.autosaveName = Self.dividerName
        item.button?.image = NSImage(systemSymbolName: "chevron.compact.left", accessibilityDescription: "Bubble divider")
        item.button?.toolTip = "⌘-drag icons to the left of this to tuck them into Bubble"
        divider = item
    }

    /// Removing a status item also forgets its saved position, which has to outlive it.
    private func removeDivider() {
        guard let divider else { return }
        let position = UserDefaults.standard.object(forKey: Self.positionKey)
        NSStatusBar.system.removeStatusItem(divider)
        UserDefaults.standard.set(position, forKey: Self.positionKey)
        self.divider = nil
    }

    /// First run: tucks the icons Bubble covers, without any setup. macOS only lets a new item
    /// go so far left (icons never dragged by hand always stay left of it), so a few neighbours
    /// may be tucked along with them; the user can drag those back out.
    private func placeDivider() async {
        let covered = await Self.read(Self.runningApps()).filter {
            $0.x > 0 && $0.x < OverlayWindowController.shared.readoutsMaxX && !$0.app.isSystem
        }
        guard !Task.isCancelled else { return }
        guard !covered.isEmpty else {
            installDivider()
            return
        }
        // Farthest left first, moving right only if a covered icon is still outside.
        for position in [20_000.0, 4000, 2000, 1000, 500] {
            await moveDivider(to: position)
            guard !Task.isCancelled else { return }
            let edge = divider?.button?.window?.frame.minX ?? 0
            if await Self.read(covered.map(\.app)).allSatisfy({ $0.x < edge }) { return }
        }
    }

    private func moveDivider(to position: Double) async {
        if let divider { NSStatusBar.system.removeStatusItem(divider) }
        UserDefaults.standard.set(position, forKey: Self.positionKey)
        installDivider()
        try? await Task.sleep(for: .milliseconds(220))
    }

    /// Brings every icon back for a while so they can be ⌘-dragged across the divider.
    func arrange() {
        guard isEnabled, divider != nil else { return }
        openTask?.cancel()
        arrangeTask?.cancel()
        isArranging = true
        divider?.length = Self.dividerLength
        arrangeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.arrangeTime))
            guard !Task.isCancelled else { return }
            self?.finishArranging()
        }
    }

    func finishArranging() {
        guard isArranging else { return }
        arrangeTask?.cancel()
        isArranging = false
        divider?.length = Self.tuckedLength
        scheduleScan(after: 0.6)
    }

    // MARK: Opening an icon

    func open(_ item: ShelfItem) {
        guard divider != nil, !isArranging else { return }
        openTask?.cancel()
        openTask = Task { [weak self] in
            guard let self else { return }
            self.divider?.length = Self.dividerLength
            // Wait for the icon to be back on screen; its menu opens wherever it is.
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(30))
                if Task.isCancelled { return }
                if let x = await Self.position(of: item.element), x > 0 { break }
            }
            try? await Task.sleep(for: .milliseconds(60))
            if Task.isCancelled { return }

            let before = Self.windows(of: item.pid)
            await Self.press(item.element)
            // Menus and popovers are new windows of that app. Tuck back once they've gone.
            var waited = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                waited += 1
                let isOpen = !Self.windows(of: item.pid).subtracting(before).isEmpty
                if !isOpen, waited >= 4 { break }
            }
            guard !Task.isCancelled else { return }
            self.divider?.length = Self.tuckedLength
            self.scheduleScan(after: 0.6)
        }
    }

    // MARK: Reading the menu bar

    private func scheduleScan(after delay: TimeInterval) {
        scanTask?.cancel()
        scanTask = Task { [weak self] in await self?.scan(after: delay) }
    }

    private func scan(after delay: TimeInterval) async {
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, isEnabled else { return }
        let found = await Self.read(Self.runningApps())
        // Mid-open or mid-arrange every icon is on screen, so nothing would look tucked.
        guard !Task.isCancelled, isEnabled, divider?.length == Self.tuckedLength else { return }
        // Icons that are merely switched off sit at x -1; tucked ones are thousands of points out.
        items = found.filter { $0.x < -50 }.sorted { $0.x < $1.x }.map { raw in
            ShelfItem(
                id: "\(raw.app.pid)-\(raw.index)",
                name: raw.app.name,
                icon: NSRunningApplication(processIdentifier: raw.app.pid).flatMap { $0.bundleURL?.pathExtension == "app" ? $0.icon : nil },
                element: raw.element,
                pid: raw.app.pid
            )
        }
        let notch = OverlayWindowController.shared.notchMaxX
        iconsStart = found.map(\.x).filter { $0 > notch }.min()
        OverlayWindowController.shared.closedLayoutChanged()
        checkCrowding()
    }

    /// The menus of the app in front change with every app switch, and can run under the notch.
    func checkCrowding() {
        guard isEnabled, isTrusted, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != getpid() else { return }
        let pid = front.processIdentifier
        crowdTask?.cancel()
        crowdTask = Task { [weak self] in
            let end = await Self.menusEnd(of: pid)
            guard let self, !Task.isCancelled, end != self.menusEnd else { return }
            self.menusEnd = end
            OverlayWindowController.shared.closedLayoutChanged()
        }
    }

    private struct App: Sendable {
        let pid: pid_t
        let name: String
        let isSystem: Bool
    }

    private struct RawItem: @unchecked Sendable {
        let app: App
        let index: Int
        let element: AXUIElement
        let x: CGFloat
    }

    private static func runningApps() -> [App] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.processIdentifier > 0, app.processIdentifier != getpid() else { return nil }
            let bundleID = app.bundleIdentifier ?? ""
            let isSystem = ["com.apple.controlcenter", "com.apple.systemuiserver", "com.apple.TextInputMenuAgent"].contains(bundleID)
            return App(pid: app.processIdentifier, name: app.localizedName ?? bundleID, isSystem: isSystem)
        }
    }

    /// Asks every app for its menu bar icons, off the main thread since a busy app can stall.
    private nonisolated static func read(_ apps: [App]) async -> [RawItem] {
        await withTaskGroup(of: [RawItem].self) { group in
            for app in apps {
                group.addTask {
                    let element = AXUIElementCreateApplication(app.pid)
                    AXUIElementSetMessagingTimeout(element, 0.25)
                    guard let bar = AX.element(element, kAXExtrasMenuBarAttribute) else { return [] }
                    return AX.children(bar).enumerated().compactMap { index, child in
                        guard let x = AX.frame(child)?.minX else { return nil }
                        return RawItem(app: app, index: index, element: child, x: x)
                    }
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
    }

    private nonisolated static func menusEnd(of pid: pid_t) async -> CGFloat? {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        guard let bar = AX.element(element, kAXMenuBarAttribute), let last = AX.children(bar).last else { return nil }
        return AX.frame(last)?.maxX
    }

    private nonisolated static func position(of element: AXUIElement) async -> CGFloat? {
        AX.frame(element)?.minX
    }

    /// The app doesn't answer until its menu closes, so the timeout is expected, not an error.
    private nonisolated static func press(_ element: AXUIElement) async {
        AXUIElementSetMessagingTimeout(element, 0.25)
        AXUIElementPerformAction(element, kAXPressAction as CFString)
    }

    private static func windows(of pid: pid_t) -> Set<Int> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid else { return nil }
            return window[kCGWindowNumber as String] as? Int
        })
    }
}

/// The few Accessibility reads the shelf needs.
private enum AX {
    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }

    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = value(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = value(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = value(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return nil }
        return rect
    }
}
