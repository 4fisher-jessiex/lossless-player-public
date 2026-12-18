import SwiftUI

/// 发现板块:只留四个音源的官网歌单和推荐——
/// 私人服务器(最新入库/随机专辑)、Qobuz(新专辑/热门/
/// 编辑精选)、Tidal(官方推荐歌单,没登录不显示)、
/// Deezer(官方热门单曲榜+热门歌单,公开接口没填 ARL
/// 也显示)。官方推荐多英文,另加中文板块排在前面:
/// 私人服务器华语专辑、Qobuz/Tidal/Deezer 中文歌单
/// (华语关键词搜歌单筛出来的)。点歌走各自音源播放,
/// 不再有 QQ 榜单。
///
/// 性能:数据放 DiscoverModel,首页把每个板块标题、每首
/// 榜单歌都拆成独立 List 行,逐行懒加载回收;横向卡片
/// 用 LazyHStack。板块接口挂了静默隐藏。
@MainActor
final class DiscoverModel: ObservableObject {
    @Published var privateNewest: [SubsonicService.Album] = []
    @Published var privateRandom: [SubsonicService.Album] = []
    @Published var newAlbums: [QSearchAlbumItem] = []
    @Published var hotAlbums: [QSearchAlbumItem] = []
    @Published var editorPlaylists: [QSearchPlaylistItem] = []
    @Published var tidalPlaylists: [TidalService.Playlist] = []
    @Published var deezerChart: [SourceTrack] = []
    @Published var deezerPlaylists: [DeezerService.Playlist] = []
    // 中文板块(排在英文官方推荐前面)
    @Published var privateChinese: [SubsonicService.Album] = []
    @Published var qobuzChinese: [QSearchPlaylistItem] = []
    @Published var tidalChinese: [TidalService.Playlist] = []
    @Published var deezerChinese: [DeezerService.Playlist] = []
    @Published var isLoading = false
    @Published var hasLoaded = false
    /// 正在刷新的板块(标题旁刷新按钮转圈/禁用)
    @Published var refreshing: Set<Section> = []

    enum Section: Hashable, CaseIterable {
        case privateNewest, privateRandom
        case qobuzNew, qobuzHot, qobuzEditor
        case tidal, deezerChart, deezerPlaylists
        case privateChinese, qobuzChinese
        case tidalChinese, deezerChinese
    }

    var allEmpty: Bool {
        privateNewest.isEmpty && privateRandom.isEmpty
            && newAlbums.isEmpty && hotAlbums.isEmpty
            && editorPlaylists.isEmpty && tidalPlaylists.isEmpty
            && deezerChart.isEmpty && deezerPlaylists.isEmpty
            && privateChinese.isEmpty && qobuzChinese.isEmpty
            && tidalChinese.isEmpty && deezerChinese.isEmpty
    }

    /// 各板块并发加载,挂了的静默为空;哪个先回来哪个先上屏
    /// (逐个赋值,不等最慢的那个,首页更快有内容)。
    /// 私人服务器没配置/Tidal 没登录时对应接口直接空。
    /// force=true 是下拉刷新:正在加载也重新拉一遍四音源,
    /// 且等全部拉完才返回(下拉转圈才不会提前结束)。
    func load(qobuz: QobuzDownloader, force: Bool = false) async {
        guard force || !isLoading else { return }
        isLoading = true
        await withTaskGroup(of: Void.self) { group in
            for section in Section.allCases {
                group.addTask { @MainActor in
                    await self.fetch(section, qobuz: qobuz)
                }
            }
        }
        isLoading = false
        hasLoaded = true
    }

    /// 单个板块刷新(标题旁按钮):只重拉这一块,不动其他板块
    func refresh(_ section: Section, qobuz: QobuzDownloader) async {
        guard !refreshing.contains(section) else { return }
        await fetch(section, qobuz: qobuz)
    }

