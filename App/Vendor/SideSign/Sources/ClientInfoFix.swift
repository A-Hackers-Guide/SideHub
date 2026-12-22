//
//  ClientInfoFix.swift
//  SideSign (SideHub patch)
//
//  Since 2026-11-20 Apple's GrandSlam edge answers "503 Service Temporarily Unavailable" when
//  X-Mme-Client-Info carries the OS label "macOS;" and accepts the older "Mac OS X;" label.
//  Same fix as SideStore PR #1809 (github.com/SideStore/SideStore/pull/1809).
//

import Foundation

public enum ClientInfoFix {
    public static func appleSafe(_ clientInfo: String) -> String {
        clientInfo.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
    }
}
