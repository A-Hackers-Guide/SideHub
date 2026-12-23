//
//  SideHubAccount.swift
//  SideHubJIT
//
//  SideHub's own Apple ID sign-in and signing. Talks to Apple through SideSign
//  (SideStore's signing library) and installs profiles through StikDebug's device link.
//  No SideStore screens are involved.
//
//  What it does:
//   1. Signs in with Apple ID + password (+ two-factor code) using anisette data.
//   2. Picks the free Personal Team and registers this iPhone if needed.
//   3. Creates (once) a "SideHub" development certificate and keeps it in the keychain.
//      LiveContainer signs the apps you add with it.
//   4. Downloads fresh 7-day profiles for SideHub's own app IDs and installs them on the
//      iPhone over the loopback connection. Installing fresh profiles is what keeps
//      SideHub from expiring, with no Mac needed.
//
//  Password and session live only in this iPhone's keychain (ThisDeviceOnly) and
//  are only sent to Apple. Nothing secret is ever written to the log.
//

import Foundation
import Combine
import Security
import UIKit
import SideSign

@MainActor
public final class SideHubAccount: ObservableObject {
    public static let shared = SideHubAccount()

    // MARK: Published state for the UI

    public enum Stage: Equatable {
        case idle
        case working(String)
        case failed(String)
        case succeeded(String)

        public var isWorking: Bool { if case .working = self { return true } else { return false } }
    }

    public struct PhoneOption: Identifiable, Equatable, Sendable {
        public let id: String
        public let number: String
    }

    public struct TwoFactorPrompt: Identifiable, Equatable {
        public let id = UUID()
        public let message: String
        public let error: String?
        public let phones: [PhoneOption]
    }

    public struct SigningResult: Sendable {
        public let p12: Data
        public let password: String
    }

    @Published public private(set) var stage: Stage = .idle
    @Published public var twoFactor: TwoFactorPrompt?
    @Published public private(set) var appleID: String? = UserDefaults.standard.string(forKey: Keys.appleID)
    @Published public private(set) var teamName: String? = UserDefaults.standard.string(forKey: Keys.teamName)
    @Published public private(set) var teamID: String? = UserDefaults.standard.string(forKey: Keys.teamID)
    @Published public private(set) var certificateExpiry: Date? = UserDefaults.standard.object(forKey: Keys.certExpiry) as? Date
    @Published public private(set) var profilesExpiry: Date? = UserDefaults.standard.object(forKey: Keys.profilesExpiry) as? Date
    @Published public private(set) var lastRefresh: Date? = UserDefaults.standard.object(forKey: Keys.lastRefresh) as? Date

    public var isSignedIn: Bool { appleID != nil && teamID != nil }
    public var hasStoredPassword: Bool { Vault.string(Keys.password) != nil }

    /// Called with the new certificate so the app can hand it to LiveContainer's signer.
    public var onCertificate: ((SigningResult) -> Void)?

    private let portal = DeveloperPortal.shared
    private let xcodeVersion = "26.0 (26A242)"
    private var twoFactorContinuation: CheckedContinuation<TwoFactorResponse, Never>?
    private var interactive = true

    private enum Keys {
        static let appleID = "SHAccountAppleID"
        static let teamName = "SHAccountTeamName"
        static let teamID = "SHAccountTeamID"
        static let certExpiry = "SHAccountCertExpiry"
        static let certSerial = "SHAccountCertSerial"
        static let profilesExpiry = "SHAccountProfilesExpiry"
        static let lastRefresh = "SHAccountLastRefresh"
        static let anisetteID = "SHAnisetteIdentifier"
        static let lastAnisette = "SHLastAnisetteServer"
        // keychain
        static let password = "appleIDPassword"
        static let session = "session"
        static let p12 = "certificateP12"
        static let p12Password = "certificatePassword"
        static let adiBlob = "anisetteAdiBlob"
    }

    private func log(_ message: String) { SideHubLog.log("account", message) }

    // MARK: Two-factor UI hooks

    public func submitCode(_ code: String) { resumeTwoFactor(.verificationCode(code.trimmingCharacters(in: .whitespaces))) }
    public func requestText(to phone: PhoneOption) { resumeTwoFactor(.requestSMS(phoneID: phone.id)) }
    public func requestCall(to phone: PhoneOption) { resumeTwoFactor(.requestVoice(phoneID: phone.id)) }
    public func cancelTwoFactor() { resumeTwoFactor(.cancel) }

