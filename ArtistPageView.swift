import SwiftUI

// MARK: - 歌手页 / 专辑栏 / 歌手栏(四音源聚合)
//
// 搜索歌手、本地歌手、私人服务器歌手、Qobuz 歌手、
// 热门歌手都进同一个 ArtistPageView:热门歌曲、专辑、
// 相关歌单四家(私人服务器/Qobuz/Tidal/Deezer)各自
// 搜、并发加载、谁先回来谁先上屏,没配置/没登录的家
// 静默跳过。点歌走各自音源播放(边下边播管线不变)。
// 底部专辑栏:本地 + 私人服务器推荐 + Qobuz/Tidal/Deezer
// 推荐专辑;歌手栏:本地 + 私人服务器歌手 + 四音源热门
// 歌手。卡片统一 MediaCardItem/ArtistCardItem,详情统一
// MediaCollectionDetailView(曲目列表,点歌播放)。

/// 歌手名匹配:繁简归一后相等 3 / 包含 2 / 共同前缀 1
/// (和换源匹配同一套打分,见 QobuzDownloader.nameScore)
enum ArtistMatch {
    static func score(_ a: String, _ b: String) -> Int {
        QobuzDownloader.nameScore(a, b)
    }
    static func normalize(_ s: String) -> String {
        QobuzDownloader.normalizeName(s)
    }
}

/// 专辑/歌单卡片(四音源统一形状,点进详情拉曲目)
struct MediaCardItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let coverURL: URL?
    let source: TrackSource
    var coverData: Data? = nil
    let loadTracks: () async -> [Track]
}

/// 歌手卡片(带各源歌手 id,进歌手页免得再解析一遍)
struct ArtistCardItem: Identifiable {
    let id: String
    let name: String
    let subtitle: String
    let coverURL: URL?
    let source: TrackSource
    var coverData: Data? = nil
    var localTracks: [Track] = []
    var qobuzArtistId: String? = nil
    var subsonicArtistId: String? = nil
    var tidalArtistId: String? = nil
    var deezerArtistId: String? = nil
}

// MARK: 卡片转换(各源原始结构 -> 统一卡片)

func mediaCard(qobuzAlbum album: QSearchAlbumItem,
               qobuz: QobuzDownloader) -> MediaCardItem {
    MediaCardItem(
        id: "qobuz-album:\(album.id)",
        title: qHans(album.title ?? album.id),
        subtitle: qHans(album.artist?.name ?? "Qobuz 专辑"),
        coverURL: album.image?.bestURL,
        source: .qobuz,
        loadTracks: {
            guard let detail = await qobuz.loadAlbum(albumId: album.id)
            else { return [] }
            return (detail.tracks?.items ?? []).map {
                qPlayerTrack(from: $0,
                             albumTitle: detail.title ?? album.title ?? "",
                             albumArtist: detail.artist?.name
                                ?? album.artist?.name ?? "",
                             coverURL: detail.image?.bestURL
                                ?? album.image?.bestURL)
            }
        })
}

func mediaCard(qobuzPlaylist playlist: QSearchPlaylistItem,
               qobuz: QobuzDownloader) -> MediaCardItem {
    MediaCardItem(
        id: "qobuz-playlist:\(playlist.id)",
        title: qHans(playlist.name ?? playlist.id),
        subtitle: playlist.tracksCount.map { "\($0) 首" } ?? "Qobuz 歌单",
        coverURL: playlist.coverURL,
        source: .qobuz,
        loadTracks: {
            guard let (detail, tracks) =
                    await qobuz.loadPlaylist(playlistId: playlist.id)
            else { return [] }
            return tracks.map {
                qPlayerTrack(from: $0,
                             albumTitle: detail.name ?? playlist.name ?? "",
                             albumArtist: $0.performer?.name ?? "",
                             coverURL: playlist.coverURL)
            }
        })
}

func mediaCard(tidalAlbum album: TidalService.Album) -> MediaCardItem {
    MediaCardItem(
        id: "tidal-album:\(album.id)", title: album.title,
        subtitle: album.subtitle, coverURL: album.coverURL,
        source: .tidal,
        loadTracks: {
            await TidalService.albumTracks(id: album.id)
                .map { $0.playerTrack }
        })
}

