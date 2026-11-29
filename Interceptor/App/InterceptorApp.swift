import InterceptorEngine
import SwiftUI

@main
struct InterceptorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    private var viewModel: AppViewModel {
        appDelegate.viewModel
    }

    var body: some Scene {
        Window("Interceptor", id: "main") {
            MainWindowView(viewModel: viewModel, appDelegate: appDelegate)
                .tint(Color("AccentColor"))
        }
        .defaultSize(width: 840, height: 500)
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            InterceptorCommands(viewModel: viewModel, appDelegate: appDelegate)
        }

        Window("Events", id: "events") {
            EventsWindowView(viewModel: viewModel, appDelegate: appDelegate)
                .tint(Color("AccentColor"))
        }
        .defaultSize(width: 740, height: 420)
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        MenuBarExtra {
            MenuBarPopoverView(viewModel: viewModel, appDelegate: appDelegate)
                .tint(Color("AccentColor"))
        } label: {
            MenuBarStatusLabelView(symbolName: menuBarSymbolName, appDelegate: appDelegate)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbolName: String {
        if viewModel.engine.anyBridgeRunning {
            return "waveform.badge.checkmark"
        }
        let hasIssue = viewModel.engine.telemetryByBridgeID.values.contains {
            switch $0.state {
            case .permissionRequired, .error: true
            default: false
            }
        }
        if hasIssue {
            return "exclamationmark.triangle"
        }
        if viewModel.engine.anyBridgeActiveOrPending {
            return "waveform.badge.exclamationmark"
        }
        return "waveform"
    }
}

private struct MenuBarStatusLabelView: View {
    let symbolName: String
    let appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Label {
            Text("Interceptor")
        } icon: {
            Image(systemName: symbolName)
        }
        .onAppear {
            appDelegate.openMainWindowAction = { openWindow(id: "main") }
            appDelegate.openEventsWindowAction = { openWindow(id: "events") }
        }
    }
}

/// Native macOS menu bar commands — routes `⌘,` to the in-window Settings sheet and removes unused `Edit` and `View` menus.
struct InterceptorCommands: Commands {
    @Bindable var viewModel: AppViewModel
    let appDelegate: AppDelegate

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                appDelegate.showMainWindow(openSettings: true)
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("Check for Updates…") {
                appDelegate.showMainWindow(openSettings: true)
                viewModel.checkForUpdates()
            }
        }

        CommandGroup(replacing: .undoRedo) {}
        CommandGroup(replacing: .pasteboard) {}
        CommandGroup(replacing: .textEditing) {}
        CommandGroup(replacing: .textFormatting) {}
        CommandGroup(replacing: .sidebar) {}
        CommandGroup(replacing: .toolbar) {}

        CommandGroup(after: .newItem) {
            Button("New Virtual Bridge") {
                viewModel.addBridge()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("Add Channel") {
                viewModel.addChannelToSelectedBridge()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(viewModel.selectedBridge == nil)

            Divider()

            Button("Refresh Audio Interfaces") {
                viewModel.refreshDevices()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        }

        CommandMenu("Bridge") {
            let isSelectedActive = viewModel.selectedBridge.map { viewModel.engine.isBridgeActiveOrPending($0.id) } ?? false
            let canStartSelected = viewModel.selectedBridge.map { viewModel.engine.canStartBridge($0.id) } ?? false

            Button(isSelectedActive ? "Stop Bridge" : "Start Bridge") {
                viewModel.toggleSelectedBridge()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!canStartSelected && !isSelectedActive)

            Button("Stop All Bridges") {
                viewModel.stopAllBridges()
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(!viewModel.engine.anyBridgeActiveOrPending)

            Divider()

            Button(viewModel.isBridgeInfoPresented ? "Hide Bridge Info" : "Show Bridge Info") {
                viewModel.isBridgeInfoPresented.toggle()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(viewModel.selectedBridge == nil)

            Divider()

            Button("Events") {
                appDelegate.showEventsWindow()
            }
            .keyboardShortcut("e", modifiers: .command)
        }
    }
}
