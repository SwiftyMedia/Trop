//
//  NetworkStatus.swift
//  Trop
//
//  Created by 686udjie on 27/12/2026.
//

import Foundation
import Network

/// Whether the phone has a connection
@MainActor
final class NetworkStatus {
    static let shared = NetworkStatus()

    private let monitor = NWPathMonitor()
    /// True until the first answer, so nothing waits needlessly
    private(set) var isOnline = true

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let isOnline = path.status == .satisfied
            Task { @MainActor [weak self] in self?.isOnline = isOnline }
        }
        monitor.start(queue: .main)
    }

    /// False when there is still no connection after `limit`, which also counts the time iOS suspended the app
    func waitUntilOnline(limit: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while !isOnline, Date() < deadline {
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return false }
        }
        return Date() < deadline
    }
}