    private func fetch(_ section: Section,
                       qobuz: QobuzDownloader) async {
        guard !refreshing.contains(section) else { return }
        refreshing.insert(section)
        defer { refreshing.remove(section) }
        // 刷新失败接口返回空:已有内容时保留旧的,别让板块
        // 因为一次网络抖动整块消失;首次加载为空照常赋值。
        switch section {
        case .privateNewest:
            let value = await Self.privateAlbums(type: "newest")
            if !value.isEmpty || privateNewest.isEmpty {
                privateNewest = value
            }
        case .privateRandom:
            let value = await Self.privateAlbums(type: "random")
            if !value.isEmpty || privateRandom.isEmpty {
                privateRandom = value
            }
        case .qobuzNew:
            let value = await qobuz.featuredAlbums(type: "new-releases")
            if !value.isEmpty || newAlbums.isEmpty { newAlbums = value }
        case .qobuzHot:
            let value = await qobuz.featuredAlbums(type: "most-streamed")
            if !value.isEmpty || hotAlbums.isEmpty { hotAlbums = value }
        case .qobuzEditor:
            let value = await qobuz.featuredPlaylists(type: "editor-picks")
            if !value.isEmpty || editorPlaylists.isEmpty {
                editorPlaylists = value
            }
        case .tidal:
            let value = await TidalService.featuredPlaylists()
            if !value.isEmpty || tidalPlaylists.isEmpty {
                tidalPlaylists = value
            }
        case .deezerChart:
            let value = await DeezerService.chartTracks()
            if !value.isEmpty || deezerChart.isEmpty {
                deezerChart = value
            }
        case .deezerPlaylists:
            let value = await DeezerService.chartPlaylists()
            if !value.isEmpty || deezerPlaylists.isEmpty {
                deezerPlaylists = value
            }
        case .privateChinese:
            let value = (try? await SubsonicService
                .chineseAlbums()) ?? []
            if !value.isEmpty || privateChinese.isEmpty {
                privateChinese = value
            }
        case .qobuzChinese:
            let value = await qobuz.chinesePlaylists()
            if !value.isEmpty || qobuzChinese.isEmpty {
                qobuzChinese = value
            }
        case .tidalChinese:
            let value = await TidalService.chinesePlaylists()
            if !value.isEmpty || tidalChinese.isEmpty {
                tidalChinese = value
            }
        case .deezerChinese:
            let value = await DeezerService.chinesePlaylists()
            if !value.isEmpty || deezerChinese.isEmpty {
                deezerChinese = value
            }
        }
    }

    private static func privateAlbums(type: String)
        async -> [SubsonicService.Album] {
        (try? await SubsonicService.albums(type: type, size: 20)) ?? []
    }
}

// MARK: - 发现行(首页 List 逐行拼装)

/// 板块标题行
struct DiscoverHeaderRow: View {
    let title: String
    let source: String
    var onPlayAll: (() -> Void)? = nil
    var isRefreshing = false
    var onRefresh: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(Color(.label))
            Text(source)
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Spacer()
            if let onRefresh {
                Button(action: onRefresh) {
                    if isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.bold())
                            .foregroundStyle(Theme.accent)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isRefreshing)
                .accessibilityLabel("刷新\(title)")
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
            }
            if let onPlayAll {
                Button(action: onPlayAll) {
                    Label("播放全部", systemImage: "play.fill")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 18)
    }
}

