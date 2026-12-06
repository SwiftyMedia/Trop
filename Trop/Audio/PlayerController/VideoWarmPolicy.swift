//
//  VideoWarmPolicy.swift
//  Trop
//
// Created by 686udjie on 06/12/2026.
//

import Foundation
import Network

/// When a video warm-up may stream in the background: not in Low Power
/// Mode, Low Data Mode or on an expensive (cellular, hotspot) network, the
/// same line Canvas draws for its lookups.
final class VideoWarmPolicy: @unchecked Sendable {
    static let shared = VideoWarmPolicy()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var hasPath = false
    private var isExpensive = false
    private var isConstrained = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.withLock {
                self.hasPath = true
                self.isExpensive = path.isExpensive
                self.isConstrained = path.isConstrained
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.686udjie.Trop.videoWarmPolicy"))
    }

    var allowsWarmUp: Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        // No verdict yet: it could be cellular, so wait for one.
        return lock.withLock { hasPath && !isExpensive && !isConstrained }
    }
}
