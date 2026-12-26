//
//  DiscordGateway.swift
//  Trop
//
//  Created by 686udjie on 24/12/2026.
//

import Foundation
import SwiftyTube

/// Keeps one WebSocket to Discord's Gateway alive and sends presence over it
actor DiscordGateway {
    /// The last two end the connection until `connect` is called again
    enum Event { case ready, status(String), tokenRejected(String), refused }

    private enum Opcode: Int, Encodable {
        case dispatch = 0
        case heartbeat = 1
        case identify = 2
        case presenceUpdate = 3
        case resume = 6
        case reconnect = 7
        case invalidSession = 9
        case hello = 10
        case heartbeatAcknowledged = 11
    }

    private struct Message<Body: Encodable>: Encodable {
        let op: Opcode
        let d: Body
    }

    private struct Identify: Encodable {
        let token: String
        let intents = 0
        let properties = ["os": "iOS", "browser": "Trop", "device": "Trop"]
    }

    private struct Resume: Encodable {
        let token: String
        let sessionId: String
        let seq: Int
    }

    let (events, continuation) = AsyncStream.makeStream(of: Event.self)

    private var token = ""
    /// Its status is the account's own, so Trop's connection doesn't show someone online who isn't
    private var presence = DiscordPresence()
    private var runTask: Task<Void, Never>?
    var isRunning: Bool { runTask != nil }
    private var heartbeatTask: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var isReady = false
    private var heartbeatAcknowledged = true
    private var failedAttempts = 0

    // Needed to pick a dropped session back up
    private var sessionId: String?
    private var resumeURL: URL?
    private var sequence: Int?

    func connect(token: String) {
        guard runTask == nil else { return }
        self.token = token
        failedAttempts = 0
        forgetSession()
        runTask = Task { await run() }
    }

    /// Clears the presence and ends the session
    func disconnect() async {
        runTask?.cancel()
        runTask = nil
        heartbeatTask?.cancel()
        presence.activities = []
        let wasReady = isReady
        isReady = false
        guard let socket else { return }
        self.socket = nil
        if wasReady {
            await send(.presenceUpdate, presence, on: socket)
        }
        socket.cancel(with: .normalClosure, reason: nil)
    }

    /// Kept and sent again after a reconnect
    func update(_ activity: DiscordPresence.Activity?) async {
        presence.activities = activity.map { [$0] } ?? []
        guard isReady, let socket else { return }
        await send(.presenceUpdate, presence, on: socket)
    }

    // MARK: - Connection

    private func run() async {
        while !Task.isCancelled {
            let ending = await runConnection()
            guard !Task.isCancelled else { return }
            if let ending {
                runTask = nil
                continuation.yield(ending)
                return
            }
            // Doubles up to a minute, and varies so apps don't all return at once
            let seconds = min(pow(2, Double(failedAttempts)), 60) * .random(in: 0.75...1.25)
            failedAttempts += 1
            Log.discord.info("Reconnecting in \(Int(seconds.rounded()))s canResume=\(sessionId != nil)")
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    /// Reads from a new socket until it closes, and returns nil when it's worth another try
    private func runConnection() async -> Event? {
        guard let url = resumeURL ?? URL(string: "wss://gateway.discord.gg") else { return .refused }
        let socket = URLSession.shared.webSocketTask(with: url.appending(queryItems: [
            URLQueryItem(name: "v", value: "10"),
            URLQueryItem(name: "encoding", value: "json")
        ]))
        // The first message lists friends and servers, which can pass the 1 MB default
        socket.maximumMessageSize = 32 * 1024 * 1024
        self.socket = socket
        socket.resume()

        // A newer connection may own the state by the time something arrives
        while let message = try? await socket.receive(), self.socket === socket {
            await handle(message, on: socket)
        }
        guard self.socket === socket else { return nil }
        self.socket = nil
        isReady = false
        heartbeatTask?.cancel()

        let code = socket.closeCode.rawValue
        Log.discord.info("Gateway closed code=\(code)")
        switch code {
        case 4004: return .tokenRejected(token)
        case 4010...4014: return .refused
        // The session is gone, so the next connection starts a new one
        case 1000, 1001, 4003, 4007, 4009: forgetSession()
        default: break
        }
        return nil
    }

    private func forgetSession() {
        sessionId = nil
        resumeURL = nil
        sequence = nil
    }

    // MARK: - Messages

    private func handle(_ message: URLSessionWebSocketTask.Message, on socket: URLSessionWebSocketTask) async {
        guard case .string(let text) = message, let payload = try? JSONNode(Data(text.utf8)) else { return }
        sequence = payload["s"]?.int ?? sequence
        let data = payload["d"]

        switch payload["op"]?.int.flatMap(Opcode.init) {
        case .hello:
            startHeartbeat(every: .milliseconds(data?["heartbeat_interval"]?.int ?? 41_250), on: socket)
            if let sessionId, let sequence {
                await send(.resume, Resume(token: "Bearer \(token)", sessionId: sessionId, seq: sequence), on: socket)
            } else {
                await send(.identify, Identify(token: "Bearer \(token)"), on: socket)
            }
        case .heartbeat:
            await send(.heartbeat, sequence, on: socket)
        case .heartbeatAcknowledged:
            heartbeatAcknowledged = true
            failedAttempts = 0
        case .reconnect:
            closeToResume(socket)
        case .invalidSession:
            if data?.bool != true { forgetSession() }
            closeToResume(socket)
        case .dispatch:
            let event = payload["t"]?.string
            let settings = event == "READY" ? data?["user_settings"] : event == "USER_SETTINGS_UPDATE" ? data : nil
            if let status = settings?["status"]?.string {
                presence.status = status
                continuation.yield(.status(status))
                // Discord doesn't always move Trop's own connection along
                if isReady { await send(.presenceUpdate, presence, on: socket) }
            }
            guard event == "READY" || event == "RESUMED" else { return }
            if event == "READY" {
                sessionId = data?["session_id"]?.string
                resumeURL = data?["resume_gateway_url"]?.string.flatMap(URL.init)
            }
            isReady = true
            Log.discord.info("Gateway ready")
            continuation.yield(.ready)
            await send(.presenceUpdate, presence, on: socket)
        default:
            break
        }
    }

    private func send(_ opcode: Opcode, _ body: some Encodable, on socket: URLSessionWebSocketTask) async {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        guard let data = try? encoder.encode(Message(op: opcode, d: body)),
              let text = String(data: data, encoding: .utf8) else { return }
        // A failed send also ends the read loop, which reconnects
        try? await socket.send(.string(text))
    }

    /// Any code but 1000 and 1001 lets the session be resumed
    private func closeToResume(_ socket: URLSessionWebSocketTask) {
        socket.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: 4000) ?? .abnormalClosure, reason: nil)
    }

    private func startHeartbeat(every interval: Duration, on socket: URLSessionWebSocketTask) {
        heartbeatAcknowledged = true
        heartbeatTask = Task {
            // Discord asks for a random first delay
            try? await Task.sleep(for: interval * Double.random(in: 0...1))
            while !Task.isCancelled {
                guard heartbeatAcknowledged else {
                    Log.discord.info("Gateway stopped answering")
                    closeToResume(socket)
                    return
                }
                heartbeatAcknowledged = false
                await send(.heartbeat, sequence, on: socket)
                try? await Task.sleep(for: interval)
            }
        }
    }
}
