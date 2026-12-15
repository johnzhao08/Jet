import Foundation
import CoreGraphics

/// Notes about rare bugs, kept on this device (never in a vault, never synced) so their cause can be found.
/// On iPad they are in Documents/Jet Logs, which the Files app shows under On My iPad › Jet › Jet Logs, and
/// Finder shows when the iPad is connected. Each file keeps roughly its last 150 KB, newest last; the first
/// line written in each launch names the app build and system.
enum DiagnosticLog: String {
    /// Erasing the eraser guard put back or threw away (see `EraserGuard`).
    case eraser = "eraser-log.txt"
    /// Finger drags on a page that didn't scroll it, and when scrolling worked again.
    case scroll = "scroll-log.txt"

    /// The folder the logs go in, chosen once per launch (on first use, which `prepare` makes early).
    /// iPad vaults are folders in Documents too, so a folder is only used if Jet made it: it holds a hidden
    /// marker file. A vault or other folder already named "Jet Logs" is left alone and the next name is used.
    /// Once made, the folder also keeps a vault from being created with its name.
    static let folder: URL = chooseFolder()

    private static let markerName = ".jet-diagnostic-logs"

    private static func chooseFolder() -> URL {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if os(iOS)
        let base = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let names = ["Jet Logs", "Jet Diagnostic Logs"]
        #else
        let base = support
        let names = ["Jet Logs"]
        #endif
        for name in names {
            let candidate = base.appendingPathComponent(name, isDirectory: true)
            if fm.fileExists(atPath: candidate.appendingPathComponent(markerName).path) { return candidate }
            if !fm.fileExists(atPath: candidate.path), makeFolder(candidate) { return candidate }
        }
        // Out of sight, but never in anyone's way.
        return support.appendingPathComponent("Jet Diagnostic Logs", isDirectory: true)
    }

    /// Makes a log folder with its marker. False if either couldn't be made.
    @discardableResult
    private static func makeFolder(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil else { return false }
        return fm.createFile(atPath: url.appendingPathComponent(markerName).path,
                             contents: Data("Jet's diagnostic logs. Safe to delete.\n".utf8))
    }

    private static let queue = DispatchQueue(label: "Jet.DiagnosticLog", qos: .utility)
    /// The logs written to in this launch. Only touched on `queue`.
    private static var started: Set<String> = []

    /// Appends a line, stamped with the time, off the main thread.
    func write(_ line: String) {
        let stamped = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
        let name = rawValue
        Self.queue.async {
            var text = stamped
            if !Self.started.contains(name) {
                Self.started.insert(name)
                text = "— " + Self.systemDescription + "\n" + text
            }
            Self.append(text, to: Self.folder.appendingPathComponent(name))
        }
    }

    private static func append(_ text: String, to url: URL) {
        let fm = FileManager.default
        // Deleted in Files while Jet was open: made again, marker and all.
        if !fm.fileExists(atPath: folder.path) { makeFolder(folder) }
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
        let size = (try? handle.offset()) ?? 0
        try? handle.close()
        if size > 200_000, let all = try? String(contentsOf: url, encoding: .utf8) {
            try? String(all.suffix(150_000)).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// e.g. "Jet 1.0 (24) on iPad15,5, Version 27.2 (Build 24C5089c)".
    private static var systemDescription: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        var system = utsname()
        uname(&system)
        let machine = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return "Jet \(version) (\(build)) on \(machine), \(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    /// Sets up the log folder at launch, so it's there to find in Files and its name is taken. Build 23 kept
    /// the eraser log in Application Support, which nothing outside the app can reach: it is moved into the
    /// folder so its notes can be read, beside a newer log rather than over it.
    static func prepare() {
        queue.async {
            let fm = FileManager.default
            let folder = folder
            let old = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("eraser-log.txt")
            guard fm.fileExists(atPath: old.path) else { return }
            let current = folder.appendingPathComponent(DiagnosticLog.eraser.rawValue)
            let target = fm.fileExists(atPath: current.path)
                ? folder.appendingPathComponent("eraser-log-build-23.txt") : current
            if fm.fileExists(atPath: target.path) { return }
            try? fm.moveItem(at: old, to: target)
        }
    }

    static func describe(_ rect: CGRect) -> String {
        rect.isNull ? "none" : String(format: "(%.0f,%.0f %.0fx%.0f)", rect.minX, rect.minY, rect.width, rect.height)
    }

    static func describe(_ point: CGPoint) -> String { String(format: "(%.0f,%.0f)", point.x, point.y) }

    static func describe(_ size: CGSize) -> String { String(format: "%.0fx%.0f", size.width, size.height) }
}
