import AppKit
import UsageCore

/// A vendor's own LOGO where the mark stands (2026-12-30, user-approved
/// drawing). It is the vendor's file and never changes: no tint, no grey, no
/// halo, no colour behind it, nothing cut out of it. So what the character
/// says by changing stands BESIDE the logo: an outage as a round "!", the
/// pending-notice dot next to it, and in the Dot form an old reading as a dash.
/// Each has a width of its own and belongs to the logo's harness (the dash to
/// its cell), so hover, click and the panel's anchor follow.
extension StatusItemRenderer {
    /// Loaded once per launch (`HarnessLogos`), so two models holding the same
    /// one compare equal, and no redraw reads or decodes a file.
    struct Logo: Equatable {
        let pictures: ProviderLogo.Pair<NSImage>
        let side: CGFloat
    }

    static let outageGap: CGFloat = 2.5
    static let outageDiameter: CGFloat = 12
    static let newsGap: CGFloat = 1
    /// How far the dot's lower edge stands above the bar's middle.
    static let newsRise: CGFloat = 1.5
    static let dashHeight: CGFloat = 2

    /// The logo and what stands beside it, in that order.
    static func logoRuns(_ logo: Logo, of group: Model.Group) -> [Tagged] {
        var runs: [Run] = [.logo(logo)]
        if let incident = group.incident {
            runs += [.gap(outageGap), .outage(incidentFill(incident))]
        }
        if group.indicator { runs += [.gap(newsGap), .news] }
        return runs.map { Tagged(run: $0, harness: group.harnessID) }
    }

    static func drawOutage(_ fill: NSColor, x: CGFloat, height: CGFloat) {
        let disc = NSRect(
            x: x, y: (height - outageDiameter) / 2, width: outageDiameter, height: outageDiameter)
        fill.setFill()
        NSBezierPath(ovalIn: disc).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .heavy), .foregroundColor: NSColor.white,
        ]
        let size = ("!" as NSString).size(withAttributes: attributes)
        ("!" as NSString).draw(
            at: NSPoint(x: disc.midX - size.width / 2, y: disc.midY - size.height / 2),
            withAttributes: attributes)
    }

    static func drawNews(x: CGFloat, height: CGFloat) {
        bright.setFill()
        NSBezierPath(ovalIn: NSRect(
            x: x, y: height / 2 + newsRise, width: indicatorDiameter, height: indicatorDiameter)).fill()
    }

    static func drawDash(x: CGFloat, height: CGFloat) {
        staleColor.setFill()
        NSBezierPath(
            roundedRect: NSRect(
                x: x, y: (height - dashHeight) / 2, width: sentinelWidth, height: dashHeight),
            xRadius: dashHeight / 2, yRadius: dashHeight / 2).fill()
    }
}
