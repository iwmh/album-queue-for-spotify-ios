import SwiftUI

struct DiscoveryView: View {
    let state: AppState
    @State private var picker = false
    @State private var discard = false
    @State private var removal: Removal?
    @State private var selection: Set<String> = []
    @State private var result: DiscoveryAddResult?
    @State private var adding = false

    private struct Removal {
        let range: QueueRemoval
        let boundary: String
        let outsideQueueCount: Int
    }

    private var playlist: PlaylistState? { state.discoveryStatus?.state }

    private var queuedIDs: Set<String> {
        Set(state.queueStatus?.state?.items.compactMap { $0.album?.id } ?? [])
    }

    private var canEdit: Bool {
        !state.accountBusy && !state.queueBusy && !state.playbackStarting && !adding
    }

    var body: some View {
        let candidates = DiscoveryAlbum.candidates(from: playlist?.items ?? [])
        let selectedIDs = selection.subtracting(queuedIDs)
        let selectedAlbums = candidates.filter { selectedIDs.contains($0.id) }.map(\.album)
        List {
            if state.account == nil {
                SpotifySignInRow(state: state)
            } else {
                if let result { resultSection(result) }
                if let status = state.discoveryStatus {
                    if let message = status.recoveryMessage {
                        Section {
                            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            if status.pending {
                                Button("保留中の削除を解除", role: .destructive) { discard = true }
                                    .disabled(!canEdit)
                            }
                        }
                    }
                    if let playlist {
                        sourceSection(playlist, candidates: candidates, pending: status.pending)
                    } else if !status.pending {
                        Section {
                            Button("発掘用プレイリストを選ぶ") { picker = true }.disabled(!canEdit)
                        } footer: {
                            Text("公開プレイリストの曲は、Spotifyの「…」→「他のプレイリストに追加」で自分のプレイリストへコピーすると、ここから取り込めます。")
                        }
                    }
                } else if state.queueBusy || state.accountBusy {
                    ProgressView("発掘用プレイリストを確認中")
                } else {
                    LoadFailure(message: "発掘用プレイリストを確認できませんでした。") { Task { await refresh(manual: true) } }
                }
            }
        }
        .navigationTitle("発掘")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                RefreshButton { Task { await refresh(manual: true) } }.disabled(!canEdit)
                AccountButton(state: state)
                if playlist != nil {
                    Menu {
                        Button("発掘用プレイリストを変更", systemImage: "link") { picker = true }
                            .disabled(!canEdit || state.discoveryStatus?.pending == true)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("発掘用プレイリストの操作")
                    .accessibilityIdentifier("discovery-menu")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !candidates.isEmpty { addBar(selectedAlbums) }
        }
        .sheet(isPresented: $picker) {
            NavigationStack { DiscoverySourcePicker(state: state) }
        }
        .confirmationDialog("「発掘」から外しますか？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { item in
            Button("\(item.range.positions.count)曲を外す", role: .destructive) {
                removal = nil
                Task { await state.remove(item.range, slot: .discovery) }
            }
        } message: { item in
            Text(removalMessage(item))
        }
        .confirmationDialog("保留中の削除を解除しますか？", isPresented: $discard, titleVisibility: .visible) {
            Button("保留を解除", role: .destructive) { Task { await state.discardPending(slot: .discovery) } }
        } message: {
            Text("Spotifyに反映済みの変更は取り消されません。")
        }
        .task(id: state.tab == .discovery) {
            if state.tab == .discovery && !state.accountBusy { await refresh() }
        }
        .refreshable { await refresh(manual: true) }
        .onChange(of: playlist?.playlist.id) { _, _ in
            selection = []
            result = nil
        }
        .onChange(of: playlist?.snapshot) { _, _ in
            selection.formIntersection(candidates.map(\.id))
        }
    }

    private func sourceSection(_ playlist: PlaylistState, candidates: [DiscoveryAlbum], pending: Bool) -> some View {
        let queued = queuedIDs
        let groups = Dictionary(uniqueKeysWithValues: playlist.groups.map { ($0.id, $0) })
        return Section {
            if candidates.isEmpty {
                Text("収録アルバムを取得できる曲がありません。").foregroundStyle(.secondary)
            }
            ForEach(candidates) { item in
                albumRow(item, playlist: playlist, positions: groups[item.id]?.positions ?? [],
                         queued: queued.contains(item.id), canRemove: canEdit && !pending)
            }
        } header: {
            Text(playlist.playlist.name)
        } footer: {
            Link(destination: playlist.playlist.spotifyURL) { SpotifyAttribution() }
                .accessibilityLabel("Spotifyで発掘用プレイリストを開く")
        }
    }

    private func addBar(_ albums: [Album]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.queueStatus?.pending == true {
                Text("「次に聴く」で保留中の更新を確認してください。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !albums.isEmpty && state.discoveryStatus?.pending != true {
                Text("追加できた作品の曲は発掘用プレイリストから外れます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button {
                Task { await add(albums) }
            } label: {
                Group {
                    if adding {
                        ProgressView("追加中")
                    } else if albums.isEmpty {
                        Label("次に聴くに追加", systemImage: "plus")
                    } else {
                        Label("\(albums.count)作品を次に聴くに追加", systemImage: "plus")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(albums.isEmpty || !canEdit || state.queueStatus?.pending == true || state.discoveryStatus?.pending == true)
            .accessibilityIdentifier("discovery-add")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.regularMaterial)
    }

    private func albumRow(_ item: DiscoveryAlbum, playlist: PlaylistState, positions: [Int],
                          queued: Bool, canRemove: Bool) -> some View {
        let selected = selection.contains(item.id) && !queued
        return HStack(spacing: 12) {
            Button {
                if selected { selection.remove(item.id) }
                else { selection.insert(item.id) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: queued ? "checkmark.circle" : selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    AlbumArtwork(url: item.album.artwork, size: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.album.title).font(.headline)
                        Text(item.album.artist).font(.subheadline).foregroundStyle(.secondary)
                        if queued {
                            Text("次に聴くに追加済み").font(.caption).foregroundStyle(.secondary)
                        } else if let kind = item.album.releaseKind?.label {
                            Text(kind).font(.caption).foregroundStyle(.secondary)
                        }
                        if !item.sourceTrackNames.isEmpty {
                            Text(sourceDescription(item.sourceTrackNames))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(queued || adding)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("discovery-album-\(item.id)")

            Menu {
                Button("このアルバムまで発掘から外す", systemImage: "minus.circle", role: .destructive) {
                    selectRemoval(.throughAlbum(item.id), boundary: "「\(item.album.title)」の最後の曲", from: playlist)
                }
                .disabled(!canRemove)
                if positions.count > 1 {
                    Menu("曲を指定してここまで外す") {
                        ForEach(positions, id: \.self) { position in
                            let track = playlist.items[position].track
                            let name = track?.name ?? "曲名不明"
                            Button(trackTitle(track), role: .destructive) {
                                selectRemoval(.throughTrack(position), boundary: "「\(item.album.title)」の「\(name)」", from: playlist)
                            }
                        }
                    }
                    .disabled(!canRemove)
                }
                Link("Spotifyでアルバムを開く", destination: item.album.spotifyURL)
            } label: {
                Image(systemName: "ellipsis").frame(minWidth: 36, minHeight: 36)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(item.album.title)の操作")
            .accessibilityIdentifier("discovery-album-actions-\(item.id)")
        }
    }

    private func sourceDescription(_ names: [String]) -> String {
        let titles = names.prefix(2).joined(separator: "、")
        return names.count > 2 ? "きっかけの曲  \(titles) ほか\(names.count - 2)曲" : "きっかけの曲  \(titles)"
    }

    private func resultSection(_ result: DiscoveryAddResult) -> some View {
        Section("追加結果") {
            Text("追加 \(result.added.count)作品 · 追加済み \(result.alreadyQueued.count)作品")
                .accessibilityIdentifier("discovery-result")
            ForEach(result.failures.indices, id: \.self) { index in
                Text(result.failures[index]).font(.footnote).foregroundStyle(.secondary)
            }
            if result.stoppedEarly {
                Text("残りの作品は選択したままです。問題を解消してから再試行できます。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func trackTitle(_ track: Track?) -> String {
        guard let track else { return "曲名不明" }
        guard track.number > 0 else { return track.name }
        let number = track.disc > 1 ? "\(track.disc)–\(track.number)" : String(track.number)
        return "\(number)  \(track.name)"
    }

    private func selectRemoval(_ target: QueueRemoval.Target, boundary: String, from playlist: PlaylistState) {
        guard let range = playlist.removal(target) else { return }
        let albumIDs = Set(range.positions.compactMap { playlist.items[$0].album?.id })
        removal = Removal(range: range, boundary: boundary, outsideQueueCount: albumIDs.subtracting(queuedIDs).count)
    }

    private func removalMessage(_ item: Removal) -> String {
        let range = "一覧の先頭から\(item.boundary)までを発掘用プレイリストから外します。"
        guard item.outsideQueueCount > 0 else { return range }
        return range + "\n現在「次に聴く」にない作品が\(item.outsideQueueCount)件含まれます。"
    }

    private func refresh(manual: Bool = false) async {
        await state.refreshQueue(manual: manual, slot: .discovery)
    }

    private func add(_ albums: [Album]) async {
        guard !adding, !albums.isEmpty else { return }
        adding = true
        result = nil
        defer { adding = false }
        if let outcome = await state.addDiscoveredAlbums(albums) {
            selection.subtract(outcome.added.union(outcome.alreadyQueued))
            result = outcome
        }
    }
}

private struct DiscoverySourcePicker: View {
    let state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var playlists: [Playlist]?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        List {
            if let error {
                LoadFailure(message: error) { Task { await load(manual: true) } }
            } else if let playlists {
                if playlists.isEmpty {
                    Text("発掘用に選べる本人所有のプレイリストがありません。").foregroundStyle(.secondary)
                }
                ForEach(playlists) { playlist in
                    Button(playlist.name) {
                        Task {
                            if await state.reconnect(playlist.id, slot: .discovery) {
                                dismiss()
                            } else if let notice = state.notice {
                                error = notice
                                state.notice = nil
                            }
                        }
                    }
                    .disabled(state.queueBusy || state.accountBusy || state.playbackStarting)
                    .accessibilityIdentifier("discovery-source-\(playlist.id)")
                }
            } else {
                ProgressView("プレイリストを読み込み中")
            }
        }
        .navigationTitle("発掘用プレイリスト")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } } }
        .task { await load() }
        .refreshable { await load(manual: true) }
    }

    private func load(manual: Bool = false) async {
        guard let account = state.account, !loading else { return }
        loading = true
        defer { loading = false }
        if manual { await state.spotify.allowManualRetry() }
        do {
            let fetched = try await state.queue.ownedPlaylists(account: account, slot: .discovery)
            guard !Task.isCancelled, state.account?.id == account.id else { return }
            playlists = fetched
            error = nil
        } catch where !Task.isCancelled && state.account?.id == account.id {
            if case AppError.signInRequired = error {
                dismiss()
                state.show(error)
            } else {
                self.error = error.localizedDescription
            }
        } catch {}
    }
}
