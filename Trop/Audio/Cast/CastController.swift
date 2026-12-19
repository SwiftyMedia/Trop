//
//  CastController.swift
//  Trop
//
//  Created by 686udjie on 11/12/2026.
//

import Foundation
import GoogleCast
import Observation

/// A song as the Cast device gets it
struct CastItem {
    let videoId: String
    let url: URL
    let title: String
    let artist: String
    let artworkURL: URL?
    let duration: TimeInterval?

    /// Container type, from the stream URL's `mime` parameter
    var contentType: String {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "mime" }?.value ?? "audio/mp4"
    }

    /// The song's network stream; the device can't reach downloads on the phone
    @MainActor
    static func resolve(_ song: SongItem) async -> CastItem? {
        do {
            let result = try await PlaybackManager.shared.resolve(videoId: song.videoId)
            guard let url = URL(string: result.streamUrl), url.isCastable else {
                Log.cast.error("No stream the cast device can reach for videoId=\(song.videoId)")
                return nil
            }
            return CastItem(
                videoId: song.videoId,
                url: url,
                title: song.title,
                artist: song.artists.map(\.name).joined(separator: ", "),
                artworkURL: URL(string: song.thumbnailUrl ?? NowPlaying.artworkURL(for: song.videoId)),
                duration: song.duration > 0 ? TimeInterval(song.duration) : nil
            )
        } catch {
            Log.cast.error("No stream to cast for videoId=\(song.videoId): \(error)")
            return nil
        }
    }
}

/// Google Cast: plays the queue on a Cast device and keeps NowPlaying in step with it
@MainActor
@Observable
final class CastController: NSObject {
    static let shared = CastController()

    /// A Cast session is up, so playback commands go to the device
    private(set) var isCasting = false
    /// The connected device's name
    private(set) var deviceName: String?

    /// Song the device is on
    @ObservationIgnored private(set) var remoteVideoId: String?
    @ObservationIgnored private var client: GCKRemoteMediaClient?
    @ObservationIgnored private var remoteState: GCKMediaPlayerState = .unknown
    /// Where the phone picks up when casting ends
    @ObservationIgnored private var lastPosition: TimeInterval = 0
    /// Song being loaded, so the old song's status meanwhile isn't read as this one's
    @ObservationIgnored private var loadingVideoId: String?
    /// Song whose follower is already queued on the device
    @ObservationIgnored private var upcomingQueuedFor: String?
    @ObservationIgnored private var upcomingTask: Task<Void, Never>?

    /// Set once Google Cast is picked, so later launches look for the device again
    private static let usedKey = "cast.hasUsedGoogleCast"

    override private init() {
        super.init()
    }

    /// Sets up the SDK; discovery, which asks for local network access, waits until Google Cast is first picked
    static func configure() {
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.disableDiscoveryAutostart = true
        options.startDiscoveryAfterFirstTapOnCastButton = false
        options.stopReceiverApplicationWhenEndingSession = true
        GCKCastContext.setSharedInstanceWith(options)
        let context = GCKCastContext.sharedInstance()
        context.sessionManager.add(shared)
        if UserDefaults.standard.bool(forKey: usedKey) {
            context.discoveryManager.startDiscovery()
        }
    }

    /// Opens the Cast device list
    func presentPicker() {
        UserDefaults.standard.set(true, forKey: Self.usedKey)
        let context = GCKCastContext.sharedInstance()
        if !context.discoveryManager.discoveryActive {
            context.discoveryManager.startDiscovery()
        }
        context.presentCastDialog()
    }

    // MARK: - Playback

    /// Plays a song on the device, skipping to it when it's queued there next
    func load(_ item: CastItem, startAt: TimeInterval, autoplay: Bool) {
        guard let client else { return }
        upcomingTask?.cancel()
        loadingVideoId = item.videoId
        remoteVideoId = item.videoId
        upcomingQueuedFor = nil
        lastPosition = startAt
        if startAt == 0, autoplay, client.mediaStatus?.nextQueueItem?.mediaInformation.contentID == item.videoId {
            client.queueNextItem()
            return
        }
        let queue = GCKMediaQueueDataBuilder(queueType: .generic)
        queue.items = [queueItem(item)]
        queue.repeatMode = .off
        let request = GCKMediaLoadRequestDataBuilder()
        request.queueData = queue.build()
        request.autoplay = NSNumber(value: autoplay)
        request.startTime = startAt
        client.loadMedia(with: request.build())
        Log.cast.info("Loading videoId=\(item.videoId) type=\(item.contentType) at=\(Int(startAt))")
    }

    /// Pauses or resumes the device; starts the current song there when it has none
    func setPaused(_ paused: Bool) {
        guard let client else { return }
        if paused {
            client.pause()
        } else if remoteState == .idle || client.mediaStatus?.mediaInformation == nil {
            let np = NowPlaying.shared
            PlayerController.shared.castCurrentSong(startAt: np.currentTime < np.duration - 1 ? np.currentTime : 0, autoplay: true)
        } else {
            client.play()
        }
    }

    func seek(to time: TimeInterval) {
        guard let client else { return }
        lastPosition = time
        let options = GCKMediaSeekOptions()
        options.interval = time
        client.seek(with: options)
    }

