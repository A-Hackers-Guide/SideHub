//
//  SideHubSettingsView.swift
//  SideHub
//
//  The Settings tab. Everything SideHub needs lives here, in SideHub's own screens.
//

import SwiftUI
import UniformTypeIdentifiers
import SideHubJIT

struct SideHubSettingsView: View {
    @ObservedObject private var status = SideHubStatus.shared
    @ObservedObject private var account = SideHubAccount.shared
    @AppStorage("SHJITByDefault") private var jitByDefault = true
    @AppStorage("SHFullScreenApps") private var fullScreenApps = true
    @AppStorage(SideHubLog.enabledKey) private var loggingOn = true
    @AppStorage(SideHubRefresh.autoKey) private var autoRefresh = true
    @AppStorage("SHExpiryAlerts") private var expiryAlerts = false
    @Environment(\.openURL) private var openURL

    @State private var showSetup = false
    @State private var confirmSignOut = false
    @State private var confirmRemovePairing = false
    @State private var pickingPairingFile = false
    @State private var backingUp = false
    @State private var message: String?
    @State private var refreshMessage: String?
    @State private var macMessage: String?
    @State private var dataMessage: String?

    var body: some View {
        NavigationView {
            Form {
                appleIDSection
                connectionSection
                refreshSection
                macSection
                dataSection
                logSection
                aboutSection
            }
            .navigationTitle("Settings")
            .fileImporter(isPresented: $pickingPairingFile,
                          allowedContentTypes: [.propertyList, UTType(filenameExtension: "mobiledevicepairing") ?? .data, .data]) { result in
                if case .success(let url) = result { status.importPairingFile(url); message = status.notice }
            }
            .confirmationDialog("Sign out of \(account.appleID ?? "your Apple ID")?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) { account.signOut() }
            } message: {
                Text("Your apps keep working until signing expires. Sign in again to refresh.")
            }
            .confirmationDialog("Remove the pairing file?", isPresented: $confirmRemovePairing, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    try? SideHubJIT.removePairingFile()
                    SideHubLog.log("jit", "Pairing file removed")
                    status.refresh()
                }
            } message: {
                Text("JIT and on-device refresh stop working until you add a pairing file again.")
            }
            .fullScreenCover(isPresented: $showSetup) { SideHubSetupView() }
            .sideHubTwoFactorSheet()
        }
        .navigationViewStyle(.stack)
    }

    // MARK: Apple ID

    private var appleIDSection: some View {
        Section {
            if account.isSignedIn {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill").font(.system(size: 36)).foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        Text(account.appleID ?? "").font(.headline)
                        Text(account.teamName ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Signing", value: status.expiryText)
                if let last = account.lastRefresh {
                    LabeledContent("Last refresh", value: last.formatted(.relative(presentation: .named)))
                }
                LabeledContent("Certificate", value: status.certificateReady ? "Ready" : "Not made yet")
                Button {
                    Task { await SideHubRefresh.refreshIfNeeded(force: true, interactive: true) }
                } label: {
                    HStack {
                        Label("Refresh Now", systemImage: "arrow.clockwise")
                        if account.stage.isWorking { Spacer(); ProgressView() }
                    }
                }
                .disabled(account.stage.isWorking)
                SideHubStageText(stage: account.stage)
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
            } else {
                NavigationLink {
                    SideHubSignInView()
                } label: {
                    Label("Sign in with Apple ID", systemImage: "person.crop.circle.badge.plus")
                }
                LabeledContent("Signing", value: status.expiryText)
            }
        } header: {
            Text("Apple ID")
        } footer: {
            Text("SideHub signs in to Apple itself, makes its own certificate for the apps you add, and installs fresh 7-day profiles so it never expires while LocalDevVPN is on.")
        }
    }

    // MARK: Connection & JIT

    private var connectionSection: some View {
        Section {
            HStack {
                Label("Status", systemImage: status.jit.isReady ? "bolt.fill" : "bolt.slash")
                Spacer()
                Text(status.jit.title).foregroundStyle(status.jit.isReady ? .green : .secondary)
            }
            if case .disconnected(let reason?) = status.jit {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            Button {
                SideHubLog.log("jit", "Reconnect requested")
                SideHubJIT.connect(reconnect: true)
                status.refresh()
            } label: {
                if status.jit.isConnecting {
                    Label { Text("Connecting…") } icon: { ProgressView() }
                } else {
                    Label("Reconnect", systemImage: "antenna.radiowaves.left.and.right")
                }
            }
                .disabled(!SideHubJIT.hasPairingFile || status.jit.isConnecting)
            SideHubPairingControls()
            Button { pickingPairingFile = true } label: { Label("Choose Pairing File…", systemImage: "doc.badge.plus") }
            if SideHubJIT.hasPairingFile {
                Button("Remove Pairing File", role: .destructive) { confirmRemovePairing = true }
            }
            Button { openURL(URL(string: "https://apps.apple.com/search?term=LocalDevVPN")!) } label: {
                Label("Get LocalDevVPN", systemImage: "arrow.down.app")
            }
            Toggle(isOn: $jitByDefault) { Label("New apps launch with JIT", systemImage: "bolt.badge.automatic") }
            Toggle(isOn: $fullScreenApps) { Label("Open apps full screen", systemImage: "arrow.up.left.and.arrow.down.right") }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Connection & JIT")
        } footer: {
            Text(SideHubJIT.deviceNeedsJITScripts
                 ? "Turn on LocalDevVPN, then SideHub connects to this iPhone's developer services by itself. This iPhone only gives JIT to apps with a JIT script, which SideHub picks automatically for supported apps such as emulators."
                 : "Turn on LocalDevVPN, then SideHub connects to this iPhone's developer services by itself.")
            + Text(fullScreenApps ? "\n\nFull-screen apps have no buttons over them. Tap with five fingers to close one. To leave it running, press and hold the SideHub icon on the Home Screen and choose Back to SideHub. The app keeps running with JIT; tap it in SideHub to return." : "")
        }
    }

    // MARK: Refresh

    private var refreshSection: some View {
        Section {
            Toggle(isOn: $autoRefresh) { Label("Refresh automatically", systemImage: "clock.arrow.circlepath") }
                .onChange(of: autoRefresh) { _, on in SideHubRefresh.autoRefreshEnabled = on }
            Toggle(isOn: $expiryAlerts) { Label("Expiry alerts", systemImage: "bell.badge") }
                .onChange(of: expiryAlerts) { _, on in
                    if on { Task { expiryAlerts = await status.requestNotificationPermission() } }
                    else { status.scheduleExpiryNotifications() }   // removes pending alerts
                }
            Button {
                UIPasteboard.general.string = "sidehub://refresh"
                refreshMessage = "Copied sidehub://refresh"
            } label: { Label("Copy Siri & Shortcuts Link", systemImage: "link") }
            if let refreshMessage { Text(refreshMessage).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Automatic refresh")
        } footer: {
            Text("SideHub refreshes when you open it and in the background when it has under 3 days left. For a daily refresh, make a Shortcuts automation (Time of Day ▸ Run Immediately) that opens sidehub://refresh. Or say \"Hey Siri, refresh my apps in SideHub\".")
        }
    }

    // MARK: Mac

    private var macSection: some View {
        Section {
            LabeledContent("SideHub Helper",
                           value: status.helperLastSeen.map { "Seen \($0.formatted(.relative(presentation: .named)))" } ?? "Not connected")
            Button {
                status.refresh(connect: true)
                macMessage = status.notice ?? "Nothing new from the Mac"
            } label: { Label("Check for Files from Mac", systemImage: "arrow.down.circle") }
            if let macMessage { Text(macMessage).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Mac")
        } footer: {
            Text("Optional. SideHub Helper in your Mac's menu bar warns before expiry and reinstalls SideHub over USB or Wi-Fi as a backup, so it never stays expired.")
        }
    }

    // MARK: Data

    private var dataSection: some View {
        Section {
            Button {
                NotificationCenter.default.post(name: .sideHubShowSources, object: nil)
            } label: {
                Label("App Sources", systemImage: "square.stack.3d.up")
            }
            Button {
                backingUp = true
                Task.detached {
                    let result = Result { try SideHubBackup.makeFullBackup() }
                    await MainActor.run {
                        backingUp = false
                        switch result {
                        case .success(let url):
                            SideHubLog.log("backup", "Full backup made")
                            SideHubBackup.share(url)
                        case .failure(let error):
                            SideHubLog.log("backup", "Full backup failed: \(error.localizedDescription)")
                            dataMessage = error.localizedDescription
                        }
                    }
                }
            } label: {
                HStack {
                    Label("Back Up Everything", systemImage: "externaldrive.fill.badge.plus")
                    if backingUp { Spacer(); ProgressView() }
                }
            }
            .disabled(backingUp)
            NavigationLink {
                SideHubPermissionsView(showsDone: false)
            } label: {
                Label("Permissions for All Apps", systemImage: "checkmark.shield")
            }
            if let dataMessage { Text(dataMessage).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Data")
        } footer: {
            Text("Apps, their code and their saves live in SideHub's own folder on this iPhone. Back Up Everything zips that folder (apps and their saves) so you can keep it in Files or on a Mac. Back up a single app's saves by long-pressing it in Apps.")
        }
    }

    // MARK: Log

    private var logSection: some View {
        Section {
            Toggle(isOn: $loggingOn) { Label("Keep a log", systemImage: "doc.text") }
                .onChange(of: loggingOn) { _, on in if on { SideHubLog.log("app", "Logging turned on") } }
            NavigationLink { SideHubLogView() } label: { Label("View Log", systemImage: "text.magnifyingglass") }
        } header: {
            Text("Log")
        } footer: {
            Text("Records sign-in, signing, connection, JIT and backup steps to help fix problems. Passwords and codes are never recorded. Turn it off once everything works.")
        }
    }

    // MARK: About

    private var aboutSection: some View {
        Section {
            Button { showSetup = true } label: { Label("Setup Guide", systemImage: "checklist") }
            LabeledContent("Version", value: Bundle.main.infoDictionary?["SHVersion"] as? String ?? "1.0")
        } footer: {
            Text("SideHub is built on LiveContainer, SideStore's SideSign and StikDebug (AGPL-3.0).")
        }
    }
}

/// On-device pairing (iOS 27+). Shared by Settings and the setup guide.
struct SideHubPairingControls: View {
    @Environment(\.openURL) private var openURL
    @State private var phase: SideHubPairing.Phase = .idle

    var body: some View {
        Group {
            if SideHubPairing.isSupported {
                switch phase {
                case .idle, .failed:
                    Button {
                        SideHubLog.log("jit", "On-device pairing started")
                        SideHubPairing.start()
                    } label: { Label("Pair This iPhone", systemImage: "iphone.radiowaves.left.and.right") }
                    if case .failed(let reason) = phase {
                        Text(reason).font(.caption).foregroundStyle(.red)
                    }
                case .waitingForSettings:
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Open Settings ▸ Privacy & Security ▸ Developer Mode and tap \"Pair with SideHub\".")
                            .font(.callout)
                        HStack {
                            Button("Open Settings") {
                                // Try the Settings home page; fall back to SideHub's own settings page.
                                guard let main = URL(string: "App-prefs:") else { return }
                                openURL(main) { accepted in
                                    if accepted { SideHubPairing.didOpenSettings(); return }
                                    if let fallback = URL(string: UIApplication.openSettingsURLString) {
                                        openURL(fallback) { ok in if ok { SideHubPairing.didOpenSettings() } }
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            Button("Cancel", role: .cancel) { SideHubPairing.cancel() }
                                .buttonStyle(.bordered)
                        }
                    }
                case .confirming:
                    HStack { ProgressView(); Text("Confirming pairing…") }
                case .success:
                    Label("Paired, pairing file saved", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                }
            }
        }
        .onReceive(SideHubPairing.changes) { _ in
            DispatchQueue.main.async {
                phase = SideHubPairing.phase
                switch phase {
                case .success:
                    SideHubLog.log("jit", "On-device pairing succeeded")
                    SideHubStatus.shared.refresh(connect: true)
                case .failed(let reason):
                    SideHubLog.log("jit", "On-device pairing failed: \(reason)")
                default: break
                }
            }
        }
        .onAppear { phase = SideHubPairing.phase }
    }
}