func mediaCard(tidalPlaylist playlist: TidalService.Playlist)
    -> MediaCardItem {
    MediaCardItem(
        id: "tidal-playlist:\(playlist.id)", title: playlist.title,
        subtitle: playlist.subtitle, coverURL: playlist.coverURL,
        source: .tidal,
        loadTracks: {
            await TidalService.playlistTracks(uuid: playlist.id)
                .map { $0.playerTrack }
        })
}

func mediaCard(deezerAlbum album: DeezerService.Album) -> MediaCardItem {
    MediaCardItem(
        id: "deezer-album:\(album.id)", title: album.title,
        subtitle: album.subtitle, coverURL: album.coverURL,
        source: .deezer,
        loadTracks: {
            await DeezerService.albumTracks(id: album.id)
                .map { $0.playerTrack }
        })
}

func mediaCard(deezerPlaylist playlist: DeezerService.Playlist)
    -> MediaCardItem {
    MediaCardItem(
        id: "deezer-playlist:\(playlist.id)", title: playlist.title,
        subtitle: playlist.subtitle, coverURL: playlist.coverURL,
        source: .deezer,
        loadTracks: {
            await DeezerService.playlistTracks(id: playlist.id)
                .map { $0.playerTrack }
        })
}

func mediaCard(subsonicAlbum album: SubsonicService.Album)
    -> MediaCardItem {
    MediaCardItem(
        id: "subsonic-album:\(album.id)", title: album.name,
        subtitle: album.artist
            + (album.year > 0 ? " · \(album.year)" : "")
            + (album.songCount > 0 ? " · \(album.songCount) 首" : ""),
        coverURL: album.coverURL,
        source: .subsonic,
        loadTracks: {
            ((try? await SubsonicService.albumSongs(albumId: album.id))
                ?? []).map { $0.playerTrack }
        })
}

func mediaCard(subsonicPlaylist playlist: SubsonicService.Playlist)
    -> MediaCardItem {
    MediaCardItem(
        id: "subsonic-playlist:\(playlist.id)", title: playlist.name,
        subtitle: playlist.subtitle, coverURL: playlist.coverURL,
        source: .subsonic,
        loadTracks: {
            await SubsonicService.playlistSongs(playlistId: playlist.id)
                .map { $0.playerTrack }
        })
}

// MARK: 横向卡片行

