import Foundation
import UIKit

/// 音源优先级设置:私人服务器优先(默认)/ Qobuz 优先。
/// 存 UserDefaults,搜索分区顺序、换源兜底链、榜单点歌
/// 匹配顺序都按它排,改完立即生效。
enum SourcePriority: String, CaseIterable {
    case subsonicFirst = "subsonic_first"
    case qobuzFirst = "qobuz_first"

    static let defaultsKey = "source_priority"

    static var current: SourcePriority {
        get {
            let raw = UserDefaults.standard.string(forKey: defaultsKey)
            return raw.flatMap(SourcePriority.init(rawValue:)) ?? .subsonicFirst
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    /// 在线音源按优先级排好的顺序
    var orderedSources: [TrackSource] {
        switch self {
        case .subsonicFirst: return [.subsonic, .qobuz]
        case .qobuzFirst: return [.qobuz, .subsonic]
        }
    }

    var label: String {
        switch self {
        case .subsonicFirst: return "私人服务器优先"
        case .qobuzFirst: return "Qobuz 优先"
        }
    }
}

/// 中文歌单筛选:四音源官方推荐多是英文,发现页另开
/// 中文板块——按华语关键词搜歌单,再用标题筛一遍,
/// 只留中文/华语相关的,免得搜回来一堆无关英文单。
enum ChinesePlaylist {
    /// 各源搜歌单用的关键词(顺序即相关性优先顺序)
    static let keywords = ["华语流行", "国语", "中文歌单", "Mandopop"]

    static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value)
                || (0x3400...0x4DBF).contains($0.value)
        }
    }

    /// 标题(或副标题/描述)算不算中文歌单:
    /// 带汉字,或英文标题里明说华语/Mandopop/C-Pop 等
    static func matches(_ texts: String?...) -> Bool {
        let joined = texts.compactMap { $0 }.joined(separator: " ")
        if containsCJK(joined) { return true }
        let lower = joined.lowercased()
        return ["mandopop", "c-pop", "cpop", "cantopop",
                "chinese", "mandarin", "cantonese",
                "taiwan", "hong kong"].contains {
            lower.contains($0)
        }
    }

    /// 排序分:中文标题最靠前,其次英文华语单
    static func score(_ title: String) -> Int {
        containsCJK(title) ? 0 : 1
    }
}

/// 音源:本地文件 / 私人服务器(Subsonic/Navidrome,自己的歌)/
/// Qobuz / Tidal / Deezer(后三家无损,填自己账号凭证才出现)。
/// 私人服务器与 Qobuz 的先后由 SourcePriority 设置决定
/// (默认私人服务器优先),其后依次 Tidal、Deezer。
/// 发现页只留这四家的官网歌单/推荐。Spotify 按 wf 要求不加。
enum TrackSource: String, CaseIterable {
    case local
    case subsonic
    case qobuz
    case tidal
    case deezer

    var label: String {
        switch self {
        case .local: return "本地"
        case .subsonic: return "私人服务器"
        case .qobuz: return "Qobuz"
        case .tidal: return "Tidal"
        case .deezer: return "Deezer"
        }
    }

    /// 走边下边播管线(下载/缓存/纯流三模式、已下载标记、
    /// 队列混排都复用 MultiSourceStore)的音源:私人服务器、
    /// Tidal、Deezer。Deezer 文件是加密的,下完解密再播。
    var isMultiSource: Bool {
        self == .subsonic || self == .tidal || self == .deezer
    }

    /// 播不了时自动换源的顺序:私人服务器/Qobuz 按音源
    /// 优先级设置排,其后 Tidal、Deezer。没填凭证的家
    /// 搜索匹配会直接跳过。都试完才报错提示。
    static var fallbackOrder: [TrackSource] {
        SourcePriority.current.orderedSources + [.tidal, .deezer]
    }
}

/// 播放页格式信息:格式/采样率/位深/比特率/文件大小,
/// 能拿到多少显示多少(本地探文件、云端取流信息、缓存完
/// 再探本地文件修正)。fileSizeEstimated=true 时大小是估算。
struct AudioFormatInfo: Hashable, Codable {
    var format: String? = nil        // FLAC / MP3 / M4A…
    var sampleRateHz: Int? = nil
    var bitDepth: Int? = nil
    var bitrateKbps: Int? = nil
    var fileSizeBytes: Int64? = nil
    var fileSizeEstimated = false
    var channels: Int? = nil

