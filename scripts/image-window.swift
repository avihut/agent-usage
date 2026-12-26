#!/usr/bin/env swift
// The window a person sees when they open the app's disk image: the app left,
// Applications right, an arrow between them and one line of text. This draws
// the picture behind the two icons and writes Finder's saved layout, so
// neither is a binary file in git, and no Finder is asked to do it (that takes
// a permission, and there is nobody to give it on GitHub).
//
//   swift scripts/image-window.swift picture <file.tiff>   draw the picture
//   swift scripts/image-window.swift layout <folder>       write its .DS_Store
//   swift scripts/image-window.swift check <folder>        read both back
//
// <folder> is the mounted image, with the picture already in it as
// .background.tiff. `layout` comes after mounting because the layout names the
// image it belongs to. What `check` prints ends up in a public log.
//
// Why the picture's place is written by hand, and in the older of Finder's two
// formats: docs/WORKFLOW.md, Distribution.

import AppKit

// MARK: - The design

/// The one colour to choose; arrow and text follow from it. Finder writes the
/// two names itself, in black or in white, and on this grey both can be read
/// (4.6:1 either way).
let background = 0x6F7680

/// The window, title bar included, and the picture. The title bar hides a
/// strip whose height differs between versions of macOS, so the lowest 40
/// points of the picture are background only.
let size = CGSize(width: 640, height: 360)
let iconSize: CGFloat = 112
let pictureName = ".background.tiff"
/// The icons' centres, from the top left.
let icons = [
    (name: "AgentUsage.app", x: 193, y: 128),
    (name: "Applications", x: 447, y: 128),
]
let sentence = "Drag Agent Usage onto Applications to install it"

func channel(_ shift: Int) -> CGFloat { CGFloat(background >> shift & 0xFF) / 255 }
let red = channel(16), green = channel(8), blue = channel(0)
let ink = 0.2126 * red + 0.7152 * green + 0.0722 * blue > 0.6
    ? NSColor(srgbRed: 0.42, green: 0.42, blue: 0.42, alpha: 1) : .white

struct Failure: Error {
    let sentence: String
    init(_ sentence: String) { self.sentence = sentence }
}

// MARK: - The picture

/// Both sizes in one file: Finder takes the one that fits the screen.
func drawPicture(to file: URL) throws {
    guard let tiff = CGImageDestinationCreateWithURL(file as CFURL, "public.tiff" as CFString, 2, nil)
    else { throw Failure("can't write the picture") }
    for scale in [1, 2] {
        CGImageDestinationAddImage(tiff, try drawPicture(scale: scale), [
            kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5], // LZW
        ] as CFDictionary)
    }
    guard CGImageDestinationFinalize(tiff) else { throw Failure("can't write the picture") }
}

func drawPicture(scale: Int) throws -> CGImage {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
              data: nil, width: Int(size.width) * scale, height: Int(size.height) * scale,
              bitsPerComponent: 8, bytesPerRow: 0, space: space,
              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw Failure("can't draw the picture") }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    defer { NSGraphicsContext.current = nil }

    NSColor(srgbRed: red, green: green, blue: blue, alpha: 1).setFill()
    CGRect(origin: .zero, size: size).fill()

    // Drawn from the bottom left; the icons are placed from the top left.
    let middle = CGPoint(x: size.width / 2, y: size.height - CGFloat(icons[0].y))
    let tip = CGPoint(x: middle.x + 17, y: middle.y)
    let arrow = NSBezierPath()
    arrow.lineWidth = 4
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: CGPoint(x: middle.x - 17, y: middle.y))
    arrow.line(to: tip)
    arrow.move(to: CGPoint(x: tip.x - 14, y: tip.y + 14))
    arrow.line(to: tip)
    arrow.line(to: CGPoint(x: tip.x - 14, y: tip.y - 14))
    ink.setStroke()
    arrow.stroke()

    let text = NSAttributedString(string: sentence, attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: ink,
    ])
    text.draw(at: CGPoint(x: middle.x - text.size().width / 2, y: 90))

    guard let image = context.makeImage() else { throw Failure("can't draw the picture") }
    return image
}

// MARK: - Bytes

