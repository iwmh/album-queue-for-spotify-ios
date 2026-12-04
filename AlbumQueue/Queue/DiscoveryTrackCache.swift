import Foundation

actor DiscoveryTrackCache {
    private struct Key: Hashable {
        let accountID: String
        let albumID: String
    }

    private struct Entry {
        let tracks: [Track]
        let fetchedAt: ContinuousClock.Instant
    }

    private let api: any SpotifyServing
    private let clock = ContinuousClock()
    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: Task<[Track], Error>] = [:]
    private var backgroundRequestRunning = false
    private var nextBackgroundRequest: ContinuousClock.Instant?

    init(api: any SpotifyServing) {
        self.api = api
    }

    func tracks(for album: Album, accountID: String, background: Bool = false) async throws -> [Track] {
        let key = Key(accountID: accountID, albumID: album.id)
        while true {
            try Task.checkCancellation()
            if let entry = entries[key], entry.fetchedAt.duration(to: clock.now) < .seconds(300),
               album.trackCount == nil || album.trackCount == entry.tracks.count {
                return entry.tracks
            }
            if let task = inFlight[key] { return try await task.value }
            guard background else { break }
            if backgroundRequestRunning {
                try await clock.sleep(for: .milliseconds(250))
            } else if let nextBackgroundRequest, nextBackgroundRequest > clock.now {
                try await clock.sleep(until: nextBackgroundRequest)
            } else {
                break
            }
        }

        if background { backgroundRequestRunning = true }
        let task = Task { try await api.tracks(albumID: album.id) }
        inFlight[key] = task
        defer {
            inFlight[key] = nil
            if background {
                backgroundRequestRunning = false
                nextBackgroundRequest = clock.now.advanced(by: .seconds(2))
            }
        }
        let tracks = try await task.value
        if !tracks.isEmpty, album.trackCount == nil || album.trackCount == tracks.count {
            entries[key] = Entry(tracks: tracks, fetchedAt: clock.now)
            if entries.count > 120, let oldest = entries.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
        return tracks
    }
}
