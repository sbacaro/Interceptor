import AppKit
import CoreServices
import Foundation
import SwiftUI

/// AppKit delegate managing:
/// - Menu Bar-first launch at login: starts silently in the Menu Bar (`.accessory`, no Dock icon,
///   no open windows) when launched at login or in the background, and opens the main window only
///   on explicit user launch or reopen.
/// - Multi-window Dock visibility lifecycle: appears in the Dock (`.regular`) exclusively while at
///   least one app window (`Main` or `Events`) is open or miniaturized, and closes to Menu Bar
///   (`.accessory`) immediately when all app windows close.
/// - Deterministic Core Audio teardown on app termination.
/// - Clean top macOS menu bar by pruning unused `Edit`, `Format`, and `View` top-level menus.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let viewModel: AppViewModel

    /// Closure registered by SwiftUI (`openWindow(id: "main")`) to reopen the primary window.
    var openMainWindowAction: (() -> Void)?

    /// Closure registered by SwiftUI (`openWindow(id: "events")`) to reopen the diagnostic Events window.
    var openEventsWindowAction: (() -> Void)?

    var activeEventsWindow: NSWindow? {
        eventsWindow
    }

    private weak var mainWindow: NSWindow?
    private var mainWindowObservers: [NSObjectProtocol] = []
    private weak var eventsWindow: NSWindow?
    private var eventsWindowObservers: [NSObjectProtocol] = []
    private var mainMenuObserver: NSObjectProtocol?
    private var closingWindowIDs: Set<ObjectIdentifier> = []
    private var pendingAccessoryTransition = false
    private var isOpeningWindow = false
    private var pendingOpenSettings = false

    private static let prunedMenuTitles: Set<String> = ["Edit", "Format", "View"]

    override convenience init() {
        self.init(viewModel: AppViewModel())
    }

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    /// Determines whether this launch was an interactive user launch that should open the main window (`true`),
    /// or an automatic Login Item / background launch that should stay only in the Menu Bar (`false`).
    static func shouldOpenMainWindowOnLaunch(
        appleEvent: NSAppleEventDescriptor?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        if arguments.contains("--background") || arguments.contains("--launched-at-login") {
            return false
        }

        if environment["XCTestConfigurationFilePath"] != nil {
            return false
        }

        if let appleEvent {
            guard appleEvent.eventClass == AEEventClass(kCoreEventClass) else {
                return false
            }

            let eventID = appleEvent.eventID
            if eventID == AEEventID(kAEReopenApplication) {
                return true
            }

            guard eventID == AEEventID(kAEOpenApplication) else {
                return false
            }

            if let propData = appleEvent.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) {
                let enumCode = propData.enumCodeValue
                let typeCode = propData.typeCodeValue
                let launchCode = enumCode != 0 ? enumCode : typeCode
                if launchCode == OSType(keyAELaunchedAsLogInItem) ||
                    launchCode == OSType(keyAELaunchedAsServiceItem) {
                    return false
                }
            }

            return true
        }

        // Direct launches from Xcode (`⌘R`) may not carry a LaunchServices AppleEvent.
        if environment["__XCODE_BUILT_PRODUCTS_DIR_PATHS"] != nil ||
            environment["IDE_DISABLED_OS_ACTIVITY_DT_MODE"] != nil {
            return true
        }

        return false
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Login launch is managed exclusively via SMAppService.mainApp ("Open Interceptor at login").
        // Disabling AppKit login session relaunch prevents macOS "Reopen windows when logging back in"
        // from relaunching Interceptor with foreground windows at boot.
        NSApp.disableRelaunchOnLogin()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let shouldOpenWindow = Self.shouldOpenMainWindowOnLaunch(
            appleEvent: NSAppleEventManager.shared().currentAppleEvent
        )

        pruneUnusedTopLevelMenus()
        installMainMenuObserver()

        if shouldOpenWindow {
            showMainWindow(openSettings: false)
        } else {
            ensureAccessoryActivationPolicyIfNoWindowsOpen()
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pruneUnusedTopLevelMenus()
            self.installMainMenuObserver()
            if !shouldOpenWindow {
                self.ensureAccessoryActivationPolicyIfNoWindowsOpen()
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        pruneUnusedTopLevelMenus()
        viewModel.refreshLaunchAtLoginStatus()
        syncMainWindowVisibility()
        syncEventsWindowVisibility()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Closing all windows keeps Interceptor alive in the Menu Bar so active audio bridges stay uninterrupted.
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Reopening Interceptor from /Applications, Spotlight, or a pinned Dock icon restores the main window
        // whenever neither Main nor Events is currently visible on screen (ignoring MenuBarExtra status windows).
        if !hasVisibleUserWindow {
            showMainWindow(openSettings: false)
            return false
        }
        ensureRegularActivationPolicy()
        NSApp.activate()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeObservers(&mainWindowObservers)
        removeObservers(&eventsWindowObservers)
        if let observer = mainMenuObserver {
            NotificationCenter.default.removeObserver(observer)
            mainMenuObserver = nil
        }
        viewModel.shutdown()
    }

    // MARK: - Window & Dock Visibility

    /// Registers the primary SwiftUI window so we observe ONLY its lifecycle events
    /// (close, miniaturize, occlusion, key focus) and completely suspend UI meter polling when hidden.
    func registerMainWindow(_ window: NSWindow) {
        closingWindowIDs.remove(ObjectIdentifier(window))
        pendingAccessoryTransition = false
        if mainWindow !== window {
            removeObservers(&mainWindowObservers)
            mainWindow = window

            let nc = NotificationCenter.default
            mainWindowObservers = [
                nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        self?.handleMainWindowWillClose(window)
                    }
                },
                nc.addObserver(forName: NSWindow.willMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.viewModel.setMainWindowVisible(false)
                    }
                },
                nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        if let window {
                            self?.closingWindowIDs.remove(ObjectIdentifier(window))
                        }
                        self?.ensureRegularActivationPolicy()
                        self?.syncMainWindowVisibility()
                    }
                },
                nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.syncMainWindowVisibility()
                    }
                },
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        if let window {
                            self?.closingWindowIDs.remove(ObjectIdentifier(window))
                        }
                        self?.ensureRegularActivationPolicy()
                        self?.syncMainWindowVisibility()
                    }
                }
            ]
        }

        ensureRegularActivationPolicy()
        syncMainWindowVisibility()

        if pendingOpenSettings {
            pendingOpenSettings = false
            viewModel.isSettingsPresented = true
        }
    }

    /// Registers the dedicated diagnostic Events window so we observe its lifecycle events
    /// and sync `eventLog.isEventsWindowVisible` plus multi-window Dock visibility.
    func registerEventsWindow(_ window: NSWindow) {
        closingWindowIDs.remove(ObjectIdentifier(window))
        pendingAccessoryTransition = false
        if eventsWindow !== window {
            removeObservers(&eventsWindowObservers)
            eventsWindow = window

            let nc = NotificationCenter.default
            eventsWindowObservers = [
                nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        self?.handleEventsWindowWillClose(window)
                    }
                },
                nc.addObserver(forName: NSWindow.willMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.viewModel.engine.eventLog.isEventsWindowVisible = false
                    }
                },
                nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        if let window {
                            self?.closingWindowIDs.remove(ObjectIdentifier(window))
                        }
                        self?.ensureRegularActivationPolicy()
                        self?.syncEventsWindowVisibility()
                    }
                },
                nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.syncEventsWindowVisibility()
                    }
                },
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    Task { @MainActor [weak self, weak window] in
                        if let window {
                            self?.closingWindowIDs.remove(ObjectIdentifier(window))
                        }
                        self?.ensureRegularActivationPolicy()
                        self?.syncEventsWindowVisibility()
                    }
                }
            ]
        }

        ensureRegularActivationPolicy()
        syncEventsWindowVisibility()
    }

    /// Restores Dock presence, opens or focuses the main window, and optionally presents the Settings sheet.
    func showMainWindow(openSettings: Bool = false) {
        pendingAccessoryTransition = false
        isOpeningWindow = true
        if openSettings {
            pendingOpenSettings = true
        }
        if let window = mainWindow {
            closingWindowIDs.remove(ObjectIdentifier(window))
        }
        ensureRegularActivationPolicy()

        let needsSceneOpen = mainWindow.map { !$0.isVisible && !$0.isMiniaturized } ?? true
        if needsSceneOpen {
            requestOpenMainWindow()
        }

        if let window = mainWindow {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }

        NSApp.activate()
        pruneUnusedTopLevelMenus()
        viewModel.setMainWindowVisible(true)

        if openSettings, mainWindow != nil {
            pendingOpenSettings = false
            viewModel.isSettingsPresented = true
        }

        // Follow up on the next runloop turn after `.accessory -> .regular` or scene creation to ensure key focus.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.mainWindow == nil {
                self.requestOpenMainWindow()
            }
            self.pruneUnusedTopLevelMenus()
            if let window = self.mainWindow {
                self.closingWindowIDs.remove(ObjectIdentifier(window))
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate()
            self.syncMainWindowVisibility()
            if self.pendingOpenSettings || openSettings {
                self.pendingOpenSettings = false
                self.viewModel.isSettingsPresented = true
            }
            self.isOpeningWindow = false
        }
    }

    /// Restores Dock presence if needed and opens or focuses the dedicated Events diagnostic window (`⌘E`).
    func showEventsWindow() {
        pendingAccessoryTransition = false
        isOpeningWindow = true
        if let window = eventsWindow {
            closingWindowIDs.remove(ObjectIdentifier(window))
        }
        ensureRegularActivationPolicy()

        let needsSceneOpen = eventsWindow.map { !$0.isVisible && !$0.isMiniaturized } ?? true
        if needsSceneOpen {
            requestOpenEventsWindow()
        }

        if let window = eventsWindow {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }

        NSApp.activate()
        pruneUnusedTopLevelMenus()
        viewModel.engine.eventLog.isEventsWindowVisible = true

        // Follow up on the next runloop turn after `.accessory -> .regular` or first-open to ensure key focus.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.eventsWindow == nil {
                self.requestOpenEventsWindow()
            }
            self.pruneUnusedTopLevelMenus()
            if let window = self.eventsWindow {
                self.closingWindowIDs.remove(ObjectIdentifier(window))
                if window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate()
            self.syncEventsWindowVisibility()
            self.isOpeningWindow = false
        }
    }

    private func requestOpenMainWindow() {
        if let openMainWindowAction {
            openMainWindowAction()
        } else {
            EnvironmentValues().openWindow(id: "main")
        }
    }

    private func requestOpenEventsWindow() {
        if let openEventsWindowAction {
            openEventsWindowAction()
        } else {
            EnvironmentValues().openWindow(id: "events")
        }
    }

    private var hasVisibleUserWindow: Bool {
        isWindowVisibleAndUnminiaturized(mainWindow) || isWindowVisibleAndUnminiaturized(eventsWindow)
    }

    private var hasOpenOrMiniaturizedUserWindow: Bool {
        isWindowOpenOrMiniaturized(mainWindow) || isWindowOpenOrMiniaturized(eventsWindow)
    }

    private func isWindowVisibleAndUnminiaturized(_ window: NSWindow?) -> Bool {
        guard let window, !closingWindowIDs.contains(ObjectIdentifier(window)) else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    private func isWindowOpenOrMiniaturized(_ window: NSWindow?) -> Bool {
        guard let window, !closingWindowIDs.contains(ObjectIdentifier(window)) else { return false }
        return window.isVisible || window.isMiniaturized
    }

    private func ensureRegularActivationPolicy() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            pruneUnusedTopLevelMenus()
        }
    }

    private func ensureAccessoryActivationPolicyIfNoWindowsOpen() {
        guard !isOpeningWindow, !hasOpenOrMiniaturizedUserWindow else { return }
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func syncMainWindowVisibility() {
        guard let window = mainWindow else {
            viewModel.setMainWindowVisible(false)
            return
        }
        if !window.isVisible && !window.isMiniaturized {
            closingWindowIDs.remove(ObjectIdentifier(window))
        }
        let visibleOnScreen = window.isVisible &&
            !window.isMiniaturized &&
            window.occlusionState.contains(.visible)
        viewModel.setMainWindowVisible(visibleOnScreen)
    }

    private func syncEventsWindowVisibility() {
        guard let window = eventsWindow else {
            viewModel.engine.eventLog.isEventsWindowVisible = false
            return
        }
        if !window.isVisible && !window.isMiniaturized {
            closingWindowIDs.remove(ObjectIdentifier(window))
        }
        let visibleOnScreen = window.isVisible &&
            !window.isMiniaturized &&
            (window.occlusionState.contains(.visible) || window.isKeyWindow)
        viewModel.engine.eventLog.isEventsWindowVisible = visibleOnScreen
    }

    private func handleMainWindowWillClose(_ window: NSWindow?) {
        if let window {
            closingWindowIDs.insert(ObjectIdentifier(window))
        }
        pendingOpenSettings = false
        viewModel.setMainWindowVisible(false)
        viewModel.isSettingsPresented = false
        viewModel.isBridgeInfoPresented = false
        scheduleAccessoryPolicyTransitionIfNoWindowsVisible(closingWindow: window)
    }

    private func handleEventsWindowWillClose(_ window: NSWindow?) {
        if let window {
            closingWindowIDs.insert(ObjectIdentifier(window))
        }
        viewModel.engine.eventLog.isEventsWindowVisible = false
        scheduleAccessoryPolicyTransitionIfNoWindowsVisible(closingWindow: window)
    }

    private func scheduleAccessoryPolicyTransitionIfNoWindowsVisible(closingWindow: NSWindow?) {
        pendingAccessoryTransition = true

        // Switch to accessory policy on the next runloop tick only if neither Main nor Events remains
        // visible or miniaturized, so closing one window keeps an open or minimized other window in the Dock.
        DispatchQueue.main.async { [weak self, weak closingWindow] in
            guard let self else { return }
            defer {
                if let closingWindow, !closingWindow.isVisible {
                    self.closingWindowIDs.remove(ObjectIdentifier(closingWindow))
                }
            }
            guard self.pendingAccessoryTransition, !self.isOpeningWindow else { return }
            self.pendingAccessoryTransition = false
            self.ensureAccessoryActivationPolicyIfNoWindowsOpen()
        }
    }

    private func removeObservers(_ observers: inout [NSObjectProtocol]) {
        let nc = NotificationCenter.default
        for observer in observers {
            nc.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func installMainMenuObserver() {
        guard mainMenuObserver == nil, let mainMenu = NSApp.mainMenu else { return }
        mainMenuObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didAddItemNotification,
            object: mainMenu,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneUnusedTopLevelMenus()
            }
        }
    }

    private func pruneUnusedTopLevelMenus() {
        guard let mainMenu = NSApp.mainMenu else { return }
        for index in mainMenu.items.indices.reversed() where index > 0 {
            let item = mainMenu.items[index]
            let isEmptySubmenu = item.submenu?.items.isEmpty == true
            if Self.prunedMenuTitles.contains(item.title) || isEmptySubmenu {
                mainMenu.removeItem(at: index)
            }
        }
    }
}