// Big-endian, as every number in these formats is. Cut to its size: an alias
// has 32 bits for a file number that may have more.
func u16(_ value: Int) -> Data { Data([1, 0].map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
func u32(_ value: Int) -> Data { Data([3, 2, 1, 0].map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
func ascii(_ text: String) -> Data { Data(text.utf8) }
func utf16(_ text: String) -> Data { join(text.utf16.map { u16(Int($0)) }) }
func join(_ parts: [Data]) -> Data { parts.reduce(into: Data()) { $0 += $1 } }

/// A length byte, the text, and zeros up to `room`.
func pascal(_ text: String, room: Int) -> Data {
    let bytes = Data(text.utf8.prefix(room - 1))
    return join([Data([UInt8(bytes.count)]), bytes, Data(count: room - 1 - bytes.count)])
}

/// Reads front to back and refuses to run over the end: `check` also gets
/// files this script didn't write.
struct Reader {
    let data: Data
    var at = 0

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, at >= 0, count <= data.count - at else { throw Failure("the layout is damaged") }
        defer { at += count }
        return data.subdata(in: at..<at + count)
    }

    mutating func number() throws -> Int {
        try bytes(4).reduce(0) { $0 << 8 | Int($1) }
    }

    mutating func text(_ count: Int) throws -> String {
        String(decoding: try bytes(count), as: UTF8.self)
    }
}

// MARK: - Where the picture is

/// The path the system itself uses. Foundation's `resolvingSymlinksInPath`
/// drops a leading /private, so what it gives is not below its own volume.
func real(_ file: URL) -> URL {
    guard let path = realpath(file.path, nil) else { return file }
    defer { free(path) }
    return URL(filePath: String(cString: path))
}

/// An alias record, version 2: which volume (name and creation date), and
/// which file on it. Times are seconds since 1904, in UTC. macOS would also
/// write the paths of the Mac that built the image.
func alias(to picture: URL) throws -> Data {
    let file = real(picture)
    let values = try file.resourceValues(forKeys: [
        .volumeNameKey, .volumeCreationDateKey, .volumeURLKey, .creationDateKey,
    ])
    var facts = stat(), folder = stat()
    guard let volume = values.volumeName, let volumeDate = values.volumeCreationDate,
          let volumeRoot = values.volume.map({ real($0).path }), let fileDate = values.creationDate,
          lstat(file.path, &facts) == 0, lstat(file.deletingLastPathComponent().path, &folder) == 0
    else { throw Failure("can't tell which volume the picture is on") }
    func seconds(_ date: Date) -> Int { Int(date.timeIntervalSince1970) + 2_082_844_800 }
    guard volumeRoot == "/" || file.path.hasPrefix(volumeRoot + "/") else {
        throw Failure("can't tell where on its volume the picture is")
    }
    let path = volumeRoot == "/" ? file.path : String(file.path.dropFirst(volumeRoot.count))
    let name = file.lastPathComponent

    func field(_ tag: Int, _ value: Data) -> Data {
        join([u16(tag), u16(value.count), value, Data(count: value.count % 2)])
    }
    func date(_ date: Date) -> Data { join([Data(count: 2), u32(seconds(date)), Data(count: 2)]) }
    func counted(_ text: String) -> Data { join([u16(text.utf16.count), utf16(text)]) }

    let body = join([
        u16(0), // a file, not a folder
        pascal(volume, room: 28), u32(seconds(volumeDate)), ascii("H+"), u16(4),
        u32(Int(folder.st_ino)), pascal(name, room: 64),
        u32(Int(facts.st_ino)), u32(seconds(fileDate)),
        Data(count: 8), // creator and type
        u16(-1), u16(-1), // no relative path
        u32(0xD02), Data(count: 12),
        field(2, ascii(volume + path.replacingOccurrences(of: "/", with: ":"))),
        field(14, counted(name)),
        field(15, counted(volume)),
        field(16, date(volumeDate)),
        field(17, date(fileDate)),
        field(18, ascii(path)),
        field(19, ascii(volumeRoot == "/" ? "/" : "/Volumes/\(volume)")), // where it usually is
        u16(-1), u16(0),
    ])
    return join([Data(count: 4), u16(body.count + 8), u16(2), body])
}

/// The file macOS itself finds by that alias. Its converter is marked
/// deprecated along with aliases, though reading old ones is what it is for:
/// looked up by name, so that it doesn't warn on every run.
func resolve(_ alias: Data) -> URL? {
    typealias Convert = @convention(c) (CFAllocator?, CFData) -> Unmanaged<CFData>?
    guard let convert = dlsym(dlopen(nil, RTLD_NOW), "CFURLCreateBookmarkDataFromAliasRecord"),
          let bookmark = unsafeBitCast(convert, to: Convert.self)(nil, alias as CFData)?.takeRetainedValue()
    else { return nil }
    var stale = false
    return try? URL(
        resolvingBookmarkData: bookmark as Data, options: [.withoutUI, .withoutMounting],
        bookmarkDataIsStale: &stale)
}

// MARK: - The layout

/// One entry of a .DS_Store: whose it is ("." is the folder itself), which
/// property, what kind of value, and the value.
struct Record {
    let name: String, property: String, kind: String, value: Data

    var data: Data {
        join([
            u32(name.utf16.count), utf16(name), ascii(property + kind),
            kind == "blob" ? u32(value.count) : Data(), value,
        ])
    }

    init(name: String, property: String, kind: String, value: Data) {
        (self.name, self.property, self.kind, self.value) = (name, property, kind, value)
    }

    init(from reader: inout Reader) throws {
        let count = try reader.number()
        name = String(data: try reader.bytes(count * 2), encoding: .utf16BigEndian) ?? ""
        property = try reader.text(4)
        kind = try reader.text(4)
        switch kind {
        case "blob": value = try reader.bytes(try reader.number())
        case "long", "type": value = try reader.bytes(4)
        default: throw Failure("the layout holds a kind of value this script never writes")
        }
    }
}

func writeLayout(in folder: URL) throws {
    let picture = folder.appending(path: pictureName)
    guard FileManager.default.fileExists(atPath: picture.path) else {
        throw Failure("no \(pictureName) in the folder, so the layout has nothing to point to")
    }
    func list(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }
    let window = try list([
        "WindowBounds": "{{200, 200}, {\(Int(size.width)), \(Int(size.height))}}",
        "ShowToolbar": false, "ShowSidebar": false, "ContainerShowSidebar": false,
        "ShowStatusBar": false, "ShowPathbar": false, "ShowTabView": false,
        "PreviewPaneVisibility": false, "SidebarWidth": 0,
    ])
    let view = try list([
        "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": Double(iconSize), "textSize": 13.0,
        "labelOnBottom": true, "showItemInfo": false, "showIconPreview": false,
        "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0,
        "backgroundType": 2, "backgroundImageAlias": try alias(to: picture),
        "backgroundColorRed": Double(red), "backgroundColorGreen": Double(green),
        "backgroundColorBlue": Double(blue),
    ])
    // In the order Finder searches them: by name, then by property.
    let records = [
        Record(name: ".", property: "bwsp", kind: "blob", value: window),
        Record(name: ".", property: "icvp", kind: "blob", value: view),
        Record(name: ".", property: "vSrn", kind: "long", value: u32(1)),
        Record(name: ".", property: "vstl", kind: "type", value: ascii("icnv")),
    ] + icons.map {
        let place = join([u32($0.x), u32($0.y), Data(repeating: 0xFF, count: 6), Data(count: 2)])
        return Record(name: $0.name, property: "Iloc", kind: "blob", value: place)
    }
    try store(records).write(to: folder.appending(path: ".DS_Store"))
}

/// A .DS_Store of one page. The file is cut into blocks whose sizes are powers
/// of two, and a table says where each is: 0 is the table, 1 the head of the
/// tree, 2 its only page. An address is the offset plus the size's exponent;
/// offsets don't count the file's first four bytes.
func store(_ records: [Record]) throws -> Data {
    let table = (at: 2048, bits: 11), head = (at: 32, bits: 5), page = (at: 4096, bits: 12)
    func numbers(_ values: [Int]) -> Data { join(values.map(u32)) }

    let pageData = join([numbers([0, records.count])] + records.map(\.data))
    guard pageData.count <= 1 << page.bits else { throw Failure("the layout doesn't fit into one page") }
    let headData = numbers([2, 0, records.count, 1, 1 << page.bits])

    var tableData = numbers([3, 0, table.at | table.bits, head.at | head.bits, page.at | page.bits])
    tableData += Data(count: 4 * (256 - 3))
    tableData += join([u32(1), pascal("DSDB", room: 5), u32(1)])
    // Free blocks by size: whatever the header (the first 32 bytes) and the
    // three blocks leave of the 2 GB a .DS_Store may grow to.
    for bits in 0..<32 {
        let free = (6...10).contains(bits) || (13...30).contains(bits)
        tableData += numbers(free ? [1, 1 << bits] : [0])
    }

    var file = Data(count: page.at + (1 << page.bits))
    func put(_ data: Data, at offset: Int) { file.replaceSubrange(offset..<offset + data.count, with: data) }
    put(join([ascii("Bud1"), numbers([table.at, 1 << table.bits, table.at])]), at: 0)
    put(headData, at: head.at)
    put(tableData, at: table.at)
    put(pageData, at: page.at)
    return join([u32(1), file])
}

func readRecords(_ file: Data) throws -> [Record] {
    var reader = Reader(data: file)
    guard try reader.number() == 1, try reader.text(4) == "Bud1" else { throw Failure("the layout is damaged") }
    let table = try reader.number() + 4
    func open(block: Int) throws -> Reader {
        var entry = Reader(data: file, at: table + 8 + 4 * block)
        return Reader(data: file, at: (try entry.number() & ~31) + 4)
    }
    // Block 1 and one page: how `store` writes it, and Finder can't change it
    // in an image nobody can write to.
    var head = try open(block: 1)
    var page = try open(block: try head.number())
    guard try head.number() == 0, try page.number() == 0 else {
        throw Failure("the layout is not the one this script writes")
    }
    let count = try page.number()
    guard count < 100 else { throw Failure("the layout is damaged") }
    return try (0..<count).map { _ in try Record(from: &page) }
}

// MARK: - The check

func check(_ folder: URL) throws {
    guard let file = try? Data(contentsOf: folder.appending(path: ".DS_Store")) else {
        throw Failure("no saved layout (.DS_Store): the window would be bare")
    }
    // First, and never saying what it found.
    guard !namesSomebody(file) else {
        throw Failure("the layout holds a home folder or a user name of the Mac that built it")
    }
    let records = try readRecords(file)
    func value(_ name: String, _ property: String) throws -> Data {
        guard let record = records.first(where: { $0.name == name && $0.property == property }) else {
            throw Failure("the layout has no \(property) for \(name == "." ? "the window" : name)")
        }
        return record.value
    }
    func list(_ property: String) throws -> [String: Any] {
        let list = try? PropertyListSerialization.propertyList(from: try value(".", property), format: nil)
        guard let list = list as? [String: Any] else { throw Failure("the layout's \(property) is damaged") }
        return list
    }

    let window = try list("bwsp")
    let frame = NSRectFromString(window["WindowBounds"] as? String ?? "")
    guard frame.size == size else { throw Failure("the window is not as big as the picture") }
    for bar in ["ShowToolbar", "ShowSidebar", "ShowStatusBar", "ShowPathbar", "ShowTabView"] {
        guard window[bar] as? Bool == false else { throw Failure("the window doesn't hide everything: \(bar)") }
    }
    guard try value(".", "vstl") == ascii("icnv") else { throw Failure("the window doesn't show icons") }
    print("window: \(Int(frame.width)) x \(Int(frame.height)), icons only")

    for icon in icons {
        var place = Reader(data: try value(icon.name, "Iloc"))
        let x = try place.number(), y = try place.number()
        guard x == icon.x, y == icon.y else { throw Failure("\(icon.name) is in the wrong place") }
        print("\(icon.name): \(x), \(y)")
    }

    let picture = folder.appending(path: pictureName)
    guard let image = CGImageSourceCreateWithURL(picture as CFURL, nil) else {
        throw Failure("no picture (\(pictureName)): the window would be bare")
    }
    let widths = (0..<CGImageSourceGetCount(image)).map { CGImageSourceCreateImageAtIndex(image, $0, nil)?.width }
    guard widths == [Int(size.width), Int(size.width) * 2] else {
        throw Failure("the picture doesn't hold both sizes, for ordinary and for Retina screens")
    }
    let view = try list("icvp")
    guard view["backgroundType"] as? Int == 2, let reference = view["backgroundImageAlias"] as? Data else {
        throw Failure("the layout names no picture: the window would be bare")
    }
    // Byte for byte what this image's own picture gives, and macOS finds it:
    // here, or in a second copy of this image that is open as well.
    guard reference == (try alias(to: picture)), let found = resolve(reference),
          (try? alias(to: found)) == reference
    else { throw Failure("the layout points to a picture that is not the one beside it") }
    print("picture: \(pictureName), found")
}

/// Any home folder, and this Mac's user as a word of its own; in plain text,
/// and in the two-byte text these formats also use.
func namesSomebody(_ file: Data) -> Bool {
    let user = NSRegularExpression.escapedPattern(for: NSUserName())
    let pattern = "[/:]Users[/:]|(?<![A-Za-z])\(user)(?![A-Za-z])"
    return [file, file.filter { $0 != 0 }].contains { bytes in
        let text = String(data: bytes, encoding: .isoLatin1) ?? ""
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}

// MARK: - The command

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count == 2, let command = arguments.first, let path = arguments.last,
      ["picture", "layout", "check"].contains(command)
else {
    FileHandle.standardError.write(Data("usage: image-window.swift picture <file.tiff> | layout <folder> | check <folder>\n".utf8))
    exit(2)
}
let target = URL(filePath: path)
do {
    switch command {
    case "picture": try drawPicture(to: target)
    case "layout": try writeLayout(in: target)
    default: try check(target)
    }
} catch {
    // A system error's own text can hold a path.
    let reason = (error as? Failure)?.sentence ?? "\(command) failed (\((error as NSError).domain) \((error as NSError).code))"
    FileHandle.standardError.write(Data("image-window: \(reason)\n".utf8))
    exit(1)
}
