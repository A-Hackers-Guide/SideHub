//
//  SideHubLog.swift
//  SideHubJIT
//
//  One log for everything SideHub does: sign-in, signing, connection, JIT, backups.
//  Written to Documents/SideHub/Logs/sidehub.log. Can be switched off in Settings.
//  Never records passwords, codes, tokens or certificate passwords.
//

import Foundation

public enum SideHubLog {
    public static let enabledKey = "SHLoggingEnabled"
    private static let queue = DispatchQueue(label: "sidehub.log", qos: .utility)
    private static let maxBytes = 2 * 1024 * 1024

    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    public static var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("SideHub/Logs/sidehub.log")
    }

    public static let didChange = Notification.Name("SideHubLogDidChange")

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// `area` is a short tag like "account", "jit", "signing".
    public static func log(_ area: String, _ message: String) {
        guard isEnabled else { return }
        let now = Date()
        let key = "[\(area)] \(message)"
        queue.async {
            // Collapse a line repeated back to back: keep the first, count the rest, and note the
            // count when something else is logged (or every 1000 repeats). A runaway loop can't
            // flood the log and push the useful lines out.
            if key == lastKey {
                repeatCount += 1
                guard repeatCount % 1000 == 0 else { return }
                append("\(stamp.string(from: now)) [log] Previous line repeated \(repeatCount) times so far\n")
                return
            }
            if repeatCount > 0 {
                append("\(stamp.string(from: now)) [log] Previous line repeated \(repeatCount) more times\n")
            }
            lastKey = key
            repeatCount = 0
            append("\(stamp.string(from: now)) \(key)\n")
        }
    }

    // Guarded by `queue`.
    private static var lastKey: String?
    private static var repeatCount = 0

    private static func append(_ line: String) {
        let url = fileURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int), size > maxBytes {
            let old = url.deletingPathExtension().appendingPathExtension("old.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
        scheduleChangeNotification()
    }

    // didChange is posted at most twice a second, however fast lines arrive. Guarded by `queue`.
    private static var notifyScheduled = false

    private static func scheduleChangeNotification() {
        guard !notifyScheduled else { return }
        notifyScheduled = true
        queue.asyncAfter(deadline: .now() + 0.5) {
            notifyScheduled = false
            DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
        }
    }

    /// The newest `maxBytes` of the log (starting at a line boundary), without reading the whole file.
    public static func readTail(maxBytes: Int = 200 * 1024) -> (text: String, truncated: Bool) {
        queue.sync {
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return ("", false) }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
            try? handle.seek(toOffset: start)
            var data = (try? handle.readToEnd()) ?? Data()
            if start > 0, let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
                data = data.subdata(in: data.index(after: newline)..<data.endIndex)
            }
            return (String(decoding: data, as: UTF8.self), start > 0)
        }
    }

    public static func read() -> String {
        queue.sync { (try? String(contentsOf: fileURL, encoding: .utf8)) ?? "" }
    }

    public static func clear() {
        queue.sync {
            try? FileManager.default.removeItem(at: fileURL)
            try? FileManager.default.removeItem(at: fileURL.deletingPathExtension().appendingPathExtension("old.log"))
        }
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
