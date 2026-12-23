//
//  SideHubPermissions.swift
//  SideHub
//
//  Apps inside SideHub run as SideHub, so every permission granted here is shared by all of them.
//  This screen asks for each one in turn. Health, HomeKit, Siri and similar need entitlements a
//  free Apple ID can't sign, so they aren't requested (asking would crash).
//

import AppTrackingTransparency
import AVFoundation
import Contacts
import CoreBluetooth
import CoreLocation
import CoreMotion
import EventKit
import LocalAuthentication
import MediaPlayer
import Network
import Photos
import Speech
import SwiftUI
import UserNotifications
import SideHubJIT

enum SideHubPermissionState { case granted, denied, notAsked, limited }

struct SideHubPermission: Identifiable {
    let id: String
    let title: String
    let icon: String
    let status: @MainActor () -> SideHubPermissionState
    let request: @MainActor () async -> Void
}

@MainActor
final class SideHubPermissions: NSObject, ObservableObject {
    static let shared = SideHubPermissions()
    static let askedKey = "SHPermissionsAsked"

    @Published private(set) var revision = 0
    @Published private(set) var requestingAll = false

    private let locationManager = CLLocationManager()
    private var locationContinuation: CheckedContinuation<Void, Never>?
    private var bluetooth: CBCentralManager?
    private var bluetoothContinuation: CheckedContinuation<Void, Never>?
    private var localNetworkBrowser: NWBrowser?

    override init() {
        super.init()
        locationManager.delegate = self
    }

    /// Statuses are read once per reload, not on every redraw: some (Calendars, Reminders)
    /// open a connection to a system service each time they're checked.
    @Published private(set) var states: [String: SideHubPermissionState] = [:]

    func reload() {
        var next: [String: SideHubPermissionState] = [:]
        for permission in all { next[permission.id] = permission.status() }
        states = next
        revision += 1
    }

    func state(_ permission: SideHubPermission) -> SideHubPermissionState {
        states[permission.id] ?? permission.status()
    }

