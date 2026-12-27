// DownloaderKit 模块:共享曲目模型(播放器与下载器共用,故随模块走)
import Foundation
import UIKit

/// 音源:本地文件 / Qobuz / 网易云 / QQ 音乐 / 酷狗 / 咪咕 /
/// 私人服务器(Subsonic/Navidrome,自己的歌)。
/// Spotify、Apple Music 是 DRM 加密拿不到音频文件,不做音源,
/// 只在发现页做榜单同步后去其他音源匹配播放;汽水音乐没有公开接口,做不了。
public enum TrackSource: String, CaseIterable {
    case local
    case qobuz
    case netease
    case qq
    case kugou
    case migu
    case subsonic

    public var label: String {
        switch self {
        case .local: return "本地"
        case .qobuz: return "Qobuz"
        case .netease: return "网易云"
        case .qq: return "QQ音乐"
        case .kugou: return "酷狗"
        case .migu: return "咪咕"
        case .subsonic: return "私人服务器"
        }
    }

    /// 走多音源管线边下边播的在线音源(下载/缓存/纯流三模式、
    /// 已下载标记、队列混排都复用 MultiSourceStore)。
    /// 私人服务器也算:stream 接口拿原始文件,落点逻辑和多音源一致。
    public var isMultiSource: Bool {
        switch self {
        case .netease, .qq, .kugou, .migu, .subsonic: return true
        case .local, .qobuz: return false
        }
    }

    /// 播不了时自动换源的顺序:Qobuz 优先(无损),再依次其他家。
    /// 很多歌某一家没版权,五家轮着找,总有一家能播。
    /// 私人服务器不进兜底链:不拿自己曲库去匹配榜单歌
    /// (服务器没开还会白等超时);但服务器歌播不了时,
    /// 会按这个顺序去其他音源找同名歌。
    public static let fallbackOrder: [TrackSource] =
        [.qobuz, .netease, .qq, .kugou, .migu]
}

/// 一首歌曲:本地文件,或云端曲目(还没下载,边下边播)
public struct Track: Identifiable, Hashable {
    public var id: String {
        if let sourceId, effectiveSource != .local {
            return "\(effectiveSource.rawValue):\(sourceId)"
        }
        if let qobuzId { return "qobuz:\(qobuzId)" }
        return url.path
    }
    /// 本地文件路径;云端曲目是占位 URL(qobuz://pending/…、netease://… 等),
    /// 下载缓存完成后由播放引擎换成本地文件路径
    public var url: URL
    public var title: String
    public var artist: String
    public var album: String
    public var duration: TimeInterval
    public var coverData: Data?
    public var embeddedLyrics: String?
    /// 音质信息,如 "FLAC 24bit/192kHz"、"网易云 · 320kbps"
    public var qualityText: String
    /// Qobuz 曲目 id;nil = 非 Qobuz 歌。榜单歌点播时先为 nil,
    /// 播放前自动去 Qobuz 搜同名同歌手匹配后填上
    public var qobuzId: String? = nil
    /// 云端封面图地址(搜索结果/榜单带图时用,本地无封面数据时显示)
    public var coverURL: URL? = nil
    /// 音源;nil 时按 qobuzId 推断(有 qobuzId 是 Qobuz,否则本地),
    /// 兼容旧构造点
    public var source: TrackSource? = nil
    /// 音源内的曲目 id:网易云歌曲 id / QQ songmid / 酷狗 hash /
    /// 咪咕 contentId / Qobuz id / Subsonic 歌曲 id
    public var sourceId: String? = nil
    /// 音源附加参数:酷狗拿播放地址要 album_id,存在这里;
    /// 私人服务器存文件后缀(flac/mp3…),下载落盘定扩展名用
    public var sourceExtra: String? = nil

    public init(url: URL, title: String, artist: String, album: String,
                duration: TimeInterval, coverData: Data?,
                embeddedLyrics: String?, qualityText: String,
                qobuzId: String? = nil, coverURL: URL? = nil,
                source: TrackSource? = nil, sourceId: String? = nil,
                sourceExtra: String? = nil) {
        self.url = url
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.coverData = coverData
        self.embeddedLyrics = embeddedLyrics
        self.qualityText = qualityText
        self.qobuzId = qobuzId
        self.coverURL = coverURL
        self.source = source
        self.sourceId = sourceId
        self.sourceExtra = sourceExtra
    }

    /// 显示兜底:标题/歌手/专辑为空或纯空格时绝不显示空白
    /// (私人服务器等音源偶有空字段)。本地文件用文件名兜底。
    public var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if url.isFileURL {
            let f = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !f.isEmpty { return f }
        }
        return "未知歌曲"
    }
    public var displayArtist: String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知歌手" : a
    }
    public var displayAlbum: String {
        let a = album.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知专辑" : a
    }

    public var effectiveSource: TrackSource {
        if let source { return source }
        return qobuzId != nil ? .qobuz : .local
    }

    /// 还没落到本地文件的云端曲目
    public var isCloud: Bool { !url.isFileURL }

    public var coverImage: UIImage? {
        guard let coverData else { return nil }
        return UIImage(data: coverData)
    }

    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
    // == 要包含封面/专辑等可变字段,否则联网补全后 onChange(tracks) 不触发
    public static func == (lhs: Track, rhs: Track) -> Bool {
        lhs.id == rhs.id
            && lhs.url == rhs.url
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.album == rhs.album
            && lhs.coverData == rhs.coverData
            && lhs.coverURL == rhs.coverURL
            && lhs.source == rhs.source
            && lhs.sourceId == rhs.sourceId
            && lhs.qualityText == rhs.qualityText
    }
}

public enum RepeatMode: Int, CaseIterable {
    case off = 0
    case all = 1
    case one = 2

    public var iconName: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

public func formatTime(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    public let total = Int(seconds.rounded())
    public let m = total / 60
    public let s = total % 60
    return String(format: "%d:%02d", m, s)
}
