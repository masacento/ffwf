import ApplicationServices
import Cocoa

private let axWindowNumberAttribute = "AXWindowNumber" as CFString

class WindowManager: ObservableObject {
    static let shared = WindowManager()

    @Published var windows: [WindowInfo] = []
    private var isRefreshing = false
    private let refreshLock = NSLock()

    init() {
        setupWorkspaceObservers()
    }

    private func setupWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter

        // Refresh when apps launch
        center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshWindows()
        }

        // Refresh when apps terminate
        center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshWindows()
        }

        // Refresh when apps are activated (windows might become visible)
        center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshWindows()
        }
    }

    func refreshWindows() {
        // Prevent concurrent refreshes
        refreshLock.lock()
        guard !isRefreshing else {
            refreshLock.unlock()
            return
        }
        isRefreshing = true
        refreshLock.unlock()

        print("🔄 WindowManager: Starting window refresh...")

        let excludedBundleIdentifiers = Set(
            AppConfigManager.shared.config.excludedBundleIdentifiers
        )

        // Run window enumeration on background thread for speed
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var newWindows: [WindowInfo] = []

            // Get running applications, filtering out background processes
            let runningApps = NSWorkspace.shared.runningApplications.filter { app in
                // Skip background processes and daemons that never have user windows
                (app.activationPolicy == .regular || app.activationPolicy == .accessory)
                    && !excludedBundleIdentifiers.contains(app.bundleIdentifier ?? "")
            }

            print("  Found \(runningApps.count) running apps to enumerate")

            // Process apps in parallel for speed
            let queue = DispatchQueue(label: "window-enumeration", attributes: .concurrent)
            let group = DispatchGroup()
            let lock = NSLock()

            for app in runningApps {
                group.enter()
                queue.async {
                    defer { group.leave() }
                    let pid = app.processIdentifier
                    let appName = app.localizedName ?? "Unknown"

                    // Use AX API to get windows for this app
                    let axApp = AXUIElementCreateApplication(pid)
                    var windowsRef: CFTypeRef?

                    guard
                        AXUIElementCopyAttributeValue(
                            axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                        let axWindows = windowsRef as? [AXUIElement]
                    else {
                        return
                    }

                    // Get app icon once per app (not per window)
                    let appIcon = app.icon

                    var appWindows: [WindowInfo] = []

                    for axWindow in axWindows {
                        // Get window title
                        var titleRef: CFTypeRef?
                        let title: String
                        if AXUIElementCopyAttributeValue(
                            axWindow, kAXTitleAttribute as CFString, &titleRef) == .success,
                            let axTitle = titleRef as? String
                        {
                            title = axTitle
                        } else {
                            title = ""
                        }

                        // Get window number for stable matching with CGWindowList
                        var windowNumberRef: CFTypeRef?
                        var windowNumber: Int = -1
                        if AXUIElementCopyAttributeValue(
                            axWindow, axWindowNumberAttribute, &windowNumberRef) == .success,
                            let axNumber = windowNumberRef as? NSNumber
                        {
                            windowNumber = axNumber.intValue
                        }

                        // Skip windows without titles and app name
                        guard !title.isEmpty || !appName.isEmpty else { continue }

                        let windowInfo = WindowInfo(
                            id: 0,  // Will be reassigned after sorting
                            title: title,
                            ownerName: appName,
                            processID: pid,
                            windowNumber: windowNumber,
                            icon: appIcon
                        )

                        appWindows.append(windowInfo)
                    }

                    // Thread-safe append
                    lock.lock()
                    newWindows.append(contentsOf: appWindows)
                    lock.unlock()
                }
            }

            // Wait for all apps to be processed
            group.wait()

            // Build Z-order map (frontmost first) from CGWindowList
            var zOrderIndexByKey: [String: Int] = [:]
            var zOrderIndexByTitleKey: [String: Int] = [:]
            if let windowListInfo = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
            {
                for (index, info) in windowListInfo.enumerated() {
                    guard let pid = info[kCGWindowOwnerPID as String] as? Int,
                        let windowNumber = info[kCGWindowNumber as String] as? Int
                    else { continue }
                    let key = "\(pid):\(windowNumber)"
                    if zOrderIndexByKey[key] == nil {
                        zOrderIndexByKey[key] = index
                    }
                    if let windowName = info[kCGWindowName as String] as? String,
                        !windowName.isEmpty
                    {
                        let titleKey = "\(pid):\(windowName)"
                        if zOrderIndexByTitleKey[titleKey] == nil {
                            zOrderIndexByTitleKey[titleKey] = index
                        }
                    }
                }
            }

            // Sort by Z-order, then stable fallback by app/title
            newWindows.sort { lhs, rhs in
                let lhsKey = "\(lhs.processID):\(lhs.windowNumber)"
                let rhsKey = "\(rhs.processID):\(rhs.windowNumber)"
                let lhsTitleKey = "\(lhs.processID):\(lhs.title)"
                let rhsTitleKey = "\(rhs.processID):\(rhs.title)"
                let lhsZ = zOrderIndexByKey[lhsKey] ?? zOrderIndexByTitleKey[lhsTitleKey] ?? Int.max
                let rhsZ = zOrderIndexByKey[rhsKey] ?? zOrderIndexByTitleKey[rhsTitleKey] ?? Int.max

                if lhsZ != rhsZ {
                    return lhsZ < rhsZ
                }

                if lhs.ownerNameLower != rhs.ownerNameLower {
                    return lhs.ownerNameLower < rhs.ownerNameLower
                }

                if lhs.titleLower != rhs.titleLower {
                    return lhs.titleLower < rhs.titleLower
                }

                if lhs.processID != rhs.processID {
                    return lhs.processID < rhs.processID
                }

                return lhs.windowNumber < rhs.windowNumber
            }

            // Reassign IDs after all windows collected
            for (index, window) in newWindows.enumerated() {
                newWindows[index] = WindowInfo(
                    id: index,
                    title: window.title,
                    ownerName: window.ownerName,
                    processID: window.processID,
                    windowNumber: window.windowNumber,
                    icon: window.icon
                )
            }

            print("  ✓ Found \(newWindows.count) total windows")

            // Update on main thread
            DispatchQueue.main.async {
                self.windows = newWindows
                print("  ✓ Published \(newWindows.count) windows to UI")

                // Clear refresh lock
                self.refreshLock.lock()
                self.isRefreshing = false
                self.refreshLock.unlock()
            }
        }
    }

    func activateWindow(_ window: WindowInfo) {

        // Get the application by PID
        let app = NSRunningApplication(processIdentifier: window.processID)
        app?.activate()

        // Use AX API to focus the specific window
        let axApp = AXUIElementCreateApplication(window.processID)
        var windowsRef: CFTypeRef?

        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            == .success,
            let windows = windowsRef as? [AXUIElement]
        {

            // Try to find and focus the specific window
            for axWindow in windows {
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef)
                    == .success,
                    let title = titleRef as? String,
                    title == window.title
                {
                    AXUIElementSetAttributeValue(
                        axWindow, kAXMainAttribute as CFString, true as CFTypeRef)
                    AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
                    return
                }
            }

            // If we didn't find exact match, just raise the first window
            if let firstWindow = windows.first {
                AXUIElementSetAttributeValue(
                    firstWindow, kAXMainAttribute as CFString, true as CFTypeRef)
                AXUIElementPerformAction(firstWindow, kAXRaiseAction as CFString)
            }
        }
    }

    func activateWindowForFunctionKey(functionKeyIndex: Int) {
        guard functionKeyIndex >= 0 else { return }

        let config = AppConfigManager.shared.config
        let key = "F\(functionKeyIndex + 1)"
        guard let targetBundleIdentifier = config.functionKeySwitching[key] else { return }
        guard
            let app = NSRunningApplication.runningApplications(
                withBundleIdentifier: targetBundleIdentifier
            ).first
        else { return }

        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var windowsRef: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
            let windows = windowsRef as? [AXUIElement],
            !windows.isEmpty
        else {
            return
        }

        var currentIndex: Int?
        for (index, axWindow) in windows.enumerated() {
            var mainRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(
                axWindow, kAXMainAttribute as CFString, &mainRef) == .success,
                let isMain = mainRef as? Bool,
                isMain
            {
                currentIndex = index
                break
            }
        }

        if currentIndex == nil {
            for (index, axWindow) in windows.enumerated() {
                var focusedRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(
                    axWindow, kAXFocusedAttribute as CFString, &focusedRef) == .success,
                    let isFocused = focusedRef as? Bool,
                    isFocused
                {
                    currentIndex = index
                    break
                }
            }
        }

        var targetIndex = min(functionKeyIndex, windows.count - 1)
        if let currentIndex, currentIndex == targetIndex, windows.count > 1 {
            targetIndex = (currentIndex + 1) % windows.count
        }
        let targetWindow = windows[targetIndex]

        app.activate(options: [.activateIgnoringOtherApps])
        AXUIElementSetAttributeValue(
            targetWindow, kAXMainAttribute as CFString, true as CFTypeRef)
        AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
    }
}
