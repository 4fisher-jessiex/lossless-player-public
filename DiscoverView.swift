import SwiftUI
import DownloaderKit

/// 发现板块数据:Qobuz 官方推荐(新专辑/热门/编辑歌单)+ 网易云、QQ、
/// 酷狗榜单 + Apple Music 热门。
///
/// 性能:以前整个发现区是一个 List 行里塞一个大 VStack(3 个横向滚动
/// + 6 个榜单共 60 行),List 没法回收、进首页要一次性全建出来,
/// 滚动明显掉帧。现在数据放 DiscoverModel,首页把每个板块标题、
/// 每首榜单歌都拆成独立 List 行,逐行懒加载回收;横向卡片用
/// LazyHStack。榜单歌点按 Qobuz 优先:所有榜单歌先去 Qobuz 搜
/// 同名同歌手匹配无损版播,Qobuz 没有/播不了再按兜底链
/// (网易云->QQ->酷狗->咪咕)换其他音源。Apple Music 是 DRM
/// 拿不到音频,同样走这条匹配。Spotify 没有公开免登录榜单接口,不做。
/// 板块接口挂了静默隐藏。
@MainActor
final class DiscoverModel: ObservableObject {
    @Published var newAlbums: [QSearchAlbumItem] = []
    @Published var hotAlbums: [QSearchAlbumItem] = []
    @Published var editorPlaylists: [QSearchPlaylistItem] = []
    @Published var neteaseHot: [ChartTrack] = []
    @Published var neteaseNew: [ChartTrack] = []
    @Published var qqHot: [ChartTrack] = []
    @Published var qqNew: [ChartTrack] = []
    @Published var kugouTop: [ChartTrack] = []
    @Published var appleHot: [ChartTrack] = []
    @Published var isLoading = false
    @Published var hasLoaded = false

    var allEmpty: Bool {
        newAlbums.isEmpty && hotAlbums.isEmpty && editorPlaylists.isEmpty
            && neteaseHot.isEmpty && neteaseNew.isEmpty
            && qqHot.isEmpty && qqNew.isEmpty
            && kugouTop.isEmpty && appleHot.isEmpty
    }

    /// 各板块并发加载,挂了的静默为空;哪个先回来哪个先上屏
    /// (逐个赋值,不等最慢的那个,首页更快有内容)
    func load(qobuz: QobuzDownloader) async {
        guard !isLoading else { return }
        isLoading = true
        async let newAlbumsTask = qobuz.featuredAlbums(type: "new-releases")
        async let hotAlbumsTask = qobuz.featuredAlbums(type: "most-streamed")
        async let playlistsTask = qobuz.featuredPlaylists(type: "editor-picks")
        async let neteaseHotTask = ChartService.netease(playlistId: "3778678")
        async let neteaseNewTask = ChartService.netease(playlistId: "3779629")
        async let qqHotTask = ChartService.qq(topId: "26")
        async let qqNewTask = ChartService.qq(topId: "27")
        async let kugouTask = ChartService.kugou(rankId: "8888")
        async let appleTask = ChartService.appleMusic()
        neteaseHot = await neteaseHotTask
        qqHot = await qqHotTask
        kugouTop = await kugouTask
        newAlbums = await newAlbumsTask
        hotAlbums = await hotAlbumsTask
        editorPlaylists = await playlistsTask
        neteaseNew = await neteaseNewTask
        qqNew = await qqNewTask
        appleHot = await appleTask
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

/// 榜单整单进队列:Qobuz 优先——每首先组装成待匹配的 Qobuz 曲目,
/// 播到时先去 Qobuz 搜同名同歌手匹配无损版;Qobuz 没有/播不了,
/// 播放引擎按兜底链(网易云->QQ->酷狗->咪咕)自动换其他音源。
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
              qualityText: "Qobuz",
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
    /// 榜单来源信息(仅记录出处);点播时一律 Qobuz 优先匹配,
    /// 不用本音源直播
    var source: TrackSource = .qobuz
    var sourceId: String? = nil
    var qualityLabel: String = ""
    var extra: String? = nil
}

/// 网易云 / QQ 音乐公开榜单接口(非官方,失败返回空数组静默隐藏)
enum ChartService {
    private static let browserUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    private static func fetchJSON(_ urlString: String, referer: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        return dict
    }

