//
//  SideHubSetupView.swift
//  SideHub
//
//  First-run setup: Apple ID (via built-in SideStore) → VPN + pairing file (for JIT and
//  on-device refresh) → Mac helper (optional) → auto-refresh & alerts.
//

import SwiftUI
import UniformTypeIdentifiers
import SideHubJIT

struct SideHubSetupView: View {
    @ObservedObject private var status = SideHubStatus.shared
    @AppStorage("SHSetupComplete") private var setupComplete = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var step = 0
    @State private var pickingPairingFile = false
    @State private var message: String?
    @State private var notificationsOn = false
    @State private var pairingPhase: SideHubPairing.Phase = .idle

    private let lastStep = 4

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ProgressView(value: Double(step), total: Double(lastStep))
                    .padding(.horizontal)
                    .padding(.top, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch step {
                        case 0: welcome
                        case 1: appleID
                        case 2: connection
                        case 3: macHelper
                        default: refreshAndAlerts
                        }
                        if let message {
                            Text(message)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .transition(.opacity)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 560, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                footer
            }
            .navigationTitle("Set up SideHub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip setup") { finish() }
                        .font(.callout)
                }
            }
        }
        .navigationViewStyle(.stack)
        .fileImporter(isPresented: $pickingPairingFile,
                      allowedContentTypes: [.propertyList, UTType(filenameExtension: "mobiledevicepairing") ?? .data, .data]) { result in
            if case .success(let url) = result { status.importPairingFile(url) }
            message = status.notice
        }
        .onAppear { status.start() }
        .animation(.easeInOut(duration: 0.2), value: step)
    }

    // MARK: Steps

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "square.grid.3x3.square.badge.ellipsis")
                .font(.system(size: 56, weight: .semibold))
                .foregroundStyle(.tint)
            Text("All your sideloaded apps, in one app.")
                .font(.title.bold())
            bullet("shippingbox.fill", "Unlimited apps", "Apps run inside SideHub, so the 3-app limit doesn't apply. Their code and saves stay in SideHub's folder on this iPhone.")
            bullet("bolt.fill", "Tap to launch with JIT", "SideHub enables JIT itself with StikDebug's engine.")
            bullet("arrow.clockwise", "Stays signed", "Built-in SideStore re-signs SideHub, plus Siri, Shortcuts, alerts and your Mac as backups.")
        }
    }

    private var appleID: some View {
        VStack(alignment: .leading, spacing: 16) {
            header("person.crop.circle.badge.checkmark", "Sign in with your Apple ID",
                   "SideHub signs with a free Apple ID through its built-in SideStore. You type your Apple ID and password into SideStore's sign-in screen; they go to Apple, and SideHub never stores them.")
            if status.hasBuiltInSideStore {
                numbered(1, "Tap Open SideStore and sign in.")
                numbered(2, "In SideStore, tap My Apps ▸ Refresh All once, so SideHub is re-signed with SideStore's certificate.")
                numbered(3, "Come back and tap Import certificate.")
                HStack {
                    Button { LCUtils.openSideStore() } label: { Label("Open SideStore", systemImage: "arrow.up.forward.app") }
                        .buttonStyle(.borderedProminent)
                    Button {
                        message = status.importCertificateFromBuiltInSideStore() ?? "Certificate imported ✓"
                    } label: { Label("Import certificate", systemImage: "key.fill") }
                        .buttonStyle(.bordered)
                }
            } else {
                Text("This build doesn't include SideStore (run scripts/build_sidestore.sh on your Mac and rebuild). You can still import a certificate in Settings ▸ JIT-Less.")
                    .foregroundStyle(.secondary)
            }
            checkRow(status.certificateReady, "Signing certificate", status.certificateReady ? "Ready" : "Not imported yet")
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 16) {
            header("bolt.horizontal.circle", "Connect for JIT and refresh",
                   "JIT and on-device refresh talk to this iPhone through a local VPN. Nothing leaves your device.")
            numbered(1, "Install LocalDevVPN (free) from the App Store and turn it on.")
            Button { openURL(URL(string: "https://apps.apple.com/search?term=LocalDevVPN")!) } label: {
                Label("Get LocalDevVPN", systemImage: "arrow.down.app")
            }
            .buttonStyle(.bordered)
            numbered(2, SideHubPairing.isSupported
                     ? "Create your pairing file right here (no computer needed), or pick one made with iloader on a computer."
                     : "Add your pairing file: make it with iloader on your Mac and send it with SideHub Helper (next step), or pick the file.")
            if SideHubPairing.isSupported {
                onDevicePairing
            }
            Button { pickingPairingFile = true } label: { Label("Choose pairing file", systemImage: "doc.badge.plus") }
                .buttonStyle(.bordered)
            numbered(3, "Test the connection.")
            HStack {
                Button {
                    status.refresh(connect: true)
                    SideHubJIT.connect(reconnect: true)
                } label: { Label("Test connection", systemImage: "antenna.radiowaves.left.and.right") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!SideHubJIT.hasPairingFile)
                if status.jit == .connecting || status.jit == .preparing { ProgressView() }
            }
            checkRow(status.jit.isReady, "JIT", jitDetail)
        }
    }

    @ViewBuilder
    private var onDevicePairing: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch pairingPhase {
            case .idle, .failed:
                Button {
                    SideHubPairing.start()
                } label: { Label("Pair this iPhone", systemImage: "iphone.radiowaves.left.and.right") }
                    .buttonStyle(.borderedProminent)
                if case .failed(let reason) = pairingPhase {
                    Text(reason).font(.caption).foregroundStyle(.red)
                }
            case .waitingForSettings:
                Text("Now open Settings ▸ Privacy & Security ▸ Developer Mode and tap \"Pair with SideHub\".")
                    .font(.callout)
                HStack {
                    Button {
                        if let url = URL(string: "App-prefs:") ?? URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                            SideHubPairing.didOpenSettings()
                        }
                    } label: { Label("Open Settings", systemImage: "gear") }
                        .buttonStyle(.borderedProminent)
                    Button("Cancel", role: .cancel) { SideHubPairing.cancel() }
                        .buttonStyle(.bordered)
                }
            case .confirming:
                HStack { ProgressView(); Text("Confirming pairing…") }
            case .success:
                Label("Paired — pairing file saved", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
        .onReceive(SideHubPairing.changes) { _ in
            DispatchQueue.main.async {
                pairingPhase = SideHubPairing.phase
                if pairingPhase == .success { status.refresh(connect: true) }
            }
        }
        .onAppear { pairingPhase = SideHubPairing.phase }
    }

    private var macHelper: some View {
        VStack(alignment: .leading, spacing: 16) {
            header("laptopcomputer.and.iphone", "Connect your Mac (optional)",
                   "SideHub Helper lives in your Mac's menu bar and opens at login. It makes your pairing file, sends it here, warns you before SideHub expires, and can reinstall SideHub over USB or Wi-Fi if it ever does.")
            numbered(1, "On your Mac, open SideHub Helper (installed by scripts/setup.sh).")
            numbered(2, "Plug this iPhone in once, tap Trust, and keep it unlocked.")
            numbered(3, "In the helper's menu, choose Send Pairing File to iPhone.")
            Button { status.refresh(connect: true); message = status.notice ?? (SideHubJIT.hasPairingFile ? "Pairing file found ✓" : "Nothing received yet") } label: {
                Label("Check for files from Mac", systemImage: "arrow.down.circle")
            }
            .buttonStyle(.bordered)
            checkRow(status.helperLastSeen != nil, "SideHub Helper",
                     status.helperLastSeen.map { "Last seen \($0.formatted(.relative(presentation: .named)))" } ?? "Not connected yet")
            checkRow(SideHubJIT.hasPairingFile, "Pairing file", SideHubJIT.hasPairingFile ? "Installed" : "Missing")
        }
    }

    private var refreshAndAlerts: some View {
        VStack(alignment: .leading, spacing: 16) {
            header("clock.arrow.circlepath", "Keep it signed automatically",
                   "A free Apple ID signs apps for 7 days. SideHub refreshes itself through SideStore; add these so it happens without you.")
            Toggle(isOn: $notificationsOn) {
                VStack(alignment: .leading) {
                    Text("Expiry alerts")
                    Text("Reminders 2 days, 1 day and 2 hours before expiry").font(.caption).foregroundStyle(.secondary)
                }
            }
            .onChange(of: notificationsOn) { _, on in
                if on { Task { notificationsOn = await status.requestNotificationPermission() } }
            }
            Text("Daily auto-refresh with Shortcuts").font(.headline)
            numbered(1, "Shortcuts ▸ Automation ▸ + ▸ Time of Day (e.g. 3:00 AM, Daily) ▸ Run Immediately.")
            numbered(2, "Add the action Refresh All Apps (SideHub). Keep LocalDevVPN on.")
            numbered(3, "Or just say \"Hey Siri, Refresh All Apps\".")
            Button { openURL(URL(string: "shortcuts://")!) } label: { Label("Open Shortcuts", systemImage: "square.2.layers.3d") }
                .buttonStyle(.bordered)
        }
    }

    // MARK: Pieces

    private var jitDetail: String {
        if case .disconnected(let reason?) = status.jit { return reason }
        return status.jit.title
    }

    private var footer: some View {
        HStack {
            if step > 0 {
                Button("Back") { step -= 1; message = nil }
                    .buttonStyle(.bordered)
            }
            Spacer()
            Button(step == lastStep ? "Done" : (step == 0 ? "Get started" : "Continue")) {
                message = nil
                if step == lastStep { finish() } else { step += 1 }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(.bar)
    }

    private func finish() {
        setupComplete = true
        status.refresh(connect: true)
        dismiss()
    }

    private func header(_ icon: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: icon).font(.system(size: 40, weight: .semibold)).foregroundStyle(.tint)
            Text(title).font(.title2.bold())
            Text(detail).foregroundStyle(.secondary)
        }
    }

    private func bullet(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(.tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func numbered(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.callout.bold()).foregroundStyle(.white)
                .frame(width: 22, height: 22).background(Circle().fill(Color.accentColor))
            Text(text)
        }
    }

    private func checkRow(_ ok: Bool, _ title: String, _ detail: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
            Text(title).font(.headline)
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
    }
}
