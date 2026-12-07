import Foundation
import Testing
@testable import AlbumQueue

struct QueueTests {
    @Test func orderedAdditionRemovalAndReaddition() async throws {
        let api = QueueFixture()
        let file = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        var queue = QueueCoordinator(api: api, file: file)
        let account = QueueFixture.account
        let a = QueueFixture.a
        let b = QueueFixture.b

        #expect(try await queue.add(a, account: account) == .added)
        #expect(try await queue.add(b, account: account) == .added)
        #expect(try await queue.add(a, account: account) == .alreadyQueued)
        let status = try await queue.refresh(account: account)
        let before = try #require(status.state)
        let aURIs = QueueFixture.orderedTracks(for: a).compactMap(\.uri)
        let bURIs = QueueFixture.orderedTracks(for: b).compactMap(\.uri)
        #expect(before.items.compactMap(\.uri) == aURIs + bURIs)
        #expect(await api.appendCounts == [100, 3, 2])
        #expect(before.groups.map(\.album.id) == [a.id, b.id])

        await api.loseNextRemovalResponse()
        try await queue.remove(try #require(before.removal(.throughAlbum(a.id))), account: account)
        #expect(await api.removalCounts == [100, 3])
        let saved = await api.savedAlbums()
        #expect(saved == [a])
        #expect(api.favoriteURIs == [aURIs[0]])
        queue = QueueCoordinator(api: api, file: file)
        let after = try await queue.refresh(account: account)
        #expect(after.state?.items.compactMap(\.uri) == bURIs)
        #expect(try await queue.add(a, account: account) == .added)
    }

    @Test func resumesAfterTimeoutWithoutRepeatingSuccessfulBatch() async throws {
        let api = QueueFixture()
        await api.failAppend(number: 2, applying: false)
        let file = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = QueueCoordinator(api: api, file: file)
        await #expect(throws: AppError.self) { try await first.add(QueueFixture.a, account: QueueFixture.account) }
        #expect(await api.itemCount == 100)

        let relaunched = QueueCoordinator(api: api, file: file, uncertaintyDelay: 0)
        let recovered = try await relaunched.refresh(account: QueueFixture.account)
        #expect(!recovered.pending)
        #expect(await api.appendCounts == [100, 3, 3])
        #expect(recovered.state?.items.compactMap(\.uri) == QueueFixture.orderedTracks(for: QueueFixture.a).compactMap(\.uri))
    }

    @Test func reconcilesLostAppendAndCreateResponses() async throws {
        let api = QueueFixture()
        await api.loseNextCreateResponse(applies: true)
        await api.failAppend(number: 1, applying: true)
        let queue = QueueCoordinator(api: api, file: nil)
        #expect(try await queue.add(QueueFixture.a, account: QueueFixture.account) == .added)
        #expect(await api.creationCount == 1)
        #expect(await api.appendCounts == [100, 3])
    }

    @Test func usesSpotifyItemsAndWriteSnapshotWhenPlaylistMetadataLags() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let queue = QueueCoordinator(api: api, file: nil)
        let album = QueueFixture.b
        let other = QueueFixture.a
        await api.seedDiscovery([
            PlaylistItem(uri: "spotify:track:b1", alternateURI: nil, album: album),
            PlaylistItem(uri: "spotify:track:a1", alternateURI: nil, album: other)
        ])
        _ = try await queue.reconnect(to: "unrelated", account: account, slot: .discovery)
        await api.delayPlaylistMetadataAfterWrites()

        #expect(try await queue.add(album, account: account, discoverySourceID: "unrelated") == .added)
        let destination = try await queue.refresh(account: account)
        #expect(!destination.pending)
        #expect(destination.state?.snapshot == "1")
        #expect(destination.state?.items.compactMap(\.uri) == ["spotify:track:b1", "spotify:track:b2"])
        let source = try await queue.refresh(account: account, slot: .discovery)
        #expect(!source.pending)
        #expect(source.state?.snapshot == "2")
        #expect(source.state?.items.compactMap(\.uri) == ["spotify:track:a1"])
        #expect(try await queue.refresh(account: account, slot: .discovery).state?.items.count == 1)
        #expect(await api.appendCounts == [2])
        #expect(await api.removalCounts == [1])

        #expect(try await queue.add(other, account: account) == .added)
        let afterBatches = try await queue.refresh(account: account)
        #expect(afterBatches.state?.snapshot == "3")
        #expect(afterBatches.state?.items.count == 105)
        #expect(await api.appendCounts == [2, 100, 3])
    }