    private func resumeTwoFactor(_ response: TwoFactorResponse) {
        twoFactor = nil
        twoFactorContinuation?.resume(returning: response)
        twoFactorContinuation = nil
    }

    private func handleTwoFactor(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        guard interactive else {
            log("Apple wants a two-factor code; skipped during background refresh (no code was sent)")
            return .cancel
        }
        switch request {
        case .selectDeliveryMethod(let preferred, let phones):
            log("Apple asked for two-factor verification (\(preferred.rawValue))")
            switch preferred {
            case .trustedDevice: return .requestTrustedDevice
            case .sms: return phones.first.map { .requestSMS(phoneID: $0.id) } ?? .requestTrustedDevice
            case .voice: return phones.first.map { .requestVoice(phoneID: $0.id) } ?? .requestTrustedDevice
            }
        case .trustedDevice(let error):
            return await askForCode("Enter the 6-digit code shown on your other Apple device.", error: error, phones: [])
        case .sms(let phones, _, let error):
            return await askForCode("Enter the 6-digit code Apple texted to you.", error: error, phones: phones)
        case .voice(let phones, _, let error):
            return await askForCode("Enter the 6-digit code Apple read to you.", error: error, phones: phones)
        }
    }

    private func askForCode(_ message: String, error: String?, phones: [TrustedPhoneNumber]) async -> TwoFactorResponse {
        guard interactive else {
            log("Two-factor code needed but SideHub is refreshing in the background; skipped")
            return .cancel
        }
        if let error { log("Two-factor: \(error)") }
        return await withCheckedContinuation { continuation in
            twoFactorContinuation?.resume(returning: .cancel)
            twoFactorContinuation = continuation
            let prompt = TwoFactorPrompt(message: message, error: error,
                                         phones: phones.map { PhoneOption(id: $0.id, number: $0.number) })
            twoFactor = prompt
            // Never wait forever if nobody answers.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                if let self, self.twoFactor?.id == prompt.id {
                    self.log("Two-factor code not entered within 5 minutes; cancelled")
                    self.cancelTwoFactor()
                }
            }
        }
    }

    // MARK: Sign in / out

    /// Full sign-in from the Settings screen. `bundleID` is SideHub's own bundle identifier.
    public func signIn(appleID rawAppleID: String, password: String, remember: Bool, bundleID: String) async {
        let appleID = rawAppleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appleID.isEmpty, !password.isEmpty else {
            stage = .failed("Enter your Apple ID and password.")
            return
        }
        guard !refreshing else {
            stage = .failed("SideHub is already talking to Apple. Try again in a moment.")
            return
        }
        refreshing = true
        defer { refreshing = false }
        interactive = true
        log("Signing in as \(Self.redact(appleID))")
        do {
            let (session, team) = try await authenticate(appleID: appleID, password: password)
            if remember { Vault.set(password, Keys.password) } else { Vault.remove(Keys.password) }
            saveAccount(appleID: appleID, team: team)
            try await setUpSigning(team: team, session: session, bundleID: bundleID)
        } catch {
            fail(error)
        }
    }

    /// Re-signs everything with the saved account. Used by the Refresh button, background
    /// refresh, the Mac helper and Shortcuts. Never shows UI when `interactive` is false.
    private var refreshing = false

    public func refresh(bundleID: String, interactive: Bool = true) async -> Bool {
        guard !refreshing else { return false }   // a tap while one is already running
        refreshing = true
        defer { refreshing = false }
        self.interactive = interactive
        guard let appleID, isSignedIn else {
            stage = .failed("Sign in with your Apple ID first.")
            return false
        }
        log("Refreshing (\(interactive ? "manual" : "background"))")
        do {
            let (session, team) = try await currentSession(appleID: appleID)
            try await setUpSigning(team: team, session: session, bundleID: bundleID)
            return true
        } catch {
            fail(error)
            return false
        }
    }

    public func signOut() {
        log("Signed out")
        for key in [Keys.password, Keys.session] { Vault.remove(key) }
        for key in [Keys.appleID, Keys.teamName, Keys.teamID] { UserDefaults.standard.removeObject(forKey: key) }
        appleID = nil; teamName = nil; teamID = nil
        stage = .idle
    }

    // MARK: Certificate from the Mac

    /// Imports the Mac's Apple Development certificate (sent by SideHub Helper). It's the certificate
    /// SideHub itself is signed with, so it's always in SideHub's profiles. Returns an error message or nil.
    public func importCertificate(p12: Data, password: String) -> String? {
        do {
            let keyStore = try KeyStore(p12Data: p12, password: password)
            if let notAfter = keyStore.certificate.notAfter, notAfter < Date() {
                return "That certificate has expired."
            }
            Vault.set(p12, Keys.p12)
            Vault.set(password, Keys.p12Password)
            UserDefaults.standard.set(keyStore.certificate.serialNumberHex, forKey: Keys.certSerial)
            if let notAfter = keyStore.certificate.notAfter {
                UserDefaults.standard.set(notAfter, forKey: Keys.certExpiry)
                certificateExpiry = notAfter
            }
            log("Imported certificate from Mac (\(keyStore.certificate.commonName ?? "Apple Development"), \(keyStore.certificate.serialNumberHex.prefix(8))…)")
            onCertificate?(SigningResult(p12: p12, password: password))
            return nil
        } catch {
            log("Certificate import failed: \(error.localizedDescription)")
            return "Couldn't read the certificate: \(error.localizedDescription)"
        }
    }

    // MARK: Steps

    private func authenticate(appleID: String, password: String) async throws -> (Session, Team) {
        stage = .working("Contacting Apple…")
        let servers = await anisetteServers()
        let start = servers.firstIndex(where: { $0.absoluteString == UserDefaults.standard.string(forKey: Keys.lastAnisette) }) ?? 0
        // Each try is a full password sign-in, so keep it short: Apple's 503s get worse with every
        // attempt, and background refresh has ~30 s in total.
        let quickTries = min(servers.count, interactive ? 4 : 2)
        let attempts = min(servers.count, interactive ? 6 : 3)
        var lastError: Error?
        var authResult: AuthSession?
        // Apple sometimes answers "503 Service Temporarily Unavailable" for sign-in data from a busy or
        // distrusted anisette server. Wrong passwords and other real errors stop right away.
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            let server = servers[(start + attempt) % servers.count]
            if attempt == quickTries {
                log("First \(quickTries) servers failed; trying \(attempts - quickTries) more as a last resort")
            }
            do {
                let anisette = try await fetchAnisette(from: server)
                stage = .working(attempt == 0 ? "Signing in…"
                                 : attempt < quickTries ? "Signing in (try \(attempt + 1))…"
                                 : "Signing in (last resort \(attempt + 1) of \(attempts))…")
                authResult = try await portal.authenticate(
                    appleID: appleID, password: password, anisetteData: anisette,
                    xcodeVersion: xcodeVersion,
                    accountRepairHandler: { _, _ in .proceed },
                    verificationHandler: { [weak self] request in
                        guard let self else { return .cancel }
                        return await self.handleTwoFactor(request)
                    })
                UserDefaults.standard.set(server.absoluteString, forKey: Keys.lastAnisette)
                break
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastError = error
                guard Self.isAppleBusy(error) || Self.isAnisetteFailure(error) else { throw Self.friendly(error) }
                log("Apple refused sign-in data from \(server.host ?? "server") (\(Self.isAppleBusy(error) ? "503" : "anisette error")); trying another")
            }
        }
        guard let auth = authResult else {
            throw SideHubError("Apple's sign-in service is refusing requests right now (503). This is on Apple's side, often after several tries in a row. Wait 10–15 minutes, then try again. If it keeps happening, turn off Low Data Mode and any VPN other than LocalDevVPN.\n\nDetails: \(Self.shortDescription(lastError))")
        }
        log("Signed in")
        if let data = try? JSONEncoder().encode(auth.session) { Vault.set(data, Keys.session) }

        stage = .working("Finding your team…")
        let teams = try await portal.fetchTeams(for: auth.account, session: auth.session)
        guard let team = teams.first(where: { $0.type == .free }) ?? teams.first else {
            throw SideHubError("This Apple ID has no developer team. Sign in once at developer.apple.com, then try again.")
        }
        log("Using team \(team.name) (\(team.identifier))")
        return (auth.session, team)
    }

    private func currentSession(appleID: String) async throws -> (Session, Team) {
        if let data = Vault.data(Keys.session),
           var session = try? JSONDecoder().decode(Session.self, from: data),
           session.isValid,
           let teamID {
            log("Reusing saved Apple session")
            do {
                session.anisetteData = try await fetchAnisetteWithFailover()
                let account = try await portal.fetchAccount(session: session)
                let teams = try await portal.fetchTeams(for: account, session: session)
                if let team = teams.first(where: { $0.identifier == teamID }) { return (session, team) }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                log("Saved session didn't work (\(Self.shortDescription(error))); signing in again")
            }
        }
        guard let password = Vault.string(Keys.password) else {
            throw SideHubError("Your Apple sign-in expired. Open Settings ▸ Apple ID and sign in again.")
        }
        return try await authenticate(appleID: appleID, password: password)
    }

    private func setUpSigning(team: Team, session: Session, bundleID: String) async throws {
        let connected = await ensureConnection()

        if connected, let udid = try? await withDeviceRetry({ try await Self.deviceUDID() }) {
            stage = .working("Registering this iPhone…")
            let devices = try await portal.fetchDevices(for: team, session: session)
            if devices.contains(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
                log("iPhone already registered")
            } else {
                _ = try await portal.registerDevice(name: "SideHub – \(UIDevice.current.name)", identifier: udid,
                                                    type: .iPhone, team: team, session: session)
                log("Registered this iPhone")
            }
        }

        stage = .working("Preparing certificate…")
        let signing = try await ensureCertificate(team: team, session: session)
        onCertificate?(signing)

        guard connected else {
            log("Not connected; profiles not installed")
            throw SideHubError("Certificate ready, but SideHub couldn't reach the iPhone's developer services to install profiles. Turn on LocalDevVPN, check Settings ▸ Connection, then tap Refresh.")
        }

        stage = .working("Installing profiles…")
        let expiry = try await installProfiles(team: team, session: session, bundleID: bundleID)
        let now = Date()
        UserDefaults.standard.set(expiry, forKey: Keys.profilesExpiry)
        UserDefaults.standard.set(now, forKey: Keys.lastRefresh)
        profilesExpiry = expiry
        lastRefresh = now
        let text = "Signed until \(expiry.formatted(date: .abbreviated, time: .shortened))"
        log(text)
        stage = .succeeded(text)
    }

    private func ensureCertificate(team: Team, session: Session) async throws -> SigningResult {
        let portalCerts = try await portal.fetchCertificates(for: team, session: session)
        if let p12 = Vault.data(Keys.p12), let password = Vault.string(Keys.p12Password),
           let serial = UserDefaults.standard.string(forKey: Keys.certSerial),
           portalCerts.contains(where: { $0.serialNumberHex.caseInsensitiveCompare(serial) == .orderedSame }) {
            log("Certificate still valid")
            return SigningResult(p12: p12, password: password)
        }

        let keyStore: KeyStore
        do {
            keyStore = try await portal.addCertificate(machineName: "SideHub", to: team, session: session)
        } catch {
            // Free teams allow only a couple of development certificates. Make room by revoking
            // older SideHub certificates only. Xcode's own certificate is never touched.
            let text = "\(error) \(error.localizedDescription)".lowercased()
            guard text.contains("maximum number of certificates") || text.contains("pending certificate request") else {
                throw error   // network trouble etc.: never revoke anything because of it
            }
            let inUse = UserDefaults.standard.string(forKey: Keys.certSerial)
            let ours = portalCerts.filter {
                ($0.metadata["machineName"] ?? "").hasPrefix("SideHub") && $0.serialNumberHex != inUse
            }
            guard !ours.isEmpty else {
                log("Could not create certificate: \(Self.shortDescription(error))")
                throw SideHubError("Your Apple ID already has its development certificate (the one Xcode made on your Mac), and free accounts can't have another. On your Mac, choose SideHub Helper ▸ Send Signing Certificate to iPhone, then tap Refresh here.")
            }
            for cert in ours {
                _ = try? await portal.revokeCertificate(cert, for: team, session: session)
                log("Revoked old SideHub certificate \(cert.serialNumberHex.prefix(8))…")
            }
            keyStore = try await portal.addCertificate(machineName: "SideHub", to: team, session: session)
        }

        let password = UUID().uuidString
        let p12 = try keyStore.exportP12(password: password)
        Vault.set(p12, Keys.p12)
        Vault.set(password, Keys.p12Password)
        UserDefaults.standard.set(keyStore.certificate.serialNumberHex, forKey: Keys.certSerial)
        if let notAfter = keyStore.certificate.notAfter {
            UserDefaults.standard.set(notAfter, forKey: Keys.certExpiry)
            certificateExpiry = notAfter
        }
        log("Created SideHub certificate \(keyStore.certificate.serialNumberHex.prefix(8))…")
        return SigningResult(p12: p12, password: password)
    }

    private func installProfiles(team: Team, session: Session, bundleID: String) async throws -> Date {
        let appIDs = try await portal.fetchAppIDs(for: team, session: session)
        let ours = appIDs.filter { $0.bundleIdentifier == bundleID || $0.bundleIdentifier.hasPrefix(bundleID + ".") }
        guard !ours.isEmpty else {
            throw SideHubError("Apple has no app ID for \(bundleID). Install SideHub from the Mac once, then try again.")
        }
        let serial = UserDefaults.standard.string(forKey: Keys.certSerial) ?? ""
        var earliest = Date.distantFuture
        for appID in ours {
            let profile = try await portal.downloadProvisioningProfile(for: appID, team: team, session: session)
            let hasCert = profile.certificates.contains { $0.serialNumberHex.caseInsensitiveCompare(serial) == .orderedSame }
            log("Profile for \(appID.bundleIdentifier): \(profile.certificates.count) certificate(s), includes SideHub's: \(hasCert), expires \(profile.expirationDate)")
            try await withDeviceRetry { try await Self.installProfile(profile.data) }
            earliest = min(earliest, profile.expirationDate)
        }
        log("Installed \(ours.count) profile(s)")
        return earliest
    }

    /// Runs a device-link operation; if it fails because the tunnel went stale, reconnects once
    /// with a fresh tunnel and tries again.
    private func withDeviceRetry<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch where isTunnelConnectionFailure(error) {
            try Task.checkCancellation()
            log("iPhone link failed (\(Self.shortDescription(error))); reconnecting once")
            TunnelManager.shared.markDisconnected(reason: "device request failed during signing")
            // Let the main-actor state update land before ensureConnection reads it.
            await Task.yield()
            guard await ensureConnection() else { throw error }
            try Task.checkCancellation()
            return try await operation()
        }
    }

    private func ensureConnection() async -> Bool {
        if TunnelManager.shared.isConnected { return true }
        guard SideHubJIT.hasPairingFile else {
            log("No pairing file; can't reach developer services")
            return false
        }
        stage = .working("Connecting to the iPhone…")
        SideHubJIT.connect()
        // Background refresh has ~30 s in total, so wait less there.
        for _ in 0..<(interactive ? 40 : 16) {
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if TunnelManager.shared.isConnected { return true }
        }
        log("Connection timed out: \(TunnelManager.shared.lastError?.localizedDescription ?? "no reason given")")
        return false
    }

    private func fail(_ error: Error) {
        let message: String
        if error is CancellationError {
            message = "Refresh was stopped before it finished. Open SideHub and tap Refresh to try again."
        } else if let e = error as? SideHubError { message = e.message } else { message = Self.shortDescription(error) }
        log("Failed: \(message)")
        stage = .failed(message)
    }

    private func saveAccount(appleID: String, team: Team) {
        UserDefaults.standard.set(appleID, forKey: Keys.appleID)
        UserDefaults.standard.set(team.name, forKey: Keys.teamName)
        UserDefaults.standard.set(team.identifier, forKey: Keys.teamID)
        self.appleID = appleID
        self.teamName = team.name
        self.teamID = team.identifier
    }

    // MARK: Anisette

    private func fetchAnisetteWithFailover() async throws -> AnisetteData {
        var lastError: Error?
        // The server that worked last goes first; after 4 quick tries, every other server is a last resort.
        var servers = await anisetteServers()
        if let last = UserDefaults.standard.string(forKey: Keys.lastAnisette),
           let i = servers.firstIndex(where: { $0.absoluteString == last }) {
            servers.insert(servers.remove(at: i), at: 0)
        }
        // In the background there's no time for a long tour of servers.
        if !interactive { servers = Array(servers.prefix(3)) }
        let quickTries = min(servers.count, 4)
        for (i, server) in servers.enumerated() {
            try Task.checkCancellation()
            if i == quickTries {
                log("First \(quickTries) sign-in data servers failed; trying the other \(servers.count - quickTries) as a last resort")
            }
            do {
                let data = try await fetchAnisette(from: server)
                UserDefaults.standard.set(server.absoluteString, forKey: Keys.lastAnisette)
                return data
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                lastError = error
            }
        }
        throw lastError ?? SideHubError("No sign-in data server answered.")
    }

    private func anisetteServers() async -> [URL] {
        var servers: [URL] = []
        if let list = try? await AnisetteDataManager.shared.fetchServerList(from: URL(string: "https://servers.sidestore.io/servers.json")!) {
            servers = list.servers.filter { !$0.isHidden }.compactMap { URL(string: $0.address) }
        }
        if servers.isEmpty { servers = [URL(string: "https://ani.sidestore.io")!] }
        return servers
    }

    private func fetchAnisette(from server: URL) async throws -> AnisetteData {
        let identifier: UUID
        if let saved = UserDefaults.standard.string(forKey: Keys.anisetteID), let uuid = UUID(uuidString: saved) {
            identifier = uuid
        } else {
            identifier = UUID()
            UserDefaults.standard.set(identifier.uuidString, forKey: Keys.anisetteID)
        }
        // Each anisette server provisions its own machine state; never hand one server's state to another.
        let blobKey = Keys.adiBlob + "|" + (server.host ?? server.absoluteString)
        Vault.remove(Keys.adiBlob)   // shared blob from older builds
        func fetch(_ blob: Data?) async throws -> AnisetteData {
            let (data, newBlob) = try await AnisetteDataManager.shared.fetchAnisetteDataWithFailover(
                servers: [server], identifier: identifier, existingAdiBlob: blob,
                onSuccess: { url in SideHubLog.log("account", "Anisette from \(url.host ?? url.absoluteString)") })
            if let newBlob { Vault.set(newBlob, blobKey) }
            return data
        }
        let saved = Vault.data(blobKey)
        do {
            return try await fetch(saved)
        } catch where saved != nil {
            // Stale or mismatched provisioning: start fresh with this server once.
            log("Anisette state for \(server.host ?? "server") was stale; provisioning again")
            Vault.remove(blobKey)
            return try await fetch(nil)
        }
    }

    // MARK: Error wording

    static func isAppleBusy(_ error: Error) -> Bool {
        if case ServerError.invalidResponseFormat(let raw) = error { return raw.contains("503") || raw.contains("<html") }
        if case ServerError.underlyingError(let code, _) = error { return code == 503 }
        return (error as NSError).code == 503
    }

    static func isAnisetteFailure(_ error: Error) -> Bool { error is AnisetteError }

    /// A description that is safe to log and show. SideSign's ServerError carries Apple's raw reply,
    /// which can contain session tokens, so the payload is never included.
    static func shortDescription(_ error: Error?) -> String {
        guard let error else { return "unknown" }
        if let server = error as? ServerError {
            switch server {
            case .invalidResponseFormat(let raw):
                return raw.contains("503") ? "503 Service Temporarily Unavailable" : "unexpected reply from Apple"
            case .badServerResponse(let reason, _): return String(reason.prefix(120))
            case .missingKey(let key, _): return "Apple's reply was missing \(key)"
            case .underlyingError(let code, let message): return "\(message.prefix(160)) (\(code))"
            }
        }
        return String(error.localizedDescription.prefix(200))
    }

    static func friendly(_ error: Error) -> Error {
        if error is SideHubError { return error }
        if error is ServerError { return SideHubError("Apple sent an unexpected reply (\(shortDescription(error))). Try again in a few minutes.") }
        return error
    }

    // MARK: Device link

    nonisolated static func deviceUDID() async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do { continuation.resume(returning: try JITEnableContext.shared.deviceUDID()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    nonisolated static func installProfile(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try JITEnableContext.shared.addProfile(data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func redact(_ appleID: String) -> String {
        guard let at = appleID.firstIndex(of: "@") else { return "\(appleID.prefix(2))…" }
        return "\(appleID.prefix(2))…\(appleID[at...])"
    }
}

public struct SideHubError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Keychain (this device only, available after first unlock so background refresh works)

enum Vault {
    private static let service = "SideHub"

    static func set(_ data: Data, _ key: String) {
        remove(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func set(_ string: String, _ key: String) { set(Data(string.utf8), key) }

    static func data(_ key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func string(_ key: String) -> String? { data(key).flatMap { String(data: $0, encoding: .utf8) } }

    static func remove(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
