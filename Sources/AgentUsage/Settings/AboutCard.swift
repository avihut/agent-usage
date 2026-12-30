import SwiftUI
import UsageCore

/// Settings → General → About: the version, who is signed in, and the
/// inventory of what the app reads and contacts, one block per metered
/// harness.
struct AboutCard: View {
    var store: UsageStore
    var registry: ProviderRegistry
    /// Every harness the app meters, hidden ones included.
    let harnesses: [any UsageProvider]

    /// About every agent, with a logo here or not: a name has an owner too.
    private static let ownersNote =
        "The agents' names and logos belong to their owners. Agent Usage isn't affiliated with them or endorsed by them."

    var body: some View {
        SettingsCard("About") {
            infoRow("Version", "v\(AppIdentity.version)")
            // Identity before inventory: whose usage this Mac is
            // metering, from the presence ledger (spec §10, amendment
            // 2026-08-25). Absent means nothing tracks accounts — the
            // row simply doesn't exist, never a guess.
            if let presence = store.accountPresence {
                Divider()
                infoRow("Account", accountLine(presence))
            }
            // ONE BLOCK PER METERED HARNESS (0.101.0, spec §10 amendment
            // 2026-09-20): the app reads every harness it finds, so the
            // card that names what it reads has to be the union. A
            // hidden harness is still metered, so it is still listed —
            // the card is inventory, not display.
            ForEach(harnesses, id: \.id) { harness in
                Divider()
                HarnessPrivacyBlock(
                    registry: registry, provider: harness,
                    several: harnesses.count > 1)
            }
            Divider()
            // APP-scoped, not any provider's — which is why they sit
            // below the harness blocks rather than inside one. The rate
            // feed is ONE document every harness slices, fetched once
            // however many are metered (amendments 2026-08-13,
            // 2026-09-20).
            infoRow("Rate feed", "raw.githubusercontent.com")
            if store.appUpdate != nil {
                Divider()
                infoRow("Update check", "api.github.com")
            }
            note(
                (store.provider.quotaCommand != nil
                    // Limits the agent's own tool reports (spec §10
                    // amendment 2026-11-21, second).
                    ? "Activity comes from this Mac's local \(store.provider.agentName) files, read-only. Its plan limits come from \(store.provider.agentName) itself: the app runs its limits report (no agent turn) now and then while you use it, and the CLI asks \(store.provider.serviceName) with its own sign-in. This app connects nowhere for it and keeps only the limits. No analytics, no telemetry."
                    : store.isLocalProvider
                    ? "Everything comes from this Mac's local \(store.provider.agentName) session files, read-only — including the limit percentages \(store.provider.agentName) itself records. Nothing is fetched from \(store.provider.serviceName). No analytics, no telemetry."
                    : "Usage comes from \(store.provider.serviceName)'s own usage endpoint; activity and tokens from this Mac's local \(store.provider.agentName) transcripts, read-only. No analytics, no telemetry.")
                    + (store.provider.statusFeed == nil
                        ? ""
                        : " The status feed is \(store.provider.serviceName)'s public status page, read with a plain request carrying no sign-in, no cookies, and nothing about you.")
                    + (store.provider.accountIdentity == nil
                        ? ""
                        : " The signed-in account is read from \(store.provider.agentName)'s own local config, read-only — it labels usage on this Mac and is never sent anywhere.")
                    + (store.provider.accountIdentity?.readsPromotions == true
                        ? " Promotions running for that account come from the same file: only their label, their dates and the sentence that announces them are kept."
                        : ""))
            note(Self.ownersNote)
        }
    }

    /// The About card's identity row: who is signed in, which org when it
    /// says something (a personal "<email>'s Organization" repeats the
    /// label and stays out), and since when. Identity only — the plan has
    /// its own label in the panel.
    private func accountLine(_ presence: AccountPresenceCard) -> String {
        guard let account = presence.current else { return "signed out" }
        var parts = [account.label]
        if let org = account.organizationName, !org.isEmpty,
           !org.hasPrefix(account.label) {
            parts.append(org)
        }
        if let since = presence.since {
            parts.append("since \(UsageFormatting.updatedStamp(since, now: Date()))")
        }
        return parts.joined(separator: " · ")
    }
}
