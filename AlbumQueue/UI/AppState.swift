import Foundation
import Observation

@MainActor
@Observable
final class AppState {
    enum Tab: Hashable { case new, queue, library }

    let spotify: any SpotifyServing
    let musicBrainz: any MusicBrainzServing
    let queue: QueueCoordinator
    private let signingIn: any SpotifySigningIn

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

    init(spotify: any SpotifyServing, musicBrainz: any MusicBrainzServing,
         signingIn: any SpotifySigningIn, queue: QueueCoordinator) {
        self.spotify = spotify
        self.musicBrainz = musicBrainz
        self.signingIn = signingIn
        self.queue = queue
    }

    static func live() -> AppState {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-fixture") {
            let fixture = FixtureSpotify(connected: !arguments.contains("-fixture-signed-out"),
                                         hasPublicPlaylist: arguments.contains("-fixture-public-playlist"))
            return AppState(spotify: fixture, musicBrainz: FixtureMusicBrainz(), signingIn: fixture,
                            queue: QueueCoordinator(api: fixture, file: nil))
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
                        queue: QueueCoordinator(api: spotify, file: directory.appending(path: "queue.json")))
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
        guard !accountBusy, !queueBusy else { return }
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
        guard !accountBusy, !queueBusy else { return }
        accountBusy = true
        defer { accountBusy = false }
        do {
            try await signingIn.signOut()
            account = nil
            accountError = nil
            queueStatus = nil
        } catch {
            show(error)
        }
    }

    func refreshQueue(manual: Bool = false) async {
        guard let account, !queueBusy else { return }
        queueBusy = true
        defer { queueBusy = false }
        if manual { await spotify.allowManualRetry() }
        await syncQueue(account)
    }

    func add(_ album: Album) async {
        guard let account, !queueBusy else { return }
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
        guard let account, !queueBusy else { return }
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
        guard let account, !queueBusy else { return false }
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
        guard let account, !queueBusy else { return }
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
        }
        if case AppError.unavailable(let tracks) = error {
            unavailableTracks = tracks
        } else {
            notice = error.localizedDescription
        }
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
            }
        }
    }
}
