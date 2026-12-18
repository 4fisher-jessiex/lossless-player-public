import Foundation
import SwiftUI

// MARK: - 收藏 / 自建歌单(本地持久化)
//
// 一份 Documents/.user-library.json 存收藏 + 自建歌单。
// 云端歌只存音源与曲目 id(不存临时流地址),点播时按原
// 音源重新取流/走边听边缓存;本地歌存相对 Documents 的
// 路径,重装同沙盒路径变化也能找回。已下载到本地的云端
// 歌收藏时仍记原音源,不会变成一条本地文件记录。

struct SavedTrackRecord: Codable, Identifiable, Hashable {
    var id: String
    var source: String
    var sourceId: String?
    var qobuzId: String?
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var coverURL: String?
    var qualityText: String
    var sourceExtra: String?
    var formatInfo: AudioFormatInfo?
    var localRelativePath: String?
    var addedAt: TimeInterval

    init(track: Track) {
        let effective = track.effectiveSource
        let cloudId = effective == .qobuz
            ? (track.qobuzId ?? track.sourceId)
            : track.sourceId
        if effective != .local, let cloudId, !cloudId.isEmpty {
            id = "\(effective.rawValue):\(cloudId)"
            source = effective.rawValue
            sourceId = effective == .qobuz ? nil : cloudId
            qobuzId = effective == .qobuz ? cloudId : nil
            localRelativePath = nil
        } else {
            // 纯本地歌(或还没匹配上音源的榜单歌已落本地):
            // 相对 Documents 存,找不到相对关系就存绝对路径
            let docs = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask)[0].path
            let path = track.url.path
            let relative = path.hasPrefix(docs + "/")
                ? String(path.dropFirst(docs.count + 1)) : path
            id = "local:\(relative)"
            source = TrackSource.local.rawValue
            sourceId = nil
            qobuzId = nil
            localRelativePath = relative
        }
        title = track.displayTitle
        artist = track.displayArtist
        album = track.displayAlbum
        duration = track.duration
        coverURL = track.coverURL?.absoluteString
        qualityText = track.qualityText
        sourceExtra = track.sourceExtra
        formatInfo = track.formatInfo
        addedAt = Date().timeIntervalSince1970
    }

    var trackSource: TrackSource {
        TrackSource(rawValue: source) ?? .local
    }

    var playerTrack: Track {
        let url: URL
        if trackSource == .local {
            let docs = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask)[0]
            if let rel = localRelativePath, !rel.hasPrefix("/") {
                url = docs.appendingPathComponent(rel)
            } else if let rel = localRelativePath {
                url = URL(fileURLWithPath: rel)
            } else {
                url = docs.appendingPathComponent("Music")
            }
        } else if trackSource == .qobuz {
            url = URL(string: "qobuz://track/\(qobuzId ?? sourceId ?? "")")!
        } else {
            url = URL(string:
                "\(trackSource.rawValue)://track/\(sourceId ?? "")")!
        }
        return Track(
            url: url, title: title, artist: artist, album: album,
            duration: duration, coverData: nil, embeddedLyrics: nil,
            qualityText: qualityText.isEmpty
                ? trackSource.label : qualityText,
            qobuzId: qobuzId,
            coverURL: coverURL.flatMap { URL(string: $0) },
            source: trackSource, sourceId: sourceId,
            sourceExtra: sourceExtra, formatInfo: formatInfo)
    }
}

struct UserPlaylist: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var tracks: [SavedTrackRecord] = []
    var createdAt: TimeInterval
    var updatedAt: TimeInterval

    var coverURL: URL? {
        tracks.lazy.compactMap {
            $0.coverURL.flatMap { URL(string: $0) }
        }.first
    }
}

@MainActor
final class UserLibraryStore: ObservableObject {
    static let shared = UserLibraryStore()

    @Published private(set) var favorites: [SavedTrackRecord] = []
    @Published private(set) var playlists: [UserPlaylist] = []

    private struct Payload: Codable {
        var favorites: [SavedTrackRecord] = []
        var playlists: [UserPlaylist] = []
    }

