// A bot's picture: a small pixel character, put together from parts the user picks.
// Each part is rows of 16 letters, one letter a pixel ("." is see-through), drawn over the
// one before it: body, outfit, hair, extra.

import AppKit

struct Face: Codable, Equatable, Hashable {
    var skin = 0, hair = 0, tint = 0, outfit = 0, color = 0, extra = 0

    /// The parts of a character, by the name shown for each.
    static let parts: [(name: String, key: WritableKeyPath<Face, Int>, count: Int)] = [
        ("Skin", \.skin, skins.count), ("Hair", \.hair, hairs.count), ("Hair color", \.tint, tints.count),
        ("Outfit", \.outfit, outfits.count), ("Color", \.color, colors.count), ("Extra", \.extra, extras.count),
    ]
    static func random() -> Face {
        var f = Face()
        for p in parts { f[keyPath: p.key] = Int.random(in: 0..<p.count) }
        return f
    }
    /// For a bot made before there were pictures: always the same one for the same id.
    static func made(from id: String) -> Face {
        var n: UInt64 = 5381
        for b in id.utf8 { n = n &* 33 &+ UInt64(b) }
        var f = Face()
        // Stirred for each part, so that ids much alike still look different.
        for p in parts { n = (n ^ (n >> 29)) &* 6364136223846793005 &+ 1442695040888963407; f[keyPath: p.key] = Int((n >> 33) % UInt64(p.count)) }
        return f
    }

    // -- the picture ----------------------------------------------------------------

    private static var made: [Face: CGImage] = [:]
    /// 16 by 16 pixels, on a tile in the outfit's colour.
    var picture: CGImage? {
        if let c = Face.made[self] { return c }
        func pick<T>(_ a: [T], _ i: Int) -> T { a[((i % a.count) + a.count) % a.count] }
        func shade(_ c: Int, _ k: Double) -> Int { [16, 8, 0].reduce(0) { $0 | (Int(Double(c >> $1 & 255) * k) << $1) } }
        func pale(_ c: Int) -> Int { [16, 8, 0].reduce(0) { $0 | ((255 - (255 - (c >> $1 & 255)) * 2 / 5) << $1) } }
        let skin = pick(Face.skins, self.skin), hair = pick(Face.tints, tint), cloth = pick(Face.colors, color), accent = pick(Face.colors, color + 3)
        let ink: [Character: Int] = ["k": 0x1E1B2E, "s": skin, "S": shade(skin, 0.82), "p": shade(skin, 0.9), "m": 0xB4504E, "w": 0xF7F3EA,
                                     "h": hair, "H": shade(hair, 0.68), "o": cloth, "O": shade(cloth, 0.76),
                                     "a": accent, "A": shade(accent, 0.76), "y": 0xF4C542, "r": 0xD8453E]
        var px = [UInt8](repeating: 255, count: 16 * 16 * 4)
        func set(_ x: Int, _ y: Int, _ c: Int) { for (i, s) in [16, 8, 0].enumerated() { px[(y * 16 + x) * 4 + i] = UInt8(c >> s & 255) } }
        for y in 0..<16 { for x in 0..<16 { set(x, y, pale(cloth)) } }
        for (from, rows) in [(3, Face.base), pick(Face.outfits, outfit), pick(Face.hairs, self.hair), pick(Face.extras, extra)] {
            for (i, row) in rows.enumerated() { for (x, ch) in row.enumerated() { if let c = ink[ch] { set(x, from + i, c) } } }
        }
        guard let data = CGDataProvider(data: Data(px) as CFData),
              let img = CGImage(width: 16, height: 16, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 64, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: data, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        Face.made[self] = img
        return img
    }

    /// For menus and lists that take an NSImage.
    func image(_ side: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            guard let c = NSGraphicsContext.current?.cgContext, let p = picture else { return false }
            FaceView.draw(p, in: r, c)
            return true
        }
    }

    // -- the parts --------------------------------------------------------------------

