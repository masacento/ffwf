import Carbon
import SwiftUI

@main
struct FFWFApp: App {
    static let version = "1.2.0"

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private let searchHotkeyID: UInt32 = 1
    private let functionKeyHotkeyBaseID: UInt32 = 10
    private let functionKeyCodes: [UInt32] = [
        UInt32(kVK_F1),
        UInt32(kVK_F2),
        UInt32(kVK_F3),
        UInt32(kVK_F4),
        UInt32(kVK_F5),
    ]

    var statusItem: NSStatusItem?
    var searchWindow: NSWindow?
    var settingsWindow: NSWindow?
    var aboutWindow: NSWindow?
    var eventMonitor: Any?
    var hotkeyRef: EventHotKeyRef?
    var hotkeyEventHandler: EventHandlerRef?
    var functionKeyHotkeyRefs: [EventHotKeyRef?] = Array(repeating: nil, count: 5)
    var menu: NSMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Listen for hotkey changes
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotkeyDidChange),
            name: .hotkeyChanged,
            object: nil
        )
        // Create status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(
                systemSymbolName: "magnifyingglass.circle",
                accessibilityDescription: "FFWF Window Finder")
            button.action = #selector(handleStatusItemClick)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            // Update tooltip with current hotkey
            updateTooltip()
        }

        // Create menu for right-click (but don't assign it yet)
        menu = NSMenu()
        menu?.addItem(
            NSMenuItem(title: "About FFWF", action: #selector(showAbout), keyEquivalent: ""))
        menu?.addItem(NSMenuItem.separator())
        menu?.addItem(
            NSMenuItem(title: "Settings...", action: #selector(showSettings), keyEquivalent: ","))
        menu?.addItem(NSMenuItem.separator())
        menu?.addItem(
            NSMenuItem(
                title: "Quit FFWF", action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q"))

        // Create search window
        configureSearchWindow()

        // Register global hotkeys (search + Finder swap)
        registerGlobalHotkeys()

        // Don't show in Dock
        NSApp.setActivationPolicy(.accessory)

        // Check for required permissions
        checkAccessibilityPermission()

        // Start loading windows immediately at startup
        WindowManager.shared.refreshWindows()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    func checkAccessibilityPermission() {
        // Check if we have accessibility permission
        let trusted = AXIsProcessTrusted()

        if !trusted {
            // Show alert after a short delay to ensure the app is fully loaded
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                let alert = NSAlert()
                alert.messageText = "Accessibility Permission Required"
                alert.informativeText = """
                    FFWF needs Accessibility permission to function properly.

                    Without this permission, FFWF cannot:
                    • Read the list of open windows
                    • Switch between windows
                    • Display window titles

                    Please grant Accessibility permission in System Settings.
                    """
                alert.alertStyle = .warning
                alert.addButton(withTitle: "Open System Settings")
                alert.addButton(withTitle: "Quit")

                let response = alert.runModal()

                if response == .alertFirstButtonReturn {
                    // Open System Settings to Accessibility
                    NSWorkspace.shared.open(
                        URL(
                            string:
                                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
                        )!)

                    // Show follow-up instructions
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        let followUp = NSAlert()
                        followUp.messageText = "Enable FFWF in Accessibility"
                        followUp.informativeText = """
                            1. Click the lock icon and enter your password
                            2. Find "FFWF" in the list
                            3. Toggle the switch ON
                            4. Quit and relaunch FFWF

                            FFWF will continue running in the background, but won't work until you grant permission and restart.
                            """
                        followUp.alertStyle = .informational
                        followUp.addButton(withTitle: "OK")
                        followUp.runModal()
                    }
                } else {
                    // User chose to quit
                    NSApp.terminate(nil)
                }
            }
        }
    }

    @objc func handleStatusItemClick(_ sender: Any?) {
        // Check if this is a right click
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            // Show menu for right-click
            if let button = statusItem?.button, let menu = menu {
                statusItem?.menu = menu
                button.performClick(nil)
                statusItem?.menu = nil
            }
            return
        }

        // Left-click: toggle popover
        togglePopover()
    }

    func togglePopover() {
        if let window = searchWindow, window.isVisible {
            hidePopover()
        } else {
            showPopover()
        }
    }

    func showPopover() {
        guard let window = searchWindow else { return }
        centerSearchWindow(window)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func hidePopover() {
        searchWindow?.orderOut(nil)
    }

    func registerGlobalHotkeys() {
        // Unregister existing hotkey if any
        if let existingRef = hotkeyRef {
            UnregisterEventHotKey(existingRef)
            hotkeyRef = nil
        }

        for index in 0..<functionKeyHotkeyRefs.count {
            if let existingRef = functionKeyHotkeyRefs[index] {
                UnregisterEventHotKey(existingRef)
                functionKeyHotkeyRefs[index] = nil
            }
        }

        // Remove existing event handler if any
        if let existingHandler = hotkeyEventHandler {
            RemoveEventHandler(existingHandler)
            hotkeyEventHandler = nil
        }

        // Get hotkey from settings
        let hotkey = HotkeySettings.shared.hotkey

        var hotKeyID = EventHotKeyID()
        hotKeyID.id = searchHotkeyID
        hotKeyID.signature = 0x4646_4657  // 'FFFW' as OSType

        var eventType = EventTypeSpec()
        eventType.eventClass = OSType(kEventClassKeyboard)
        eventType.eventKind = OSType(kEventHotKeyPressed)

        var handler: EventHandlerRef?
        InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, theEvent, userData) -> OSStatus in
                guard
                    let userData = userData,
                    let theEvent = theEvent
                else { return noErr }

                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    theEvent,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )

                guard status == noErr else { return noErr }

                let appDelegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    appDelegate.handleHotkey(id: hotKeyID.id)
                }

                return noErr
            }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)

        hotkeyEventHandler = handler

        RegisterEventHotKey(
            hotkey.keyCode, hotkey.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotkeyRef)

        for index in 0..<functionKeyCodes.count {
            var functionHotKeyID = EventHotKeyID()
            functionHotKeyID.id = functionKeyHotkeyBaseID + UInt32(index)
            functionHotKeyID.signature = 0x4646_4657  // 'FFFW' as OSType

            let keyCode = functionKeyCodes[index]
            RegisterEventHotKey(
                keyCode,
                0,
                functionHotKeyID,
                GetApplicationEventTarget(),
                0,
                &functionKeyHotkeyRefs[index]
            )
        }
    }

    @objc func hotkeyDidChange() {
        registerGlobalHotkeys()
        updateTooltip()
    }

    private func handleHotkey(id: UInt32) {
        switch id {
        case searchHotkeyID:
            togglePopover()
        case functionKeyHotkeyBaseID..<(functionKeyHotkeyBaseID + UInt32(functionKeyCodes.count)):
            let index = Int(id - functionKeyHotkeyBaseID)
            WindowManager.shared.activateWindowForFunctionKey(functionKeyIndex: index)
        default:
            break
        }
    }

    func updateTooltip() {
        let hotkey = HotkeySettings.shared.hotkey
        let tooltip = "FFWF - Fast Fuzzy Window Finder (\(hotkey.displayString))"

        if let button = statusItem?.button {
            button.toolTip = tooltip
            button.setAccessibilityLabel("FFWF Window Finder")
            button.setAccessibilityHelp(
                "Click to search and switch windows, or press \(hotkey.displayString)")
        }
    }

    @objc func showSettings() {
        // Create or show settings window
        if settingsWindow == nil {
            let settingsView = SettingsView()
            let hostingController = NSHostingController(rootView: settingsView)

            let window = NSWindow(contentViewController: hostingController)
            window.title = "FFWF Settings"
            window.styleMask = [.titled, .closable]
            window.center()
            window.setFrameAutosaveName("SettingsWindow")

            settingsWindow = window
        }

        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showAbout() {
        // Create or show about window
        if aboutWindow == nil {
            let aboutView = AboutView(version: FFWFApp.version)
            let hostingController = NSHostingController(rootView: aboutView)

            let window = NSWindow(contentViewController: hostingController)
            window.title = "About FFWF"
            window.styleMask = [.titled, .closable]
            window.center()
            window.setFrameAutosaveName("AboutWindow")

            aboutWindow = window
        }

        aboutWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    @objc private func appDidResignActive() {
        hidePopover()
    }

    private func configureSearchWindow() {
        if searchWindow != nil { return }

        let contentView = ContentView(hideWindow: hidePopover)
        let hostingController = NSHostingController(rootView: contentView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "FFWF"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.setContentSize(NSSize(width: 600, height: 400))

        searchWindow = window
    }

    private func centerSearchWindow(_ window: NSWindow) {
        let size = window.frame.size
        let screen = screenForCurrentPointer() ?? NSScreen.main
        let screenFrame = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame

        let origin = NSPoint(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.midY - size.height / 2
        )
        window.setFrameOrigin(origin)
    }

    private func screenForCurrentPointer() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouseLocation) }
    }
}
