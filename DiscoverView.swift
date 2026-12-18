import SwiftUI

/// 发现板块数据:只保留 Qobuz 官方推荐(新专辑/热门/编辑歌单)
/// + QQ 音乐榜单(热歌/新歌)。QQ 只是榜单列表,不是音源:
/// 点歌先去私人服务器、再去 Qobuz 搜同名同歌手匹配播放,
/// 两家都没有就报错提示。
///
/// 性能:以前整个发现区是一个 List 行里塞一个大 VStack,List 没法
/// 回收、进首页要一次性全建出来,滚动明显掉帧。现在数据放
/// DiscoverModel,首页把每个板块标题、每首榜单歌都拆成独立
/// List 行,逐行懒加载回收;横向卡片用 LazyHStack。
/// 板块接口挂了静默隐藏。
@MainActor
final class DiscoverModel: ObservableObject {
    @Published var newAlbums: [QSearchAlbumItem] = []
    @Published var hotAlbums: [QSearchAlbumItem] = []
    @Published var editorPlaylists: [QSearchPlaylistItem] = []
    @Published var qqHot: [ChartTrack] = []
    @Published var qqNew: [ChartTrack] = []
    @Published var isLoading = false
    @Published var hasLoaded = false

    var allEmpty: Bool {
        newAlbums.isEmpty && hotAlbums.isEmpty && editorPlaylists.isEmpty
            && qqHot.isEmpty && qqNew.isEmpty
    }

    /// 各板块并发加载,挂了的静默为空;哪个先回来哪个先上屏
    /// (逐个赋值,不等最慢的那个,首页更快有内容)
    func load(qobuz: QobuzDownloader) async {
        guard !isLoading else { return }
        isLoading = true
        async let newAlbumsTask = qobuz.featuredAlbums(type: "new-releases")
        async let hotAlbumsTask = qobuz.featuredAlbums(type: "most-streamed")
        async let playlistsTask = qobuz.featuredPlaylists(type: "editor-picks")
        async let qqHotTask = ChartService.qq(topId: "26")
        async let qqNewTask = ChartService.qq(topId: "27")
        qqHot = await qqHotTask
        newAlbums = await newAlbumsTask
        hotAlbums = await hotAlbumsTask
        editorPlaylists = await playlistsTask
        qqNew = await qqNewTask
        isLoading = false
        hasLoaded = true
    }
}

// MARK: - 发现行(首页 List 逐行拼装)

/// 板块标题行
struct DiscoverHeaderRow: View {
    let title: String
    let source: String
    var onPlayAll: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(Color(.label))
            Text(source)
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
            Spacer()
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
    }
}

/// 歌单横向卡片行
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
    }
}

/// 榜单单曲行(独立 List 行,逐行回收)
struct ChartTrackRow: View {
    let rank: Int
    let item: ChartTrack
    let isLast: Bool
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
                    Text(item.title)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                        .lineLimit(1)
                    Text(item.artist)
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

/// 榜单整单进队列:每首先组装成待匹配曲目,播到时先去私人
/// 服务器搜同名同歌手匹配自己的歌,没有再去 Qobuz 匹配无损版;
/// 两家都没有就报错提示跳下一首。
@MainActor
func playChartTracks(_ tracks: [ChartTrack], from index: Int,
                     player: PlayerEngine) {
    let queue = tracks.map { item in
        Track(url: URL(string: "qobuz://pending/\(UUID().uuidString)")!,
              title: item.title,
              artist: item.artist,
              album: item.album.isEmpty ? "未知专辑" : item.album,
              duration: item.duration,
              coverData: nil,
              embeddedLyrics: nil,
              qualityText: "私人服务器 / Qobuz",
              qobuzId: nil,
              coverURL: item.coverURL,
              source: .qobuz,
              sourceId: nil)
    }
    guard queue.indices.contains(index) else { return }
    player.play(track: queue[index], in: queue)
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

// MARK: - 榜单数据

struct ChartTrack: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
}

/// QQ 音乐公开榜单接口(非官方,失败返回空数组静默隐藏)。
/// 只是榜单列表,不作音源;请求机型写死 iPhone 16 Pro,
/// 不带任何登录 cookie。
enum ChartService {
    /// QQ 音乐榜单:26 热歌榜 / 27 新歌榜
    static func qq(topId: String) async -> [ChartTrack] {
        let url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg"
            + "?topid=\(topId)&format=json&inCharset=utf-8&outCharset=utf-8"
            + "&notice=0&platform=h5&needNewCode=1&tpl=3&page=detail&type=top"
        guard let request = MultiSourceService.qqRequest(url),
              let dict = await MultiSourceService.fetchJSON(request),
              let songlist = dict["songlist"] as? [[String: Any]] else { return [] }
        return songlist.compactMap { entry in
            guard let data = entry["data"] as? [String: Any],
                  let title = data["songname"] as? String, !title.isEmpty else { return nil }
            let singers = data["singer"] as? [[String: Any]] ?? []
            let artist = singers.compactMap { $0["name"] as? String }
                .joined(separator: " / ")
            var cover: URL?
            if let albummid = data["albummid"] as? String, !albummid.isEmpty {
                cover = URL(string:
                    "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(albummid).jpg")
            }
            return ChartTrack(title: title,
                              artist: artist.isEmpty ? "未知歌手" : artist,
                              album: data["albumname"] as? String ?? "",
                              coverURL: cover,
                              duration: data["interval"] as? Double ?? 0)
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
