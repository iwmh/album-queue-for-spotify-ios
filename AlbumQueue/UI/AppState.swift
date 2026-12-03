import Foundation
import Observation

@MainActor
@Observable
final class AppState {
    enum Tab: Hashable { case new, queue }

    let spotify: any SpotifyServing
    let musicBrainz: any MusicBrainzServing
    let queue: QueueCoordinator
    private let signingIn: any SpotifySigningIn
    private let player: any SpotifyPlaybackServing

    var tab: Tab = .new
    var account: SpotifyAccount?
    var queueStatus: QueueStatus?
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
    private(set) var playbackAlbum: (album: Album, tracks: [Track])?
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
                                         hasPublicPlaylist: arguments.contains("-fixture-public-playlist"))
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
                await refreshQueue()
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
            resetPlayback()
        } catch {
            show(error)
        }
    }

    func refreshQueue(manual: Bool = false) async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        if manual { await spotify.allowManualRetry() }
        await syncQueue(account)
    }

    func play(_ album: QueuedAlbum, manual: Bool = false) async {
        guard let account, !accountBusy, !queueBusy, !playbackStarting else { return }
        guard queueStatus?.state?.groups.contains(album) == true else {
            playbackError = "プレイリストの内容が変わりました。「次に聴く」を更新してからお試しください。"
            return
        }

        playbackStarting = true
        resetPlayback()
        defer { playbackStarting = false }
        if manual { await spotify.allowManualRetry() }
        do {
            let tracks = try await spotify.tracks(albumID: album.album.id)
            playbackAlbum = (album.album, tracks)
            guard let first = tracks.first, first.spotifyURL != nil else {
                throw AppError.service("Spotifyからアルバムの先頭曲を取得できませんでした。")
            }
            if let reason = first.unavailable {
                throw AppError.service("先頭曲「\(first.name)」を再生できません。\(reason)")
            }
            try Task.checkCancellation()
            try await player.play(album: album.album)
            for delay in [0, 300, 600, 1_200] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                await readPlayback(accountID: account.id, revision: playbackRevision)
                guard account.id == self.account?.id, !playbackStatusUnavailable else { return }
                if let playback, playback.isPlaying, playback.isFromAlbum(album.album),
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

    func finish(_ item: QueuedAlbum) async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        do {
            try await queue.finish(item, account: account)
        } catch {
            show(error)
        }
        await syncQueue(account, preservingNotice: true)
    }

    func reconnect(_ id: String) async -> Bool {
        guard let account, !queueBusy, !playbackStarting else { return false }
        queueBusy = true
        defer { queueBusy = false }
        do {
            let state = try await queue.reconnect(to: id, account: account)
            queueStatus = QueueStatus(state: state, operation: nil, recoveryMessage: nil)
            return true
        } catch {
            show(error)
            return false
        }
    }

    func discardPending() async {
        guard let account, !queueBusy, !playbackStarting else { return }
        queueBusy = true
        defer { queueBusy = false }
        do {
            try await queue.discardPending(account: account)
            await syncQueue(account)
        } catch {
            show(error)
        }
    }

    func show(_ error: any Error) {
        if error is CancellationError || Task.isCancelled { return }
        if case AppError.signInRequired = error {
            account = nil
            queueStatus = nil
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
        playbackAlbum = nil
    }

    private func readPlayback(accountID: String, revision: Int) async {
        do {
            let result = try await player.playback()
            guard !Task.isCancelled, account?.id == accountID, playbackRevision == revision else { return }
            playback = result
            playbackStatusUnavailable = false
            if playbackUnconfirmed, let result, result.isPlaying, let playbackAlbum,
               result.isFromAlbum(playbackAlbum.album) { playbackUnconfirmed = false }
        } catch where !Task.isCancelled && account?.id == accountID && playbackRevision == revision {
            if case AppError.signInRequired = error {
                show(error)
            } else {
                playback = nil
                playbackStatusUnavailable = true
            }
        } catch {}
    }

    private func syncQueue(_ account: SpotifyAccount, preservingNotice: Bool = false) async {
        guard self.account?.id == account.id else { return }
        do {
            queueStatus = try await queue.refresh(account: account, resume: !preservingNotice)
        } catch {
            if !preservingNotice || (notice == nil && unavailableTracks.isEmpty) {
                show(error)
            } else if case AppError.signInRequired = error {
                self.account = nil
                queueStatus = nil
                accountError = error.localizedDescription
                resetPlayback()
            }
        }
    }
}
