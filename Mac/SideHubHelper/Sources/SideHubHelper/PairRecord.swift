//
//  PairRecord.swift
//  SideHub Helper
//
//  Reads the pairing record this Mac already has with the iPhone (made when you tapped "Trust")
//  from usbmuxd. That record is exactly the pairing file SideHub needs for JIT and for installing
//  profiles, so no separate pairing tool is required.
//

import Foundation

enum PairRecord {
    static func read(udid: String) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HelperError("Couldn't open a socket") }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = "/var/run/usbmuxd"
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            path.utf8CString.withUnsafeBytes { buf.copyMemory(from: $0) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else { throw HelperError("Couldn't talk to usbmuxd") }

        let request: [String: Any] = ["MessageType": "ReadPairRecord", "PairRecordID": udid,
                                      "ClientVersionString": "sidehub-helper", "ProgName": "SideHubHelper"]
        let body = try PropertyListSerialization.data(fromPropertyList: request, format: .xml, options: 0)
        var header = [UInt32(16 + body.count), 1, 8, 1].map { $0.littleEndian }
        var packet = Data(bytes: &header, count: 16)
        packet.append(body)
        try packet.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                guard n > 0 else { throw HelperError("usbmuxd write failed") }
                sent += n
            }
        }
        func readExactly(_ count: Int) throws -> Data {
            var out = Data(count: count)
            var got = 0
            try out.withUnsafeMutableBytes { raw in
                while got < count {
                    let n = recv(fd, raw.baseAddress! + got, count - got, 0)
                    guard n > 0 else { throw HelperError("usbmuxd read failed") }
                    got += n
                }
            }
            return out
        }
        let head = try readExactly(16)
        let length = Int(head.withUnsafeBytes { $0.load(as: UInt32.self) }.littleEndian) - 16
        let reply = try readExactly(length)
        guard let dict = try PropertyListSerialization.propertyList(from: reply, format: nil) as? [String: Any],
              let recordData = dict["PairRecordData"] as? Data,
              var record = try PropertyListSerialization.propertyList(from: recordData, format: nil) as? [String: Any] else {
            throw HelperError("This Mac isn't paired with the iPhone yet. Unlock it, plug it in and tap Trust.")
        }
        record["UDID"] = udid
        return try PropertyListSerialization.data(fromPropertyList: record, format: .xml, options: 0)
    }
}

extension DeviceControl {
    static func sendMacPairing(udid: String, bundleID: String, device: PhoneDevice) async throws {
        let data = try PairRecord.read(udid: udid)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let file = tmp.appendingPathComponent("pairingFile.plist")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file, options: .completeFileProtection)
        try await sendPairingFile(file, bundleID: bundleID, device: device)
    }
}
