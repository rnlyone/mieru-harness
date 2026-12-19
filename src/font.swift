import AppKit
import CoreText

/// The typeface of the interface: the system font, or Lexend (bundled, SIL Open Font
/// License). Lexend replaces the system font wherever the app asks for it, so every label,
/// button and message takes it without each view knowing. Code stays monospaced.
enum InterfaceFont {
    static let lexendName = "Lexend"
    private static var cache: [String: NSFont] = [:]
    private static var installed = false

    /// Lexend unless System is chosen in Settings (MIERU_FONT=lexend|system overrides it for a
    /// preview run). Lexend is the main font since 1.4.1.
    static var lexend: Bool {
        get {
            if let env = ProcessInfo.processInfo.environment["MIERU_FONT"] { return env.lowercased() == "lexend" }
            return UserDefaults.standard.string(forKey: "interfaceFont") != "system"
        }
        set { UserDefaults.standard.set(newValue ? "lexend" : "system", forKey: "interfaceFont") }
    }

    /// Call once, before the first window is made.
    static func install() {
        guard lexend, !installed, register() else { return }
        installed = true
        swap(#selector(NSFont.systemFont(ofSize:weight:)), #selector(NSFont.mieru_systemFont(ofSize:weight:)))
        swap(#selector(NSFont.systemFont(ofSize:)), #selector(NSFont.mieru_systemFont(ofSize:)))
        swap(#selector(NSFont.boldSystemFont(ofSize:)), #selector(NSFont.mieru_boldSystemFont(ofSize:)))
        swap(#selector(NSFont.labelFont(ofSize:)), #selector(NSFont.mieru_labelFont(ofSize:)))
        swap(#selector(NSFont.messageFont(ofSize:)), #selector(NSFont.mieru_messageFont(ofSize:)))
    }

    private static func register() -> Bool {
        guard let url = Bundle.main.url(forResource: "Lexend-VariableFont_wght", withExtension: "ttf", subdirectory: "fonts")
                ?? ProcessInfo.processInfo.environment["MIERU_FONT_FILE"].map({ URL(fileURLWithPath: $0) }) else { return false }
        var error: Unmanaged<CFError>?
        if !CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error) {
            // Already there (a copy installed on this Mac) is fine.
            if NSFont(name: lexendName, size: 12) == nil { return false }
        }
        return NSFont(name: lexendName, size: 12) != nil
    }

    private static func swap(_ a: Selector, _ b: Selector) {
        guard let m1 = class_getClassMethod(NSFont.self, a), let m2 = class_getClassMethod(NSFont.self, b) else { return }
        method_exchangeImplementations(m1, m2)
    }

    /// Lexend at a weight, from its variable `wght` axis (100–900). Slightly smaller than
    /// asked: Lexend is wider than the system font, and the layout was drawn for that.
    static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont? {
        let w: Int
        switch weight.rawValue {
        case ..<(-0.7): w = 200
        case ..<(-0.5): w = 100
        case ..<(-0.2): w = 300
        case ..<(0.15): w = 400
        case ..<(0.27): w = 500
        case ..<(0.35): w = 600
        case ..<(0.5): w = 700
        case ..<(0.6): w = 800
        default: w = 900
        }
        let key = "\(size)-\(w)"
        if let hit = cache[key] { return hit }
        let tag = NSNumber(value: 0x7767_6874) // 'wght'
        let d = NSFontDescriptor(name: lexendName, size: size).addingAttributes([.variation: [tag: NSNumber(value: w)]])
        guard let f = NSFont(descriptor: d, size: (size * 0.95).rounded(.toNearestOrEven)) else { return nil }
        cache[key] = f
        return f
    }
}

extension NSFont {
    // After the swap these names call the system's own versions.
    @objc class func mieru_systemFont(ofSize size: CGFloat, weight: NSFont.Weight) -> NSFont {
        InterfaceFont.font(size, weight) ?? mieru_systemFont(ofSize: size, weight: weight)
    }
    @objc class func mieru_systemFont(ofSize size: CGFloat) -> NSFont {
        InterfaceFont.font(size == 0 ? NSFont.systemFontSize : size, .regular) ?? mieru_systemFont(ofSize: size)
    }
    @objc class func mieru_boldSystemFont(ofSize size: CGFloat) -> NSFont {
        InterfaceFont.font(size == 0 ? NSFont.systemFontSize : size, .bold) ?? mieru_boldSystemFont(ofSize: size)
    }
    @objc class func mieru_labelFont(ofSize size: CGFloat) -> NSFont {
        InterfaceFont.font(size == 0 ? NSFont.labelFontSize : size, .regular) ?? mieru_labelFont(ofSize: size)
    }
    @objc class func mieru_messageFont(ofSize size: CGFloat) -> NSFont {
        InterfaceFont.font(size == 0 ? NSFont.systemFontSize : size, .regular) ?? mieru_messageFont(ofSize: size)
    }
}