    var displayLine: String? {
        var parts: [String] = []
        if let format, !format.isEmpty { parts.append(format) }
        if let bitDepth, bitDepth > 0 { parts.append("\(bitDepth)bit") }
        if let sampleRateHz, sampleRateHz > 0 {
            let khz = Double(sampleRateHz) / 1000
            let text = khz.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f", khz)
                : String(format: "%.1f", khz)
            parts.append("\(text)kHz")
        }
        if let bitrateKbps, bitrateKbps > 0 {
            parts.append("\(bitrateKbps)kbps")
        }
        if let channels, channels > 0 {
            parts.append(channels == 1 ? "单声道"
                         : channels == 2 ? "立体声" : "\(channels)声道")
        }
        if let fileSizeBytes, fileSizeBytes > 0 {
            let mb = Double(fileSizeBytes) / 1_048_576
            let size = mb >= 1
                ? String(format: "%.1fMB", mb)
                : String(format: "%.0fKB", Double(fileSizeBytes) / 1024)
            parts.append((fileSizeEstimated ? "约" : "") + size)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 用新信息补齐/覆盖旧信息(云端先有档位信息,
    /// 缓存完探到真实文件再修正大小/采样率)
    func merged(with other: AudioFormatInfo?) -> AudioFormatInfo {
        guard let other else { return self }
        var result = self
        if let v = other.format { result.format = v }
        if let v = other.sampleRateHz { result.sampleRateHz = v }
        if let v = other.bitDepth { result.bitDepth = v }
        if let v = other.bitrateKbps { result.bitrateKbps = v }
        if let v = other.fileSizeBytes {
            result.fileSizeBytes = v
            result.fileSizeEstimated = other.fileSizeEstimated
        }
        if let v = other.channels { result.channels = v }
        return result
    }
}

/// 一首歌曲:本地文件,或云端曲目(还没下载,边下边播)
struct Track: Identifiable, Hashable {
    var id: String {
        if let sourceId, effectiveSource != .local {
            return "\(effectiveSource.rawValue):\(sourceId)"
        }
        if let qobuzId { return "qobuz:\(qobuzId)" }
        return url.path
    }
    /// 本地文件路径;云端曲目是占位 URL(qobuz://pending/…、subsonic://… 等),
    /// 下载缓存完成后由播放引擎换成本地文件路径
    var url: URL
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var coverData: Data?
    var embeddedLyrics: String?
    /// 音质信息,如 "FLAC 24bit/192kHz"、"私人服务器 · FLAC"
    var qualityText: String
    /// Qobuz 曲目 id;nil = 非 Qobuz 歌。榜单歌点播时先为 nil,
    /// 播放前按兜底链搜同名同歌手匹配后填上
    var qobuzId: String? = nil
    /// 云端封面图地址(搜索结果/榜单带图时用,本地无封面数据时显示)
    var coverURL: URL? = nil
    /// 音源;nil 时按 qobuzId 推断(有 qobuzId 是 Qobuz,否则本地),
    /// 兼容旧构造点
    var source: TrackSource? = nil
    /// 音源内的曲目 id:Qobuz id / Subsonic 歌曲 id
    var sourceId: String? = nil
    /// 音源附加参数:私人服务器存文件后缀(flac/mp3…),下载落盘定扩展名用
    var sourceExtra: String? = nil
    /// 格式/采样率/位深/比特率/大小(播放页显示)
    var formatInfo: AudioFormatInfo? = nil

    /// 显示兜底:标题/歌手/专辑为空或纯空格时绝不显示空白
    /// (私人服务器等音源偶有空字段)。本地文件用文件名兜底。
    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if url.isFileURL {
            let f = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !f.isEmpty { return f }
        }
        return "未知歌曲"
    }
    var displayArtist: String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知歌手" : a
    }
    var displayAlbum: String {
        let a = album.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知专辑" : a
    }

    var effectiveSource: TrackSource {
        if let source { return source }
        return qobuzId != nil ? .qobuz : .local
    }

    /// 还没落到本地文件的云端曲目
    var isCloud: Bool { !url.isFileURL }

    var coverImage: UIImage? {
        guard let coverData else { return nil }
        return UIImage(data: coverData)
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    // == 要包含封面/专辑等可变字段,否则联网补全后 onChange(tracks) 不触发
    static func == (lhs: Track, rhs: Track) -> Bool {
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
            && lhs.formatInfo == rhs.formatInfo
    }
}

enum RepeatMode: Int, CaseIterable {
    case off = 0
    case all = 1
    case one = 2

    var iconName: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

func formatTime(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded())
    let m = total / 60
    let s = total % 60
    return String(format: "%d:%02d", m, s)
}
