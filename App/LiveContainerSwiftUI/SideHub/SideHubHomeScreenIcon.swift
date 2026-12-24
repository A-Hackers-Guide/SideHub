//
//  SideHubHomeScreenIcon.swift
//  SideHub
//
//  "Add to Home Screen" for an app in SideHub, like Safari's. iOS has no API for an app to put an
//  icon on the Home Screen, so SideHub makes a small configuration profile with a Home Screen icon
//  (a web clip) whose link is sidehub://livecontainer-launch?…, serves it to Safari from this
//  iPhone only (127.0.0.1), and iOS installs it from Settings. Tapping the icon opens SideHub
//  straight into the app, with JIT when it's on for that app. No Shortcuts, no banner.
//

import Foundation
import Network
import SafariServices
import SideHubJIT
import UIKit

@MainActor
enum SideHubHomeScreenIcon {
    private static var server: ProfileServer?

    /// Asks first, then opens Safari with the profile for this app.
    static func add(_ app: LCAppModel) {
        let name = app.appInfo.displayName() ?? "App"
        let alert = UIAlertController(
            title: "Add \(name) to Home Screen",
            message: "SideHub asks to download an icon for \(name). Tap Allow, then Done. Open Settings, tap Profile Downloaded at the top, and tap Install.\n\nThe icon opens \(name) right in SideHub.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Continue", style: .default) { _ in
            Task { await serve(app) }
        })
        present(alert)
    }

    private static func serve(_ app: LCAppModel) async {
        let name = app.appInfo.displayName() ?? "App"
        do {
            let profile = try makeProfile(for: app)
            server?.stop()
            let server = ProfileServer(body: profile)
            self.server = server
            let port = try await server.start()
            let file = name.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
            guard let url = URL(string: "http://127.0.0.1:\(port)/\(file.isEmpty ? "App" : file).mobileconfig") else { return }
            // A Safari sheet inside SideHub: SideHub stays in front, so iOS keeps its little server running
            // (in the background iOS cuts its network and Safari would wait forever).
            SideHubLog.log("apps", "Home Screen icon for \(name): serving on port \(port)")
            let safari = SFSafariViewController(url: url)
            safari.dismissButtonStyle = .done
            present(safari)
        } catch {
            SideHubLog.log("apps", "Home Screen icon for \(name) failed: \(error.localizedDescription)")
            let alert = UIAlertController(title: "Couldn't make the icon", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            present(alert)
        }
    }

    private static func makeProfile(for app: LCAppModel) throws -> Data {
        let name = app.appInfo.displayName() ?? "App"
        let link = SideHubAppGrid.launchURL(for: app)
        // Stable per app (and container), so adding it again replaces the old icon instead of doubling it.
        let key = ((app.appInfo.relativeBundlePath ?? name) + "." + (app.uiSelectedContainer?.folderName ?? ""))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
        var clip: [String: Any] = [
            "PayloadType": "com.apple.webClip.managed",
            "PayloadVersion": 1,
            "PayloadIdentifier": "com.sidehub.homescreen.\(key).clip",
            "PayloadUUID": UUID().uuidString,
            "PayloadDisplayName": name,
            "Label": name,
            "URL": link,
            "Icon": iconPNG(for: app, name: name),
            "IsRemovable": true,
            "Precomposed": true,
            // Not a web app: a full-screen clip gets its own window that stays in the app switcher.
            // A plain clip makes iOS hand the sidehub:// link straight to SideHub.
            "FullScreen": false,
        ]
        // Ask iOS to hand the link straight to SideHub.
        // Apple documents this key for MDM installs; if iOS ignores it, the icon still works as before.
        if let bundleID = Bundle.main.bundleIdentifier {
            clip["TargetApplicationBundleIdentifier"] = bundleID
        }
        let profile: [String: Any] = [
            "PayloadType": "Configuration",
            "PayloadVersion": 1,
            "PayloadIdentifier": "com.sidehub.homescreen.\(key)",
            "PayloadUUID": UUID().uuidString,
            "PayloadDisplayName": "\(name) (SideHub)",
            "PayloadDescription": "Adds \(name) to your Home Screen. Tapping it opens \(name) in SideHub. Remove it any time by deleting the icon or this profile.",
            "PayloadOrganization": "SideHub",
            "PayloadRemovalDisallowed": false,
            "PayloadContent": [clip],
        ]
        return try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
    }

    private static func iconPNG(for app: LCAppModel, name: String) -> Data {
        let size = CGSize(width: 180, height: 180)
        let source: UIImage? = SideHubAppIcon.hasIcon(app.appInfo.bundlePath()) ? app.appInfo.iconIsDarkIcon(false) : nil
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            if let source {
                source.draw(in: CGRect(origin: .zero, size: size))
            } else {
                UIColor(SideHubAppIcon.color(for: name)).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let letter = String(name.prefix(1)).uppercased() as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 84, weight: .bold), .foregroundColor: UIColor.white]
                let box = letter.size(withAttributes: attrs)
                letter.draw(at: CGPoint(x: (size.width - box.width) / 2, y: (size.height - box.height) / 2), withAttributes: attrs)
            }
        }
        return image.pngData() ?? Data()
    }

    private static func present(_ vc: UIViewController) {
        guard var top = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        top.present(vc, animated: true)
    }
}

/// Serves one profile to Safari on 127.0.0.1 for two minutes, then stops. Only this iPhone can reach it.
private final class ProfileServer: @unchecked Sendable {
    private let body: Data
    private let queue = DispatchQueue(label: "com.sidehub.profile-server")
    private var listener: NWListener?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init(body: Data) { self.body = body }

    @MainActor
    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        // Bound to 127.0.0.1: only apps on this iPhone (Safari) can reach it.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        // Safari opens while SideHub goes to the background: keep serving long enough to finish.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SideHub icon profile") { [weak self] in
            Task { @MainActor in self?.stop() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.stop() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed = true
                    cont.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    @MainActor
    func stop() {
        listener?.cancel()
        listener = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(connection, buffer: Data())
    }

    /// Reads the whole request (up to the blank line) before answering: closing with unread data
    /// resets the connection, and Safari then says the connection was lost.
    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            let headerEnd = Data("\r\n\r\n".utf8)
            if buffer.range(of: headerEnd) != nil || isComplete || error != nil || buffer.count > 65536 {
                self.respond(connection)
            } else {
                self.readRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/x-apple-aspen-config\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [queue] _ in
            // Let Safari finish reading before the socket goes away.
            queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
        })
    }
}
