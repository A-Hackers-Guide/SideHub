//
//  SideHubStatus.swift
//  SideHub
//
//  Hub-wide state: signing expiry, JIT connection, SideStore certificate, Mac helper hand-off,
//  expiry notifications. Everything persistent lives in the hub's own container, so it survives
//  hub updates and re-signing (same bundle ID → same data container).
//

import Foundation
import Combine
import UIKit
import UserNotifications
import SideHubJIT

@MainActor
final class SideHubStatus: ObservableObject {
    static let shared = SideHubStatus()

    @Published private(set) var jit: SideHubJIT.Status = .noPairingFile
    @Published private(set) var expiry: Date?
    @Published private(set) var certificateReady = false
    @Published private(set) var helperLastSeen: Date?
    @Published var lastJITResult: String?
    @Published var notice: String?

    var hasBuiltInSideStore: Bool { UserDefaults.sideStoreExist() }

    /// Folder the Mac helper and the hub use to hand files to each other.
    static let exchangeURL = LCPath.docPath.appendingPathComponent("SideHub", isDirectory: true)
    static let inboxURL = exchangeURL.appendingPathComponent("Inbox", isDirectory: true)
    static let statusFileURL = exchangeURL.appendingPathComponent("status.json")
    static let helperFileURL = exchangeURL.appendingPathComponent("helper.json")

    private var cancellables = Set<AnyCancellable>()
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        SideHubJIT.bootstrap()
        SideHubJITBridge.registerDefaults()
        try? FileManager.default.createDirectory(at: Self.inboxURL, withIntermediateDirectories: true)

        SideHubJIT.statusChanges
            .sink { [weak self] in self?.refreshJIT() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.refresh(connect: true) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in self?.writeStatusFile() }
            .store(in: &cancellables)
        refresh(connect: true)
    }

    func refresh(connect: Bool = false) {
        importFromInbox()
        expiry = Self.readProvisioningExpiry()
        certificateReady = LCSharedUtils.certificatePassword() != nil
        helperLastSeen = Self.readHelperLastSeen()
        if connect { SideHubJIT.connect() }
        refreshJIT()
        scheduleExpiryNotifications()
        writeStatusFile()
    }

    private func refreshJIT() {
        // Publishers fire on objectWillChange; read the new value on the next turn.
        DispatchQueue.main.async { self.jit = SideHubJIT.status }
    }

    // MARK: Pairing file / Mac helper hand-off

    func importPairingFile(_ url: URL) {
        do {
            try SideHubJIT.importPairingFile(from: url)
            notice = "Pairing file imported"
            SideHubJIT.connect(reconnect: true)
        } catch {
            notice = "Couldn't import pairing file: \(error.localizedDescription)"
        }
        refreshJIT()
    }

    /// The Mac helper drops a pairing file into Documents/SideHub/Inbox over USB or Wi-Fi.
    private func importFromInbox() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: Self.inboxURL, includingPropertiesForKeys: nil) else { return }
        for item in items where ["plist", "mobiledevicepairing"].contains(item.pathExtension.lowercased()) {
            importPairingFile(item)
            try? fm.removeItem(at: item)
        }
    }

    private static func readHelperLastSeen() -> Date? {
        guard let data = try? Data(contentsOf: helperFileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ts = obj["lastSeen"] as? Double else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    /// Read by the Mac helper so it can warn you and re-install before the hub expires.
    func writeStatusFile() {
        var obj: [String: Any] = [
            "updated": Date().timeIntervalSince1970,
            "bundleID": Bundle.main.bundleIdentifier ?? "",
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "jitReady": jit.isReady,
            "certificateReady": certificateReady,
        ]
        if let expiry { obj["expiry"] = expiry.timeIntervalSince1970 }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
            try? data.write(to: Self.statusFileURL, options: .atomic)
        }
    }

    // MARK: Signing expiry

    /// Expiration of the hub's own provisioning profile (7 days on a free Apple ID).
    static func readProvisioningExpiry() -> Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex)
        else { return nil }
        let plistData = data.subdata(in: start.lowerBound..<end.upperBound)
        let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        return plist?["ExpirationDate"] as? Date
    }

    var expiryText: String {
        guard let expiry else { return "Signing date unknown" }
        let remaining = expiry.timeIntervalSinceNow
        if remaining <= 0 { return "Expired — refresh now" }
        let days = Int(remaining / 86_400), hours = Int(remaining.truncatingRemainder(dividingBy: 86_400) / 3600)
        return days > 0 ? "Signed for \(days)d \(hours)h" : "Expires in \(hours)h"
    }

    var expiryIsUrgent: Bool { (expiry?.timeIntervalSinceNow ?? .infinity) < 2 * 86_400 }

    func requestNotificationPermission() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { scheduleExpiryNotifications() }
        return granted
    }

    func scheduleExpiryNotifications() {
        let center = UNUserNotificationCenter.current()
        let ids = ["sidehub.expiry.48h", "sidehub.expiry.24h", "sidehub.expiry.2h"]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        guard let expiry else { return }
        let offsets: [(String, TimeInterval, String)] = [
            (ids[0], 48 * 3600, "SideHub expires in 2 days"),
            (ids[1], 24 * 3600, "SideHub expires tomorrow"),
            (ids[2], 2 * 3600, "SideHub expires in 2 hours"),
        ]
        for (id, offset, title) in offsets {
            let fire = expiry.addingTimeInterval(-offset)
            guard fire > Date() else { continue }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = "Open SideHub and tap Refresh (or plug in near your Mac running SideHub Helper) to keep your apps working."
            content.sound = .default
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            center.add(UNNotificationRequest(identifier: id, content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)))
        }
    }

    // MARK: SideStore certificate (needed to run apps on iOS 26+)

    /// Imports the signing certificate the built-in SideStore saved after you signed in.
    @discardableResult
    func importCertificateFromBuiltInSideStore() -> String? {
        func read(_ account: String) -> Data? {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrService as String: "com.kdt.livecontainer",   // where LiveContainer's SideStore fork stores it
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ]
            var item: CFTypeRef?
            return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
        }
        guard let cert = read("signingCertificate") else {
            return "No certificate yet. Sign in inside SideStore first, then come back."
        }
        let password = read("signingCertificatePassword").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        LCUtils.appGroupUserDefault.set(cert, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateReady = true
        writeStatusFile()
        return nil
    }
}
