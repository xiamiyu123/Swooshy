import AppKit

@MainActor
protocol AlertPresenting {
    func show(title: String, message: String)
}

@MainActor
final class AppAlertPresenter: AlertPresenting {
    private var isShowingAlert = false

    func show(title: String, message: String) {
        guard !isShowingAlert else {
            return
        }
        isShowingAlert = true
        defer { isShowingAlert = false }

        NSApplication.shared.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
