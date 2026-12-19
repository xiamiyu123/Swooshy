import AppKit
import Carbon.HIToolbox

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var globalHotKeyController: GlobalHotKeyController?
    private var settingsWindowController: SettingsWindowController?
    private var welcomeWindowController: WelcomeWindowController?
    private var dockGestureController: DockGestureController?
    private var isFinalizingTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchOptions = LaunchOptions()
        let hadDebugLoggingBeforeReset = DebugLog.isEnabled
        if hadDebugLoggingBeforeReset {
            DebugLog.info(DebugLog.app, "Swooshy launch sequence started")
            if launchOptions.resetUserConfiguration {
                DebugLog.info(
                    DebugLog.app,
                    "Launch argument \(LaunchOptions.resetUserConfigurationArgument) detected; resetting user configuration"
                )
            }
            if launchOptions.clearCache {
                DebugLog.info(
                    DebugLog.app,
                    "Launch argument \(LaunchOptions.clearCacheArgument) detected; clearing persisted caches"
                )
            }
        }
        launchOptions.apply()

        let settingsStore = SettingsStore()
        if !hadDebugLoggingBeforeReset {
            DebugLog.info(DebugLog.app, "Swooshy launch sequence started")
        }
        DebugLog.info(DebugLog.app, "Debug log file path: \(DebugLog.logFilePathDescription)")
        let permissionManager = AccessibilityPermissionManager()
        let hotKeyRegistrationStatusStore = HotKeyRegistrationStatusStore()
        let windowRegistry = WindowRegistry()
        let dockTargetResolver = DockTargetResolver(registry: windowRegistry)
        let windowManager = WindowManager(
            registry: windowRegistry,
            dockTargetResolver: dockTargetResolver,
            settingsStore: settingsStore
        )
        let layoutEngine = WindowLayoutEngine()
        let windowActionRunner = WindowActionRunner(
            windowManager: windowManager,
            layoutEngine: layoutEngine
        )
        let alertPresenter = AppAlertPresenter()
        let gestureTargetCaptureController = GestureTargetCaptureController()
        let launchAtLoginController = LaunchAtLoginController()
        let gestureFeedbackPresenter = GestureFeedbackController(settingsStore: settingsStore)
        let dockGestureController = DockGestureController(
            windowManager: windowManager,
            registry: windowRegistry,
            dockTargetResolver: dockTargetResolver,
            layoutEngine: layoutEngine,
            alertPresenter: alertPresenter,
            gestureFeedbackPresenter: gestureFeedbackPresenter,
            settingsStore: settingsStore,
            gestureTargetCaptureController: gestureTargetCaptureController
        )
        let settingsWindowController = SettingsWindowController(
            settingsStore: settingsStore,
            hotKeyRegistrationStatusStore: hotKeyRegistrationStatusStore,
            gestureTargetCaptureController: gestureTargetCaptureController,
            launchAtLoginController: launchAtLoginController,
            previewUpdateAvailable: launchOptions.previewUpdateAvailable,
            showGestureTriggerRegions: { [weak dockGestureController] settingsWindowFrame in
                dockGestureController?.showGestureTriggerRegions(settingsWindowFrame: settingsWindowFrame)
            },
            startGestureTargetCapture: { [weak dockGestureController] in
                dockGestureController?.startGestureTargetCapture()
            },
            cancelGestureTargetCapture: { [weak dockGestureController] in
                dockGestureController?.cancelGestureTargetCapture()
            },
            onPointerInsideChanged: { [weak dockGestureController] isInside in
                dockGestureController?.setSettingsWindowHoverSuppressed(isInside)
            },
            onShortcutRecordingChanged: { [weak self] isRecording in
                self?.globalHotKeyController?.setSuspendedForShortcutRecording(isRecording)
            }
        )
        let welcomeWindowController = WelcomeWindowController(
            settingsStore: settingsStore,
            permissionManager: permissionManager,
            launchAtLoginController: launchAtLoginController,
            onOpenSettings: { [weak settingsWindowController] in
                settingsWindowController?.show()
            }
        )

        self.settingsWindowController = settingsWindowController
        self.welcomeWindowController = welcomeWindowController

        statusBarController = StatusBarController(
            permissionManager: permissionManager,
            windowActionRunner: windowActionRunner,
            alertPresenter: alertPresenter,
            settingsStore: settingsStore,
            hotKeyRegistrationStatusStore: hotKeyRegistrationStatusStore,
            settingsWindowController: settingsWindowController,
            welcomeWindowController: welcomeWindowController
        )

        globalHotKeyController = GlobalHotKeyController(
            windowActionRunner: windowActionRunner,
            alertPresenter: alertPresenter,
            settingsStore: settingsStore,
            registrationStatusStore: hotKeyRegistrationStatusStore
        )

        self.dockGestureController = dockGestureController

        if launchOptions.previewHotKeyRegistrationFailure {
            let previewAction = WindowAction.center
            hotKeyRegistrationStatusStore.recordFailure(
                HotKeyRegistrationFailure(
                    action: previewAction,
                    binding: settingsStore.hotKeyBinding(for: previewAction),
                    status: OSStatus(eventHotKeyExistsErr)
                )
            )
            settingsWindowController.showShortcuts()
            DebugLog.info(
                DebugLog.app,
                "Launch argument \(LaunchOptions.previewHotKeyRegistrationFailureArgument) detected; previewing hotkey registration failure style"
            )
        } else if launchOptions.previewUpdateAvailable {
            settingsWindowController.showAbout()
            DebugLog.info(
                DebugLog.app,
                "Launch argument \(LaunchOptions.previewUpdateAvailableArgument) detected; previewing update available style"
            )
        } else if settingsStore.consumeWelcomeGuidePresentationFlag() {
            welcomeWindowController.show()
        }

        DebugLog.info(DebugLog.app, "Swooshy launch sequence completed")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isFinalizingTermination else {
            return .terminateLater
        }
        isFinalizingTermination = true
        shutdownControllers()

        var didReply = false
        let finishTermination: @MainActor () -> Void = {
            guard !didReply else { return }
            didReply = true
            sender.reply(toApplicationShouldTerminate: true)
        }

        Task { @MainActor in
            await DebugLog.flush()
            finishTermination()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
            MainActor.assumeIsolated {
                finishTermination()
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        shutdownControllers()
    }

    private func shutdownControllers() {
        settingsWindowController?.shutdown()
        settingsWindowController = nil
        welcomeWindowController?.shutdown()
        welcomeWindowController = nil
        dockGestureController?.shutdown()
        dockGestureController = nil
        globalHotKeyController?.shutdown()
        globalHotKeyController = nil
        statusBarController?.shutdown()
        statusBarController = nil
    }
}
