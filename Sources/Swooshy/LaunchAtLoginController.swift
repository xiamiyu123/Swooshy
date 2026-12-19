import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class LaunchAtLoginController {
    private(set) var isEnabled: Bool = false
    private(set) var statusMessage: String?

    init() {
        refresh()
    }

    func setEnabled(_ enabled: Bool, localize: (String) -> String) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }

            refresh(using: localize)
        } catch {
            refresh(using: localize)
            if statusMessage == nil {
                statusMessage = localize("settings.launch_at_login.error")
            }
            DebugLog.error(DebugLog.settings, "Failed to update launch-at-login state: \(error.localizedDescription)")
        }
    }

    func refresh(localize: ((String) -> String)? = nil) {
        let status = SMAppService.mainApp.status
        isEnabled = status == .enabled

        guard let localize else {
            statusMessage = nil
            return
        }

        updateStatusMessage(for: status, localize: localize)
    }

    private func refresh(using localize: (String) -> String) {
        let status = SMAppService.mainApp.status
        isEnabled = status == .enabled
        updateStatusMessage(for: status, localize: localize)
    }

    private func updateStatusMessage(for status: SMAppService.Status, localize: (String) -> String) {
        switch status {
        case .requiresApproval:
            statusMessage = localize("settings.launch_at_login.requires_approval")
        default:
            statusMessage = nil
        }
    }
}