    static let skins = [0xF6D3B3, 0xE8B58C, 0xC98B5E, 0x9A623C, 0x6B4226, 0xF3C6C0, 0x8FD19E, 0xA9B8F0]
    static let tints = [0x2B2233, 0x5A3825, 0xA8622E, 0xE3B34C, 0xD24B3E, 0x4C7BD9, 0x9A5BC4, 0xD9DCE6]
    static let colors = [0x3E7BD6, 0xD9534F, 0x3FA66B, 0xE59A35, 0x8A5BC9, 0x2FA3A8, 0xE078A6, 0x5B6478]
    typealias Layer = (from: Int, rows: [String])

    static let base = [
        "....kkkkkkkk....", "...kssssssssk...", "...kssssssssk...", "...kssssssssk...", "..ksskssssksSk..", "..ksskssssksSk..",
        "...kpsssssspk...", "...ksssmmsssk...", "....kssssssk....", "....kkSSSSkk....", "..kkoooSSoookk..", ".koooooooooooOk.", ".koooooooooooOk.",
    ]
    static let outfits: [Layer] = [
        (13, []),                                                                    // plain shirt
        (13, ["..kkooowwoookk..", ".koooowaawoooOk.", ".koooooaaooooOk."]),         // suit and tie
        (13, ["..kkOooSSooOkk..", ".kooowoooowooOk.", ".kooowoooowooOk."]),         // hoodie
        (13, ["..kwwwaaaawwwk..", ".kwwOwwaawwOwwk.", ".kOOowwwwwwoOOk."]),         // armour
        (13, ["..kkoooSSoookk..", ".kwwwwwwwwwwwwk.", ".koooooooooooOk."]),         // stripes
        (13, ["..kkaooaaooakk..", ".koooooaaooooOk.", ".koooooaaooooOk."]),         // robe
    ]
    static let hairs: [Layer] = [
        (2, ["....HHHHHHHH....", "...HhhhhhhhhH...", "..HhhhhhhhhhhH..", "..HhhhhhhhhhhH..", "..Hhh..hh..hhH..", "..Hh........hH.."]),
        (0, ["....H..H..H.....", "...HhHHhHHhH....", "..HhhhhhhhhhH...", "..HhhhhhhhhhhH..", ".HhhhhhhhhhhhhH.", "..HhhhhhhhhhhH..", "..HhH.hH.hH.hH.."]),
        (2, ["....HHHHHHHH....", "...HhhhhhhhhH...", "..HhhhhhhhhhhH..", "..HhhhhhhhhhhH..", "..HhhhhH...hhH..", "..Hh........hH..", "..Hh........hH..",
             "..Hh........hH..", "..Hh........hH..", "..Hh........hH..", "..HhH......HhH..", "..HHH......HHH.."]),
        (2, ["....HHHHHHHH....", "...HhhhhhhhhH...", "..HhhhhhhhhhhH..", "..HhhhhhhhhhhH..", "..HhhhhhhhhhhH..", "..Hh........hH..", "..Hh........hH..",
             "..Hh........hH..", "..Hhh......hhH..", "..HHH......HHH.."]),
        (0, ["......HHHH......", ".....HhhhhH.....", "....HHhhhhHH....", "...HhhhhhhhhH...", "..HhhhhhhhhhhH..", "..HhhhhhhhhhhH..", "..Hhh......hhH..", "..H..........H.."]),
        (1, ["....HHHHHHHH....", "..HHhhhhhhhhHH..", ".HhhhhhhhhhhhhH.", ".HhhhhhhhhhhhhH.", ".HhhhhhhhhhhhhH.", ".HhhhH.hh.HhhhH.", ".Hhh........hhH.",
             ".Hhh........hhH.", "..HH........HH.."]),
        (2, ["....HHHHHHHH....", "HH.HhhhhhhhhH.HH", "HhHhhhhhhhhhhHhH", "HhHhhhhhhhhhhHhH", "HhHhh..hh..hhHhH", "HhH..........HhH", "HhH..........HhH", ".H............H."]),
        (2, []),                                                                     // none
    ]
    static let extras: [Layer] = [
        (0, []),
        (6, ["...kkkk..kkkk...", "...kwkkkkkkwk...", "...kwkk..kkwk...", "...kkkk..kkkk..."]),                                            // glasses
        (1, ["....aaaaaaaa....", "...a........a...", "..a..........a..", ".a............a.", ".a............a.", "kaa..........aak",
             "kaa..........aak", "kaa..........aak"]),                                                                                   // headphones
        (1, ["....AAAAAAAA....", "...AaaaaaaaaA...", "..AaaaaaaaaaaA..", "..AaaaawwaaaaA..",
             "kkkkkkkkkkkkkk.."]),                                                                                                       // cap
        (0, ["...y...yy...y...", "...yy.yyyy.yy...", "...yyyyyyyyyy...", "...yryyrryyry..."]),                                            // crown
        (0, [".........aa.....", "......aaaa......", ".....aayaaa.....", "....aaaaaaaa....", "...yyyyyyyyyy...", "AAAAAAAAAAAAAAAA"]),    // wizard's hat
        (0, ["..kk........kk..", "..kakk....kkak..", "..kaak....kaak.."]),                                                                // cat ears
        (5, ["...kkkkkkkkkk...", "....kkkk........", "....kkkk........", "....kkk........."]),                                            // eye patch
        (9, ["...kaaaaaaaak...", "...kaaaaaaaak...", "....kaaaaaak...."]),                                                                // mask
    ]
}

