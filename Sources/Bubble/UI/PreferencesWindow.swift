import AppKit
import SwiftUI

@MainActor
final class PreferencesWindowController {
    static let shared = PreferencesWindowController()

    private var window: NSWindow?

    private init() {}

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        // Bubble is an accessory app, so it must activate itself for the window to take focus.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: PreferencesView(prefs: .shared, shelf: .shared)))
        window.styleMask = [.titled, .closable]
        window.title = "Bubble"
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}

private struct PreferencesView: View {
    @Bindable var prefs: Preferences
    let shelf: MenuBarShelf

    var body: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(
                    get: { prefs.launchAtLogin },
                    set: { prefs.setLaunchAtLogin($0) }
                ))
                Picker("Refresh", selection: $prefs.refreshInterval) {
                    ForEach(Preferences.refreshOptions, id: \.self) { seconds in
                        Text(seconds == 1 ? "Every second" : "Every \(Int(seconds)) seconds").tag(seconds)
                    }
                }
            }

            Section("Notch") {
                Toggle("Open on hover", isOn: $prefs.openOnHover)
                Toggle("Haptic feedback", isOn: $prefs.haptics)
            }

            Section {
                Toggle("Quick terminal", isOn: $prefs.terminalEnabled)
            } footer: {
                Text("A terminal tab in the notch. Turning it off ends its shell.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Menu bar icons in the notch", isOn: Binding(
                    get: { prefs.menuBarShelf },
                    set: { enabled in
                        prefs.menuBarShelf = enabled
                        if enabled { shelf.requestAccess() }
                    }
                ))
                if prefs.menuBarShelf {
                    Toggle("Keep icons showing", isOn: $prefs.shelfStaysOut)
                    if shelf.isBlocked {
                        LabeledContent {
                            Button("Open Settings…") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!)
                            }
                        } label: {
                            Text("Blocked by macOS")
                            Text("Under Allow in the Menu Bar, turn on Bubble and any app you've opened it from, such as a code editor or terminal.")
                        }
                    } else if shelf.isTrusted {
                        LabeledContent(shelf.isArranging ? "⌘-drag icons left of the ‹" : "Tucked icons: \(shelf.items.count)") {
                            Button(shelf.isArranging ? "Done" : "Arrange…") {
                                shelf.isArranging ? shelf.finishArranging() : shelf.arrange()
                            }
                        }
                    } else {
                        LabeledContent("Needs Accessibility access") {
                            Button("Open Settings…") {
                                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                            }
                        }
                    }
                }
            } footer: {
                Text("Icons the open notch would cover move to its right side, three at a time; swipe sideways for the rest. When an app's menus need the left side, its readouts move to the right.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Compact view") {
                Toggle("Battery time", isOn: $prefs.showBatteryTime)
                Toggle("CPU core temperature", isOn: $prefs.showTemperature)
            }

            Section {
                Picker("Display", selection: $prefs.display) {
                    ForEach(DisplayChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
            } footer: {
                Text("⌃⌥⌘B opens or closes Bubble.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Spacer()
                    Button("Quit Bubble") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
    }
}