    @Test func keepsAcceptedUpdateQuietUntilSpotifyReturnsWrittenItems() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let queue = QueueCoordinator(api: api, file: nil)
        await api.delayPlaylistMetadataAfterWrites()
        await api.hideWrittenPlaylistItems()

        await #expect {
            try await queue.add(QueueFixture.b, account: account)
        } throws: {
            if case AppError.playlistSyncPending = $0 { return true }
            return false
        }
        let awaiting = try await queue.refresh(account: account, resume: false)
        #expect(awaiting.operation == .synchronizing)
        #expect(awaiting.recoveryMessage == nil)
        #expect(awaiting.state?.items.isEmpty == true)
        #expect(await api.appendCounts == [2])

        await api.revealWrittenPlaylistItems()
        let refreshed = try await queue.refresh(account: account)
        #expect(!refreshed.pending)
        #expect(refreshed.state?.items.compactMap(\.uri) == ["spotify:track:b1", "spotify:track:b2"])
        #expect(await api.appendCounts == [2])
    }

    @Test func ambiguousCreationDoesNotPostAgainOrChooseByName() async throws {
        let api = QueueFixture()
        await api.loseNextCreateResponse(applies: false)
        let queue = QueueCoordinator(api: api, file: nil)
        await #expect(throws: AppError.self) { try await queue.add(QueueFixture.a, account: QueueFixture.account) }
        let status = try await queue.refresh(account: QueueFixture.account)
        #expect(status.pending)
        #expect(status.state == nil)
        await #expect(throws: AppError.self) { try await queue.add(QueueFixture.a, account: QueueFixture.account) }
        #expect(await api.creationCount == 1)
        let options = try await queue.ownedPlaylists(account: QueueFixture.account)
        #expect(options.map(\.id) == ["unrelated", "public", "unknown", "shared"])
        let reconnected = try await queue.reconnect(to: "unrelated", account: QueueFixture.account)
        #expect(reconnected.playlist.id == "unrelated")
    }

    @Test func ownedPlaylistCanBeEditedRegardlessOfVisibility() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let file = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let queue = QueueCoordinator(api: api, file: file)
        let playlist = try await api.createPlaylist(marker: "fixture")
        await api.setDedicatedPublicFlag(true)
        await #expect {
            try await queue.reconnect(to: "foreign", account: account)
        } throws: {
            if case AppError.playlistIneligible = $0 { return true }
            return false
        }

        let connected = try await queue.reconnect(to: playlist.id, account: account)
        #expect(connected.playlist.id == playlist.id)
        #expect(connected.playlist.isPublic == true)
        #expect(await api.appendCounts.isEmpty)
        let relaunched = QueueCoordinator(api: api, file: file)
        #expect(try await relaunched.refresh(account: account).state?.playlist.id == playlist.id)
        #expect(try await relaunched.add(QueueFixture.b, account: account) == .added)

        let withAlbum = try await relaunched.refresh(account: account)
        try await relaunched.remove(try #require(withAlbum.state?.removal(.throughAlbum(QueueFixture.b.id))), account: account)
        #expect(await api.removalCounts == [2])

        await api.setDedicatedPublicFlag(false)
        #expect(try await relaunched.add(QueueFixture.b, account: account) == .added)
        await api.setDedicatedPublicFlag(nil)
        #expect(try await relaunched.refresh(account: account).state?.playlist.id == playlist.id)
    }

    @Test func unconfirmedCreationCanBeClearedAfterServerCheck() async throws {
        let api = QueueFixture()
        await api.loseNextCreateResponse(applies: false)
        let queue = QueueCoordinator(api: api, file: nil, uncertaintyDelay: 0)
        await #expect(throws: AppError.self) { try await queue.add(QueueFixture.b, account: QueueFixture.account) }
        #expect(try await queue.refresh(account: QueueFixture.account).operation == .creation)
        try await queue.discardPending(account: QueueFixture.account)
        #expect(try await queue.add(QueueFixture.b, account: QueueFixture.account) == .added)
        #expect(await api.creationCount == 2)
    }

    @Test func externalEditsStopPendingWrites() async throws {
        let api = QueueFixture()
        await api.failAppend(number: 2, applying: false)
        let queue = QueueCoordinator(api: api, file: nil, uncertaintyDelay: 0)
        await #expect(throws: AppError.self) { try await queue.add(QueueFixture.a, account: QueueFixture.account) }
        await api.addOutside(uri: "spotify:track:outside", album: QueueFixture.b)
        let refresh = try await queue.refresh(account: QueueFixture.account)
        #expect(refresh.pending)
        #expect(refresh.recoveryMessage?.contains("変わりました") == true)
        #expect(await api.appendCounts == [100, 3])
        try await queue.discardPending(account: QueueFixture.account)
        let fresh = try await queue.refresh(account: QueueFixture.account)
        #expect(!fresh.pending)
        #expect(fresh.state?.items.last?.uri == "spotify:track:outside")
    }

    @Test func refreshReusesPlaylistItemsUntilThatPlaylistChanges() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let queue = QueueCoordinator(api: api, file: nil)
        let playlist = try await api.createPlaylist(marker: "fixture")
        await api.addOutside(uri: "spotify:track:a1", album: QueueFixture.a)
        await api.seedDiscovery([PlaylistItem(uri: "spotify:track:b1", alternateURI: nil, album: QueueFixture.b)])
        _ = try await queue.reconnect(to: playlist.id, account: account)
        _ = try await queue.reconnect(to: "unrelated", account: account, slot: .discovery)

        await api.setDedicatedPublicFlag(true)
        let unchangedQueue = try await queue.refresh(account: account)
        #expect(unchangedQueue.state?.playlist.isPublic == true)
        #expect(unchangedQueue.state?.items.compactMap(\.uri) == ["spotify:track:a1"])
        let unchangedDiscovery = try await queue.refresh(account: account, slot: .discovery)
        #expect(unchangedDiscovery.state?.items.compactMap(\.uri) == ["spotify:track:b1"])
        #expect(await api.playlistItemReads == [playlist.id: 1, "unrelated": 1])

        await api.addOutside(uri: "spotify:track:a2", album: QueueFixture.a)
        let editedQueue = try await queue.refresh(account: account)
        #expect(editedQueue.state?.items.compactMap(\.uri) == ["spotify:track:a1", "spotify:track:a2"])
        _ = try await queue.refresh(account: account, slot: .discovery)
        #expect(await api.playlistItemReads == [playlist.id: 2, "unrelated": 1])
    }

    @Test func removingOneCopyOfTheSamePlaylistURIIsRefused() async throws {
        let api = QueueFixture()
        let queue = QueueCoordinator(api: api, file: nil)
        _ = try await queue.add(QueueFixture.b, account: QueueFixture.account)
        try await api.append(["spotify:track:a1", "spotify:track:b1"], to: "dedicated")
        let refreshed = try await queue.refresh(account: QueueFixture.account)
        #expect(refreshed.state?.groups.map(\.album.id) == ["b", "a"])
        let first = try #require(refreshed.state?.removal(.onlyTrack(0)))
        await #expect(throws: AppError.self) {
            try await queue.remove(first, account: QueueFixture.account)
        }
        #expect(await api.removalCounts.isEmpty)
    }

    @Test func groupsInterleavedTracksInAlbumOrderAndRemovesOnlyTheChosenTrack() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let playlist = try await api.createPlaylist(marker: "fixture")
        try await api.append(["spotify:track:b2", "spotify:track:a1", "spotify:track:b1"], to: playlist.id)
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.deletingLastPathComponent()) }
        let queue = QueueCoordinator(api: api, file: journal)
        let initial = try await queue.reconnect(to: playlist.id, account: account)
        let album = try #require(initial.groups.first)
        #expect(initial.groups.map(\.id) == ["b", "a"])
        #expect(album.positions == [2, 0])

        try await queue.remove(try #require(initial.removal(.onlyTrack(2))), account: account)
        let relaunched = QueueCoordinator(api: api, file: journal)
        let latest = try await relaunched.refresh(account: account)
        #expect(latest.state?.items.compactMap(\.uri) == ["spotify:track:b2", "spotify:track:a1"])
        #expect(latest.state?.groups.first?.positions == [0])
        #expect(await api.removalCounts == [1])
        #expect(try await relaunched.add(QueueFixture.b, account: account) == .alreadyQueued)
    }

    @Test func removalThroughTrackOrAlbumUsesDisplayedOrderAndRejectsStaleSelections() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let playlist = try await api.createPlaylist(marker: "fixture")
        try await api.append(["spotify:track:b2", "spotify:track:a1", "spotify:track:b1",
                              "spotify:track:a2", "spotify:track:deluxe1"], to: playlist.id)
        let queue = QueueCoordinator(api: api, file: nil)
        let initial = try await queue.reconnect(to: playlist.id, account: account)
        let throughTrack = try #require(initial.removal(.throughTrack(1)))
        let throughAlbum = try #require(initial.removal(.throughAlbum(QueueFixture.a.id)))
        #expect(throughTrack.positions == [2, 0, 1])
        #expect(throughAlbum.positions == [2, 0, 1, 3])
        let visibleOnly = try #require(initial.removal(.throughAlbum(QueueFixture.a.id), albumIDs: [QueueFixture.a.id]))
        #expect(visibleOnly.positions == [1, 3])

        try await queue.remove(throughTrack, account: account)
        let refreshed = try await queue.refresh(account: account)
        let remaining = try #require(refreshed.state)
        #expect(remaining.items.compactMap(\.uri) == ["spotify:track:a2", "spotify:track:deluxe1"])
        await #expect(throws: AppError.self) { try await queue.remove(throughAlbum, account: account) }

        try await queue.remove(try #require(remaining.removal(.throughAlbum(QueueFixture.a.id))), account: account)
        let finished = try await queue.refresh(account: account)
        #expect(finished.state?.items.compactMap(\.uri) == ["spotify:track:deluxe1"])
        #expect(await api.removalCounts == [3, 1])
    }

    @Test func discoverySourcePersistsIndependentlyAndClearingItLeavesThePlaybackQueueIntact() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let journal = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: journal.deletingLastPathComponent()) }
        let original = QueueCoordinator(api: api, file: journal)
        #expect(try await original.add(QueueFixture.b, account: account) == .added)
        let seeded = [QueueFixture.a, QueueFixture.b].map { album in
            PlaylistItem(uri: "spotify:track:\(album.id)1", alternateURI: nil, album: album)
        }
        await api.seedDiscovery(seeded)
        _ = try await original.reconnect(to: "unrelated", account: account, slot: .discovery)

        let relaunched = QueueCoordinator(api: api, file: journal)
        let source = try #require(try await relaunched.refresh(account: account, slot: .discovery).state)
        #expect(source.playlist.id == "unrelated")
        let otherAccount = SpotifyAccount(id: "isolated", userID: "anotherUser", name: "Other")
        #expect(try await relaunched.refresh(account: otherAccount, slot: .discovery).state == nil)
        #expect(!(try await relaunched.ownedPlaylists(account: account, slot: .discovery)).contains { $0.id == "dedicated" })
        await #expect(throws: AppError.self) { try await relaunched.reconnect(to: "unrelated", account: account) }
        await #expect(throws: AppError.self) { try await relaunched.reconnect(to: "dedicated", account: account, slot: .discovery) }

        let range = try #require(source.removal(.throughAlbum(QueueFixture.a.id)))
        await api.loseNextRemovalResponse()
        try await relaunched.remove(range, account: account, slot: .discovery)
        #expect(try await relaunched.refresh(account: account, slot: .discovery).state?.items.compactMap(\.uri) == ["spotify:track:b1"])
        #expect(try await relaunched.refresh(account: account).state?.items.compactMap(\.uri) == ["spotify:track:b1", "spotify:track:b2"])
        #expect(await api.removalCounts == [1])

        _ = try await relaunched.reconnect(to: "public", account: account, slot: .discovery)
        #expect(try await relaunched.refresh(account: account, slot: .discovery).state?.playlist.id == "public")
        #expect(try await relaunched.refresh(account: account).state?.playlist.id == "dedicated")
    }

    @Test func unavailableTracksDoNotCreateOrAppend() async throws {
        let api = QueueFixture()
        await api.restrictNextAlbum()
        let queue = QueueCoordinator(api: api, file: nil)
        do {
            _ = try await queue.add(QueueFixture.a, account: QueueFixture.account)
            Issue.record("The incomplete album was accepted")
        } catch AppError.unavailable(let tracks) {
            #expect(tracks.contains { $0.contains("配信地域") && $0.contains("曲") })
        }
        #expect(await api.creationCount == 0)
        #expect(await api.appendCounts.isEmpty)
    }

    @Test func discoveryShowsWholeAlbumDurationAndReusesTrackListOnAdd() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let queue = QueueCoordinator(api: api, file: nil)
        let album = QueueFixture.b
        let tracks = QueueFixture.orderedTracks(for: album)
        #expect(AlbumTrackDetails.fromPlaylistTracks([tracks[0], tracks[0]], expectedCount: 2) == nil)
        let sourceDetails = AlbumTrackDetails.fromPlaylistTracks([tracks[0], tracks[0], tracks[1]], expectedCount: 2)
        #expect(sourceDetails?.count == 2)
        #expect(sourceDetails?.durationMilliseconds == 243_000)

        let fetchedDetails = try await queue.discoveryTrackDetails(for: album, accountID: account.id)
        #expect(fetchedDetails?.count == 2)
        #expect(fetchedDetails?.durationMilliseconds == sourceDetails?.durationMilliseconds)
        _ = try await queue.reconnect(to: "unrelated", account: account, slot: .discovery)
        #expect(try await queue.add(album, account: account, discoverySourceID: "unrelated") == .added)
        #expect(await api.albumTrackReads == [album.id: 1])
    }

    @Test func discoveryCleanupOnlyRemovesTracksFromNewlyQueuedAlbums() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let queue = QueueCoordinator(api: api, file: nil)
        let a = QueueFixture.a
        let b = QueueFixture.b
        let deluxe = QueueFixture.editions[2]
        let a1 = PlaylistItem(uri: "spotify:track:a1", alternateURI: nil, album: a)
        let a3 = PlaylistItem(uri: "spotify:track:a3", alternateURI: nil, album: a)
        let b1 = PlaylistItem(uri: "spotify:track:b1", alternateURI: nil, album: b)
        let deluxe1 = PlaylistItem(uri: "spotify:track:deluxe1", alternateURI: nil, album: deluxe)
        await api.seedDiscovery([b1, a1, deluxe1, a3, a1])
        _ = try await queue.reconnect(to: "unrelated", account: account, slot: .discovery)
        #expect(try await queue.add(b, account: account) == .added)
        #expect(try await queue.add(b, account: account, discoverySourceID: "unrelated") == .alreadyQueued)
        #expect(try await queue.add(a, account: account, discoverySourceID: "unrelated") == .added)
        await api.restrictNextAlbum()
        await #expect(throws: AppError.self) {
            try await queue.add(deluxe, account: account, discoverySourceID: "unrelated")
        }

        let source = try await queue.refresh(account: account, slot: .discovery)
        #expect(!source.pending)
        #expect(source.state?.items.compactMap(\.uri) == ["spotify:track:b1", "spotify:track:deluxe1"])
        #expect(await api.removalCounts == [2])
        let destination = try await queue.refresh(account: account)
        #expect(destination.state?.items.compactMap(\.uri) ==
            (QueueFixture.orderedTracks(for: b) + QueueFixture.orderedTracks(for: a)).compactMap(\.uri))
        #expect(await api.playlistItemReads == ["dedicated": 4, "unrelated": 2])
    }

    @Test func discoveryCleanupRecoversAfterUnconfirmedAppendAndRemoval() async throws {
        let api = QueueFixture()
        let account = QueueFixture.account
        let file = temporaryJournal()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let first = QueueCoordinator(api: api, file: file)
        let a = QueueFixture.a
        await api.seedDiscovery([
            PlaylistItem(uri: "spotify:track:a1", alternateURI: nil, album: a),
            PlaylistItem(uri: "spotify:track:b1", alternateURI: nil, album: QueueFixture.b)
        ])
        _ = try await first.reconnect(to: "unrelated", account: account, slot: .discovery)
        await api.failAppend(number: 2, applying: false)
        await #expect(throws: AppError.self) {
            try await first.add(a, account: account, discoverySourceID: "unrelated")
        }
        let untouched = try await first.refresh(account: account, slot: .discovery)
        #expect(untouched.state?.items.compactMap(\.uri) == ["spotify:track:a1", "spotify:track:b1"])
        #expect(await api.removalCounts.isEmpty)

        let second = QueueCoordinator(api: api, file: file, uncertaintyDelay: 0)
        #expect(try await second.refresh(account: account).state?.items.count == 103)
        await api.loseNextRemovalResponse(applies: false)
        let pending = try await second.refresh(account: account, slot: .discovery)
        #expect(pending.pending)
        #expect(pending.state?.items.count == 2)

        let third = QueueCoordinator(api: api, file: file, uncertaintyDelay: 0)
        let recovered = try await third.refresh(account: account, slot: .discovery)
        #expect(!recovered.pending)
        #expect(recovered.state?.items.compactMap(\.uri) == ["spotify:track:b1"])
        #expect(await api.removalCounts == [1, 1])
        #expect(await api.appendCounts == [100, 3, 3])
    }

    private func temporaryJournal() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "queue.json")
    }
}

