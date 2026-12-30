import AppKit
import UsageCore

/// The vendors' logos this app carries, read once from its own bundle. Looked
/// up by provider id, because a digest names a harness by id and carries no
/// picture. Nil means today's character, whatever the reason: no logo
/// declared, no folder, a file missing or not drawn right by macOS. The windows
/// and the menu bar are asked apart: an agent can have its logo in one of them.
@MainActor
enum HarnessLogos {
    private static let windows = byProvider { logo, id in pictures(logo.windows, of: id) }
    private static let menuBars = byProvider { logo, id in
        logo.menuBar.flatMap { bar in
            pictures(bar.files, of: id).map { StatusItemRenderer.Logo(pictures: $0, side: bar.side) }
        }
    }

    private static func byProvider<Found>(_ find: (ProviderLogo, String) -> Found?) -> [String: Found] {
        var found: [String: Found] = [:]
        for provider in HarnessResolution.standardProviders() {
            found[provider.id] = provider.logo.flatMap { find($0, provider.id) }
        }
        return found
    }

    private static func pictures(
        _ files: ProviderLogo.Files, of providerID: String
    ) -> ProviderLogo.Pair<NSImage>? {
        guard let root = Bundle.main.resourceURL?.appending(path: ProviderLogo.folderName) else { return nil }
        return ProviderLogo.read(files, of: providerID, in: root)?.whole { data in
            NSImage(data: data).flatMap { $0.isValid && $0.size.height > 0 ? $0 : nil }
        }
    }

    static func has(_ providerID: String) -> Bool { windows[providerID] != nil }

    /// Whose logo it is, while this app draws it anywhere.
    static func credit(of provider: any UsageProvider) -> String? {
        windows[provider.id] != nil || menuBars[provider.id] != nil ? provider.logo?.credit : nil
    }

    /// One line per declared logo that isn't drawn. The app says nothing and
    /// draws the character; the snapshot hatch fails on it.
    static func faults() -> [String] {
        HarnessResolution.standardProviders().flatMap { provider -> [String] in
            guard let logo = provider.logo else { return [] }
            return (windows[provider.id] == nil ? ["\(provider.id): its logo for the windows can't be drawn"] : [])
                + (logo.menuBar != nil && menuBars[provider.id] == nil
                    ? ["\(provider.id): its logo for the menu bar can't be drawn"] : [])
        }
    }

    /// The logo in a square of `side` points, scaled as a whole.
    static func image(of providerID: String, side: CGFloat, onDark: Bool) -> NSImage? {
        guard let logo = windows[providerID]?.on(dark: onDark) else { return nil }
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { box in
            logo.drawWhole(in: box)
            return true
        }
    }

    /// What the menu bar item draws for this agent.
    static func menuBar(of providerID: String) -> StatusItemRenderer.Logo? { menuBars[providerID] }
}

extension NSImage {
    /// As large as `box` allows without a change of its shape, and centred.
    func drawWhole(in box: NSRect) {
        let scale = min(box.width, box.height) / max(size.width, size.height)
        let fitted = NSSize(width: size.width * scale, height: size.height * scale)
        draw(in: NSRect(
            x: box.midX - fitted.width / 2, y: box.midY - fitted.height / 2,
            width: fitted.width, height: fitted.height))
    }
}
