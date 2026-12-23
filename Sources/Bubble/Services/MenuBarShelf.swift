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

/// Why nothing can be tucked; both are for the user to fix in System Settings.
enum ShelfProblem {
    /// Bubble isn't allowed Accessibility.
    case access
    /// macOS isn't showing the divider: System Settings → Menu Bar has a switch for every app's
    /// items. Bubble's may be off, or that of an app macOS has filed Bubble under as well (one it
    /// was once opened from); either one blocks it.
    case blocked

    var settings: URL {
        switch self {
        case .access: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .blocked: URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!
        }
    }
}

/// Tucks menu bar icons away and opens them from the notch.
///
/// macOS has no API for hiding another app's icon. What it does allow is a status item of our
/// own, a divider, that grows wide enough to push everything on its left off the screen.
/// Bubble places it so that every icon the open notch would cover is tucked; ⌘-dragging more
/// icons to the left of it tucks those too.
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
    private static let askedKey = "askedForAccessibility"
    private static let tuckedLength: CGFloat = 10_000
    private static let dividerLength: CGFloat = 12
    private static let arrangeTime: TimeInterval = 30

    private(set) var items: [ShelfItem] = []
    private(set) var isTrusted = AXIsProcessTrusted()
    private(set) var isArranging = false
    private(set) var isBlocked = false
    var problem: ShelfProblem? {
        if !isTrusted { return .access }
        return isBlocked ? .blocked : nil
    }
    /// Where the front app's menus end, and where the icons still in the menu bar begin, in
    /// screen coordinates: the room the collapsed notch has on either side.
    @ObservationIgnored private(set) var menusEnd: CGFloat?
    @ObservationIgnored private(set) var iconsStart: CGFloat?

    @ObservationIgnored private var divider: NSStatusItem?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var trustTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// Set while the divider is being placed. It's briefly gone then, so nothing but turning the
    /// feature off may interrupt this; anything that would scan waits for it to finish.
    @ObservationIgnored private var placeTask: Task<Void, Never>?
    @ObservationIgnored private var blockedTask: Task<Void, Never>?
    @ObservationIgnored private var arrangeTask: Task<Void, Never>?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var crowdTask: Task<Void, Never>?
    @ObservationIgnored private var isEnabled = false
    /// Icons the last placement couldn't get out of the way, so it isn't retried for the same ones.
    @ObservationIgnored private var stuck: Set<String> = []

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
            if !UserDefaults.standard.bool(forKey: Self.askedKey) {
                UserDefaults.standard.set(true, forKey: Self.askedKey)
                requestAccess()
            }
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
            MainActor.assumeIsolated { MenuBarShelf.shared.checkStillTucked() }
        })

        if UserDefaults.standard.bool(forKey: Self.placedKey) {
            installDivider()
            divider?.length = Self.tuckedLength
            scheduleScan(after: 0.6)
        } else {
            place()
        }
    }

    private func stop() {
        for task in [trustTask, scanTask, placeTask, blockedTask, arrangeTask, openTask, crowdTask] { task?.cancel() }
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        placeTask = nil
        stuck = []
        isBlocked = false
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

    private func place() {
        guard placeTask == nil else { return }
        openTask?.cancel()
        scanTask?.cancel()
        placeTask = Task { [weak self] in
            await self?.placeDivider()
            guard let self, !Task.isCancelled else { return }
            self.placeTask = nil
            UserDefaults.standard.set(true, forKey: Self.placedKey)
            self.divider?.length = Self.tuckedLength
            self.scheduleScan(after: 0.6)
        }
    }

    /// Puts the divider just right of every icon the open notch would cover. A saved position
    /// isn't a plain screen coordinate, so this looks for the leftmost one that works.
    private func placeDivider() async {
        // Icons keep their distance from the right edge whatever is left of them, so where they
        // sit with no divider at all is what counts.
        removeDivider()
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        // Icons that were tucked take a moment longer to come back.
        var found = await Self.read(Self.runningApps())
        for _ in 0..<15 where found.contains(where: { $0.x < -50 }) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            found = await Self.read(Self.runningApps())
        }
        guard !Task.isCancelled else { return }
        let covered = found.filter(Self.isCovered)
        guard !covered.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.positionKey)
            installDivider()
            return
        }

        let farLeft = 20_000.0
        if await tucks(covered, from: farLeft) { return }
        var works = 0.0
        var fails = 4000.0
        for _ in 0..<9 where !Task.isCancelled {
            let middle = (works + fails) / 2
            if await tucks(covered, from: middle) { works = middle } else { fails = middle }
        }
        guard !Task.isCancelled else { return }
        await moveDivider(to: works > 0 ? works : farLeft)
    }

    /// Whether every one of these icons is left of the divider when it's at this position.
    private func tucks(_ covered: [RawItem], from position: Double) async -> Bool {
        await moveDivider(to: position)
        let edge = divider?.button?.window?.frame.minX ?? 0
        let ids = Set(covered.map(\.id))
        return await Self.read(covered.map(\.app)).allSatisfy { !ids.contains($0.id) || $0.x < edge }
    }

    /// Between the camera and the open notch's right edge. System icons can't be tucked.
    private static func isCovered(_ item: RawItem) -> Bool {
        let overlay = OverlayWindowController.shared
        return !item.app.isSystem && item.x > overlay.notchMaxX && item.x < overlay.openMaxX
    }

    private func moveDivider(to position: Double) async {
        if let divider { NSStatusBar.system.removeStatusItem(divider) }
        UserDefaults.standard.set(position, forKey: Self.positionKey)
        installDivider()
        try? await Task.sleep(for: .milliseconds(220))
    }

    /// Brings every icon back for a while so they can be ⌘-dragged across the divider.
    func arrange() {
        guard isEnabled, divider != nil, placeTask == nil else { return }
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
        guard divider != nil, !isArranging, placeTask == nil else { return }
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
        // Placing ends with a scan of its own.
        guard placeTask == nil else { return }
        scanTask?.cancel()
        scanTask = Task { [weak self] in await self?.scan(after: delay) }
    }

    private func scan(after delay: TimeInterval) async {
        try? await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, isEnabled else { return }
        guard divider != nil else {
            place()
            return
        }
        let found = await Self.read(Self.runningApps())
        // Mid-open or mid-arrange every icon is on screen, so nothing would look tucked.
        guard !Task.isCancelled, isEnabled, divider?.length == Self.tuckedLength else { return }
        // An icon that turned up under the open notch, right of the divider: place it again.
        let exposed = Set(found.filter(Self.isCovered).map(\.id))
        if exposed.isEmpty { stuck = [] }
        if !exposed.isEmpty, exposed != stuck {
            stuck = exposed
            place()
            return
        }
        // The full-width divider moves whatever is left of it, so if nothing at all moved after it
        // was placed for these icons, it isn't in the menu bar.
        isBlocked = !exposed.isEmpty && !found.contains { $0.x < -50 }
        blockedTask?.cancel()
        if isBlocked { waitUntilAllowed(found.filter(Self.isCovered)) }
        // Icons that are merely switched off sit at x -1; tucked ones are thousands of points out.
        items = found.filter { $0.x < -50 }.sorted { $0.x < $1.x }.map { raw in
            ShelfItem(
                id: raw.id,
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

    /// macOS doesn't announce the switch either, and it only looks at a blocked item again when a
    /// menu bar item is added. So keep adding the divider afresh until it takes effect, right of
    /// every icon so that it's sure to move them, and then place it properly.
    private func waitUntilAllowed(_ exposed: [RawItem]) {
        blockedTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                guard self.placeTask == nil, !self.isArranging else { continue }
                await self.moveDivider(to: 1)
                guard !Task.isCancelled, self.placeTask == nil else { return }
                self.divider?.length = Self.tuckedLength
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                for item in exposed {
                    guard let x = await Self.position(of: item.element), x < -50 else { continue }
                    self.place()
                    return
                }
            }
        }
    }

    /// Notices the switch being turned off while icons are tucked: they come back by themselves,
    /// and leaving System Settings is an app switch.
    private func checkStillTucked() {
        guard let element = items.first?.element, divider?.length == Self.tuckedLength else { return }
        Task { [weak self] in
            guard let x = await Self.position(of: element), x >= -50 else { return }
            self?.scheduleScan(after: 0.6)
        }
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
        var id: String { "\(app.pid)-\(index)" }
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
