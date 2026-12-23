//
//  SideHubNetLog.swift
//  SideHubJIT
//
//  Detailed connection log: every network step of a JIT connection and the exact reply it got
//  (Bonjour results, socket errors with errno, library errors verbatim, timings). Written to
//  sidehub.log with the tag [net]. Never records pairing keys, certificates or tokens.
//

import Darwin
import Foundation
import Network

enum SideHubNetLog {
    static func log(_ message: String) { SideHubLog.log("net", message) }

    static func ms(since start: DispatchTime) -> String {
        let ns = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
        return String(format: "%.0f ms", Double(ns) / 1_000_000)
    }

    /// Every network interface that is up, with its IPv4/IPv6 addresses.
    static func interfaces() -> String {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return "getifaddrs failed: errno \(errno) \(String(cString: strerror(errno)))" }
        defer { freeifaddrs(first) }
        var byName: [String: [String]] = [:]
        var order: [String] = []
        var current = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            let name = String(cString: interface.pointee.ifa_name)
            guard interface.pointee.ifa_flags & UInt32(IFF_UP) != 0, let address = interface.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            if byName[name] == nil { order.append(name) }
            byName[name, default: []].append(String(cString: host))
        }
        return order.map { "\($0)=\(byName[$0]!.joined(separator: ","))" }.joined(separator: " ")
    }

    /// The system's current network path, as NWPathMonitor reports it.
    static func path() -> String {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "sidehub.netlog.path")
        let done = DispatchSemaphore(value: 0)
        var text = "path unknown (no answer in 0.5 s)"
        monitor.pathUpdateHandler = { path in
            let types: [(NWInterface.InterfaceType, String)] = [(.wifi, "wifi"), (.cellular, "cellular"), (.wiredEthernet, "wired"), (.loopback, "loopback"), (.other, "other")]
            let used = types.filter { path.usesInterfaceType($0.0) }.map(\.1)
            let ifs = path.availableInterfaces.map { "\($0.name)(\($0.type))" }
            text = "status=\(path.status) uses=[\(used.joined(separator: ","))] available=[\(ifs.joined(separator: ","))] expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
            done.signal()
        }
        monitor.start(queue: queue)
        _ = done.wait(timeout: .now() + 0.5)
        monitor.cancel()
        return queue.sync { text }
    }

    static func snapshot(_ reason: String) {
        log("\(reason) | network: \(path()) | interfaces: \(interfaces())")
    }

    /// A plain TCP connect to the address the tunnel will use, with the exact result.
    static func probe(_ address: Data, timeout: TimeInterval = 3) {
        let host = PairedDeviceDiscovery.numericHost(address) ?? "?"
        let port: UInt16 = address.withUnsafeBytes { raw in
            UInt16(bigEndian: raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_port)
        }
        let start = DispatchTime.now()
        let family = address.withUnsafeBytes { Int32($0.baseAddress!.assumingMemoryBound(to: sockaddr.self).pointee.sa_family) }
        let fd = socket(family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            log("TCP probe \(host):\(port): socket() failed errno \(errno) (\(String(cString: strerror(errno))))")
            return
        }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let result = address.withUnsafeBytes { raw in
            connect(fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(address.count))
        }
        if result == 0 {
            log("TCP probe \(host):\(port): connected immediately (\(ms(since: start)))")
            return
        }
        let connectErrno = errno
        guard connectErrno == EINPROGRESS else {
            log("TCP probe \(host):\(port): connect() errno \(connectErrno) (\(String(cString: strerror(connectErrno)))) after \(ms(since: start))")
            return
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, Int32(timeout * 1000))
        if ready == 0 {
            log("TCP probe \(host):\(port): no reply, timed out after \(ms(since: start))")
            return
        }
        if ready < 0 {
            log("TCP probe \(host):\(port): poll() errno \(errno) (\(String(cString: strerror(errno))))")
            return
        }
        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
        if soError == 0 {
            log("TCP probe \(host):\(port): connected (\(ms(since: start))) revents=0x\(String(pfd.revents, radix: 16))")
        } else {
            log("TCP probe \(host):\(port): refused/failed errno \(soError) (\(String(cString: strerror(soError)))) after \(ms(since: start)) revents=0x\(String(pfd.revents, radix: 16))")
        }
    }

    /// An error with everything it carries.
    static func describe(_ error: Error) -> String {
        let e = error as NSError
        var parts = ["domain=\(e.domain)", "code=\(e.code)", "message=\"\(e.localizedDescription)\""]
        for (key, value) in e.userInfo where key != NSLocalizedDescriptionKey {
            parts.append("\(key)=\(value)")
        }
        return parts.joined(separator: " ")
    }
}
