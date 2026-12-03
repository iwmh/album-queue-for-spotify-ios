import Foundation
import Observation

struct DiscoveryAddResult {
    var added: Set<String> = []
    var alreadyQueued: Set<String> = []
    var failures: [String] = []
    var stoppedEarly = false
}

@MainActor
@Observable
final class AppState {
    enum Tab: Hashable { case new, discovery, queue }

    let spotify: any SpotifyServing
    let musicBrainz: any MusicBrainzServing
    let queue: QueueCoordinator
    private let signingIn: any SpotifySigningIn
    private let player: any SpotifyPlaybackServing

    var tab: Tab = .new
    var account: SpotifyAccount?
    var queueStatus: QueueStatus?
    private(set) var discoveryStatus: QueueStatus?
    var accountBusy = false
    private(set) var checkedSavedSession = false
    var queueBusy = false
    var settings = false
    var notice: String?
    var unavailableTracks: [String] = []
    var accountError: String?
    private(set) var playback: SpotifyPlayback?
    private(set) var playbackStarting = false
    private(set) var playbackError: String?
    private(set) var playbackStatusUnavailable = false
    private(set) var playbackUnconfirmed = false
    private var requestedTracks: [PlaylistItem] = []
    private var playbackRevision = 0

    init(spotify: any SpotifyServing, musicBrainz: any MusicBrainzServing,
         signingIn: any SpotifySigningIn, queue: QueueCoordinator, player: any SpotifyPlaybackServing) {
        self.spotify = spotify
        self.musicBrainz = musicBrainz
        self.signingIn = signingIn
        self.queue = queue
        self.player = player
    }