/// 专辑横向卡片行(LazyHStack,滑到哪建到哪)
struct DiscoverAlbumRow: View {
    let albums: [QSearchAlbumItem]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(albums) { album in
                    NavigationLink {
                        QAlbumDetailView(albumId: album.id,
                                         title: album.title ?? album.id,
                                         artistName: album.artist?.name ?? "")
                    } label: {
                        DiscoverCard(coverURL: album.image?.bestURL,
                                     title: qHans(album.title ?? album.id),
                                     subtitle: qHans(album.artist?.name ?? ""))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .onAppear {
            CoverImageCache.prefetch(
                urls: albums.map { $0.image?.bestURL }, size: 144)
        }
    }
}

/// Qobuz 歌单横向卡片行
struct DiscoverPlaylistRow: View {
    let playlists: [QSearchPlaylistItem]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(playlists) { playlist in
                    NavigationLink {
                        QPlaylistDetailView(playlistId: playlist.id,
                                            name: playlist.name ?? playlist.id)
                    } label: {
                        DiscoverCard(
                            coverURL: playlist.coverURL,
                            title: qHans(playlist.name ?? playlist.id),
                            subtitle: playlist.tracksCount.map { "\($0) 首" } ?? "歌单")
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .onAppear {
            CoverImageCache.prefetch(
                urls: playlists.map { $0.coverURL }, size: 144)
        }
    }
}

/// 私人服务器专辑横向卡片行(最新入库/随机)
struct DiscoverPrivateAlbumRow: View {
    let albums: [SubsonicService.Album]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(albums) { album in
                    NavigationLink {
                        SubsonicAlbumView(album: album)
                    } label: {
                        DiscoverCard(coverURL: album.coverURL,
                                     title: album.name,
                                     subtitle: album.artist)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .onAppear {
            CoverImageCache.prefetch(
                urls: albums.map { $0.coverURL }, size: 144)
        }
    }
}

/// Tidal/Deezer 官方歌单横向卡片行,点进歌单详情
struct DiscoverSourcePlaylistRow: View {
    struct Item: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let coverURL: URL?
        let loadTracks: () async -> [SourceTrack]
    }
    let items: [Item]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(items) { item in
                    NavigationLink {
                        SourcePlaylistDetailView(item: item)
                    } label: {
                        DiscoverCard(coverURL: item.coverURL,
                                     title: item.title,
                                     subtitle: item.subtitle)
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

/// Tidal/Deezer 官方歌单详情:曲目列表,点歌走该音源播放
struct SourcePlaylistDetailView: View {
    @EnvironmentObject var player: PlayerEngine
    let item: DiscoverSourcePlaylistRow.Item
    @State private var tracks: [SourceTrack] = []
    @State private var isLoading = false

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
                        Text("\(tracks.count) 首")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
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
            } else if tracks.isEmpty {
                Text("曲目没加载出来,下拉或返回重试。")
                    .font(.subheadline)
                    .foregroundStyle(Color(.secondaryLabel))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(Array(tracks.enumerated()),
                        id: \.element.id) { index, track in
                    SourceTrackRow(item: track) {
                        play(from: index)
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
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            tracks = await item.loadTracks()
            isLoading = false
        }
    }

    private func play(from index: Int) {
        guard tracks.indices.contains(index) else { return }
        let queue = tracks.map { $0.playerTrack }
        player.play(track: tracks[index].playerTrack, in: queue)
    }
}

/// 官方榜单单曲行(独立 List 行,逐行回收),点歌走该音源
struct ChartTrackRow: View {
    let rank: Int
    let item: SourceTrack
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                Text("\(rank)")
                    .font(.subheadline.bold().monospacedDigit())
                    .foregroundStyle(rank <= 3 ? Theme.accent : Color(.secondaryLabel))
                    .frame(width: 24, alignment: .center)
                RemoteCoverView(url: item.coverURL, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayTitle)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                        .lineLimit(1)
                    Text(item.displayArtist)
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "play.circle")
                    .font(.title3)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 榜单整单进队列,点哪首从哪首播(走各自音源)
@MainActor
func playSourceTracks(_ tracks: [SourceTrack], from index: Int,
                      player: PlayerEngine) {
    guard tracks.indices.contains(index) else { return }
    let queue = tracks.map { $0.playerTrack }
    player.play(track: tracks[index].playerTrack, in: queue)
}

/// 发现页横向卡片:封面 + 歌名/歌手两行截断。
/// 不用实时阴影(滚动时逐卡算阴影很掉帧),改细描边,观感一样干净。
struct DiscoverCard: View {
    let coverURL: URL?
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RemoteCoverView(url: coverURL, size: 144)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Theme.separator, lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.bold())
                    .foregroundStyle(Color(.label))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
                    .lineLimit(1)
            }
            .frame(width: 144, alignment: .leading)
        }
    }
}

/// 远程封面图(带占位),圆角统一 12。走 CoverImageCache
/// 降采样+内存缓存,不用 AsyncImage(反复全尺寸解码掉帧)。
struct RemoteCoverView: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        Group {
            if let url {
                CachedRemoteCover(url: url, size: size)
            } else {
                CoverPlaceholder()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(
                        cornerRadius: min(12, size * 0.14)))
            }
        }
    }
}

extension View {
    /// 横向卡片行在首页 List 里的行样式:无内边距、无分隔线
    func discoverRowStyle() -> some View {
        self
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}
