import Foundation

// Resolve supported clients from both system-wide and per-user Applications folders.
// Keep the first system-wide path as the fallback so tests and diagnostics can still
// construct the intended command when the client is not installed on this Mac.
enum ClientPath {
    private static var applicationRoots: [URL] {
        [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                "Applications", isDirectory: true),
        ]
    }

    static func application(_ name: String) -> URL {
        resolveApplication(name, roots: applicationRoots)
    }

    static func executable(_ name: String, relativePath: String) -> String {
        resolveExecutable(name, relativePath: relativePath, roots: applicationRoots)
    }

    // Internal for isolated tests; production callers use applicationRoots above.
    static func resolveApplication(_ name: String, roots: [URL]) -> URL {
        let candidates = roots.map { $0.appendingPathComponent(name + ".app", isDirectory: true) }
        return candidates.first(where: { isDirectory($0) }) ?? candidates[0]
    }

    static func resolveExecutable(_ name: String, relativePath: String, roots: [URL]) -> String {
        let candidates = roots.map {
            $0.appendingPathComponent(name + ".app", isDirectory: true)
                .appendingPathComponent(relativePath).path
        }
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) ?? candidates[0]
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }
}
