import Foundation

/// DSH ships a private copy of zod inside nearly every one of its packages, and Node loads
/// each copy as a separate module: about 3 of the harness's 6–7 seconds to start. Copies of
/// the same version become links to one shared copy, so Node reads zod once. zod has no
/// dependencies, so the place it is loaded from cannot change what it loads. Safe to run on
/// every start: copies that are already links are left alone. Returns how many were linked.
@discardableResult
func dedupeZod(runtime: String) -> Int {
    let fm = FileManager.default
    let modules = runtime + "/node_modules"
    let shared = modules + "/.mieru-shared"
    var packages: [String] = []
    for name in (try? fm.contentsOfDirectory(atPath: modules)) ?? [] where !name.hasPrefix(".") {
        if name.hasPrefix("@") {
            for sub in (try? fm.contentsOfDirectory(atPath: modules + "/" + name)) ?? [] {
                packages.append(name + "/" + sub)
            }
        } else {
            packages.append(name)
        }
    }
    var linked = 0
    for pkg in packages.sorted() {
        let copy = modules + "/" + pkg + "/node_modules/zod"
        // Only real folders: a link is a copy handled on an earlier start.
        guard let type = try? fm.attributesOfItem(atPath: copy)[.type] as? FileAttributeType,
              type == .typeDirectory,
              let data = fm.contents(atPath: copy + "/package.json"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String,
              version.range(of: "^[0-9A-Za-z.+-]+$", options: .regularExpression) != nil
        else { continue }
        let target = shared + "/zod@" + version
        let old = copy + ".mieru-old"
        do {
            if !fm.fileExists(atPath: target) {
                // The first copy of each version becomes the shared one.
                try fm.createDirectory(atPath: shared, withIntermediateDirectories: true)
                try fm.moveItem(atPath: copy, toPath: target)
            } else {
                try? fm.removeItem(atPath: old)
                try fm.moveItem(atPath: copy, toPath: old)
            }
            // Relative, so the runtime folder can still be moved as a whole.
            let depth = pkg.split(separator: "/").count + 1
            let up = String(repeating: "../", count: depth)
            do {
                try fm.createSymbolicLink(atPath: copy, withDestinationPath: up + ".mieru-shared/zod@" + version)
            } catch {
                // Put the package back the way it was.
                if fm.fileExists(atPath: old) { try? fm.moveItem(atPath: old, toPath: copy) }
                else { try? fm.moveItem(atPath: target, toPath: copy) }
                continue
            }
            try? fm.removeItem(atPath: old)
            linked += 1
        } catch {
            continue
        }
    }
    return linked
}
