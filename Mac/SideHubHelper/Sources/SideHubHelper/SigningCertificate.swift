//
//  SigningCertificate.swift
//  SideHub Helper
//
//  Exports the Mac's "Apple Development" identity for your team (the certificate Xcode made and
//  signed SideHub with) as a password-protected .p12 and sends it to SideHub on the iPhone.
//  SideHub then signs the apps you add with the same certificate that's in its own profile.
//  macOS asks you once to allow the export (keychain prompt).
//

import Foundation
import Security

enum SigningCertificate {
    struct Export {
        let p12: Data
        let password: String
        let name: String
    }

    static func exportIdentity(teamID: String) throws -> Export {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity] else {
            throw HelperError("No signing identities in your keychain. Sign in to Xcode ▸ Settings ▸ Accounts and build SideHub once.")
        }

        var best: (SecIdentity, String, Date)?
        for identity in identities {
            var cert: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { continue }
            let name = (SecCertificateCopySubjectSummary(cert) as String?) ?? ""
            guard name.hasPrefix("Apple Development") else { continue }
            guard organizationalUnit(cert) == teamID else { continue }
            let notAfter = notAfterDate(cert) ?? .distantPast
            guard notAfter > Date() else { continue }
            if best == nil || notAfter > best!.2 { best = (identity, name, notAfter) }
        }
        guard let (identity, name, _) = best else {
            throw HelperError("No Apple Development certificate for team \(teamID) on this Mac. Build SideHub once from Xcode so it creates one.")
        }

        let password = UUID().uuidString
        var params = SecItemImportExportKeyParameters()
        params.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        params.passphrase = Unmanaged.passUnretained(password as CFString)
        var data: CFData?
        let status = SecItemExport(identity, .formatPKCS12, [], &params, &data)
        guard status == errSecSuccess, let data else {
            throw HelperError("macOS didn't allow exporting the certificate (\(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")). Click Allow when asked.")
        }
        return Export(p12: data as Data, password: password, name: name)
    }

    private static func organizationalUnit(_ cert: SecCertificate) -> String? {
        let values = SecCertificateCopyValues(cert, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [String: Any]
        guard let subject = values?[kSecOIDX509V1SubjectName as String] as? [String: Any],
              let parts = subject[kSecPropertyKeyValue as String] as? [[String: Any]] else { return nil }
        for part in parts where (part[kSecPropertyKeyLabel as String] as? String) == (kSecOIDOrganizationalUnitName as String) {
            return part[kSecPropertyKeyValue as String] as? String
        }
        return nil
    }

    private static func notAfterDate(_ cert: SecCertificate) -> Date? {
        let values = SecCertificateCopyValues(cert, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [String: Any]
        guard let entry = values?[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
              let number = entry[kSecPropertyKeyValue as String] as? NSNumber else { return nil }
        return Date(timeIntervalSinceReferenceDate: number.doubleValue)
    }
}

struct HelperError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension DeviceControl {
    /// Drops the certificate into SideHub's inbox; SideHub imports it the next time it's opened or refreshed.
    static func sendSigningCertificate(_ export: SigningCertificate.Export, bundleID: String, device: PhoneDevice) async throws {
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let p12 = tmp.appendingPathComponent("signing.p12")
        let info = tmp.appendingPathComponent("signing.json")
        defer { try? FileManager.default.removeItem(at: p12); try? FileManager.default.removeItem(at: info) }
        try export.p12.write(to: p12, options: .completeFileProtection)
        try JSONSerialization.data(withJSONObject: ["password": export.password, "name": export.name]).write(to: info)
        try await copyTo(info, remotePath: "Documents/SideHub/Inbox/signing.json", bundleID: bundleID, device: device)
        try await copyTo(p12, remotePath: "Documents/SideHub/Inbox/signing.p12", bundleID: bundleID, device: device)
    }
}
