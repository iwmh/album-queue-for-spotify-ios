import SwiftUI

struct QueueView: View {
    let state: AppState
    @State private var reconnect = false
    @State private var discard = false
    @State private var finished: QueuedAlbum?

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
                                    .disabled(state.queueBusy)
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
            }
        }
        .task(id: state.tab == .queue) {
            if state.tab == .queue { await state.refreshQueue() }
        }
        .refreshable { await state.refreshQueue(manual: true) }
        .sheet(isPresented: $reconnect) {
            NavigationStack { ReconnectView(state: state) }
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
        Section {
            Link(destination: playlist.playlist.spotifyURL) {
                Label("Spotifyでプレイリストを開く", systemImage: "arrow.up.right")
            }
        } footer: {
            Text("Spotifyでシャッフルをオフにし、先頭から再生すると曲順どおりに聴けます。")
        }

        Section("アルバム") {
            if playlist.groups.isEmpty {
                Text("次に聴くアルバムはありません。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("emptyQueue")
            }
            ForEach(playlist.groups) { item in
                VStack(alignment: .leading, spacing: 9) {
                    Link(destination: item.album.spotifyURL) {
                        SpotifyAlbumRow(album: item.album)
                    }
                    Button("聴き終えた") { finished = item }
                        .buttonStyle(.borderless)
                        .disabled(state.queueBusy || state.accountBusy || pending)
                        .accessibilityLabel("\(item.album.title)を聴き終えた")
                        .accessibilityIdentifier("finish-\(item.album.id)")
                }
                .padding(.vertical, 5)
            }
            if playlist.items.contains(where: { $0.album == nil }) {
                Text("アルバムとして表示できない項目はSpotifyで確認できます。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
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
                    Text("本人所有の非公開プレイリストが見つかりませんでした。").foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(playlist.name).font(.headline)
                        Link("Spotifyで内容を確認", destination: playlist.spotifyURL)
                        Button("このプレイリストに接続") { selected = playlist }
                            .disabled(state.queueBusy)
                    }
                    .buttonStyle(.borderless)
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
