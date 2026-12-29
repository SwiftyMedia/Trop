//
//  OpenFiles.swift
//  Trop
//
//  Created by 686udjie on 27/12/2026.
//

import Foundation

/// The files and sockets Trop has open; at iOS's limit no song, request or log opens anymore
enum OpenFiles {
    /// iOS starts apps at 256; some bundled libraries can't handle more than 1024
    private static let limit: rlim_t = 1024

    static func raiseLimit() {
        var current = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &current) == 0, current.rlim_cur < limit else { return }
        current.rlim_cur = min(limit, current.rlim_max)
        if setrlimit(RLIMIT_NOFILE, &current) != 0 {
            Log.player.error("Raising the open file limit failed: errno \(errno)")
        }
    }

    /// How many are open, then the ones open most often, to find what never closes them
    static func summary() -> (count: Int, text: String) {
        var names: [String: Int] = [:]
        for descriptor in 0..<Int32(limit) where fcntl(descriptor, F_GETFD) != -1 {
            names[name(of: descriptor), default: 0] += 1
        }
        let count = names.values.reduce(0, +)
        let top = names.sorted { $0.value > $1.value }.prefix(8).map { "\($0.value)x \($0.key)" }
        return (count, "\(count) open files: \(top.joined(separator: ", "))")
    }

    /// A file's name, or the address a socket is connected to
    private static func name(of descriptor: Int32) -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if fcntl(descriptor, F_GETPATH, &path) != -1 {
            return (String(cString: path) as NSString).lastPathComponent
        }
        var type: Int32 = 0
        var typeSize = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &typeSize) == 0 else { return "other" }
        let kind = type == SOCK_DGRAM ? "UDP" : "TCP"

        var peer = sockaddr_storage()
        var peerSize = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let hasPeer = withUnsafeMutablePointer(to: &peer) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                getpeername(descriptor, address, &peerSize) == 0
                    && getnameinfo(address, peerSize, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            }
        }
        return hasPeer ? "\(kind) \(String(cString: host))" : "\(kind) unconnected"
    }
}