    static func live() -> AppState {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-fixture") {
            let fixture = FixtureSpotify(connected: !arguments.contains("-fixture-signed-out"),
                                         hasPublicPlaylist: arguments.contains("-fixture-public-playlist"),
                                         hasDiscoveryPlaylist: arguments.contains("-fixture-discovery-playlist"))
            return AppState(spotify: fixture, musicBrainz: FixtureMusicBrainz(), signingIn: fixture,
                            queue: QueueCoordinator(api: fixture, file: nil), player: fixture)
        }
        #endif
        let configuration = AppConfiguration()
        let transport = URLSession(configuration: .ephemeral)
        let credentials = SpotifyCredentials(clientID: configuration.clientID, transport: transport,
                                             service: (Bundle.main.bundleIdentifier ?? "AlbumQueue") + ".spotify")
        let spotify = SpotifyClient(transport: transport, access: credentials)
        let musicBrainz = MusicBrainzClient(transport: transport, agent: configuration.musicBrainzAgent)
        let directory = URL.applicationSupportDirectory.appending(path: "AlbumQueue", directoryHint: .isDirectory)
        return AppState(spotify: spotify, musicBrainz: musicBrainz,
                        signingIn: SpotifyAuthorization(configuration: configuration, credentials: credentials),
                        queue: QueueCoordinator(api: spotify, file: directory.appending(path: "queue.json")),
                        player: spotify)
    }

    func restore() async {
        guard !accountBusy, account == nil else { return }
        accountBusy = true
        defer {
            accountBusy = false
            checkedSavedSession = true
        }
        do {
            account = try await spotify.account()
            accountError = nil
            await refreshQueue()
            if tab == .discovery { await refreshQueue(slot: .discovery) }
        } catch AppError.signInRequired {
            accountError = nil
        } catch where !Task.isCancelled {
            accountError = error.localizedDescription
        } catch {}
    }

    func signIn() async {
        guard !accountBusy, !queueBusy, !playbackStarting else { return }
        accountBusy = true
        defer { accountBusy = false }
        do {
            await spotify.allowManualRetry()
            if try await signingIn.signIn() {
                account = try await spotify.account()
                accountError = nil
                queueStatus = nil
                discoveryStatus = nil
                await refreshQueue()
                if tab == .discovery { await refreshQueue(slot: .discovery) }
            }
        } catch {
            show(error)
        }
    }

    func signOut() async {
        guard !accountBusy, !queueBusy, !playbackStarting else { return }
        accountBusy = true
        defer { accountBusy = false }
        do {
            try await signingIn.signOut()
            account = nil
            accountError = nil
            queueStatus = nil
            discoveryStatus = nil
            resetPlayback()
        } catch {
            show(error)
        }
    }

    func refreshQueue(manual: Bool = false, slot: PlaylistSlot = .queue) async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        if manual { await spotify.allowManualRetry() }
        await syncQueue(account, slot: slot)
    }

    func play(_ album: QueuedAlbum, manual: Bool = false) async {
        guard let account, !accountBusy, !queueBusy, !playbackStarting else { return }
        playbackStarting = true
        resetPlayback()
        defer { playbackStarting = false }
        if manual { await spotify.allowManualRetry() }
        do {
            let status = try await queue.refresh(account: account, resume: false)
            queueStatus = status
            guard let playlist = status.state, playlist.playlist.id == album.playlistID,
                  let current = playlist.groups.first(where: { $0.id == album.id }) else {
                throw AppError.queue("このアルバムの曲は現在のプレイリストにありません。")
            }
            let tracks = current.positions.map { playlist.items[$0] }
            let uris = try tracks.map { item in
                if let track = item.track, let reason = track.unavailable {
                    throw AppError.service("「\(track.name)」を再生できません。\(reason)")
                }
                guard let uri = item.alternateURI ?? item.uri, uri.isSpotifyTrackURI else {
                    throw AppError.service("Spotifyから再生に必要な曲情報を取得できませんでした。")
                }
                return uri
            }
            guard let first = tracks.first else { return }
            try Task.checkCancellation()
            try await player.play(trackURIs: uris)
            requestedTracks = tracks
            for delay in [0, 300, 600, 1_200] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                await readPlayback(accountID: account.id, revision: playbackRevision)
                guard account.id == self.account?.id, !playbackStatusUnavailable else { return }
                if let playback, playback.isPlaying,
                   playback.matches(uri: first.uri, alternateURI: first.alternateURI) { return }
            }
            playbackUnconfirmed = true
        } catch AppError.signInRequired {
            show(AppError.signInRequired)
        } catch where !Task.isCancelled {
            playbackError = error.localizedDescription
        } catch {}
    }

    func watchPlayback(accountID: String) async {
        while !Task.isCancelled && account?.id == accountID {
            if !playbackStarting && !accountBusy {
                await readPlayback(accountID: accountID, revision: playbackRevision)
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func add(_ album: Album) async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        do {
            let result = try await queue.add(album, account: account)
            notice = result == .added ? "「\(album.title)」を追加しました。" : "「\(album.title)」はすでに「次に聴く」に含まれています。"
        } catch {
            show(error)
        }
        await syncQueue(account, preservingNotice: true)
    }

    func addDiscoveredAlbums(_ albums: [Album]) async -> DiscoveryAddResult? {
        guard let account, let sourceID = discoveryStatus?.state?.playlist.id,
              !albums.isEmpty, !accountBusy, !queueBusy, !playbackStarting,
              queueStatus?.pending != true, discoveryStatus?.pending != true else { return nil }
        queueBusy = true
        defer { queueBusy = false }
        var outcome = DiscoveryAddResult()
        for (index, album) in albums.enumerated() {
            if Task.isCancelled { break }
            do {
                switch try await queue.add(album, account: account, discoverySourceID: sourceID) {
                case .added: outcome.added.insert(album.id)
                case .alreadyQueued: outcome.alreadyQueued.insert(album.id)
                }
            } catch AppError.unavailable(let tracks) {
                outcome.failures.append("「\(album.title)」\n\(tracks.first ?? "全曲を追加できませんでした。")")
            } catch AppError.signInRequired {
                show(AppError.signInRequired)
                break
            } catch where !Task.isCancelled {
                outcome.failures.append("「\(album.title)」\n\(error.localizedDescription)")
                outcome.stoppedEarly = index < albums.count - 1
                break
            } catch {
                break
            }
        }
        await syncQueue(account, preservingNotice: true)
        await syncQueue(account, slot: .discovery)
        return outcome
    }

    func remove(_ selection: QueueRemoval, slot: PlaylistSlot = .queue) async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        do {
            try await queue.remove(selection, account: account, slot: slot)
        } catch {
            show(error)
        }
        await syncQueue(account, preservingNotice: true, slot: slot)
    }

    func reconnect(_ id: String, slot: PlaylistSlot = .queue) async -> Bool {
        guard let account, !queueBusy, !playbackStarting else { return false }
        queueBusy = true
        defer { queueBusy = false }
        do {
            let state = try await queue.reconnect(to: id, account: account, slot: slot)
            setStatus(QueueStatus(state: state, operation: nil, recoveryMessage: nil), for: slot)
            return true
        } catch {
            show(error)
            return false
        }
    }

    func discardPending(slot: PlaylistSlot = .queue) async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        do {
            try await queue.discardPending(account: account, slot: slot)
            await syncQueue(account, slot: slot)
        } catch {
            show(error)
        }
    }

    func show(_ error: any Error) {
        if error is CancellationError || Task.isCancelled { return }
        if case AppError.signInRequired = error {
            account = nil
            queueStatus = nil
            discoveryStatus = nil
            accountError = error.localizedDescription
            resetPlayback()
        }
        if case AppError.unavailable(let tracks) = error {
            unavailableTracks = tracks
        } else {
            notice = error.localizedDescription
        }
    }

    private func resetPlayback() {
        playbackRevision += 1
        playback = nil
        playbackError = nil
        playbackStatusUnavailable = false
        playbackUnconfirmed = false
        requestedTracks = []
    }

    private func readPlayback(accountID: String, revision: Int) async {
        do {
            let result = try await player.playback()
            guard !Task.isCancelled, account?.id == accountID, playbackRevision == revision else { return }
            playback = result
            playbackStatusUnavailable = false
            if playbackUnconfirmed, let result, result.isPlaying,
               requestedTracks.contains(where: { result.matches(uri: $0.uri, alternateURI: $0.alternateURI) }) {
                playbackUnconfirmed = false
            }
        } catch where !Task.isCancelled && account?.id == accountID && playbackRevision == revision {
            if case AppError.signInRequired = error {
                show(error)
            } else {
                playback = nil
                playbackStatusUnavailable = true
            }
        } catch {}
    }

    private func setStatus(_ status: QueueStatus, for slot: PlaylistSlot) {
        switch slot {
        case .queue: queueStatus = status
        case .discovery: discoveryStatus = status
        }
    }

    private func syncQueue(_ account: SpotifyAccount, preservingNotice: Bool = false, slot: PlaylistSlot = .queue) async {
        guard self.account?.id == account.id else { return }
        do {
            let status = try await queue.refresh(account: account, resume: !preservingNotice, slot: slot)
            setStatus(status, for: slot)
        } catch {
            if !preservingNotice || (notice == nil && unavailableTracks.isEmpty) {
                show(error)
            } else if case AppError.signInRequired = error {
                self.account = nil
                queueStatus = nil
                discoveryStatus = nil
                accountError = error.localizedDescription
                resetPlayback()
            }
        }
    }
}