/// 专辑/歌单横向卡片行,左上角音源小徽章
struct MediaCardRow: View {
    let items: [MediaCardItem]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(items) { item in
                    NavigationLink {
                        MediaCollectionDetailView(item: item)
                    } label: {
                        DiscoverCard(coverURL: item.coverURL,
                                     title: item.title,
                                     subtitle: item.subtitle)
                            .overlay(alignment: .topLeading) {
                                SourceBadge(source: item.source)
                                    .padding(6)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .onAppear {
            CoverImageCache.prefetch(
                urls: items.map { $0.coverURL }, size: 144)
        }
    }
}

struct SourceBadge: View {
    let source: TrackSource

    var body: some View {
        Text(source.label)
            .font(.caption2.bold())
            .foregroundStyle(Color.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.accent.opacity(0.92))
            .clipShape(Capsule())
    }
}

/// 歌手头像:远程图/本地封面/首字圆,统一圆形
struct ArtistAvatarView: View {
    let name: String
    let coverURL: URL?
    var coverData: Data? = nil
    let size: CGFloat

    var body: some View {
        Group {
            if let coverData,
               let image = CoverImageCache.image(
                   data: coverData, key: "artist:\(name)",
                   maxPixel: size * 3) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if let coverURL {
                CachedRemoteCover(url: coverURL, size: size)
                    .clipShape(Circle())
            } else {
                ZStack {
                    Circle().fill(Theme.accent.opacity(0.18))
                    Text(String(name.prefix(1)))
                        .font(size > 60 ? .largeTitle.bold() : .headline)
                        .foregroundStyle(Theme.accent)
                }
                .frame(width: size, height: size)
            }
        }
        .overlay(Circle().stroke(Theme.separator, lineWidth: 0.5))
    }
}

/// 歌手横向卡片行,点进统一歌手页
struct ArtistCardRow: View {
    let items: [ArtistCardItem]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 16) {
                ForEach(items) { item in
                    NavigationLink {
                        ArtistPageView(
                            name: item.name,
                            localTracks: item.localTracks,
                            qobuzArtistId: item.qobuzArtistId,
                            subsonicArtistId: item.subsonicArtistId,
                            tidalArtistId: item.tidalArtistId,
                            deezerArtistId: item.deezerArtistId)
                    } label: {
                        VStack(spacing: 6) {
                            ArtistAvatarView(
                                name: item.name,
                                coverURL: item.coverURL,
                                coverData: item.coverData, size: 84)
                            Text(item.name)
                                .font(.subheadline.bold())
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                                .lineLimit(1)
                        }
                        .frame(width: 96)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .onAppear {
            CoverImageCache.prefetch(
                urls: items.map { $0.coverURL }, size: 84)
        }
    }
}

// MARK: 专辑/歌单详情(统一曲目页,点歌播放)

struct MediaCollectionDetailView: View {
    @EnvironmentObject var player: PlayerEngine
    let item: MediaCardItem
    @State private var tracks: [Track] = []
    @State private var isLoading = false
    @State private var loaded = false
    @State private var loadToken = 0

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    RemoteCoverView(url: item.coverURL, size: 84)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                            .lineLimit(2)
                        Text(item.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            SourceBadge(source: item.source)
                            Text("\(tracks.count) 首")
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
                Button {
                    play(from: 0)
                } label: {
                    Label("播放全部", systemImage: "play.circle.fill")
                        .font(.body.bold())
                        .foregroundStyle(Theme.accent)
                }
                .disabled(tracks.isEmpty)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if isLoading && tracks.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取曲目…")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if loaded && tracks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("曲目没加载出来。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                    Button("重试") { loadToken += 1 }
                        .buttonStyle(.bordered)
                        .tint(Theme.accent)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(Array(tracks.enumerated()),
                        id: \.element.id) { index, track in
                    TrackRow(
                        track: track,
                        isCurrent: player.currentTrack?.id == track.id,
                        isPlaying: player.isPlaying)
                        .contentShape(Rectangle())
                        .onTapGesture { play(from: index) }
                        .listRowBackground(
                            player.currentTrack?.id == track.id
                                ? Theme.accent.opacity(0.12) : Color.clear)
                        .listRowSeparatorTint(Theme.separator)
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: loadToken) {
            isLoading = true
            tracks = await item.loadTracks()
            loaded = true
            isLoading = false
        }
    }

    private func play(from index: Int) {
        guard tracks.indices.contains(index) else { return }
        player.play(track: tracks[index], in: tracks)
    }
}

// MARK: - 歌手页

struct ArtistPageView: View {
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var subsonic: SubsonicStore
    @EnvironmentObject var extra: ExtraSourceStore

    let name: String
    var localTracks: [Track] = []
    var qobuzArtistId: String? = nil
    var subsonicArtistId: String? = nil
    var tidalArtistId: String? = nil
    var deezerArtistId: String? = nil

    private struct SourceContent {
        var hot: [Track] = []
        var albums: [MediaCardItem] = []
        var playlists: [MediaCardItem] = []
        var coverURL: URL? = nil
    }

    @State private var content: [TrackSource: SourceContent] = [:]
    @State private var loadingSources: Set<TrackSource> = []
    @State private var hasLoaded = false
    @State private var showAllHot = false

    /// 音源顺序:私人/Qobuz 按优先级,其后 Tidal、Deezer
    private var orderedSources: [TrackSource] {
        TrackSource.fallbackOrder
    }

    private var configuredSources: [TrackSource] {
        orderedSources.filter { source in
            switch source {
            case .subsonic: return subsonic.isConfigured
            case .qobuz: return qobuz.isLoggedIn
            case .tidal: return extra.tidalConfigured
            case .deezer: return true // 公开接口,没填 ARL 也能看,点歌才需要
            case .local: return false
            }
        }
    }

    /// 热门歌曲四家合并:按音源优先级排,同名去重留靠前的
    private var hotTracks: [Track] {
        var seen: Set<String> = []
        var result: [Track] = []
        for source in orderedSources {
            for track in content[source]?.hot ?? [] {
                let key = ArtistMatch.normalize(track.title)
                guard !key.isEmpty, seen.insert(key).inserted else {
                    continue
                }
                result.append(track)
            }
        }
        return result
    }

    /// 专辑四家合并去重(同名同歌手留优先级靠前的)
    private var albums: [MediaCardItem] {
        var seen: Set<String> = []
        var result: [MediaCardItem] = []
        for source in orderedSources {
            for album in content[source]?.albums ?? [] {
                let key = ArtistMatch.normalize(album.title)
                guard seen.insert(key).inserted else { continue }
                result.append(album)
            }
        }
        return result
    }

    private var headerCoverURL: URL? {
        for source in orderedSources {
            if let url = content[source]?.coverURL { return url }
        }
        return hotTracks.first?.coverURL ?? albums.first?.coverURL
    }

    private var isEmpty: Bool {
        hotTracks.isEmpty && albums.isEmpty
            && content.values.allSatisfy { $0.playlists.isEmpty }
            && localTracks.isEmpty
    }

    var body: some View {
        List {
            headerRow
            if !localTracks.isEmpty {
                sectionHeader("本地歌曲", "\(localTracks.count) 首")
                ForEach(localTracks.prefix(10)) { track in
                    TrackRow(
                        track: track,
                        isCurrent: player.currentTrack?.id == track.id,
                        isPlaying: player.isPlaying)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            player.play(track: track, in: localTracks)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(Theme.separator)
                }
            }
            if !hotTracks.isEmpty {
                sectionHeader("热门歌曲", "四音源聚合 · 点歌播放",
                              onPlayAll: { playHot(from: 0) })
                let visible = showAllHot
                    ? hotTracks : Array(hotTracks.prefix(10))
                ForEach(Array(visible.enumerated()),
                        id: \.element.id) { index, track in
                    hotTrackRow(rank: index + 1, track: track) {
                        playHot(from: index)
                    }
                    .listRowInsets(EdgeInsets(
                        top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(Theme.separator)
                }
                if hotTracks.count > 10 {
                    Button(showAllHot ? "收起" : "展开全部 \(hotTracks.count) 首") {
                        showAllHot.toggle()
                    }
                    .font(.caption.bold())
                    .foregroundStyle(Theme.accent)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            if !albums.isEmpty {
                sectionHeader("专辑", "\(albums.count) 张 · 点进播放")
                MediaCardRow(items: albums)
                    .discoverRowStyle()
            }
            ForEach(orderedSources, id: \.self) { source in
                if let playlists = content[source]?.playlists,
                   !playlists.isEmpty {
                    sectionHeader("相关歌单", source.label)
                    MediaCardRow(items: playlists)
                        .discoverRowStyle()
                }
            }
            if !loadingSources.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载\(loadingSources.map { $0.label }
                        .sorted().joined(separator: "/"))…")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if hasLoaded && isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.largeTitle)
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("四家音源都没找到「\(name)」")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text(configuredSources.isEmpty
                         ? "先配置私人服务器或登录 Qobuz/Tidal/Deezer。"
                         : "换个歌手名试试,或下拉刷新。")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                    Button("重新加载") {
                        Task { await load(force: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle(qHans(name))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(force: true) }
        .task { await load(force: false) }
    }

    private var headerRow: some View {
        HStack(spacing: 16) {
            ArtistAvatarView(
                name: name, coverURL: headerCoverURL,
                coverData: localTracks.first?.coverData, size: 88)
            VStack(alignment: .leading, spacing: 6) {
                Text(qHans(name))
                    .font(.title2.bold())
                    .foregroundStyle(Color(.label))
                    .lineLimit(2)
                // 哪几家有内容一目了然
                HStack(spacing: 6) {
                    ForEach(configuredSources, id: \.self) { source in
                        let hasContent =
                            !(content[source]?.hot.isEmpty ?? true)
                            || !(content[source]?.albums.isEmpty ?? true)
                            || !(content[source]?.playlists.isEmpty ?? true)
                        Text(source.label)
                            .font(.caption2.bold())
                            .foregroundStyle(hasContent
                                             ? Color.white
                                             : Color(.secondaryLabel))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(hasContent
                                        ? Theme.accent
                                        : Color(.tertiarySystemFill))
                            .clipShape(Capsule())
                    }
                    if !localTracks.isEmpty {
                        Text("本地 \(localTracks.count) 首")
                            .font(.caption2.bold())
                            .foregroundStyle(Color(.secondaryLabel))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Capsule())
                    }
                }
                if !hotTracks.isEmpty {
                    Button {
                        playHot(from: 0)
                    } label: {
                        Label("播放热门", systemImage: "play.circle.fill")
                            .font(.body.bold())
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer()
        }
        .padding(.vertical, 8)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func sectionHeader(_ title: String, _ source: String,
                               onPlayAll: (() -> Void)? = nil)
        -> some View {
        DiscoverHeaderRow(title: title, source: source,
                          onPlayAll: onPlayAll)
            .listRowInsets(EdgeInsets(
                top: 0, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func hotTrackRow(rank: Int, track: Track,
                             onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Text("\(rank)")
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(rank <= 3
                                     ? Theme.accent
                                     : Color(.secondaryLabel))
                    .frame(width: 24, alignment: .center)
                RemoteCoverView(url: track.coverURL, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(qHans(track.displayTitle))
                        .font(.subheadline)
                        .foregroundStyle(
                            player.currentTrack?.id == track.id
                                ? Theme.accent : Color(.label))
                        .lineLimit(1)
                    Text(qHans(track.displayAlbum))
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                        .lineLimit(1)
                }
                Spacer()
                if player.currentTrack?.id == track.id {
                    EqualizerBars(isPlaying: player.isPlaying)
                }
                SourceBadge(source: track.effectiveSource)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func playHot(from index: Int) {
        let queue = hotTracks
        guard queue.indices.contains(index) else { return }
        player.play(track: queue[index], in: queue)
    }

    // MARK: 加载(四家并发,谁先回来谁先上屏)

    @MainActor
    private func load(force: Bool) async {
        guard force || !hasLoaded else { return }
        let sources = configuredSources
        loadingSources = Set(sources)
        AppLog.log("歌手页", "加载「\(name)」音源=\(sources.map { $0.label }.joined(separator: "/"))")
        await withTaskGroup(
            of: (TrackSource, SourceContent).self
        ) { group in
            for source in sources {
                group.addTask { @MainActor in
                    (source, await self.loadSource(source))
                }
            }
            for await (source, result) in group {
                content[source] = result
                loadingSources.remove(source)
            }
        }
        hasLoaded = true
    }

    @MainActor
    private func loadSource(_ source: TrackSource) async -> SourceContent {
        switch source {
        case .subsonic:
            async let hot = SubsonicService.artistTopTracks(name: name)
            async let albums = SubsonicService.artistAlbums(
                name: name, artistId: subsonicArtistId)
            async let playlists =
                SubsonicService.artistRelatedPlaylists(name: name)
            let (hotTracks, albumList, playlistList) =
                await (hot, albums, playlists)
            return SourceContent(
                hot: hotTracks.map { $0.playerTrack },
                albums: albumList.map { mediaCard(subsonicAlbum: $0) },
                playlists: playlistList.map {
                    mediaCard(subsonicPlaylist: $0)
                },
                coverURL: hotTracks.first?.coverURL
                    ?? albumList.first?.coverURL)
        case .qobuz:
            async let hot = qobuz.artistTopTracks(name: name)
            async let albums = qobuz.artistAlbums(
                name: name, artistId: qobuzArtistId)
            async let playlists = qobuz.artistRelatedPlaylists(name: name)
            let (hotTracks, albumList, playlistList) =
                await (hot, albums, playlists)
            let qobuzRef = qobuz
            return SourceContent(
                hot: hotTracks.map { qPlayerTrack(from: $0) },
                albums: albumList.map {
                    mediaCard(qobuzAlbum: $0, qobuz: qobuzRef)
                },
                playlists: playlistList.map {
                    mediaCard(qobuzPlaylist: $0, qobuz: qobuzRef)
                },
                coverURL: hotTracks.first?.album?.image?.bestURL
                    ?? albumList.first?.image?.bestURL)
        case .tidal:
            async let hot = TidalService.artistTopTracks(
                name: name, artistId: tidalArtistId)
            async let albums = TidalService.artistAlbums(
                name: name, artistId: tidalArtistId)
            async let playlists =
                TidalService.artistRelatedPlaylists(name: name)
            let (hotTracks, albumList, playlistList) =
                await (hot, albums, playlists)
            return SourceContent(
                hot: hotTracks.map { $0.playerTrack },
                albums: albumList.map { mediaCard(tidalAlbum: $0) },
                playlists: playlistList.map {
                    mediaCard(tidalPlaylist: $0)
                },
                coverURL: hotTracks.first?.coverURL
                    ?? albumList.first?.coverURL)
        case .deezer:
            async let hot = DeezerService.artistTopTracks(
                name: name, artistId: deezerArtistId)
            async let albums = DeezerService.artistAlbums(
                name: name, artistId: deezerArtistId)
            async let playlists =
                DeezerService.artistRelatedPlaylists(name: name)
            let (hotTracks, albumList, playlistList) =
                await (hot, albums, playlists)
            return SourceContent(
                hot: hotTracks.map { $0.playerTrack },
                albums: albumList.map { mediaCard(deezerAlbum: $0) },
                playlists: playlistList.map {
                    mediaCard(deezerPlaylist: $0)
                },
                coverURL: hotTracks.first?.coverURL
                    ?? albumList.first?.coverURL)
        case .local:
            return SourceContent()
        }
    }
}

// MARK: - 底部专辑栏(本地 + 四音源推荐专辑)

struct AlbumBrowseView: View {
    @EnvironmentObject var library: LibraryManager
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var subsonic: SubsonicStore
    @EnvironmentObject var extra: ExtraSourceStore

    @State private var privateAlbums: [MediaCardItem] = []
    @State private var qobuzNew: [QSearchAlbumItem] = []
    @State private var qobuzHot: [QSearchAlbumItem] = []
    @State private var tidalAlbums: [MediaCardItem] = []
    @State private var deezerAlbums: [MediaCardItem] = []
    @State private var isLoading = false
    @State private var hasLoaded = false

    private var localAlbums: [MediaCardItem] {
        let grouped = Dictionary(grouping: library.tracks, by: { $0.album })
        return grouped.map { name, tracks in
            MediaCardItem(
                id: "local-album:\(name)",
                title: name.isEmpty ? "未知专辑" : name,
                subtitle: "\(tracks.first?.displayArtist ?? "") · \(tracks.count) 首",
                coverURL: tracks.first?.coverURL,
                source: .local,
                coverData: tracks.first?.coverData,
                loadTracks: { tracks })
        }
        .sorted { $0.title.localizedStandardCompare($1.title)
            == .orderedAscending }
    }

    var body: some View {
        List {
            if !localAlbums.isEmpty {
                header("本地专辑", "\(localAlbums.count) 张",
                       allLink: AnyView(LocalAlbumListView()))
                MediaCardRow(items: Array(localAlbums.prefix(20)))
                    .discoverRowStyle()
            }
            if subsonic.isConfigured, !privateAlbums.isEmpty {
                header("推荐专辑", "私人服务器 · 最新/常听")
                MediaCardRow(items: privateAlbums)
                    .discoverRowStyle()
            }
            if qobuz.isLoggedIn, !qobuzNew.isEmpty {
                header("新专辑", "Qobuz 官方推荐")
                DiscoverAlbumRow(albums: qobuzNew)
                    .discoverRowStyle()
            }
            if qobuz.isLoggedIn, !qobuzHot.isEmpty {
                header("热门专辑", "Qobuz 大家都在听")
                DiscoverAlbumRow(albums: qobuzHot)
                    .discoverRowStyle()
            }
            if extra.tidalConfigured, !tidalAlbums.isEmpty {
                header("推荐专辑", "Tidal 官方推荐")
                MediaCardRow(items: tidalAlbums)
                    .discoverRowStyle()
            }
            if !deezerAlbums.isEmpty {
                header("热门专辑", "Deezer 官方榜单")
                MediaCardRow(items: deezerAlbums)
                    .discoverRowStyle()
            }
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载各音源专辑…")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if hasLoaded && localAlbums.isEmpty
                        && privateAlbums.isEmpty && qobuzNew.isEmpty
                        && qobuzHot.isEmpty && tidalAlbums.isEmpty
                        && deezerAlbums.isEmpty {
                emptyHint("还没有专辑",
                          "本地拷歌、配置私人服务器或登录 Qobuz/Tidal/Deezer 后,这里会出现各音源推荐专辑。")
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle("专辑")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(force: true) }
        .task { await load(force: false) }
    }

    private func header(_ title: String, _ source: String,
                        allLink: AnyView? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(Color(.label))
            Text(source)
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Spacer()
            if let allLink {
                NavigationLink {
                    allLink
                } label: {
                    Text("全部")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 18)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 6, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func emptyHint(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "square.stack")
                .font(.largeTitle)
                .foregroundStyle(Color(.secondaryLabel))
            Text(title).font(.headline)
                .foregroundStyle(Color(.label))
            Text(detail)
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
                .multilineTextAlignment(.center)
            Button("重新加载") { Task { await load(force: true) } }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @MainActor
    private func load(force: Bool) async {
        guard force || !hasLoaded, !isLoading else { return }
        isLoading = true
        await withTaskGroup(of: Void.self) { group in
            if subsonic.isConfigured {
                group.addTask { @MainActor in
                    let albums = await SubsonicService
                        .recommendedAlbums()
                    if !albums.isEmpty || self.privateAlbums.isEmpty {
                        self.privateAlbums = albums.map {
                            mediaCard(subsonicAlbum: $0)
                        }
                    }
                }
            }
            if qobuz.isLoggedIn {
                group.addTask { @MainActor in
                    async let fresh = self.qobuz
                        .featuredAlbums(type: "new-releases")
                    async let hot = self.qobuz
                        .featuredAlbums(type: "most-streamed")
                    let (freshList, hotList) = await (fresh, hot)
                    if !freshList.isEmpty || self.qobuzNew.isEmpty {
                        self.qobuzNew = freshList
                    }
                    if !hotList.isEmpty || self.qobuzHot.isEmpty {
                        self.qobuzHot = hotList
                    }
                }
            }
            if extra.tidalConfigured {
                group.addTask { @MainActor in
                    let albums = await TidalService.featuredAlbums()
                    if !albums.isEmpty || self.tidalAlbums.isEmpty {
                        self.tidalAlbums = albums.map {
                            mediaCard(tidalAlbum: $0)
                        }
                    }
                }
            }
            group.addTask { @MainActor in
                let albums = await DeezerService.chartAlbums()
                if !albums.isEmpty || self.deezerAlbums.isEmpty {
                    self.deezerAlbums = albums.map {
                        mediaCard(deezerAlbum: $0)
                    }
                }
            }
        }
        isLoading = false
        hasLoaded = true
    }
}

// MARK: - 底部歌手栏(本地 + 私人服务器 + 四音源热门歌手)

struct ArtistBrowseView: View {
    @EnvironmentObject var library: LibraryManager
    @EnvironmentObject var qobuz: QobuzDownloader
    @EnvironmentObject var subsonic: SubsonicStore
    @EnvironmentObject var extra: ExtraSourceStore

    @State private var privateArtists: [ArtistCardItem] = []
    @State private var qobuzArtists: [ArtistCardItem] = []
    @State private var tidalArtists: [ArtistCardItem] = []
    @State private var deezerArtists: [ArtistCardItem] = []
    @State private var isLoading = false
    @State private var hasLoaded = false

    private var localArtists: [ArtistCardItem] {
        let grouped = Dictionary(grouping: library.tracks, by: { $0.artist })
        return grouped.map { name, tracks in
            ArtistCardItem(
                id: "local-artist:\(name)",
                name: name.isEmpty ? "未知歌手" : name,
                subtitle: "\(tracks.count) 首",
                coverURL: tracks.first?.coverURL,
                source: .local,
                coverData: tracks.first?.coverData,
                localTracks: tracks)
        }
        .sorted { $0.localTracks.count > $1.localTracks.count }
    }

    var body: some View {
        List {
            if !localArtists.isEmpty {
                header("本地歌手", "\(localArtists.count) 位",
                       allLink: AnyView(LocalArtistListView()))
                ArtistCardRow(items: Array(localArtists.prefix(20)))
                    .discoverRowStyle()
            }
            if subsonic.isConfigured, !privateArtists.isEmpty {
                header("私人服务器歌手", "按专辑数排")
                ArtistCardRow(items: privateArtists)
                    .discoverRowStyle()
            }
            if qobuz.isLoggedIn, !qobuzArtists.isEmpty {
                header("热门歌手", "Qobuz")
                ArtistCardRow(items: qobuzArtists)
                    .discoverRowStyle()
            }
            if extra.tidalConfigured, !tidalArtists.isEmpty {
                header("热门歌手", "Tidal")
                ArtistCardRow(items: tidalArtists)
                    .discoverRowStyle()
            }
            if !deezerArtists.isEmpty {
                header("热门歌手", "Deezer 官方榜单")
                ArtistCardRow(items: deezerArtists)
                    .discoverRowStyle()
            }
            if isLoading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载各音源歌手…")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if hasLoaded && localArtists.isEmpty
                        && privateArtists.isEmpty && qobuzArtists.isEmpty
                        && tidalArtists.isEmpty && deezerArtists.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.circle")
                        .font(.largeTitle)
                        .foregroundStyle(Color(.secondaryLabel))
                    Text("还没有歌手").font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("本地拷歌、配置私人服务器或登录 Qobuz/Tidal/Deezer 后,这里会出现各音源热门歌手。")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                    Button("重新加载") { Task { await load(force: true) } }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .background(Theme.background)
        .navigationTitle("歌手")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(force: true) }
        .task { await load(force: false) }
    }

    private func header(_ title: String, _ source: String,
                        allLink: AnyView? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(Color(.label))
            Text(source)
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Spacer()
            if let allLink {
                NavigationLink {
                    allLink
                } label: {
                    Text("全部")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 18)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 6, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @MainActor
    private func load(force: Bool) async {
        guard force || !hasLoaded, !isLoading else { return }
        isLoading = true
        await withTaskGroup(of: Void.self) { group in
            if subsonic.isConfigured {
                group.addTask { @MainActor in
                    let artists = await SubsonicService.hotArtists()
                    if !artists.isEmpty || self.privateArtists.isEmpty {
                        self.privateArtists = artists
                    }
                }
            }
            if qobuz.isLoggedIn {
                group.addTask { @MainActor in
                    let artists = await self.qobuz.hotArtists()
                    if !artists.isEmpty || self.qobuzArtists.isEmpty {
                        self.qobuzArtists = artists
                    }
                }
            }
            if extra.tidalConfigured {
                group.addTask { @MainActor in
                    let artists = await TidalService.hotArtists()
                    if !artists.isEmpty || self.tidalArtists.isEmpty {
                        self.tidalArtists = artists
                    }
                }
            }
            group.addTask { @MainActor in
                let artists = await DeezerService.hotArtists()
                if !artists.isEmpty || self.deezerArtists.isEmpty {
                    self.deezerArtists = artists
                }
            }
        }
        isLoading = false
        hasLoaded = true
    }
}
