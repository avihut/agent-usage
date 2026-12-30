import Foundation

/// A vendor's own logo, as the names of its files under
/// `Support/Logos/<provider id>/` (in the app: `Contents/Resources/Logos`).
/// The files are the vendor's, byte for byte: scaled as a whole, never
/// recoloured, faded or cut. A provider without one keeps its `menuBarGlyph`,
/// and so does one whose files can't be used, so taking a logo out is only
/// deleting its folder, its checksums and its `logo` declaration.
public struct ProviderLogo: Sendable, Equatable {
    /// One of a thing for a light ground and one for a dark one, and never
    /// only half of it: a logo on one ground and a character on the other
    /// would read as two agents.
    public struct Pair<Value> {
        public let light: Value
        public let dark: Value

        public init(light: Value, dark: Value) {
            self.light = light
            self.dark = dark
        }

        /// The one for this ground.
        public func on(dark isDark: Bool) -> Value { isDark ? dark : light }

        /// Both turned into something else, or nil if either can't be.
        public func whole<Other>(_ turn: (Value) -> Other?) -> Pair<Other>? {
            guard let light = turn(light), let dark = turn(dark) else { return nil }
            return Pair<Other>(light: light, dark: dark)
        }
    }

    /// File names; the same one twice where one file serves both grounds.
    public typealias Files = Pair<String>

    /// What the menu bar item draws: the vendor's one-colour files, because an
    /// item can't recolour a logo for the bar as it does its own ink.
    public struct MenuBar: Sendable, Equatable {
        /// `light` for a bright bar, `dark` for a dark one.
        public let files: Files
        /// The square it is drawn in, in points: vendors leave different
        /// margins in their files.
        public let side: Double

        public init(files: Files, side: Double) {
            self.files = files
            self.side = side
        }
    }

    /// The folder in the app bundle's resources.
    public static let folderName = "Logos"

    /// What the panel and the windows draw.
    public let windows: Files
    /// What the menu bar item draws. Nil keeps the character there; the bar and
    /// the windows are decided apart.
    public let menuBar: MenuBar?
    /// Whose logo it is, in a sentence for Settings → General → About.
    public let credit: String

    public init(windows: Files, menuBar: MenuBar? = nil, credit: String) {
        self.windows = windows
        self.menuBar = menuBar
        self.credit = credit
    }

    /// Both files' bytes, or nil if either isn't there or can't be used.
    public static func read(_ files: Files, of providerID: String, in root: URL) -> Pair<Data>? {
        files.whole { name in
            let data = try? Data(contentsOf: root.appending(path: providerID).appending(path: name))
            return data.flatMap { isUsable($0) ? $0 : nil }
        }
    }

    /// What macOS leaves out of an SVG or draws differently, without a word
    /// (compared with a browser on macOS 27.3): a blur becomes hard patches,
    /// a blended colour a plain one.
    private static let misdrawn =
        #"filter|mask-type\W*alpha|mix-blend-mode|paint-order|@media|<(pattern|marker|symbol|foreignObject)"#

    /// An SVG that macOS draws as its vendor means it: an altered logo is
    /// worse than none. Without a `viewBox` macOS cuts the picture to its ink,
    /// and the logo would be drawn too large.
    public static func isUsable(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self)
        return text.contains("<svg") && text.contains("viewBox=")
            && text.range(of: misdrawn, options: [.regularExpression, .caseInsensitive]) == nil
    }
}

extension ProviderLogo.Pair: Equatable where Value: Equatable {}
extension ProviderLogo.Pair: Sendable where Value: Sendable {}
