//
//  SideHubJITResources.swift
//  SideHubJIT
//
//  Crash-free lookup for the bundled JIT scripts (instead of SwiftPM's Bundle.module, which
//  traps if the resource bundle isn't where it expects inside the host app).
//

import Foundation

enum SideHubJITResources {
    private final class Token {}
    static let bundleName = "SideHubJIT_SideHubJIT.bundle"

    static let bundle: Bundle? = {
        let bases = [Bundle.main.resourceURL, Bundle(for: Token.self).resourceURL, Bundle.main.privateFrameworksURL]
        for case let base? in bases {
            if let b = Bundle(url: base.appendingPathComponent(bundleName)) { return b }
        }
        return nil
    }()

    static func scriptURL(_ resourceName: String) -> URL? {
        bundle?.url(forResource: resourceName, withExtension: "js", subdirectory: "Scripts")
            ?? bundle?.url(forResource: resourceName, withExtension: "js")
            ?? Bundle.main.url(forResource: resourceName, withExtension: "js")
    }
}
