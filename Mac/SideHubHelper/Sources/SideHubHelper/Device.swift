//
//  Device.swift
//  SideHub Helper
//
//  Talks to the iPhone with Apple's own `xcrun devicectl` (USB or Wi-Fi), reading and writing
//  files in SideHub's app data container.
//

import Foundation

struct PhoneDevice: Equatable, Identifiable {
    let id: String          // CoreDevice identifier
    let name: String
    let udid: String
    let transport: String   // "wired", "localNetwork", …
    let paired: Bool

    var connectionText: String {
        switch transport {
        case "wired": return "USB"
        case "localNetwork": return "Wi-Fi"
        default: return transport.isEmpty ? "offline" : transport
        }
    }
}

struct HubStatus: Equatable {
    var expiry: Date?
    var jitReady = false
    var certificateReady = false
    var version = ""
    var updated: Date?
}

enum DeviceError: LocalizedError {
    case command(String)
    var errorDescription: String? { if case .command(let s) = self { return s }; return nil }
}

enum Shell {
    /// Runs a tool and returns stdout; throws with stderr/stdout on non-zero exit.
    @discardableResult
    static func run(_ launchPath: String, _ args: [String], cwd: URL? = nil, timeout: TimeInterval = 120,
                    onLine: (@Sendable (String) -> Void)? = nil) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: launchPath)
            process.arguments = args
            if let cwd { process.currentDirectoryURL = cwd }
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            let buffer = LockedData()
            // Signalled when the pipe reaches EOF. Children (e.g. xcodebuild's helpers) can keep the
            // write end open after the tool exits, so never block on readDataToEndOfFile.
            let eof = DispatchSemaphore(value: 0)
            out.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else {
                    handle.readabilityHandler = nil
                    eof.signal()
                    return
                }
                buffer.append(chunk)
                if let onLine, let text = String(data: chunk, encoding: .utf8) {
                    text.split(separator: "\n").forEach { onLine(String($0)) }
                }
            }
            let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            process.terminationHandler = { p in
                timer.cancel()
                // Give the handler a moment to deliver the last output, then stop reading.
                _ = eof.wait(timeout: .now() + 2)
                // No explicit close(): it could race a handler call already in flight. Removing the
                // handler stops reading; the handle closes when the Pipe is released.
                out.fileHandleForReading.readabilityHandler = nil
                let text = String(data: buffer.data, encoding: .utf8) ?? ""
                if p.terminationStatus == 0 {
                    continuation.resume(returning: text)
                } else {
                    let tail = text.split(separator: "\n").suffix(6).joined(separator: "\n")
                    continuation.resume(throwing: DeviceError.command(tail.isEmpty ? "exit \(p.terminationStatus)" : tail))
                }
            }
            do {
                try process.run()
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                timer.cancel()
                continuation.resume(throwing: error)
            }
        }
    }

    @discardableResult
    static func xcrun(_ args: [String], timeout: TimeInterval = 120) async throws -> String {
        try await run("/usr/bin/xcrun", args, timeout: timeout)
    }
}

final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    func append(_ d: Data) { lock.lock(); storage.append(d); lock.unlock() }
    var data: Data { lock.lock(); defer { lock.unlock() }; return storage }
}

enum DeviceControl {
    static let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("SideHubHelper", isDirectory: true)

    private static func jsonOutput(_ args: [String], timeout: TimeInterval = 60) async throws -> [String: Any] {
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let out = tmp.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: out) }
        try await Shell.xcrun(["devicectl"] + args + ["--json-output", out.path, "--quiet"], timeout: timeout)
        let data = try Data(contentsOf: out)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    static func listPhones() async throws -> [PhoneDevice] {
        let json = try await jsonOutput(["list", "devices"])
        let devices = ((json["result"] as? [String: Any])?["devices"] as? [[String: Any]]) ?? []
        return devices.compactMap { d in
            let hw = d["hardwareProperties"] as? [String: Any] ?? [:]
            let conn = d["connectionProperties"] as? [String: Any] ?? [:]
            let props = d["deviceProperties"] as? [String: Any] ?? [:]
            guard (hw["platform"] as? String) == "iOS",
                  (hw["reality"] as? String) != "simulated",
                  let id = d["identifier"] as? String else { return nil }
            return PhoneDevice(id: id,
                               name: props["name"] as? String ?? "iPhone",
                               udid: hw["udid"] as? String ?? id,
                               transport: conn["transportType"] as? String ?? "",
                               paired: (conn["pairingState"] as? String) == "paired")
        }
        .filter { $0.paired && !$0.transport.isEmpty }
    }

    static func isInstalled(bundleID: String, on device: PhoneDevice) async -> Bool {
        guard let json = try? await jsonOutput(["device", "info", "apps", "--device", device.id, "--bundle-id", bundleID]) else { return false }
        let apps = ((json["result"] as? [String: Any])?["apps"] as? [[String: Any]]) ?? []
        return !apps.isEmpty
    }

    /// Copies a file from SideHub's Documents folder on the phone.
    static func copyFrom(_ remotePath: String, bundleID: String, device: PhoneDevice) async throws -> Data {
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let local = tmp.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        try await Shell.xcrun(["devicectl", "device", "copy", "from", "--device", device.id,
                               "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                               "--source", remotePath, "--destination", local.path, "--quiet"], timeout: 60)
        return try Data(contentsOf: local)
    }

    /// Copies a local file into SideHub's container on the phone.
    static func copyTo(_ local: URL, remotePath: String, bundleID: String, device: PhoneDevice) async throws {
        try await Shell.xcrun(["devicectl", "device", "copy", "to", "--device", device.id,
                               "--domain-type", "appDataContainer", "--domain-identifier", bundleID,
                               "--source", local.path, "--destination", remotePath, "--quiet"], timeout: 60)
    }

    static func readStatus(bundleID: String, device: PhoneDevice) async throws -> HubStatus {
        let data = try await copyFrom("Documents/SideHub/status.json", bundleID: bundleID, device: device)
        let obj = (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        var s = HubStatus()
        if let e = obj["expiry"] as? Double { s.expiry = Date(timeIntervalSince1970: e) }
        if let u = obj["updated"] as? Double { s.updated = Date(timeIntervalSince1970: u) }
        s.jitReady = obj["jitReady"] as? Bool ?? false
        s.certificateReady = obj["certificateReady"] as? Bool ?? false
        s.version = obj["version"] as? String ?? ""
        return s
    }

    /// Tells the hub the helper is alive (shown in SideHub's setup).
    static func writeHeartbeat(bundleID: String, device: PhoneDevice) async throws {
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let file = tmp.appendingPathComponent("helper.json")
        let obj: [String: Any] = ["lastSeen": Date().timeIntervalSince1970,
                                  "host": Host.current().localizedName ?? "Mac"]
        try JSONSerialization.data(withJSONObject: obj).write(to: file)
        try await copyTo(file, remotePath: "Documents/SideHub/helper.json", bundleID: bundleID, device: device)
    }

    static func sendPairingFile(_ file: URL, bundleID: String, device: PhoneDevice) async throws {
        try await copyTo(file, remotePath: "Documents/SideHub/Inbox/pairingFile.plist", bundleID: bundleID, device: device)
    }

    static func install(app: URL, device: PhoneDevice) async throws {
        try await Shell.xcrun(["devicectl", "device", "install", "app", "--device", device.id, app.path, "--quiet"], timeout: 600)
    }
}