    lazy var all: [SideHubPermission] = [
        SideHubPermission(id: "notifications", title: "Notifications", icon: "bell.badge.fill",
            status: { [unowned self] in self.notificationState },
            request: { [unowned self] in
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
                await self.refreshNotificationState()
            }),
        SideHubPermission(id: "camera", title: "Camera", icon: "camera.fill",
            status: { Self.av(.video) },
            request: { _ = await AVCaptureDevice.requestAccess(for: .video) }),
        SideHubPermission(id: "microphone", title: "Microphone", icon: "mic.fill",
            status: { Self.av(.audio) },
            request: { _ = await AVCaptureDevice.requestAccess(for: .audio) }),
        SideHubPermission(id: "photos", title: "Photos (full access)", icon: "photo.on.rectangle",
            status: {
                switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
                case .authorized: return .granted
                case .limited: return .limited
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }),
        SideHubPermission(id: "location", title: "Location (always)", icon: "location.fill",
            status: { [unowned self] in
                switch self.locationManager.authorizationStatus {
                case .authorizedAlways: return .granted
                case .authorizedWhenInUse: return .limited
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { [unowned self] in await self.requestLocation() }),
        SideHubPermission(id: "contacts", title: "Contacts", icon: "person.crop.circle.fill",
            status: {
                switch CNContactStore.authorizationStatus(for: .contacts) {
                case .authorized: return .granted
                case .limited: return .limited
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { _ = try? await CNContactStore().requestAccess(for: .contacts) }),
        SideHubPermission(id: "calendars", title: "Calendars", icon: "calendar",
            status: { Self.event(.event) },
            request: { _ = try? await EKEventStore().requestFullAccessToEvents() }),
        SideHubPermission(id: "reminders", title: "Reminders", icon: "checklist",
            status: { Self.event(.reminder) },
            request: { _ = try? await EKEventStore().requestFullAccessToReminders() }),
        SideHubPermission(id: "bluetooth", title: "Bluetooth (controllers & accessories)", icon: "dot.radiowaves.left.and.right",
            status: {
                switch CBManager.authorization {
                case .allowedAlways: return .granted
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { [unowned self] in await self.requestBluetooth() }),
        SideHubPermission(id: "localNetwork", title: "Local Network", icon: "network",
            status: {
                guard UserDefaults.standard.bool(forKey: "SHLocalNetworkAsked") else { return .notAsked }
                return UserDefaults.standard.bool(forKey: "SHLocalNetworkDenied") ? .denied : .granted
            },
            request: { [unowned self] in await self.requestLocalNetwork() }),
        SideHubPermission(id: "motion", title: "Motion & Fitness", icon: "figure.walk",
            status: {
                switch CMMotionActivityManager.authorizationStatus() {
                case .authorized: return .granted
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { [unowned self] in await self.requestMotion() }),
        SideHubPermission(id: "speech", title: "Speech Recognition", icon: "waveform",
            status: {
                switch SFSpeechRecognizer.authorizationStatus() {
                case .authorized: return .granted
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { _ in c.resume() } } }),
        SideHubPermission(id: "music", title: "Apple Music & Media", icon: "music.note",
            status: {
                switch MPMediaLibrary.authorizationStatus() {
                case .authorized: return .granted
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { await withCheckedContinuation { c in MPMediaLibrary.requestAuthorization { _ in c.resume() } } }),
        SideHubPermission(id: "tracking", title: "Tracking (for apps that ask)", icon: "hand.raised.fill",
            status: {
                switch ATTrackingManager.trackingAuthorizationStatus {
                case .authorized: return .granted
                case .notDetermined: return .notAsked
                default: return .denied
                }
            },
            request: { _ = await ATTrackingManager.requestTrackingAuthorization() }),
        SideHubPermission(id: "faceID", title: "Face ID", icon: "faceid",
            status: {
                let context = LAContext()
                var error: NSError?
                if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
                    return UserDefaults.standard.bool(forKey: "SHFaceIDAsked") ? .granted : .notAsked
                }
                // Not allowed for SideHub, or no Face ID set up / available on this device.
                if let error, error.code == LAError.biometryNotAvailable.rawValue,
                   UserDefaults.standard.bool(forKey: "SHFaceIDAsked") { return .denied }
                return UserDefaults.standard.bool(forKey: "SHFaceIDAsked") ? .denied : .notAsked
            },
            request: {
                UserDefaults.standard.set(true, forKey: "SHFaceIDAsked")
                let context = LAContext()
                guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return }
                _ = try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                      localizedReason: "Let apps in SideHub use Face ID")
            }),
    ]

    var missingCount: Int { all.filter { state($0) != .granted }.count }

    /// Asks for every permission that hasn't been answered yet, one system prompt at a time.
    func requestAll() async {
        requestingAll = true
        defer { requestingAll = false; reload() }
        UserDefaults.standard.set(true, forKey: Self.askedKey)
        for permission in all where permission.status() == .notAsked {
            SideHubLog.log("permissions", "Asking for \(permission.title)")
            await permission.request()
            reload()
            try? await Task.sleep(nanoseconds: 400_000_000)   // let the previous alert finish dismissing
        }
        await refreshNotificationState()
        let summary = all.map { "\($0.title)=\($0.status())" }.joined(separator: ", ")
        SideHubLog.log("permissions", summary)
    }

    // MARK: Helpers

    private var notificationState: SideHubPermissionState = .notAsked
    func refreshNotificationState() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .ephemeral: notificationState = .granted
        case .provisional: notificationState = .limited
        case .notDetermined: notificationState = .notAsked
        default: notificationState = .denied
        }
        reload()
    }

    private static func av(_ type: AVMediaType) -> SideHubPermissionState {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return .granted
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    private static func event(_ type: EKEntityType) -> SideHubPermissionState {
        switch EKEventStore.authorizationStatus(for: type) {
        case .fullAccess: return .granted
        case .writeOnly: return .limited
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    private func requestLocation() async {
        await withCheckedContinuation { c in
            locationContinuation = c
            switch locationManager.authorizationStatus {
            case .notDetermined: locationManager.requestWhenInUseAuthorization()
            case .authorizedWhenInUse: locationManager.requestAlwaysAuthorization()
            default: finishLocation()
            }
            // Always-access upgrades sometimes don't call back; don't wait forever.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finishLocation() }
        }
        if locationManager.authorizationStatus == .authorizedWhenInUse {
            await withCheckedContinuation { c in
                locationContinuation = c
                locationManager.requestAlwaysAuthorization()
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finishLocation() }
            }
        }
    }

    fileprivate func finishLocation() {
        locationContinuation?.resume()
        locationContinuation = nil
    }

    private func requestBluetooth() async {
        await withCheckedContinuation { c in
            bluetoothContinuation = c
            bluetooth = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finishBluetooth() }
        }
    }

    private var motion: CMMotionActivityManager?

    /// Querying motion activity shows the prompt. Keep the manager alive until it answers.
    private func requestMotion() async {
        guard CMMotionActivityManager.isActivityAvailable() else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let manager = CMMotionActivityManager()
            motion = manager
            var resumed = false
            let finish = { if !resumed { resumed = true; c.resume() } }
            let end = Date(), start = end.addingTimeInterval(-60)
            manager.queryActivityStarting(from: start, to: end, to: .main) { _, _ in finish() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { finish() }
        }
        motion = nil
    }

    fileprivate func finishBluetooth() {
        bluetoothContinuation?.resume()
        bluetoothContinuation = nil
    }

    /// iOS has no API for local network access; browsing for a Bonjour service listed in
    /// NSBonjourServices shows the prompt. The answer isn't readable, so "granted" means
    /// "the prompt was shown and the browser started", or "denied" if iOS refused outright.
    private func requestLocalNetwork() async {
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil), using: .tcp)
        localNetworkBrowser = browser
        var refused = false
        browser.stateUpdateHandler = { state in
            if case .failed = state { refused = true }
            if case .waiting(let error) = state, case .dns(let code) = error, code == -65570 /* PolicyDenied */ { refused = true }
        }
        browser.start(queue: .main)
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        browser.cancel()
        localNetworkBrowser = nil
        UserDefaults.standard.set(true, forKey: "SHLocalNetworkAsked")
        UserDefaults.standard.set(refused, forKey: "SHLocalNetworkDenied")
    }
}

extension SideHubPermissions: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            if manager.authorizationStatus != .notDetermined { self.finishLocation() }
            self.reload()
        }
    }
}

extension SideHubPermissions: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if CBManager.authorization != .notDetermined { self.finishBluetooth() }
            self.reload()
        }
    }
}

