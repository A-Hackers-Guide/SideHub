//
//  TabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import SideHubJIT

extension Notification.Name {
    static let sideHubShowSources = Notification.Name("SideHubShowSources")
}

struct LCTabView: View {
    @State var errorShow = false
    @State var crashReportShow = false
    @State var errorInfo = ""
    
    @EnvironmentObject var sharedModel : SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var shouldToggleMainWindowOpen = false
    @State var showSources = false
    @State var sourceLink: URL?
    @Environment(\.scenePhase) var scenePhase
    @StateObject var downloadHelper = DownloadHelper()

    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    
    var body: some View {
        TabView(selection: $sharedModel.selectedTab) {
            LCAppListView()
                .tabItem {
                    Label("Apps", systemImage: "square.grid.2x2.fill")
                }
                .tag(LCTabIdentifier.apps)
            SideHubWidgetsView()
                .tabItem {
                    Label("Widgets", systemImage: "rectangle.3.group.fill")
                }
                .tag(LCTabIdentifier.widgets)
            SideHubStatsView()
                .tabItem {
                    Label("Stats", systemImage: "chart.bar.fill")
                }
                .tag(LCTabIdentifier.stats)
            SideHubStatusView()
                .tabItem {
                    Label("Status", systemImage: "checkmark.shield.fill")
                }
                .tag(LCTabIdentifier.status)
            SideHubSettingsView()
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(LCTabIdentifier.settings)
        }
        .sheet(isPresented: $showSources) {
            LCSourcesView(isSheet: true, sourceLink: $sourceLink)
                .environmentObject(sharedModel)
        }
        .onReceive(NotificationCenter.default.publisher(for: .sideHubShowSources)) { _ in
            showSources = true
        }
        .downloadAlert(helper: downloadHelper)
        .environmentObject(downloadHelper)
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationView {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if #available(iOS 16.0, *) {
                            if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                                ShareLink(item: log)
                            } else {
                                ShareLink(item: errorInfo)
                            }
                        } else {
                            Button("lc.common.copy".loc) {
                                copyError()
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task {
            closeDuplicatedWindow()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            checkPrivateContainerBookmark()
            SideHubWidgetSync.publish(apps: sharedModel.apps)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { SideHubWidgetSync.publish(apps: sharedModel.apps) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sideHubPlayStatsChanged)) { _ in
            SideHubWidgetSync.publish(apps: sharedModel.apps)
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onAppear { openPendingURL() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { openPendingURL() }
        }
        .onOpenURL { url in
            dispatchURL(url: url)
        }
    }
    
    /// An install or add-source link an app made while it was running inside SideHub (see UIKit+GuestHooks.m).
    func openPendingURL() {
        guard let s = UserDefaults.standard.string(forKey: "SideHubPendingURL"), let url = URL(string: s) else { return }
        UserDefaults.standard.removeObject(forKey: "SideHubPendingURL")
        SideHubLog.log("update", "Opening link saved by a running app: \(url.host ?? "")")
        // Give the tabs a moment to appear so they see the deep link change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { dispatchURL(url: url) }
    }

    func dispatchURL(url: URL) {
        let sideHubHosts: Set<String> = ["refresh", "settings", "widgets", "stats", "status", "apps", "home"]
        if url.scheme?.lowercased() == "sidehub", sideHubHosts.contains(url.host?.lowercased() ?? "") {
            // sidehub://refresh — for Siri, Shortcuts automations and the Mac helper
            SideHubLog.log("refresh", "Opened \(url.absoluteString)")
            // Any sidehub:// link shows SideHub itself: running apps step aside (they keep running).
            if #available(iOS 16.0, *) { SideHubGameExit.showSideHub(reason: url.absoluteString) }
            if url.host?.lowercased() == "refresh" {
                sharedModel.selectedTab = .status
                Task { await SideHubRefresh.refreshIfNeeded(force: true, interactive: true) }
            } else if url.host?.lowercased() == "settings" {
                sharedModel.selectedTab = .settings
            } else if url.host?.lowercased() == "widgets" {
                sharedModel.selectedTab = .widgets
            } else if url.host?.lowercased() == "stats" {
                sharedModel.selectedTab = .stats
            } else if url.host?.lowercased() == "status" {
                sharedModel.selectedTab = .status
            } else if url.host?.lowercased() == "apps" || url.host?.lowercased() == "home" {
                sharedModel.selectedTab = .apps
            }
            return
        }
        repeat {
            if url.isFileURL {
                sharedModel.selectedTab = .apps
                break
            }
            if url.scheme?.lowercased() == "sidestore" {
                sharedModel.selectedTab = .apps
                break
            }
            
            guard let host = url.host?.lowercased() else {
                return
            }
            
            switch host {
            case "livecontainer-launch", "install", "open-web-page", "open-url":
                sharedModel.selectedTab = .apps
            case "certificate":
                sharedModel.selectedTab = .settings
            case "source":
                // No Sources tab in SideHub: show the Sources sheet, which adds the source.
                sourceLink = url
                showSources = true
                return
            default:
                return
            }
            
        } while(false)

        sharedModel.deepLink = url
    }
    
    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }
    
    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")
        
        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "SideHub closed unexpectedly while signing an app last time. If an app won't open, delete it and add it again."
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
        
        guard let errorStr else {
            return
        }
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }
            
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }
        
        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }
        
        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }
    
    func checkAndSaveBundleId() {
        if DataManager.shared.model.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }
        
        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil), let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }
        
        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }
        
        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }
        
        if(bundleId != correctBundleId) {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }
    
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil), (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "SideHub isn't signed with a development certificate, so JIT and app signing may not work. Reinstall SideHub from Xcode or let SideHub Helper on your Mac reinstall it."
            errorShow = true
            return
        }
    }
    
    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }
        
        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            errorInfo = "Failed to create bookmark for Documents folder?"
            errorShow = true
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}