    /// 网易云榜单:3778678 热歌榜 / 3779629 新歌榜
    static func netease(playlistId: String) async -> [ChartTrack] {
        guard let request = await MultiSourceService.neteaseRequest(
            "https://music.163.com/api/playlist/detail?id=\(playlistId)"),
              let dict = await MultiSourceService.fetchJSON(request),
              let playlist = (dict["result"] as? [String: Any])
                ?? (dict["playlist"] as? [String: Any]),
              let tracks = playlist["tracks"] as? [[String: Any]] else { return [] }
        return tracks.compactMap { item in
            guard let title = item["name"] as? String, !title.isEmpty else { return nil }
            let artists = (item["artists"] as? [[String: Any]])
                ?? (item["ar"] as? [[String: Any]]) ?? []
            let artist = artists.compactMap { $0["name"] as? String }
                .joined(separator: " / ")
            let album = (item["album"] as? [String: Any])
                ?? (item["al"] as? [String: Any]) ?? [:]
            let cover = (album["picUrl"] as? String).flatMap { URL(string: $0) }
            let durationMs = (item["duration"] as? Double)
                ?? (item["dt"] as? Double) ?? 0
            let fee = (item["fee"] as? NSNumber)?.intValue ?? 0
            return ChartTrack(title: title,
                              artist: artist.isEmpty ? "未知歌手" : artist,
                              album: album["name"] as? String ?? "",
                              coverURL: cover,
                              duration: durationMs / 1000,
                              source: .netease,
                              sourceId: (item["id"] as? NSNumber)?.stringValue,
                              qualityLabel: fee == 1 ? "VIP" : "最高320k")
        }
    }

    /// QQ 音乐榜单:26 热歌榜 / 27 新歌榜
    static func qq(topId: String) async -> [ChartTrack] {
        let url = "https://c.y.qq.com/v8/fcg-bin/fcg_v8_toplist_cp.fcg"
            + "?topid=\(topId)&format=json&inCharset=utf-8&outCharset=utf-8"
            + "&notice=0&platform=h5&needNewCode=1&tpl=3&page=detail&type=top"
        guard let request = await MultiSourceService.qqRequest(url),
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
            let pay = data["pay"] as? [String: Any] ?? [:]
            let isVIP = (pay["payplay"] as? NSNumber)?.intValue == 1
            let has320 = ((data["size320"] as? NSNumber)?.doubleValue ?? 0) > 0
            return ChartTrack(title: title,
                              artist: artist.isEmpty ? "未知歌手" : artist,
                              album: data["albumname"] as? String ?? "",
                              coverURL: cover,
                              duration: data["interval"] as? Double ?? 0,
                              source: .qq,
                              sourceId: data["songmid"] as? String,
                              qualityLabel: isVIP ? "VIP" : (has320 ? "最高320k" : "128k"))
        }
    }

    /// 酷狗榜单:8888 = TOP500
    static func kugou(rankId: String) async -> [ChartTrack] {
        let url = "https://mobilecdn.kugou.com/api/v3/rank/song"
            + "?version=9108&ranktype=1&plat=0&pagesize=30&area_code=1"
            + "&page=1&rankid=\(rankId)&with_res_tag=0"
        guard let dict = await fetchJSON(url, referer: "https://www.kugou.com/"),
              let data = dict["data"] as? [String: Any],
              let info = data["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { item in
            guard let track = MultiSourceService.kugouTrack(from: item)
            else { return nil }
            return ChartTrack(title: track.title,
                              artist: track.artist,
                              album: track.album,
                              coverURL: track.coverURL,
                              duration: track.duration,
                              source: .kugou,
                              sourceId: track.sourceId,
                              qualityLabel: track.qualityLabel,
                              extra: track.extra)
        }
    }

    /// Apple Music 热门歌曲(iTunes RSS 公开 feed,中国区)。
    /// Apple Music 音频是 DRM 加密拿不到文件,这里只同步榜单,
    /// 点歌走兜底链去其他音源搜同名同歌手匹配播放。
    static func appleMusic() async -> [ChartTrack] {
        let url = "https://rss.marketingtools.apple.com/api/v2/cn/music"
            + "/most-played/25/songs.json"
        guard let dict = await fetchJSON(url, referer: "https://music.apple.com/"),
              let feed = dict["feed"] as? [String: Any],
              let results = feed["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { item in
            guard let title = item["name"] as? String, !title.isEmpty
            else { return nil }
            var cover: URL?
            if let art = item["artworkUrl100"] as? String {
                cover = URL(string: art.replacingOccurrences(
                    of: "100x100", with: "300x300"))
            }
            return ChartTrack(title: title,
                              artist: item["artistName"] as? String ?? "未知歌手",
                              album: "",
                              coverURL: cover,
                              duration: 0,
                              source: .qobuz,
                              sourceId: nil,
                              qualityLabel: "其他音源匹配")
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