// MARK: - Screen

struct SideHubPermissionsView: View {
    @ObservedObject private var permissions = SideHubPermissions.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    var showsDone = true

    var body: some View {
        List {
            Section {
                Button {
                    Task { await permissions.requestAll() }
                } label: {
                    HStack {
                        Label(permissions.requestingAll ? "Asking…" : "Allow Everything", systemImage: "checkmark.shield.fill")
                            .font(.headline)
                        Spacer()
                        if permissions.requestingAll { ProgressView() }
                    }
                }
                .disabled(permissions.requestingAll)
            } footer: {
                Text("Apps inside SideHub share SideHub's permissions, so anything you allow here works for all of them. Tap Allow on each prompt; for Location choose Allow While Using, then Change to Always Allow when asked.")
            }

            Section("Permissions") {
                ForEach(permissions.all) { permission in
                    let state = permissions.state(permission)
                    HStack {
                        Label(permission.title, systemImage: permission.icon)
                        Spacer()
                        switch state {
                        case .granted: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .limited: Text("Limited").font(.caption).foregroundStyle(.orange)
                        case .denied: Text("Off").font(.caption).foregroundStyle(.red)
                        case .notAsked:
                            Button("Allow") { Task { await permission.request(); permissions.reload() } }
                                .buttonStyle(.bordered).controlSize(.small)
                        }
                    }
                }
                .id(permissions.revision)
            }

            Section {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                } label: { Label("Open iOS Settings for SideHub", systemImage: "gear") }
            } footer: {
                Text("Anything marked Off or Limited can only be changed in iOS Settings. Health, HomeKit and Siri need a paid developer account, so they aren't available.")
            }
        }
        .navigationTitle("Permissions")
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        // Seen once is enough; don't bring this screen back on every launch.
                        UserDefaults.standard.set(true, forKey: SideHubPermissions.askedKey)
                        dismiss()
                    }
                }
            }
        }
        .task { await permissions.refreshNotificationState(); permissions.reload() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            permissions.reload()
        }
    }
}
