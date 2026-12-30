import AppKit
import UsageCore

/// The status item's fixed pictures with a LOGO, for the set in
/// `SnapshotHatch.swift`. The logo is nobody's: a square without one corner, so
/// that a turned, cut or squeezed one shows. An agent with a character stands
/// beside it in the same state. Last, the logos this app has.
@MainActor
extension AppDelegate {
    static func logoStatusItems() -> [(String, StatusItemRenderer.Model)] {
        func sign(_ ink: NSColor) -> NSImage {
            NSImage(size: NSSize(width: 14, height: 14), flipped: false) { _ in
                let path = NSBezierPath()
                path.move(to: .zero)
                for (x, y) in [(14, 0), (14, 7), (7, 14), (0, 14)] { path.line(to: NSPoint(x: x, y: y)) }
                ink.setFill()
                path.fill()
                return true
            }
        }
        let logo = StatusItemRenderer.Logo(pictures: .init(light: sign(.black), dark: sign(.white)), side: 14)
        func segments(_ session: Int, _ weekly: Int) -> [MenuBarSegment] {
            [
                MenuBarSegment(tag: "S", percent: session, level: .normal, severity: 0),
                MenuBarSegment(tag: "W", percent: weekly, level: .normal, severity: 0),
            ]
        }
        func cell(
            _ monogram: String, _ segments: [MenuBarSegment]?, stale: Bool = false,
            form: MenuBarForm = .bars, own: Bool = false
        ) -> StatusItemRenderer.Cell {
            StatusItemRenderer.Cell(
                profileID: monogram, monogram: monogram, segments: segments, stale: stale,
                focused: false, form: form, ownItem: own)
        }
        func bar(_ cells: [StatusItemRenderer.Cell], alarm: Bool = false) -> StatusItemRenderer.Model {
            StatusItemRenderer.Model(groups: [("logo", logo), ("character", nil)].map { id, logo in
                StatusItemRenderer.Model.Group(
                    harnessID: id, glyph: "◆", logo: logo, incident: alarm ? .major : nil,
                    indicator: alarm, cells: cells)
            }, expandsFocus: false)
        }
        let read = segments(35, 60)
        // Fine, an outage with something new, old numbers.
        var cases = [
            ("logo", bar([cell("A", read)])),
            ("logo-alarm", bar([cell("A", read)], alarm: true)),
            ("logo-old", bar([cell("A", read, stale: true)])),
        ]
        // What only a grey mark tells: fine beside old, never read beside
        // read and without limits, old and unused.
        for form in [MenuBarForm.dot, .rings, .bars] {
            cases.append(("logo-silent-\(form.rawValue)", bar([
                cell("A", read, form: form), cell("B", read, stale: true, form: form),
                cell("C", nil, stale: true, form: form), cell("D", nil, form: form),
                cell("E", segments(0, 0), stale: true, form: form),
            ])))
        }
        // The item an account has of its own keeps the logo; the alarm is
        // filed once.
        let split = bar([cell("A", read), cell("B", read, own: true)], alarm: true)
        for (index, item) in StatusItemRenderer.itemModels(for: split).enumerated() {
            cases.append(("logo-item-\(index)", item.model))
        }
        // Every agent as this app draws it, with its own logo where it has one.
        func agents(_ cells: [StatusItemRenderer.Cell], alarm: Bool = false) -> StatusItemRenderer.Model {
            StatusItemRenderer.Model(groups: HarnessResolution.standardProviders().map { provider in
                StatusItemRenderer.Model.Group(
                    harnessID: provider.id, glyph: provider.menuBarGlyph, accent: HarnessStyle(provider).accent,
                    logo: HarnessLogos.menuBar(of: provider.id), incident: alarm ? .major : nil,
                    indicator: alarm, cells: cells)
            }, expandsFocus: false)
        }
        cases.append(("logo-agents", agents([cell("A", read)])))
        cases.append(("logo-agents-alarm", agents([cell("A", read)], alarm: true)))
        cases.append(("logo-agents-old", agents([cell("A", read, stale: true)])))
        return cases
    }
}
