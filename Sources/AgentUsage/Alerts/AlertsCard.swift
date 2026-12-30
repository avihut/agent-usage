import AppKit
import SwiftUI
import UsageCore

/// Settings → General → Alerts: one switch, what it can and can't tell, and
/// what stands in its way.
struct AlertsCard: View {
    var desk: AlertDesk
    /// Whose announcements are told (`UsageProvider.announcer`).
    let announcer: String
    /// The accounts whose saved resets the app can ask for.
    let watches: [ResetWatch]
    /// The person's Error percentage.
    let errorPercent: Int
    /// To their switches.
    let onOpenAccounts: () -> Void
    /// Nil hides the offer: it opens at login already, or can't.
    var onOpenAtLogin: (() -> Void)?

    private var app: String { AppIdentity.displayName }

    private var isSending: Bool { desk.isOn && desk.permission == .allowed }
    private var lines: [AlertsPhrasing.Line] {
        AlertsPhrasing.lines(for: watches, announcer: announcer, app: app, isSending: isSending)
    }
    private var whenTold: String {
        "You hear of a new reset while \(app) is open, otherwise the next time you open it, if the reset hasn't ended by then."
    }

    var body: some View {
        SettingsCard("Alerts") {
            Toggle(
                "Send alerts",
                isOn: Binding(get: { desk.isOn }, set: { on in Task { await desk.setOn(on) } }))
                .toggleStyle(.switch)
                .controlSize(.small)
            if desk.isOn, desk.permission == .refused {
                row(warning("macOS doesn't let \(app) send notifications.")) {
                    Button("System Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }
            // On, and macOS has no answer: its question is still open, or it
            // forgot (a rebuilt app can be a new one to it). Asking again takes
            // a click, like the first time.
            if desk.isOn, desk.permission == .notAsked {
                row(warning("macOS has no answer from you yet, so nothing is sent.")) {
                    Button("Ask macOS") { Task { await desk.setOn(true) } }
                }
            }
            if !desk.isOn {
                note("When you turn this on, macOS asks once whether \(app) may send notifications. Until then, only the panel tells you.")
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(LimitAlert.allCases, id: \.self) { box($0) }
            }
            .disabled(!desk.isOn)
            note(AlertsPhrasing.aboutLimits(app: app))
            // These have no box: they come with the switch.
            Divider()
            Text("Limit resets").font(.callout.weight(.semibold))
            // One way to the switches, beside the first line that needs it.
            let toAccounts = watches.isEmpty ? nil : lines.first { $0.state != .on }?.text
            ForEach(lines, id: \.text) { line in
                if line.text == toAccounts {
                    row(note(line.text)) { Button("Accounts…", action: onOpenAccounts) }
                } else {
                    note(line.text)
                }
            }
            // No account, no news: the line above has said it.
            if watches.isEmpty {
                EmptyView()
            } else if let onOpenAtLogin {
                row(note("\(whenTold) It doesn't open at login.")) {
                    Button("Open at Login", action: onOpenAtLogin)
                }
            } else {
                note(whenTold)
            }
            if isSending, watches.contains(where: { $0.state == .on || $0.state == .unread }) {
                note("After you use a reset, a reminder can still come. \(app) takes it back at its next hourly check while it's open.")
            }
        }
        .task { await desk.readPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await desk.readPermission() }
        }
    }

    private func box(_ alert: LimitAlert) -> some View {
        let words = AlertsPhrasing.box(alert, errorPercent: errorPercent, app: app)
        return Toggle(isOn: Binding(
            get: { desk.limitAlerts.contains(alert) }, set: { on in Task { await desk.set(alert, on: on) } })
        ) {
            VStack(alignment: .leading, spacing: 1) {
                Text(words.title)
                note(words.detail)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func warning(_ text: String) -> some View {
        // Orange words are too faint on the light card (2:1).
        Label {
            Text(text)
        } icon: {
            Image(systemName: "bell.slash").foregroundStyle(.orange)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ text: some View, @ViewBuilder button: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline) {
            text
            Spacer(minLength: 12)
            button()
        }
    }
}