    /// The device's position and the song's length
    func position() -> (pos: TimeInterval, dur: TimeInterval) {
        let streamDuration = client?.mediaStatus?.mediaInformation?.streamDuration ?? 0
        let dur = streamDuration.isFinite && streamDuration > 0 ? streamDuration : NowPlaying.shared.duration
        guard let client, loadingVideoId == nil, remoteState != .idle else { return (lastPosition, dur) }
        return (client.approximateStreamPosition(), dur)
    }

    /// Queues the next song on the device, so it plays on while Trop sits in the background
    private func queueUpcoming(after videoId: String) {
        upcomingTask?.cancel()
        let np = NowPlaying.shared
        guard !np.isRepeatOn, let song = np.song(after: videoId) else { return }
        upcomingQueuedFor = videoId
        upcomingTask = Task { [weak self] in
            guard let item = await CastItem.resolve(song) else { return }
            guard let self, !Task.isCancelled, let client = self.client, self.remoteVideoId == videoId else { return }
            client.queueInsert([self.queueItem(item)], beforeItemWithID: kGCKMediaQueueInvalidItemID)
            Log.cast.info("Queued next videoId=\(item.videoId)")
        }
    }

    private func queueItem(_ item: CastItem) -> GCKMediaQueueItem {
        let metadata = GCKMediaMetadata(metadataType: .musicTrack)
        metadata.setString(item.title, forKey: kGCKMetadataKeyTitle)
        metadata.setString(item.artist, forKey: kGCKMetadataKeyArtist)
        if let artworkURL = item.artworkURL {
            metadata.addImage(GCKImage(url: artworkURL, width: 544, height: 544))
        }
        // contentID carries the videoId, so status updates say which song is on
        let media = GCKMediaInformationBuilder(contentURL: item.url)
        media.contentID = item.videoId
        media.streamType = .buffered
        media.contentType = item.contentType
        media.metadata = metadata
        if let duration = item.duration { media.streamDuration = duration }
        let builder = GCKMediaQueueItemBuilder()
        builder.mediaInformation = media.build()
        builder.autoplay = true
        builder.preloadTime = 10
        return builder.build()
    }

    // MARK: - Session

    private func attach(_ session: GCKCastSession) {
        client?.remove(self)
        client = session.remoteMediaClient
        client?.add(self)
        deviceName = session.device.friendlyName
        isCasting = true
    }

    /// Hands playback back to the phone, paused where the device left off
    private func detach() {
        guard isCasting else { return }
        let position = lastPosition
        upcomingTask?.cancel()
        client?.remove(self)
        client = nil
        isCasting = false
        deviceName = nil
        remoteVideoId = nil
        loadingVideoId = nil
        upcomingQueuedFor = nil
        remoteState = .unknown
        PlayerController.shared.takeBackFromCast(at: position)
    }
}

extension CastController: @preconcurrency GCKSessionManagerListener {
    func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKCastSession) {
        Log.cast.info("Session started on \(session.device.friendlyName ?? "device")")
        attach(session)
        PlayerController.shared.handOffToCast()
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didResumeCastSession session: GCKCastSession) {
        Log.cast.info("Session resumed on \(session.device.friendlyName ?? "device")")
        attach(session)
        session.remoteMediaClient?.requestStatus()
    }

    func sessionManager(_ sessionManager: GCKSessionManager, willEnd session: GCKCastSession) {
        if remoteState != .idle, let client = session.remoteMediaClient {
            lastPosition = client.approximateStreamPosition()
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKCastSession, withError error: (any Error)?) {
        Log.cast.info("Session ended\(error.map { ": \($0)" } ?? "")")
        detach()
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKCastSession, withError error: any Error) {
        Log.cast.error("Session failed to start: \(error)")
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didSuspend session: GCKCastSession, with reason: GCKConnectionSuspendReason) {
        Log.cast.info("Session suspended reason=\(reason.rawValue)")
    }
}

extension CastController: @preconcurrency GCKRemoteMediaClientListener {
    func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
        guard let status = mediaStatus else { return }
        remoteState = status.playerState
        let np = NowPlaying.shared
        switch status.playerState {
        case .playing, .paused, .buffering:
            guard let videoId = status.mediaInformation?.contentID else { return }
            if videoId == loadingVideoId { loadingVideoId = nil }
            guard loadingVideoId == nil else { return }
            lastPosition = client.approximateStreamPosition()
            remoteVideoId = videoId
            // The device moved on to its queued song by itself
            if videoId != np.videoId { np.followCast(to: videoId) }
            if status.playerState != .buffering {
                PlayerController.shared.castStateChanged(isPlaying: status.playerState == .playing)
            }
            if upcomingQueuedFor != videoId, !status.queueHasNextItem { queueUpcoming(after: videoId) }
        case .idle:
            if status.idleReason == .error {
                Log.cast.error("Device couldn't play videoId=\(remoteVideoId ?? "nil")")
                loadingVideoId = nil
                np.stopped(videoId: remoteVideoId, isEof: false)
                return
            }
            // Idle while a load is in flight is the old song stopping
            guard loadingVideoId == nil, status.idleReason == .finished, !status.queueHasNextItem else { return }
            PlayerController.shared.castStateChanged(isPlaying: false)
            np.stopped(videoId: remoteVideoId, isEof: true)
        default:
            break
        }
    }
}

extension URL {
    /// A stream the cast device can fetch itself: not a file on the phone, nor the phone's own SABR proxy
    var isCastable: Bool {
        !isFileURL && host != "127.0.0.1" && host != "localhost"
    }
}
