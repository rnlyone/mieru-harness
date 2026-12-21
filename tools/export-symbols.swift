// Exports every SF Symbol the app names as a template image (PNG at 3x), for macOS 10.15, which has no
// SF Symbols (see SymbolFallback in src/glass.swift). Run by build.sh on the build Mac:
//
//   export-symbols <out dir> src/*.swift
//
// Any string literal in the sources that names a symbol is exported (a name that is not a
// symbol is skipped), so a symbol chosen at run time from a table is covered as well.

import AppKit

let args = CommandLine.arguments.dropFirst()
guard let out = args.first else { print("usage: export-symbols <out dir> <sources…>"); exit(2) }
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

var names = Set<String>()
let literal = try! NSRegularExpression(pattern: "\"([a-z][a-z0-9]*(?:\\.[a-z0-9]+)*)\"")
for file in args.dropFirst() {
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
    for m in literal.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
        names.insert((text as NSString).substring(with: m.range(at: 1)))
    }
}

var count = 0
for name in names.sorted() {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil),
          let img = base.withSymbolConfiguration(.init(pointSize: 32, weight: .medium)) else { continue }
    // A bitmap at three times the size (a PDF context draws symbols as solid boxes).
    let scale: CGFloat = 3
    let w = Int(ceil(img.size.width * scale)), h = Int(ceil(img.size.height * scale))
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
    rep.size = img.size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(origin: .zero, size: img.size))
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent(name + ".png"))
    count += 1
}
print("  exported \(count) symbols")