    private var fileURL: URL {
        FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".user-library.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let payload = try? JSONDecoder().decode(
               Payload.self, from: data) {
            favorites = payload.favorites
            playlists = payload.playlists
        }
        AppLog.log("收藏歌单",
                   "载入收藏 \(favorites.count) 首、自建歌单 \(playlists.count) 张")
    }

    private func save() {
        let payload = Payload(favorites: favorites, playlists: playlists)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: 收藏

    func isFavorite(_ track: Track) -> Bool {
        favorites.contains { $0.id == SavedTrackRecord(track: track).id }
    }

    func isFavorite(record: SavedTrackRecord) -> Bool {
        favorites.contains { $0.id == record.id }
    }

    @discardableResult
    func toggleFavorite(_ track: Track) -> Bool {
        let record = SavedTrackRecord(track: track)
        if let index = favorites.firstIndex(where: { $0.id == record.id }) {
            favorites.remove(at: index)
            save()
            AppLog.log("收藏歌单", "取消收藏「\(record.title)」")
            return false
        }
        favorites.insert(record, at: 0)
        save()
        AppLog.log("收藏歌单",
                   "收藏「\(record.title)」音源=\(record.trackSource.label)")
        return true
    }

    func removeFavorite(record: SavedTrackRecord) {
        favorites.removeAll { $0.id == record.id }
        save()
    }

    func moveFavorites(from source: IndexSet, to destination: Int) {
        favorites.move(fromOffsets: source, toOffset: destination)
        save()
    }

    // MARK: 自建歌单

    @discardableResult
    func createPlaylist(name: String,
                        adding track: Track? = nil) -> UserPlaylist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let now = Date().timeIntervalSince1970
        var playlist = UserPlaylist(
            id: UUID().uuidString, name: trimmed,
            createdAt: now, updatedAt: now)
        if let track {
            playlist.tracks = [SavedTrackRecord(track: track)]
        }
        playlists.insert(playlist, at: 0)
        save()
        AppLog.log("收藏歌单", "新建歌单「\(trimmed)」")
        return playlist
    }

    func renamePlaylist(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = playlists.firstIndex(where: { $0.id == id })
        else { return }
        playlists[index].name = trimmed
        playlists[index].updatedAt = Date().timeIntervalSince1970
        save()
    }

    func deletePlaylist(id: String) {
        playlists.removeAll { $0.id == id }
        save()
    }

    func playlist(id: String) -> UserPlaylist? {
        playlists.first { $0.id == id }
    }

    func contains(playlistId: String, track: Track) -> Bool {
        let recordId = SavedTrackRecord(track: track).id
        return playlist(id: playlistId)?.tracks
            .contains { $0.id == recordId } ?? false
    }

    /// 加入/移出二合一,返回操作后是否在歌单里
    @discardableResult
    func toggle(track: Track, inPlaylist playlistId: String) -> Bool {
        guard let index = playlists.firstIndex(
            where: { $0.id == playlistId }) else { return false }
        let record = SavedTrackRecord(track: track)
        if let trackIndex = playlists[index].tracks.firstIndex(
            where: { $0.id == record.id }) {
            playlists[index].tracks.remove(at: trackIndex)
            playlists[index].updatedAt = Date().timeIntervalSince1970
            save()
            return false
        }
        playlists[index].tracks.append(record)
        playlists[index].updatedAt = Date().timeIntervalSince1970
        save()
        AppLog.log("收藏歌单",
                   "「\(record.title)」加入歌单「\(playlists[index].name)」")
        return true
    }

    func remove(record: SavedTrackRecord, fromPlaylist playlistId: String) {
        guard let index = playlists.firstIndex(
            where: { $0.id == playlistId }) else { return }
        playlists[index].tracks.removeAll { $0.id == record.id }
        playlists[index].updatedAt = Date().timeIntervalSince1970
        save()
    }

    func moveTracks(inPlaylist playlistId: String,
                    from source: IndexSet, to destination: Int) {
        guard let index = playlists.firstIndex(
            where: { $0.id == playlistId }) else { return }
        playlists[index].tracks.move(fromOffsets: source,
                                     toOffset: destination)
        playlists[index].updatedAt = Date().timeIntervalSince1970
        save()
    }
}

// MARK: - 行内按钮(收藏 + 加入歌单)

/// 歌曲行/播放页共用:爱心收藏 + 加入歌单。
/// plain 按钮,不会被行点击手势吞掉(与下载按钮同款)。
struct TrackActionsView: View {
    let track: Track
    var iconSize: CGFloat = 17
    @ObservedObject private var store = UserLibraryStore.shared
    @State private var showAddToPlaylist = false