/// A character's picture, its pixels sharp at any size.
final class FaceView: NSView {
    var face: Face { didSet { needsDisplay = true } }
    init(_ f: Face, side: CGFloat) {
        face = f
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ r: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext, let p = face.picture else { return }
        FaceView.draw(p, in: bounds, c)
    }
    static func draw(_ p: CGImage, in r: NSRect, _ c: CGContext) {
        c.saveGState()
        c.addPath(CGPath(roundedRect: r, cornerWidth: r.width * 0.24, cornerHeight: r.width * 0.24, transform: nil))
        c.clip()
        c.interpolationQuality = .none
        c.draw(p, in: r)
        c.restoreGState()
    }
}

/// The picture and its parts, each stepped through with a pair of arrows.
final class FacePicker: NSView {
    private(set) var face: Face { didSet { view.face = face } }
    private let view: FaceView
    init(_ f: Face) {
        face = f
        view = FaceView(f, side: 72)
        super.init(frame: .zero)
        let shuffle = ActionButton("Shuffle", symbol: "dice", size: 11.5) { [weak self] in self?.face = .random() }
        shuffle.toolTip = "Make a new character"
        let cells = Face.parts.map { p -> NSView in
            func step(_ by: Int, _ icon: String, _ tip: String) -> ActionButton {
                let b = ActionButton("", symbol: icon, size: 10) { [weak self] in
                    guard let self = self else { return }
                    self.face[keyPath: p.key] = (self.face[keyPath: p.key] + by + p.count) % p.count
                }
                b.toolTip = tip + " " + p.name.lowercased()
                b.setAccessibilityLabel(b.toolTip)
                return b
            }
            let name = makeLabel(p.name, size: 11.5)
            name.alignment = .center
            name.widthAnchor.constraint(equalToConstant: 58).isActive = true
            return hstack([step(-1, "chevron.left", "Previous"), name, step(1, "chevron.right", "Next")], spacing: 0)
        }
        let grid = vstack(stride(from: 0, to: cells.count, by: 2).map { hstack(Array(cells[$0..<min($0 + 2, cells.count)]), spacing: 6) }, spacing: 6)
        let left = vstack([view, shuffle], spacing: 4)
        left.alignment = .centerX
        let row = hstack([left, grid], spacing: 12)
        row.alignment = .top
        pin(row, in: self)
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel("The bot's picture")
    }
    required init?(coder: NSCoder) { fatalError("not used") }
}