actor QueueFixture: SpotifyServing {
    static let account = SpotifyAccount(id: "stable", userID: "owner", name: "Owner")
    static let a = Album(id: "a", title: "青", artist: "アーティスト", date: "2026-11-28",
                         artwork: nil, trackCount: 103, restriction: nil)
    static let b = Album(id: "b", title: "白", artist: "アーティスト", date: "2026-11-29",
                         artwork: nil, trackCount: 2, restriction: nil)
    static let editions = [a, b, Album(id: "deluxe", title: "青 (Deluxe Edition)", artist: "アーティスト",
                                       date: "2026-11-30", artwork: nil, trackCount: 110, restriction: nil)]
    static func orderedTracks(for album: Album) -> [Track] {
        (1...(album.trackCount ?? 1)).map { number in
            Track(uri: "spotify:track:\(album.id)\(number)", name: "曲\(number)",
                  disc: number > 51 ? 2 : 1, number: number > 51 ? number - 51 : number, unavailable: nil,
                  durationMilliseconds: 120_000 + number * 1_000)
        }
    }

    private var marker: String?
    private var dedicatedPublicFlag: Bool? = false
    private var version = 0
    private var items: [PlaylistItem] = []
    private var discoveryItems: [PlaylistItem] = []
    private var discoveryVersion = 0
    private var appendFailure: (Int, Bool)?
    private var createFailure: Bool?
    private var removeFailure: Bool?
    private var restricted = false
    private var delayPlaylistMetadata = false
    private var staleSnapshots: [String: String] = [:]
    private var hideWrittenItems = false
    private var previousQueueItems: [PlaylistItem]?
    private(set) var appendCounts: [Int] = []
    private(set) var removalCounts: [Int] = []
    private(set) var creationCount = 0
    private(set) var playlistItemReads: [String: Int] = [:]
    private(set) var albumTrackReads: [String: Int] = [:]
    let favoriteURIs = ["spotify:track:a1"]
    var itemCount: Int { items.count }

    func failAppend(number: Int, applying: Bool) { appendFailure = (number, applying) }
    func loseNextCreateResponse(applies: Bool) { createFailure = applies }
    func loseNextRemovalResponse(applies: Bool = true) { removeFailure = applies }
    func restrictNextAlbum() { restricted = true }
    func delayPlaylistMetadataAfterWrites() { delayPlaylistMetadata = true }
    func hideWrittenPlaylistItems() { hideWrittenItems = true }
    func revealWrittenPlaylistItems() {
        hideWrittenItems = false
        previousQueueItems = nil
    }
    func setDedicatedPublicFlag(_ isPublic: Bool?) { dedicatedPublicFlag = isPublic }
    func seedDiscovery(_ items: [PlaylistItem]) {
        discoveryItems = items
        discoveryVersion += 1
    }
    func addOutside(uri: String, album: Album) {
        items.append(PlaylistItem(uri: uri, alternateURI: nil, album: album))
        version += 1
    }

    func account() -> SpotifyAccount { Self.account }
    func search(_ query: String, offset: Int, genre: String) -> CatalogPage<Album> {
        CatalogPage(items: offset == 0 ? Self.editions : [], nextOffset: nil)
    }
    func savedAlbums() -> [Album] { [Self.a] }

    func album(id: String) throws -> Album {
        guard let album = Self.editions.first(where: { $0.id == id }) else { throw AppError.notFound }
        return album
    }

    func tracks(albumID: String) throws -> [Track] {
        albumTrackReads[albumID, default: 0] += 1
        let result = Array(Self.orderedTracks(for: try album(id: albumID)).reversed())
        guard restricted, let first = result.first else { return result }
        return [Track(uri: first.uri, name: first.name, disc: first.disc, number: first.number,
                      unavailable: "配信地域")] + Array(result.dropFirst())
    }

    func playlists() -> [Playlist] {
        (marker == nil ? [] : [playlistObject("dedicated", marker: marker, isPublic: dedicatedPublicFlag)]) + [
            playlistObject("unrelated"), playlistObject("public", isPublic: true), playlistObject("unknown", isPublic: nil),
            playlistObject("foreign", ownerID: "anotherUser"), playlistObject("shared", collaborative: true)
        ]
    }

    func playlist(id: String) throws -> Playlist {
        guard let value = playlists().first(where: { $0.id == id }) else { throw AppError.notFound }
        return value
    }

    func playlistItems(id: String) throws -> [PlaylistItem] {
        _ = try playlist(id: id)
        playlistItemReads[id, default: 0] += 1
        if id == "unrelated" { return discoveryItems }
        return id == "dedicated" ? previousQueueItems ?? items : []
    }

    func createPlaylist(marker: String) throws -> Playlist {
        creationCount += 1
        if let failure = createFailure {
            createFailure = nil
            if failure { self.marker = marker }
            throw URLError(.timedOut)
        }
        self.marker = marker
        return playlistObject("dedicated", marker: marker)
    }

    @discardableResult
    func append(_ uris: [String], to id: String) throws -> String {
        guard id == "dedicated" else { throw AppError.forbidden }
        appendCounts.append(uris.count)
        let failure = appendFailure?.0 == appendCounts.count ? appendFailure : nil
        if failure?.1 == false { throw URLError(.timedOut) }
        if hideWrittenItems { previousQueueItems = items }
        items += uris.map { uri in
            let album = Self.editions.first { uri.hasPrefix("spotify:track:\($0.id)") }
            let track = album.flatMap { Self.orderedTracks(for: $0).first { $0.uri == uri } }
            return PlaylistItem(uri: uri, alternateURI: nil, album: album, track: track)
        }
        if delayPlaylistMetadata, staleSnapshots[id] == nil { staleSnapshots[id] = String(version) }
        version += 1
        if failure != nil { throw URLError(.timedOut) }
        return String(version)
    }

    func remove(_ uris: [String], from id: String, snapshot: String) throws -> String {
        let currentVersion = id == "unrelated" ? discoveryVersion : version
        guard (id == "dedicated" || id == "unrelated"), String(currentVersion) == snapshot else { throw AppError.forbidden }
        removalCounts.append(uris.count)
        let failure = removeFailure
        removeFailure = nil
        if failure == false { throw URLError(.timedOut) }
        if delayPlaylistMetadata { staleSnapshots[id] = snapshot }
        if id == "unrelated" {
            discoveryItems.removeAll { $0.uri.map(uris.contains) == true }
            discoveryVersion += 1
        } else {
            items.removeAll { $0.uri.map(uris.contains) == true }
            version += 1
        }
        if failure == true { throw URLError(.timedOut) }
        return String(currentVersion + 1)
    }
    func allowManualRetry() {}

    private func playlistObject(_ id: String, marker: String? = nil, isPublic: Bool? = false,
                                ownerID: String = account.userID, collaborative: Bool = false) -> Playlist {
        Playlist(id: id, name: "次に聴く", description: marker, ownerID: ownerID,
                 isPublic: isPublic, collaborative: collaborative,
                 snapshot: staleSnapshots[id] ?? String(id == "unrelated" ? discoveryVersion : version))
    }
}
