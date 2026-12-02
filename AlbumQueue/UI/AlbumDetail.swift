import SwiftUI

struct SpotifyAlbumDetail: View {
    let album: Album
    let state: AppState
    @State private var tracks: [Track]?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        List {
            Section {
                Link(destination: album.spotifyURL) {
                    SpotifyAlbumRow(album: album, showsCount: true)
                }
                .accessibilityHint("Spotifyのアルバムを開きます")
            }
            Section {
                Link(destination: album.spotifyURL) {
                    Label("Spotifyでアルバムを開く", systemImage: "arrow.up.right")
                }
                if state.account == nil {
                    SpotifySignInRow(state: state)
                } else {
                    Button {
                        Task { await state.add(album) }
                    } label: {
                        Label("「次に聴く」に追加", systemImage: "plus")
                    }
                    .accessibilityIdentifier("addAlbum")
                    .disabled(state.queueBusy || state.accountBusy || state.playbackStarting || state.queueStatus?.pending == true)
                    if state.queueStatus?.pending == true {
                        Text("保留中の更新は「次に聴く」で確認できます。").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let restriction = album.restriction {
                    Text(restriction).foregroundStyle(.secondary)
                }
            }
            Section("収録曲 · Spotify") {
                if let error {
                    LoadFailure(message: error) { Task { await load(manual: true) } }
                } else if let tracks {
                    TrackRows(tracks: tracks)
                } else {
                    ProgressView("曲を読み込み中")
                }
            }
        }
        .navigationTitle("アルバム")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: state.account?.id) { await load() }
        .refreshable { await load(manual: true) }
    }

    private func load(manual: Bool = false) async {
        guard state.account != nil else {
            tracks = nil
            error = "収録曲の取得にはSpotifyへのログインが必要です。"
            return
        }
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if manual { await state.spotify.allowManualRetry() }
        do {
            let result = try await state.spotify.tracks(albumID: album.id)
            guard !Task.isCancelled else { return }
            tracks = result
            error = nil
        } catch where !Task.isCancelled {
            if case AppError.signInRequired = error { state.show(error) }
            self.error = error.localizedDescription
        } catch {}
    }
}

struct MusicBrainzDetail: View {
    enum Action: String {
        case open, add
        var title: String { self == .open ? "Spotifyで開く" : "「次に聴く」に追加" }
    }

    let group: ReleaseGroup
    let state: AppState
    @Environment(\.openURL) private var openURL
    @State private var release: ReleaseTracks?
    @State private var releaseLoaded = false
    @State private var releaseError: String?
    @State private var loadingTracks = false
    @State private var matching = false
    @State private var matchMessage: String?
    @State private var candidates: [Album] = []
    @State private var action: Action?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.title).font(.title2.bold())
                    Text(group.artist).font(.headline).foregroundStyle(.secondary)
                    Text("初出 \(group.date ?? "不明")").font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 5)
                Link("出典のMusicBrainzで開く", destination: group.sourceURL)
            }
            Section("Spotify") {
                if state.account == nil {
                    SpotifySignInRow(state: state)
                } else {
                    Button { Task { await match(.open) } } label: {
                        Label(Action.open.title, systemImage: "arrow.up.right")
                    }
                    .disabled(matching || state.accountBusy)
                    Button { Task { await match(.add) } } label: {
                        Label(Action.add.title, systemImage: "plus")
                    }
                    .disabled(matching || state.queueBusy || state.accountBusy || state.playbackStarting || state.queueStatus?.pending == true)
                }
                if matching { ProgressView("Spotifyで照合中") }
                if let matchMessage { Text(matchMessage).foregroundStyle(.secondary) }
            }
            Section("収録曲 · MusicBrainz") {
                if let releaseError {
                    LoadFailure(message: releaseError) { Task { await loadTracks(manual: true) } }
                } else if let release {
                    Text(release.edition).font(.footnote).foregroundStyle(.secondary)
                    TrackRows(tracks: release.tracks)
                } else if releaseLoaded {
                    Text("収録曲の情報が見つかりませんでした。").foregroundStyle(.secondary)
                } else {
                    ProgressView("曲を読み込み中")
                }
            }
        }
        .navigationTitle("アルバム")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadTracks() }
        .refreshable { await loadTracks(manual: true) }
        .sheet(isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } })) {
            NavigationStack {
                List(candidates) { album in
                    NavigationLink {
                        SpotifyCandidateDetail(album: album, actionTitle: action?.title ?? Action.open.title) {
                            if let action {
                                self.action = nil
                                Task { await run(action, album: album) }
                            }
                        }
                    } label: {
                        SpotifyAlbumRow(album: album, showsCount: true)
                    }
                }
                .navigationTitle("Spotifyの版を選択")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("キャンセル") { action = nil }
                    }
                }
            }
        }
    }

    private func loadTracks(manual: Bool = false) async {
        guard !loadingTracks else { return }
        loadingTracks = true
        defer { loadingTracks = false }
        if manual { await state.musicBrainz.allowManualRetry() }
        do {
            let loaded = try await state.musicBrainz.tracks(groupID: group.id)
            guard !Task.isCancelled else { return }
            release = loaded
            releaseLoaded = true
            releaseError = nil
        } catch where !Task.isCancelled {
            releaseError = error.localizedDescription
        } catch {}
    }

    private func match(_ action: Action) async {
        guard !matching, let accountID = state.account?.id else { return }
        matching = true
        matchMessage = nil
        defer { matching = false }
        await state.spotify.allowManualRetry()
        await state.musicBrainz.allowManualRetry()
        do {
            let matcher = ReleaseMatcher(spotify: state.spotify, musicBrainz: state.musicBrainz)
            let results = try await matcher.matches(for: group)
            guard state.account?.id == accountID, !Task.isCancelled else { return }
            if results.isEmpty {
                matchMessage = "Spotifyで未確認"
            } else if results.count == 1, let album = results.first {
                await run(action, album: album)
            } else {
                candidates = results
                self.action = action
            }
        } catch where !Task.isCancelled {
            if case AppError.signInRequired = error { state.show(error) }
            else { matchMessage = error.localizedDescription }
        } catch {}
    }

    private func run(_ action: Action, album: Album) async {
        switch action {
        case .open: openURL(album.spotifyURL)
        case .add: await state.add(album)
        }
    }
}

private struct SpotifyCandidateDetail: View {
    let album: Album
    let actionTitle: String
    let choose: () -> Void

    var body: some View {
        List {
            Link(destination: album.spotifyURL) { SpotifyAlbumRow(album: album, showsCount: true) }
            Button(actionTitle, action: choose)
        }
        .navigationTitle("Spotifyの版")
    }
}

private struct TrackRows: View {
    let tracks: [Track]

    var body: some View {
        if tracks.isEmpty {
            Text("収録曲の情報が見つかりませんでした。").foregroundStyle(.secondary)
        } else {
            ForEach(Array(tracks.enumerated()), id: \.offset) { _, track in
                if let url = track.spotifyURL {
                    Link(destination: url) { trackRow(track) }
                        .accessibilityHint("Spotifyの曲を開きます")
                } else {
                    trackRow(track)
                }
            }
        }
    }

    private func trackRow(_ track: Track) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 4) {
                Text(track.name).foregroundStyle(.primary)
                if let unavailable = track.unavailable {
                    Text(unavailable).font(.caption).foregroundStyle(.secondary)
                }
            }
        } label: {
            Text("Disc \(track.disc)・\(track.number)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityLabel("ディスク\(track.disc)、\(track.number)曲目")
        }
        .accessibilityElement(children: .combine)
    }
}
