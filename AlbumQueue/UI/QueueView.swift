import SwiftUI

struct QueueView: View {
    let state: AppState
    @State private var reconnect = false
    @State private var discard = false
    @State private var finished: QueuedAlbum?
    @State private var selectedAlbum: QueuedAlbum?

    var body: some View {
        List {
            if state.account == nil {
                SpotifySignInRow(state: state)
            } else {
                if let status = state.queueStatus {
                    if let message = status.recoveryMessage {
                        Section {
                            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            if status.pending {
                                Button(status.operation == .creation ? "作成の保留を解除" : "保留中の曲順更新を破棄",
                                       role: .destructive) { discard = true }
                                    .disabled(state.queueBusy || state.playbackStarting)
                            }
                        }
                    }

                    if let playlist = status.state {
                        playlistRows(playlist, pending: status.pending)
                    } else {
                        Section {
                            if status.recoveryMessage == nil {
                                Text("アルバムを初めて追加すると、Spotifyに専用の非公開プレイリストを作成します。")
                                    .foregroundStyle(.secondary)
                            }
                            Button("既存のプレイリストに再接続") { reconnect = true }
                                .disabled(state.queueBusy)
                        }
                    }
                }
                if state.queueBusy {
                    Section { ProgressView("プレイリストを確認中") }
                }
            }
        }
        .navigationTitle("次に聴く")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                RefreshButton { Task { await state.refreshQueue(manual: true) } }
                AccountButton(state: state)
                if let status = state.queueStatus, status.state != nil {
                    Menu {
                        Button("接続先のプレイリストを変更", systemImage: "link") { reconnect = true }
                            .disabled(state.queueBusy || state.accountBusy || state.playbackStarting || status.pending)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("プレイリストメニュー")
                    .accessibilityIdentifier("queueMenu")
                }
            }
        }
        .task(id: state.tab == .queue) {
            if state.tab == .queue { await state.refreshQueue() }
        }
        .refreshable { await state.refreshQueue(manual: true) }
        .sheet(isPresented: $reconnect) {
            NavigationStack { ReconnectView(state: state) }
        }
        .navigationDestination(item: $selectedAlbum) { item in
            if let playlist = state.queueStatus?.state, playlist.snapshot == item.snapshot,
               item.positions.lowerBound >= 0, item.positions.upperBound <= playlist.items.count {
                QueueAlbumView(state: state, album: item, playlist: playlist)
            } else {
                ContentUnavailableView("曲一覧を表示できません", systemImage: "music.note.list",
                                       description: Text("「次に聴く」を更新して、アルバムを選び直してください。"))
            }
        }
        .confirmationDialog("聴き終えたアルバムを外しますか？", isPresented: Binding(
            get: { finished != nil }, set: { if !$0 { finished = nil } }
        ), titleVisibility: .visible, presenting: finished) { item in
            Button("次に聴くから外す", role: .destructive) {
                finished = nil
                Task { await state.finish(item) }
            }
        } message: { item in
            Text("「\(item.album.title)」を専用プレイリストから外します。")
        }
        .confirmationDialog("保留を解除しますか？", isPresented: $discard, titleVisibility: .visible) {
            Button("保留を解除", role: .destructive) { Task { await state.discardPending() } }
        } message: {
            if state.queueStatus?.operation == .creation {
                Text("Spotifyの一覧で作成済みのリストが見つからないことを確認してから解除してください。")
            } else {
                Text("Spotifyに反映済みの変更はそのまま残ります。")
            }
        }
    }

    @ViewBuilder
    private func playlistRows(_ playlist: PlaylistState, pending: Bool) -> some View {
        let groups = playlist.groups
        let playingPosition = playlist.position(of: state.playback)
        Section {
            if groups.isEmpty {
                Text("次に聴くアルバムはありません。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("emptyQueue")
            }
            ForEach(groups) { item in
                VStack(alignment: .leading, spacing: 9) {
                    Button {
                        selectedAlbum = item
                        Task { await state.play(item) }
                    } label: {
                        HStack {
                            SpotifyAlbumRow(album: item.album, showsAttribution: false)
                            Spacer(minLength: 8)
                            Image(systemName: "play.circle.fill")
                                .font(.title2)
                                .foregroundStyle(Color.accentColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(state.queueBusy || state.accountBusy || state.playbackStarting)
                    .accessibilityLabel("\(item.album.title)を再生")
                    .accessibilityIdentifier("play-\(item.album.id)")
                    if let playingPosition, item.positions.contains(playingPosition), let playback = state.playback {
                        let track = playlist.items[playingPosition].track?.name ?? "曲名不明"
                        let status = playback.isPlaying ? "再生中" : "一時停止中"
                        Label("\(status) · \(track)", systemImage: playback.isPlaying ? "speaker.wave.2" : "pause")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                    Button("聴き終えた") { finished = item }
                        .buttonStyle(.borderless)
                        .disabled(state.queueBusy || state.accountBusy || state.playbackStarting || pending)
                        .accessibilityLabel("\(item.album.title)を聴き終えた")
                        .accessibilityIdentifier("finish-\(item.album.id)")
                }
                .padding(.vertical, 5)
            }
            if playlist.items.contains(where: { $0.album == nil }) {
                Text("アルバムとして表示できない項目はSpotifyで確認できます。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text(playlist.playlist.name)
        } footer: {
            Link(destination: URL(string: "https://open.spotify.com/")!) { SpotifyAttribution() }
        }
    }
}

private struct QueueAlbumView: View {
    let state: AppState
    let album: QueuedAlbum
    let playlist: PlaylistState

    var body: some View {
        let tracks = albumTracks
        let position = playingTrackIndex(in: tracks)
        let hasMultipleDiscs = tracks.contains { ($0?.disc ?? 1) > 1 }
        List {
            Section {
                SpotifyAlbumRow(album: album.album, showsAttribution: false)
                if state.playbackStarting {
                    ProgressView("再生を確認中")
                } else if let error = state.playbackError {
                    LoadFailure(message: error) { Task { await state.play(album, manual: true) } }
                } else if state.playbackUnconfirmed {
                    LoadFailure(message: "Spotifyで先頭曲の再生を確認できませんでした。再生先の端末を確認してください。") {
                        Task { await state.play(album, manual: true) }
                    }
                } else if state.playbackStatusUnavailable {
                    Text("Spotifyの再生状況を取得できません。")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(tracks.indices, id: \.self) { index in
                    let track = tracks[index]
                    let status = index == position ? state.playback.map { $0.isPlaying ? "再生中" : "一時停止中" } : nil
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(trackNumber(track, fallback: index + 1, multipleDiscs: hasMultipleDiscs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 32, alignment: .leading)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track?.name ?? "曲名不明")
                            if let status {
                                Text(status)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .accessibilityIdentifier("nowPlayingTrack")
                            }
                        }
                    }
                    .listRowBackground(status == nil ? nil : Color.accentColor.opacity(0.12))
                }
            } header: {
                Text("曲")
            } footer: {
                Link(destination: album.album.spotifyURL) { SpotifyAttribution() }
                    .accessibilityLabel("Spotifyでアルバムを開く")
            }
        }
        .navigationTitle("曲一覧")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var albumTracks: [Track?] {
        if let loaded = state.playbackAlbum, loaded.album.id == album.album.id {
            return loaded.tracks.map(Optional.some)
        }
        return playlist.items[album.positions].map(\.track)
    }

    private func playingTrackIndex(in tracks: [Track?]) -> Int? {
        guard let playback = state.playback else { return nil }
        let playlistPosition = playlist.position(of: playback)
        guard playback.isFromAlbum(album.album) || playlistPosition.map(album.positions.contains) == true else { return nil }
        let matches = tracks.indices.filter { index in
            let track = tracks[index]
            return playback.matches(uri: track?.uri, alternateURI: track?.alternateURI)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func trackNumber(_ track: Track?, fallback: Int, multipleDiscs: Bool) -> String {
        guard let track, track.number > 0 else { return String(fallback) }
        return multipleDiscs ? "\(track.disc)–\(track.number)" : String(track.number)
    }
}

private struct ReconnectView: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [Playlist]?
    @State private var error: String?
    @State private var selected: Playlist?

    var body: some View {
        List {
            if let error {
                LoadFailure(message: error) { Task { await load(manual: true) } }
            } else if let playlists {
                if playlists.isEmpty {
                    Text("ログイン中のSpotifyアカウントが所有するプレイリストが見つかりませんでした。")
                        .foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    Button(playlist.name) { selected = playlist }
                        .disabled(state.queueBusy)
                }
            } else {
                ProgressView("プレイリストを読み込み中")
            }
        }
        .navigationTitle("プレイリストに再接続")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
        .task { await load() }
        .refreshable { await load(manual: true) }
        .confirmationDialog("専用プレイリストとして接続しますか？", isPresented: Binding(
            get: { selected != nil }, set: { if !$0 { selected = nil } }
        ), titleVisibility: .visible, presenting: selected) { playlist in
            Button("接続") {
                selected = nil
                Task {
                    if await state.reconnect(playlist.id) {
                        dismiss()
                    } else if let notice = state.notice {
                        error = notice
                        state.notice = nil
                    }
                }
            }
        } message: { playlist in
            Text("「\(playlist.name)」を「次に聴く」に使います。")
        }
    }

    private func load(manual: Bool = false) async {
        guard let account = state.account else { return }
        if manual { await state.spotify.allowManualRetry() }
        do {
            playlists = try await state.queue.reconnectOptions(account: account)
            error = nil
        } catch where !Task.isCancelled {
            if case AppError.signInRequired = error {
                dismiss()
                state.show(error)
            } else {
                self.error = error.localizedDescription
            }
        } catch {}
    }
}