    var body: some View {
        HStack(spacing: 2) {
            Button {
                store.toggleFavorite(track)
            } label: {
                Image(systemName: store.isFavorite(track)
                      ? "heart.fill" : "heart")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(store.isFavorite(track)
                                     ? Theme.accent
                                     : Color(.secondaryLabel))
                    .frame(width: 34, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isFavorite(track)
                                ? "取消收藏" : "收藏")

            Button {
                showAddToPlaylist = true
            } label: {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(Color(.secondaryLabel))
                    .frame(width: 34, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("加入歌单")
        }
        .sheet(isPresented: $showAddToPlaylist) {
            AddToPlaylistView(track: track)
                .presentationDetents([.medium, .large])
        }
    }
}

struct AddToPlaylistView: View {
    let track: Track
    @ObservedObject private var store = UserLibraryStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        CoverView(track: track, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.displayTitle)
                                .font(.subheadline.bold())
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                            Text(track.displayArtist)
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(track.effectiveSource.label)
                            .font(.caption2.bold())
                            .foregroundStyle(Theme.accent)
                    }
                    .padding(.vertical, 2)
                }
                .listRowBackground(Theme.card)

                Section("新建歌单") {
                    HStack(spacing: 10) {
                        TextField("歌单名字", text: $newName)
                            .textInputAutocapitalization(.never)
                            .submitLabel(.done)
                            .onSubmit(createAndAdd)
                        Button("新建并加入", action: createAndAdd)
                            .font(.subheadline.bold())
                            .foregroundStyle(Theme.accent)
                            .disabled(newName.trimmingCharacters(
                                in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .listRowBackground(Color.clear)

                Section("我的歌单") {
                    if store.playlists.isEmpty {
                        Text("还没有自建歌单,在上面新建一张。")
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                    } else {
                        ForEach(store.playlists) { playlist in
                            Button {
                                store.toggle(track: track,
                                             inPlaylist: playlist.id)
                            } label: {
                                HStack(spacing: 12) {
                                    RemoteCoverView(
                                        url: playlist.coverURL, size: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(playlist.name)
                                            .font(.body)
                                            .foregroundStyle(Color(.label))
                                            .lineLimit(1)
                                        Text("\(playlist.tracks.count) 首")
                                            .font(.caption)
                                            .foregroundStyle(
                                                Color(.secondaryLabel))
                                    }
                                    Spacer()
                                    if store.contains(
                                        playlistId: playlist.id,
                                        track: track) {
                                        Image(systemName:
                                              "checkmark.circle.fill")
                                            .foregroundStyle(Theme.accent)
                                    } else {
                                        Image(systemName: "plus.circle")
                                            .foregroundStyle(
                                                Color(.secondaryLabel))
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }
            .listStyle(.plain)
            .background(Theme.background)
            .navigationTitle("加入歌单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func createAndAdd() {
        guard store.createPlaylist(name: newName, adding: track) != nil
        else { return }
        newName = ""
        dismiss()
    }
}

// MARK: - 收藏列表

struct FavoritesView: View {
    @EnvironmentObject var player: PlayerEngine
    @ObservedObject private var store = UserLibraryStore.shared

    private var tracks: [Track] {
        store.favorites.map { $0.playerTrack }
    }

    var body: some View {
        List {
            if store.favorites.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "heart")
                        .font(.system(size: 40))
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("还没有收藏")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("在歌曲行或播放页点爱心,\n收藏的歌会出现在这里,点播走原音源。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                HStack(spacing: 12) {
                    Button {
                        play(from: 0)
                    } label: {
                        Label("播放全部", systemImage: "play.circle.fill")
                            .font(.body.bold())
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    Text("\(store.favorites.count) 首")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                    Spacer()
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                ForEach(Array(store.favorites.enumerated()),
                        id: \.element.id) { index, record in
                    let track = record.playerTrack
                    TrackRow(track: track,
                             isCurrent: player.currentTrack?.id == track.id,
                             isPlaying: player.isPlaying)
                        .contentShape(Rectangle())
                        .onTapGesture { play(from: index) }
                        .swipeActions {
                            Button(role: .destructive) {
                                store.removeFavorite(record: record)
                            } label: {
                                Label("取消收藏", systemImage: "heart.slash")
                            }
                        }
                        .listRowBackground(
                            player.currentTrack?.id == track.id
                                ? Theme.accent.opacity(0.12) : Color.clear)
                        .listRowSeparatorTint(Theme.separator)
                }
                .onMove { store.moveFavorites(from: $0, to: $1) }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle("我的收藏")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.favorites.isEmpty { EditButton() }
        }
    }

    private func play(from index: Int) {
        let queue = tracks
        guard queue.indices.contains(index) else { return }
        player.play(track: queue[index], in: queue)
    }
}

// MARK: - 自建歌单列表 / 详情

struct UserPlaylistsView: View {
    @ObservedObject private var store = UserLibraryStore.shared
    @State private var showCreate = false
    @State private var newName = ""
    @State private var renameTarget: UserPlaylist?
    @State private var renameText = ""
    @State private var deleteTarget: UserPlaylist?

    var body: some View {
        List {
            if store.playlists.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 40))
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("还没有自建歌单")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("点右上角 + 新建,或在歌曲行点\n「加入歌单」时顺手新建。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                    Button("新建歌单") { showCreate = true }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(store.playlists) { playlist in
                    NavigationLink {
                        UserPlaylistDetailView(playlistId: playlist.id)
                    } label: {
                        HStack(spacing: 12) {
                            RemoteCoverView(url: playlist.coverURL, size: 52)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(playlist.name)
                                    .font(.body)
                                    .foregroundStyle(Color(.label))
                                    .lineLimit(1)
                                Text("\(playlist.tracks.count) 首 · 自建歌单")
                                    .font(.caption)
                                    .foregroundStyle(Color(.secondaryLabel))
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            deleteTarget = playlist
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            renameTarget = playlist
                            renameText = playlist.name
                        } label: {
                            Label("改名", systemImage: "pencil")
                        }
                        .tint(Theme.accent)
                    }
                    .contextMenu {
                        Button {
                            renameTarget = playlist
                            renameText = playlist.name
                        } label: {
                            Label("改名", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            deleteTarget = playlist
                        } label: {
                            Label("删除歌单", systemImage: "trash")
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(Theme.separator)
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle("我的歌单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showCreate = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建歌单")
            }
        }
        .alert("新建歌单", isPresented: $showCreate) {
            TextField("歌单名字", text: $newName)
            Button("取消", role: .cancel) { newName = "" }
            Button("新建") {
                store.createPlaylist(name: newName)
                newName = ""
            }
        }
        .alert("改名", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } })) {
            TextField("歌单名字", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("保存") {
                if let target = renameTarget {
                    store.renamePlaylist(id: target.id, name: renameText)
                }
                renameTarget = nil
            }
        }
        .confirmationDialog(
            "删除歌单「\(deleteTarget?.name ?? "")」?里面的歌不会被删。",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible) {
            Button("删除歌单", role: .destructive) {
                if let target = deleteTarget {
                    store.deletePlaylist(id: target.id)
                }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        }
    }
}

struct UserPlaylistDetailView: View {
    let playlistId: String
    @EnvironmentObject var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = UserLibraryStore.shared
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showDelete = false

    private var playlist: UserPlaylist? { store.playlist(id: playlistId) }
    private var tracks: [Track] {
        playlist?.tracks.map { $0.playerTrack } ?? []
    }

    var body: some View {
        List {
            if let playlist {
                HStack(spacing: 14) {
                    RemoteCoverView(url: playlist.coverURL, size: 72)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(playlist.name)
                            .font(.title3.bold())
                            .foregroundStyle(Color(.label))
                            .lineLimit(2)
                        Text("\(playlist.tracks.count) 首 · 点歌走原音源")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                        if !playlist.tracks.isEmpty {
                            Button {
                                play(from: 0)
                            } label: {
                                Label("播放全部",
                                      systemImage: "play.circle.fill")
                                    .font(.body.bold())
                                    .foregroundStyle(Theme.accent)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 6)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                if playlist.tracks.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "music.note")
                            .font(.largeTitle)
                            .foregroundStyle(Color(.secondaryLabel))
                        Text("歌单还是空的")
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                        Text("在任意歌曲行点「加入歌单」,\n把歌加进来。")
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(Array(playlist.tracks.enumerated()),
                            id: \.element.id) { index, record in
                        let track = record.playerTrack
                        TrackRow(
                            track: track,
                            isCurrent: player.currentTrack?.id == track.id,
                            isPlaying: player.isPlaying)
                            .contentShape(Rectangle())
                            .onTapGesture { play(from: index) }
                            .swipeActions {
                                Button(role: .destructive) {
                                    store.remove(record: record,
                                                 fromPlaylist: playlistId)
                                } label: {
                                    Label("移出歌单",
                                          systemImage: "minus.circle")
                                }
                            }
                            .listRowBackground(
                                player.currentTrack?.id == track.id
                                    ? Theme.accent.opacity(0.12)
                                    : Color.clear)
                            .listRowSeparatorTint(Theme.separator)
                    }
                    .onMove {
                        store.moveTracks(inPlaylist: playlistId,
                                         from: $0, to: $1)
                    }
                }
            } else {
                Text("歌单已删除")
                    .foregroundStyle(Color(.secondaryLabel))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(playlist?.name ?? "歌单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        renameText = playlist?.name ?? ""
                        showRename = true
                    } label: {
                        Label("改名", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        showDelete = true
                    } label: {
                        Label("删除歌单", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("歌单操作")
            }
            if !(playlist?.tracks.isEmpty ?? true) {
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                }
            }
        }
        .alert("改名", isPresented: $showRename) {
            TextField("歌单名字", text: $renameText)
            Button("取消", role: .cancel) {}
            Button("保存") {
                store.renamePlaylist(id: playlistId, name: renameText)
            }
        }
        .confirmationDialog(
            "删除歌单「\(playlist?.name ?? "")」?里面的歌不会被删。",
            isPresented: $showDelete, titleVisibility: .visible) {
            Button("删除歌单", role: .destructive) {
                store.deletePlaylist(id: playlistId)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func play(from index: Int) {
        let queue = tracks
        guard queue.indices.contains(index) else { return }
        player.play(track: queue[index], in: queue)
    }
}
