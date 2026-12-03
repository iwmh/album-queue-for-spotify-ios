import SwiftUI

struct QueueView: View {
    let state: AppState
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var reconnect = false
    @State private var discard = false
    @State private var removal: Removal?
    @State private var playbackAlbumID: String?

    private struct Removal {
        let selection: QueueRemoval
        let message: String
    }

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
        .environment(\.defaultMinListRowHeight, 34)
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
        .confirmationDialog("「次に聴く」から外しますか？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { item in
            Button("\(item.selection.positions.count)曲を外す", role: .destructive) {
                removal = nil
                Task { await state.remove(item.selection) }
            }
        } message: { item in
            Text(item.message)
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
        let canPlay = !state.queueBusy && !state.accountBusy && !state.playbackStarting
        let canRemove = canPlay && !pending
        Section {
            if groups.isEmpty {
                Text("次に聴くアルバムはありません。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("emptyQueue")
            }
            ForEach(groups) { item in
                albumRow(item, playlist: playlist, canPlay: canPlay, canRemove: canRemove)
                let multipleDiscs = item.positions.contains { (playlist.items[$0].track?.disc ?? 1) > 1 }
                ForEach(item.positions, id: \.self) { position in
                    trackRow(playlist.items[position], position: position, playlist: playlist,
                             status: playingPosition == position ? playbackLabel : nil,
                             multipleDiscs: multipleDiscs, canRemove: canRemove)
                }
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

    private var playbackLabel: String? {
        state.playback.map { $0.isPlaying ? "再生中" : "一時停止中" }
    }

    private func albumRow(_ album: QueuedAlbum, playlist: PlaylistState,
                          canPlay: Bool, canRemove: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Button {
                    playbackAlbumID = album.id
                    Task { await state.play(album) }
                } label: {
                    HStack(spacing: 10) {
                        AlbumArtwork(url: album.album.artwork, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.album.title).font(.headline)
                            Text("\(album.album.artist) · 残り\(album.positions.count)曲")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        Spacer(minLength: 6)
                        Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(Color.accentColor)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canPlay)
                .accessibilityLabel("\(album.album.title)の残りの曲を再生")
                .accessibilityIdentifier("play-\(album.id)")

                Menu {
                    Button("このアルバムまで外す", systemImage: "minus.circle", role: .destructive) {
                        selectRemoval(.throughAlbum(album.id), from: playlist,
                                      message: "一覧の先頭から「\(album.album.title)」の最後の曲までをSpotifyのプレイリストから外します。")
                    }
                } label: {
                    actionIcon()
                }
                .buttonStyle(.borderless)
                .disabled(!canRemove)
                .accessibilityLabel("\(album.album.title)の操作")
                .accessibilityIdentifier("album-actions-\(album.id)")
            }
            if playbackAlbumID == album.id { playbackFeedback(for: album) }
        }
        .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 10))
    }

    @ViewBuilder
    private func playbackFeedback(for album: QueuedAlbum) -> some View {
        if state.playbackStarting {
            ProgressView("再生を確認中")
        } else if let error = state.playbackError {
            LoadFailure(message: error) { Task { await state.play(album, manual: true) } }
        } else if state.playbackUnconfirmed {
            LoadFailure(message: "Spotifyで残りの曲の再生を確認できませんでした。") {
                Task { await state.play(album, manual: true) }
            }
        } else if state.playbackStatusUnavailable {
            Text("Spotifyの再生状況を取得できません。").foregroundStyle(.secondary)
        }
    }

    private func trackRow(_ item: PlaylistItem, position: Int, playlist: PlaylistState, status: String?,
                          multipleDiscs: Bool, canRemove: Bool) -> some View {
        let name = item.track?.name ?? "曲名不明"
        let removeThrough = {
            selectRemoval(.throughTrack(position), from: playlist,
                          message: "一覧の先頭から曲「\(name)」までをSpotifyのプレイリストから外します。")
        }
        return HStack(spacing: 8) {
            Text(trackNumber(item.track, multipleDiscs: multipleDiscs))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 24, alignment: .leading)
            Text(name).font(.subheadline).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            Spacer(minLength: 4)
            if let status {
                Text(status)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityIdentifier("nowPlayingTrack")
            }
            Menu {
                Button("この曲まで外す", systemImage: "minus.circle", role: .destructive, action: removeThrough)
                Button("この曲だけ外す", role: .destructive) {
                    selectRemoval(.onlyTrack(position), from: playlist,
                                  message: "曲「\(name)」をSpotifyのプレイリストから外します。")
                }
            } label: {
                actionIcon()
            }
            .buttonStyle(.borderless)
            .disabled(!canRemove || item.uri == nil)
            .accessibilityLabel("\(name)の操作")
            .accessibilityIdentifier("track-actions-\(position)")
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 10))
        .listRowBackground(status == nil ? nil : Color.accentColor.opacity(0.12))
        .swipeActions(allowsFullSwipe: false) {
            if canRemove, item.uri != nil { Button("ここまで外す", role: .destructive, action: removeThrough) }
        }
    }

    private func actionIcon() -> some View {
        Image(systemName: "ellipsis")
            .font(.subheadline)
            .frame(width: 38, height: 34)
            .contentShape(Rectangle())
    }

    private func selectRemoval(_ target: QueueRemoval.Target, from playlist: PlaylistState, message: String) {
        guard let selection = playlist.removal(target) else { return }
        removal = Removal(selection: selection, message: message)
    }

    private func trackNumber(_ track: Track?, multipleDiscs: Bool) -> String {
        guard let track, track.number > 0 else { return "–" }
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
