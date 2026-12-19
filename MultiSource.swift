import Foundation
import SwiftUI

// MARK: - 私人服务器 / Tidal / Deezer 音源
//
// 在线音源:私人服务器(Subsonic,自己的歌)与 Qobuz(见
// QobuzService)按音源优先级排,其后 Tidal、Deezer(见
// ExtraSources,填自己账号凭证才出现)。网易云/QQ/酷狗/咪咕
// 已全部删除,发现页也只留这四家的官网歌单/推荐。
// Spotify 不加。
// 歌词/封面补全来源(LRCLIB/网易云/QQ 歌词接口,见
// MetadataMatcher)不算音源,保留不动,但不再带任何登录 cookie。

/// QQ 歌词补全请求统一机型:
/// iPhone 16 Pro 写死,不读真机型号。全工程只定义这一处,
/// 别在别处再拼 UA。
enum QQDevice {
    static let modelName = "iPhone 16 Pro"
    /// iPhone 16 Pro 的机型标识
    static let modelIdentifier = "iPhone17,1"
    static let systemVersion = "18_5"
    /// 榜单/歌词用的 Safari UA(iPhone 16 Pro + iOS 18.5)
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS \(systemVersion) like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 "
        + "Mobile/15E148 Safari/604.1"
}

/// 私人服务器搜索结果里的一首歌(统一形状,行组件和队列共用)
struct SourceTrack: Identifiable {
    let source: TrackSource
    let sourceId: String // Subsonic 歌曲 id
    let title: String
    let artist: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
    /// 行内音质标签,如 "FLAC" / "MP3 320k"(实际音质播时再更新)
    let qualityLabel: String
    /// 私人服务器文件后缀(flac/mp3…),下载落盘定扩展名用
    var extra: String? = nil
    /// 格式/采样率/位深/比特率/大小(搜索结果能拿到的先填,
    /// 取流/缓存完再修正)
    var formatInfo: AudioFormatInfo? = nil
    /// 音源内歌手/专辑 id(歌手页、热门歌手聚合用,拿不到为空)
    var artistId: String? = nil
    var albumId: String? = nil

    var id: String { "\(source.rawValue):\(sourceId)" }

    /// 显示兜底:任何字段为空都不显示空白
    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "未知歌曲" : t
    }
    var displayArtist: String {
        let a = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知歌手" : a
    }
    var displayAlbum: String {
        let a = album.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "未知专辑" : a
    }

    var playerTrack: Track {
        Track(url: URL(string: "\(source.rawValue)://track/\(sourceId)")!,
              title: displayTitle,
              artist: displayArtist,
              album: displayAlbum,
              duration: duration,
              coverData: nil,
              embeddedLyrics: nil,
              qualityText: "\(source.label) · \(qualityLabel)",
              qobuzId: nil,
              coverURL: coverURL,
              source: source,
              sourceId: sourceId,
              sourceExtra: extra,
              formatInfo: formatInfo)
    }
}

enum MultiSourceError: Error {
    /// 本音源播不了(播放引擎会按兜底链自动换下一家)
    case unplayable(String)
    case network
}

/// 取流结果类型:直链音频文件,或 HLS 播放列表(Tidal EMU)。
/// 流播两者都给 AVPlayer(HLS 原生支持);下载区别大——
/// 直链单文件下,HLS 要解析 m3u8 拼 init+分段,绝不能把
/// m3u8 本身当音频存(实机 759B 播放列表校验失败)。
enum StreamKind {
    case direct
    case hls
    /// Tidal PKCE 取流的 DASH MPD:AVPlayer 播不了,
    /// 下载侧解析 MPD 拼 init+分段成 .m4a,流播等缓存
    case dash
}

struct StreamInfo {
    let url: URL
    /// 实际音质文字,如 "Tidal · FLAC"
    let quality: String
    /// 落盘扩展名(HLS/DASH 拼接为 m4a)
    let ext: String
    let kind: StreamKind
    /// DASH 的 MPD 原文(manifest 是 base64 内嵌的,没有
    /// 可下载的清单 URL);kind=.dash 时 url 只是占位
    var manifestData: Data? = nil
    /// 取流拿到的真实格式信息(采样率/位深/比特率/估算大小)
    var formatInfo: AudioFormatInfo? = nil
}

struct DownloadPlan {
    let url: URL
    let ext: String
    /// Deezer 加密文件需解密
    let needsDecrypt: Bool
    let kind: StreamKind
    var manifestData: Data? = nil
    var quality: String = ""
    var formatInfo: AudioFormatInfo? = nil
}

enum MultiSourceService {
    static let browserUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    // MARK: 搜索(失败返回 nil,界面静默隐藏该区)

    static func search(_ source: TrackSource, query: String) async -> [SourceTrack]? {
        switch source {
        case .subsonic: return await SubsonicService.search(query: query)
        case .tidal: return await TidalService.search(query: query)
        case .deezer: return await DeezerService.search(query: query)
        case .local, .qobuz: return nil
        }
    }

    /// 换源兜底用:在指定音源搜同名同歌手,挑最像的一首。
    /// 分数门槛和 Qobuz 匹配一致(歌名至少像、总分过线),
    /// 宁可说没找到,也不乱播错歌。没配置/没填凭证的家
    /// 搜索直接返回 nil 跳过;私人服务器连不上时短超时
    /// (6 秒),免得每首榜单歌都白等。
    static func resolveMatch(source: TrackSource, title: String,
                             artist: String) async -> SourceTrack? {
        guard source.isMultiSource else { return nil }
        AppLog.log("换源", "在\(source.label)找「\(title)」- \(artist)")
        let query = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        let results: [SourceTrack]?
        if source == .subsonic {
            results = await SubsonicService.search(query: query, timeout: 6)
        } else {
            results = await search(source, query: query)
        }
        guard let results, !results.isEmpty else {
            AppLog.warn("换源", "\(source.label)没搜到(或没配置/连不上)")
            return nil
        }
        AppLog.log("换源", "\(source.label)搜到 \(results.count) 首,挑最像的")
        var best: (item: SourceTrack, score: Int)?
        for item in results {
            let titleScore = QobuzDownloader.nameScore(item.title, title)
            let artistScore = QobuzDownloader.nameScore(item.artist, artist)
            let score = titleScore * 2 + artistScore
            if best == nil || score > best!.score {
                best = (item, score)
            }
        }
        guard let best,
              QobuzDownloader.nameScore(best.item.title, title) >= 2,
              best.score >= 5 else {
            AppLog.warn("换源", "\(source.label)最像的「\(best?.item.title ?? "?")」分数不够(best=\(best?.score ?? -1)),不乱播")
            return nil
        }
        AppLog.log("换源", "\(source.label)匹配上「\(best.item.title)」- \(best.item.artist)(score=\(best.score))")
        return best.item
    }

    // MARK: 播放地址(流播和下载共用;拿不到抛 unplayable)

    /// 取流结果区分直链/HLS(见 StreamInfo)。
    /// Deezer 文件是加密的,没有可直接流播的地址:抛错让
    /// 播放引擎等下载解密完播本地(纯流模式下到临时目录)。
    static func streamInfo(for track: Track) async throws -> StreamInfo {
        AppLog.log("取流", "\(track.effectiveSource.label)「\(track.title)」")
        switch track.effectiveSource {
        case .subsonic:
            let (url, quality, ext) =
                try await SubsonicService.streamURL(for: track)
            return StreamInfo(url: url, quality: quality, ext: ext,
                              kind: .direct,
                              formatInfo: track.formatInfo)
        case .tidal: return try await TidalService.streamInfo(for: track)
        case .deezer:
            AppLog.log("取流", "Deezer 无直链,等下载解密")
            throw MultiSourceError.unplayable("Deezer 需下载解密后播放")
        case .local, .qobuz:
            throw MultiSourceError.unplayable("不是多音源曲目")
        }
    }

    static func downloadPlan(for track: Track) async throws -> DownloadPlan {
        switch track.effectiveSource {
        case .deezer:
            let info = try await DeezerService.downloadInfo(for: track)
            AppLog.log("下载", "Deezer 计划 ext=\(info.ext) 需解密 \(AppLog.url(info.url))")
            return DownloadPlan(url: info.url, ext: info.ext,
                                needsDecrypt: true, kind: .direct,
                                quality: info.qualityLabel,
                                formatInfo: info.formatInfo)
        case .subsonic, .tidal:
            let info = try await streamInfo(for: track)
            let kindText = info.kind == .hls ? "HLS拼分段"
                : (info.kind == .dash ? "DASH拼分段" : "直链")
            AppLog.log("下载", "\(track.effectiveSource.label) 计划 \(info.quality) kind=\(kindText) ext=\(info.ext) \(AppLog.url(info.url))")
            return DownloadPlan(url: info.url, ext: info.ext,
                                needsDecrypt: false, kind: info.kind,
                                manifestData: info.manifestData,
                                quality: info.quality,
                                formatInfo: info.formatInfo)
        case .local, .qobuz:
            throw MultiSourceError.unplayable("不是多音源曲目")
        }
    }

    // MARK: 歌词(下载落库时顺手存同名 .lrc,拿不到静默)

    static func lyrics(for track: Track) async -> String? {
        switch track.effectiveSource {
        case .subsonic:
            // 服务器自带歌词(同步歌词优先),没有靠联网补全
            return await SubsonicService.lyrics(for: track)
        case .tidal:
            guard let id = track.sourceId else { return nil }
            return await TidalService.lyrics(trackId: id)
        case .deezer:
            guard let id = track.sourceId else { return nil }
            return await DeezerService.lyrics(trackId: id)
        case .local, .qobuz:
            return nil
        }
    }
}

/// fMP4(FLAC in MP4)抽帧:Tidal DASH 分段是 init(moov 里
/// fLaC 采样条目带 dfLa)+ 每段 moof/mdat,mdat 里就是原生
/// FLAC 帧。实机证明把拼接中的 fMP4 直接喂 AVPlayer 不出声:
/// 它按 m4a 渐进文件全量扫描建索引(loader 请求全长、把已喂
/// 数据全消费完再要下一段),8 秒无声,直到拼完切本地才播。
/// 改抽帧拼原生 FLAC 流(fLaC + dfLa 里的 STREAMINFO 等
/// 元数据块 + 各段 mdat 帧)喂 loader,和 Qobuz 直链 FLAC
/// 同一种渐进格式,5% 就能解码出声。缓存文件仍拼 fMP4 落盘。
enum FMP4FLACExtractor {
    /// 从 init 段抠 dfLa,拼原生 FLAC 文件头;不是 FLAC 返回 nil
    static func flacHeader(initData: Data) -> Data? {
        let b = [UInt8](initData)
        guard b.count > 16 else { return nil }
        func u32(_ i: Int) -> Int {
            (Int(b[i]) << 24) | (Int(b[i + 1]) << 16)
                | (Int(b[i + 2]) << 8) | Int(b[i + 3])
        }
        var i = 4
        while i + 4 <= b.count {
            // 找 dfLa box:前 4 字节是 box 大小
            if b[i] == 0x64, b[i + 1] == 0x66,
               b[i + 2] == 0x4C, b[i + 3] == 0x61 {
                let size = u32(i - 4)
                let payloadStart = i + 4
                let payloadEnd = i - 4 + size
                if size >= 8, payloadEnd <= b.count,
                   let header = buildHeader(
                       bytes: b, start: payloadStart, end: payloadEnd) {
                    return header
                }
            }
            i += 1
        }
        return nil
    }

    /// dfLa 是 FullBox:4 字节 version/flags 后跟 FLAC 元数据块
    /// (每块 1 字节 last+type、3 字节长度、数据),首块必是
    /// STREAMINFO(type 0,34 字节)。拼 fLaC + 全部元数据块,
    /// 最后一块置 last 标志。个别实现没 version/flags,两种都试。
    private static func buildHeader(bytes b: [UInt8],
                                    start: Int, end: Int) -> Data? {
        for skip in [4, 0] {
            var pos = start + skip
            var blocks: [(Int, Int)] = [] // (起始, 总长含块头)
            var ok = true
            while pos + 4 <= end {
                let type = b[pos] & 0x7F
                let len = (Int(b[pos + 1]) << 16)
                    | (Int(b[pos + 2]) << 8) | Int(b[pos + 3])
                if blocks.isEmpty, type != 0 || len != 34 {
                    ok = false; break
                }
                guard pos + 4 + len <= end else { ok = false; break }
                blocks.append((pos, 4 + len))
                pos += 4 + len
                if b[blocks[blocks.count - 1].0] & 0x80 != 0 { break }
            }
            guard ok, !blocks.isEmpty else { continue }
            var out = Data("fLaC".utf8)
            for (idx, block) in blocks.enumerated() {
                var chunk = [UInt8](b[block.0..<(block.0 + block.1)])
                if idx == blocks.count - 1 {
                    chunk[0] |= 0x80
                } else {
                    chunk[0] &= 0x7F
                }
                out.append(contentsOf: chunk)
            }
            return out
        }
        return nil
    }

    /// 抽一段里所有 mdat 的载荷(原生 FLAC 帧,按序拼接)
    static func mdatPayload(segment: Data) -> Data {
        let b = [UInt8](segment)
        var out = Data()
        var offset = 0
        while offset + 8 <= b.count {
            var size = (Int(b[offset]) << 24)
                | (Int(b[offset + 1]) << 16)
                | (Int(b[offset + 2]) << 8) | Int(b[offset + 3])
            var header = 8
            if size == 1 {
                guard offset + 16 <= b.count else { break }
                var large: Int64 = 0
                for k in 0..<8 {
                    large = (large << 8) | Int64(b[offset + 8 + k])
                }
                size = Int(min(large, Int64(b.count - offset)))
                header = 16
            } else if size == 0 {
                size = b.count - offset
            }
            guard size >= header else { break }
            let end = min(offset + size, b.count)
            if b[offset + 4] == 0x6D, b[offset + 5] == 0x64,
               b[offset + 6] == 0x61, b[offset + 7] == 0x74,
               end > offset + header {
                out.append(contentsOf: b[(offset + header)..<end])
            }
            offset += size
        }
        return out
    }
}

/// 边缓存边播的喂数通道:DASH/HLS 分段按序拼进 .part 文件,
/// 拼到阈值(约 5%)播放引擎就用 AVAssetResourceLoader 从这个
/// 增长中的文件喂 AVPlayer,不用等整首拼完。下载侧每写一段
/// 更新 writtenBytes 并通知;拼完 finished=true 且文件已改名
/// 成 dest(内容不变,loader 继续读 dest),失败 failed=true。
/// 线程安全:下载在 MainActor、loader 回调在任意队列。
final class ProgressiveFeed: @unchecked Sendable {
    /// 拼接中的 .part 文件;拼完改名后切到 dest
    private(set) var fileURL: URL
    private(set) var estimatedBytes: Int64
    /// 音频扩展名(loader 定 asset 后缀/UTI 用):flac/mp3/m4a…
    let ext: String
    var contentType: String {
        switch ext.lowercased() {
        case "flac": return "org.xiph.flac"
        case "mp3": return "public.mp3"
        case "ogg", "oga": return "org.xiph.ogg-audio"
        case "wav": return "com.microsoft.waveform-audio"
        case "aiff", "aif": return "public.aiff-audio"
        case "aac": return "public.aac-audio"
        default: return "com.apple.m4a-audio"
        }
    }
    private let lock = NSLock()
    private var _writtenBytes: Int64 = 0
    private var _finished = false
    private var _failed = false
    private var _readyFired = false
    private var observers: [() -> Void] = []

    init(partURL: URL, estimatedBytes: Int64, ext: String = "m4a") {
        self.fileURL = partURL
        self.estimatedBytes = estimatedBytes
        self.ext = ext
    }

    /// 响应头拿到真实总长后修正估算(起播阈值跟着准)
    func updateEstimated(_ total: Int64) {
        guard total > 0 else { return }
        lock.withLock { estimatedBytes = total }
    }

    var writtenBytes: Int64 { lock.withLock { _writtenBytes } }
    var isFinished: Bool { lock.withLock { _finished } }
    var isFailed: Bool { lock.withLock { _failed } }

    /// 报给 AVPlayer 的 contentLength:必须是正数全长。
    /// 实机证明未下完报 0 + 顺序读会被直接拒绝
    /// (item failed -11849 Operation Stopped,首喂 2B 就死)。
    /// 有真实总长(Qobuz/Deezer 响应头修正过估算)就报真实值,
    /// 只有估算(Tidal 抽帧 FLAC/私人服务器)就报估算;
    /// 估算缺失或已被写盘超过时按已写外推,绝不报 0、
    /// 也不报已写字节本身(那会被当成文件已到尾)。
    /// 下完后报真实总长收尾。
    var reportedContentLength: Int64 {
        lock.withLock {
            if _finished { return max(_writtenBytes, 1) }
            if estimatedBytes > _writtenBytes { return estimatedBytes }
            return max(_writtenBytes * 4, _writtenBytes + 1_048_576)
        }
    }

    /// 起播阈值:约 5% 估算大小,下限 192KB(够 init+首段
    /// 解析出时长/解码),上限 768KB。估算常按最高档码率算
    /// (Qobuz 按 24/192、Tidal 按 FLAC),实际文件小一截时
    /// 界面进度已过 5% 而阈值还没到,看着像没生效;封顶
    /// 压到 768KB 后任意音源写满约 5% 必触发。估算未知 512KB。
    var readyThreshold: Int64 {
        guard estimatedBytes > 0 else { return 524_288 }
        return min(max(estimatedBytes / 20, 196_608), 786_432)
    }
    var isReady: Bool {
        lock.withLock { _finished || _writtenBytes >= readyThreshold }
    }

    /// 订阅变化(写盘/完成/失败都通知);返回后自己读状态
    func observe(_ handler: @escaping () -> Void) {
        lock.withLock { observers.append(handler) }
    }

    private func notify() {
        let list = lock.withLock { observers }
        for handler in list { handler() }
    }

    /// 下载侧写盘后调用;首次过阈值返回 true(打日志用)
    @discardableResult
    func update(written: Int64) -> Bool {
        var crossed = false
        lock.withLock {
            _writtenBytes = max(_writtenBytes, written)
            if !_readyFired, _writtenBytes >= readyThreshold {
                _readyFired = true
                crossed = true
            }
        }
        notify()
        return crossed
    }

    func finish(destURL: URL, totalBytes: Int64) {
        lock.withLock {
            fileURL = destURL
            _writtenBytes = max(_writtenBytes, totalBytes)
            _finished = true
        }
        notify()
    }

    func fail() {
        lock.withLock { _failed = true }
        notify()
    }

    /// 读一段已拼好的数据;还没拼到返回 nil
    func read(offset: Int64, length: Int) -> Data? {
        let (url, written) = lock.withLock { (fileURL, _writtenBytes) }
        guard offset < written, length > 0,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        let want = min(Int64(length), written - offset)
        return try? handle.read(upToCount: Int(want))
    }
}


/// 直链边下边写 .part 的下载器(私人服务器/Qobuz 直链、
/// Deezer 加密文件共用):data task 数据一到就(经 transform
/// 变换,Deezer 在这里边下边解密)写盘并更新 ProgressiveFeed,
/// 写到约 5% 播放引擎就起播,后台继续下。支持 Range 断点
/// 续下(Qobuz 重试用;服务器不支持 Range 回 200 就从头写)。
/// 25 秒无新数据看门狗取消。delegate 串行队列,transform
/// (解密)不在主线程跑。
final class StreamingFileDownloader: NSObject,
    URLSessionDataDelegate, @unchecked Sendable {
    private let partURL: URL
    private let feed: ProgressiveFeed
    private let transform: ((Data) -> Data)?
    private let finishTransform: (() -> Data)?
    private let onProgress: (Int64, Int64) -> Void
    private let lock = NSLock()
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var expected: Int64 = 0
    private var resumeOffset: Int64 = 0
    private var lastDataAt = Date()
    private var continuation: CheckedContinuation<Int64, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var finished = false

    init(partURL: URL, feed: ProgressiveFeed,
         transform: ((Data) -> Data)? = nil,
         finishTransform: (() -> Data)? = nil,
         onProgress: @escaping (Int64, Int64) -> Void) {
        self.partURL = partURL
        self.feed = feed
        self.transform = transform
        self.finishTransform = finishTransform
        self.onProgress = onProgress
    }

    /// 下到 partURL;resumeOffset>0 时带 Range 续下。
    /// 返回写盘总字节(明文字节)。
    func download(from url: URL, resumeOffset: Int64 = 0) async throws -> Int64 {
        self.resumeOffset = resumeOffset
        written = resumeOffset
        if resumeOffset == 0 {
            try? FileManager.default.removeItem(at: partURL)
        }
        if !FileManager.default.fileExists(atPath: partURL.path) {
            guard FileManager.default.createFile(
                atPath: partURL.path, contents: nil) else {
                throw MultiSourceError.unplayable("临时文件创建失败")
            }
        }
        handle = try FileHandle(forWritingTo: partURL)
        try handle?.seekToEnd()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 900
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self,
                                 delegateQueue: queue)
        self.session = session
        var request = URLRequest(url: url)
        request.setValue(MultiSourceService.browserUA,
                         forHTTPHeaderField: "User-Agent")
        if resumeOffset > 0 {
            request.setValue("bytes=\(resumeOffset)-",
                             forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        self.task = task
        // 看门狗:25 秒无新数据取消
        Task.detached { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self else { return }
                let (done, stalled) = self.lock.withLock {
                    (self.finished,
                     Date().timeIntervalSince(self.lastDataAt) > 25)
                }
                if done { return }
                if stalled {
                    AppLog.warn("下载", "25 秒无新数据,看门狗取消 \(self.partURL.lastPathComponent)")
                    self.task?.cancel()
                    return
                }
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock { continuation = cont }
                task.resume()
            }
        } onCancel: {
            // 点播抢占预缓存时取消:URLSession 任务取消后
            // didCompleteWithError 会把 continuation 收尾
            task.cancel()
        }
    }

    private func complete(_ result: Result<Int64, Error>) {
        let cont: CheckedContinuation<Int64, Error>? = lock.withLock {
            if finished { return nil }
            finished = true
            let c = continuation
            continuation = nil
            return c
        }
        try? handle?.close()
        handle = nil
        session?.finishTasksAndInvalidate()
        session = nil
        switch result {
        case .success(let total): cont?.resume(returning: total)
        case .failure(let error): cont?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else {
            AppLog.error("下载", "直链 HTTP \(status) \(partURL.lastPathComponent)")
            completionHandler(.cancel)
            complete(.failure(MultiSourceError.unplayable(
                "下载 HTTP \(status)")))
            return
        }
        if resumeOffset > 0, status == 200 {
            // 服务器不支持 Range:从头写(内容同一首,feed 字节回退重数)
            AppLog.warn("下载", "服务器不支持断点续下,从头下 \(partURL.lastPathComponent)")
            try? handle?.truncate(atOffset: 0)
            try? handle?.seek(toOffset: 0)
            written = 0
            resumeOffset = 0
        }
        if response.expectedContentLength > 0 {
            expected = resumeOffset + response.expectedContentLength
            feed.updateEstimated(expected)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        lock.withLock { lastDataAt = Date() }
        let plain = transform?(data) ?? data
        guard !plain.isEmpty else { return }
        do {
            try handle?.write(contentsOf: plain)
        } catch {
            task?.cancel()
            complete(.failure(error))
            return
        }
        written += Int64(plain.count)
        if feed.update(written: written) {
            AppLog.log("下载", "已写 \(written)B 过起播阈值(约5%),通知边播 \(partURL.lastPathComponent)")
        }
        onProgress(written, expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            complete(.failure(error))
            return
        }
        if let tail = finishTransform?(), !tail.isEmpty {
            do {
                try handle?.write(contentsOf: tail)
                written += Int64(tail.count)
                feed.update(written: written)
                onProgress(written, expected)
            } catch {
                complete(.failure(error))
                return
            }
        }
        complete(.success(written))
    }
}

// MARK: - 多音源下载/缓存 store(私人服务器 / Tidal / Deezer)
//
// 和 Qobuz 一样的边听三模式落点:下载进 Music 库 / 缓存进 Cache /
// 纯流不存。索引按「音源:id」存,和 Qobuz 的索引分开文件,
// 已下载标记互不干扰。手动下载按钮始终进库。
// 例外:Deezer 文件加密边下边解密 5% 起播,纯流模式下到
// 临时目录播,不进库不进缓存索引,系统自动清理。

@MainActor
final class MultiSourceStore: ObservableObject {
    @Published var downloadedKeys: Set<String> = []
    @Published var downloadFinishedCount = 0
    @Published private(set) var states: [String: QDownloadState] = [:]
    @Published var errorMessage: String?

    private var downloadedFiles: [String: String] = [:]
    private var cachedFiles: [String: String] = [:]
    private var fractions: [String: Double] = [:]
    /// 每首歌最近一次失败的具体原因(哪一步失败),界面提示用
    private(set) var lastFailure: [String: String] = [:]
    private var handlers: [String: [(URL?) -> Void]] = [:]
    /// 进行中的分段拼接喂数通道(DASH/HLS 边缓存边播)
    private var feeds: [String: ProgressiveFeed] = [:]
    private var progressiveHandlers: [String: [(ProgressiveFeed) -> Void]] = [:]

    private struct Job {
        let track: Track
        let cacheOnly: Bool
        /// Deezer 纯流模式:下到临时目录解密播放,不落索引
        var tempOnly: Bool = false
        /// 预缓存下一首(可被点播抢占取消)
        var precache: Bool = false
        var priority: Bool = false
    }
    private var pending: [Job] = []
    private var isProcessing = false
    /// 正在下的任务(点播抢占预缓存用)
    private var activeJob: Job?
    private var activeJobTask: Task<URL, Error>?
    private var activeSession: URLSession?

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    private var musicURL: URL {
        let url = documentsURL.appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var cacheURL: URL {
        let url = documentsURL.appendingPathComponent("Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var downloadedIndexURL: URL {
        documentsURL.appendingPathComponent(".multisource-downloaded.json")
    }
    private var cachedIndexURL: URL {
        documentsURL.appendingPathComponent(".multisource-cache.json")
    }

    init() {
        downloadedFiles = loadIndex(downloadedIndexURL)
        cachedFiles = loadIndex(cachedIndexURL)
        downloadedKeys = Set(downloadedFiles.keys)
    }

    private func loadIndex(_ url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded.filter { _, relPath in
            FileManager.default.fileExists(
                atPath: documentsURL.appendingPathComponent(relPath).path)
        }
    }

    private func saveIndex(_ dict: [String: String], to url: URL) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func record(key: String, fileURL: URL, cacheOnly: Bool) {
        let docPath = documentsURL.path
        let relPath = fileURL.path.hasPrefix(docPath + "/")
            ? String(fileURL.path.dropFirst(docPath.count + 1))
            : fileURL.lastPathComponent
        if cacheOnly {
            cachedFiles[key] = relPath
            saveIndex(cachedFiles, to: cachedIndexURL)
        } else {
            downloadedFiles[key] = relPath
            downloadedKeys.insert(key)
            saveIndex(downloadedFiles, to: downloadedIndexURL)
        }
    }

    func isDownloaded(key: String) -> Bool {
        guard downloadedKeys.contains(key),
              let relPath = downloadedFiles[key] else { return false }
        return FileManager.default.fileExists(
            atPath: documentsURL.appendingPathComponent(relPath).path)
    }

    func queueState(key: String) -> QDownloadState? { states[key] }

    /// 本地已有文件(已下载优先,其次缓存)返回 URL
    func localFileURL(key: String) -> URL? {
        for relPath in [downloadedFiles[key], cachedFiles[key]] {
            guard let relPath else { continue }
            let url = documentsURL.appendingPathComponent(relPath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    func cacheFraction(key: String) -> Double? {
        guard let state = states[key], state == .pending || state == .downloading
        else { return nil }
        return state == .pending ? 0 : (fractions[key] ?? 0)
    }

    /// 清缓存时清掉多音源缓存索引(文件由 Qobuz 层统一删 Cache 目录)
    func clearCacheIndex() {
        cachedFiles = [:]
        saveIndex(cachedFiles, to: cachedIndexURL)
    }

    /// 边听时存歌,落点看边听模式;纯流模式直接返回不存不回调。
    /// 已有本地文件直接回调;已在队列只挂回调不重复下。
    /// forceTemp:纯流模式但音源没法流播(Tidal DASH)时,
    /// 像 Deezer 一样下到临时目录拼完播,不进库不进索引
    func cacheTrack(_ track: Track, mode: StreamCacheMode, priority: Bool,
                    forceTemp: Bool = false,
                    precache: Bool = false,
                    onProgressive: ((ProgressiveFeed) -> Void)? = nil,
                    completion: @escaping (URL?) -> Void) {
        let key = track.id
        if let local = localFileURL(key: key) {
            AppLog.log("下载", "\(track.effectiveSource.label)「\(track.title)」本地已有 \(local.lastPathComponent)")
            completion(local)
            return
        }
        if let onProgressive {
            // 已在拼且过了起播阈值:立刻回调,不用等
            if let feed = feeds[key], feed.isReady {
                onProgressive(feed)
            } else {
                progressiveHandlers[key, default: []].append(onProgressive)
            }
        }
        if mode == .streamOnly {
            // Deezer 需下完解密、Tidal DASH 需拼分段:
            // 纯流模式下到临时目录(边拼边播)
            guard track.effectiveSource == .deezer || forceTemp else { return }
            AppLog.log("下载", "\(track.effectiveSource.label) 纯流模式:下到临时目录处理「\(track.title)」")
            handlers[key, default: []].append(completion)
            enqueue(Job(track: track, cacheOnly: true, tempOnly: true,
                        precache: precache, priority: priority),
                    priority: priority)
            return
        }
        handlers[key, default: []].append(completion)
        enqueue(Job(track: track, cacheOnly: mode == .cache,
                    precache: precache, priority: priority),
                priority: priority)
    }

    /// 当前进行中的喂数通道(播放引擎 tick 兜底轮询用:
    /// 回调万一丢了,缓存过 5% 也能被捞回来起播)
    func progressiveFeed(key: String) -> ProgressiveFeed? {
        feeds[key]
    }

    /// 分段拼接建喂数通道;已过阈值立刻触发等着的回调
    private func makeFeed(key: String, partURL: URL,
                          estimatedBytes: Int64,
                          ext: String = "m4a") -> ProgressiveFeed {
        let feed = ProgressiveFeed(partURL: partURL,
                                   estimatedBytes: estimatedBytes, ext: ext)
        feeds[key] = feed
        feed.observe { [weak self, weak feed] in
            guard let feed, feed.isReady else { return }
            Task { @MainActor in
                guard let self,
                      let list = self.progressiveHandlers.removeValue(
                        forKey: key) else { return }
                for handler in list { handler(feed) }
            }
        }
        return feed
    }

    /// 手动点下载按钮:始终进音乐库
    func downloadSingle(_ track: Track) {
        let key = track.id
        AppLog.log("下载", "手动下载 \(track.effectiveSource.label)「\(track.title)」")
        if isDownloaded(key: key) {
            AppLog.log("下载", "已下载过,跳过")
            return
        }
        enqueue(Job(track: track, cacheOnly: false), priority: false)
    }

    private func enqueue(_ job: Job, priority: Bool) {
        let key = job.track.id
        if states[key] == .pending || states[key] == .downloading {
            if priority {
                // 点播的正是预缓存那首:升级为点播,别被抢占取消
                if activeJob?.track.id == key {
                    activeJob?.precache = false
                    activeJob?.priority = true
                }
                if let idx = pending.firstIndex(where: { $0.track.id == key }) {
                    var item = pending.remove(at: idx)
                    item.precache = false
                    item.priority = true
                    pending.insert(item, at: 0)
                }
            }
            return
        }
        if priority, let active = activeJob, active.precache,
           active.track.id != key {
            // 点播抢占:预缓存下一首占着串行队列,当前歌
            // 缓存迟迟不开始、5% 起播无从触发。取消预缓存
            // (下次轮到它再下),点播立刻排到最前。
            AppLog.log("下载", "点播抢占预缓存:取消「\(active.track.title)」,先下「\(job.track.title)」")
            activeJobTask?.cancel()
        }
        states[key] = .pending
        fractions[key] = 0
        if priority {
            pending.insert(job, at: 0)
        } else {
            pending.append(job)
        }
        guard !isProcessing else { return }
        isProcessing = true
        Task { await processQueue() }
    }

    private func processQueue() async {
        while !pending.isEmpty {
            let job = pending.removeFirst()
            let key = job.track.id
            states[key] = .downloading
            fractions[key] = max(fractions[key] ?? 0, 0.01) // 取流阶段也别显示 0%
            AppLog.log("下载", "开始 \(job.track.effectiveSource.label)「\(job.track.title)」落点=\(job.tempOnly ? "临时" : (job.cacheOnly ? "缓存" : "音乐库"))\(job.precache ? " 预缓存" : "")")
            activeJob = job
            // 单独子任务跑:点播抢占时只取消这一首,不动队列循环
            let task = Task { try await self.download(job) }
            activeJobTask = task
            do {
                let dest = try await task.value
                AppLog.log("下载", "完成「\(job.track.title)」-> \(dest.lastPathComponent)")
                if !job.tempOnly {
                    record(key: key, fileURL: dest, cacheOnly: job.cacheOnly)
                }
                states[key] = .done
                fractions[key] = 1
                if !job.cacheOnly {
                    downloadFinishedCount += 1
                }
                feeds.removeValue(forKey: key)
                progressiveHandlers.removeValue(forKey: key)
                fireHandlers(key: key, url: dest)
            } catch {
                let cancelled = error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                if cancelled, job.precache {
                    // 被点播抢占取消的预缓存:不算失败,清状态
                    // 下次轮到再下;回调照常发 nil(预缓存没人等)
                    AppLog.log("下载", "预缓存已取消「\(job.track.title)」")
                    feeds.removeValue(forKey: key)?.fail()
                    progressiveHandlers.removeValue(forKey: key)
                    states.removeValue(forKey: key)
                    fractions.removeValue(forKey: key)
                    fireHandlers(key: key, url: nil)
                    activeJob = nil
                    activeJobTask = nil
                    continue
                }
                feeds.removeValue(forKey: key)?.fail()
                progressiveHandlers.removeValue(forKey: key)
                states[key] = .failed
                // 具体卡在哪一步记下来,别只给一句笼统失败
                let reason: String
                if let multiError = error as? MultiSourceError,
                   case .unplayable(let message) = multiError {
                    reason = message
                } else if (error as? URLError)?.code == .timedOut
                            || (error as? URLError)?.code == .cancelled {
                    reason = "\(job.track.effectiveSource.label) 下载超时/停滞,已取消"
                } else {
                    reason = "\(job.track.effectiveSource.label) 下载失败:"
                        + error.localizedDescription
                }
                lastFailure[key] = reason
                AppLog.error("下载", "失败「\(job.track.title)」:\(reason)")
                let hadHandlers = handlers[key] != nil
                fireHandlers(key: key, url: nil)
                if !hadHandlers {
                    // 手动下载失败才弹提示;边听缓存失败由播放引擎处理
                    errorMessage = "「\(job.track.title)」\(reason)"
                }
            }
            activeJob = nil
            activeJobTask = nil
        }
        isProcessing = false
    }

    private func fireHandlers(key: String, url: URL?) {
        let list = handlers.removeValue(forKey: key) ?? []
        for handler in list { handler(url) }
    }

    private func download(_ job: Job) async throws -> URL {
        let plan = try await MultiSourceService.downloadPlan(for: job.track)
        let streamURL = plan.url
        let ext = plan.ext
        let needsDecrypt = plan.needsDecrypt
        let folder = job.tempOnly
            ? FileManager.default.temporaryDirectory
            : (job.cacheOnly ? cacheURL : musicURL)
        let name = "\(clean(job.track.artist)) - \(clean(job.track.title)).\(ext)"
        let dest = folder.appendingPathComponent(name)
        // 已有同名文件但不是音频(上次失败留的加密残片/错误页):
        // 删掉重下,别每次都卡在同一个坏文件上
        if FileManager.default.fileExists(atPath: dest.path),
           !Self.looksLikeAudio(dest) {
            AppLog.warn("下载", "同名文件不是音频(残片),删掉重下:\(dest.lastPathComponent)")
            try? FileManager.default.removeItem(at: dest)
        }
        if !FileManager.default.fileExists(atPath: dest.path) {
            if plan.kind == .dash {
                // DASH(Tidal PKCE):解析 MPD,init+分段拼 .m4a
                guard let mpd = plan.manifestData else {
                    throw MultiSourceError.unplayable("DASH 清单缺失")
                }
                try await downloadDASH(mpd: mpd, to: dest,
                                       key: job.track.id,
                                       estimatedBytes: Self.estimatedBytes(
                                           ext: plan.quality.contains("FLAC")
                                               ? "flac" : ext,
                                           duration: job.track.duration))
            } else if plan.kind == .hls {
                // HLS(Tidal EMU):解析 m3u8,init+分段拼成 .m4a,
                // 不能把播放列表本身当音频下
                try await downloadHLS(from: streamURL, to: dest,
                                      key: job.track.id,
                                      estimatedBytes: Self.estimatedBytes(
                                          ext: ext, duration: job.track.duration))
            } else {
                // 直链(私人服务器/Tidal BTS)与 Deezer 加密文件:
                // 边下边写 .part,Deezer 边下边解密,写到约 5%
                // 就通知播放引擎起播,不等整首下完
                if needsDecrypt, job.track.sourceId == nil {
                    throw MultiSourceError.unplayable("Deezer 曲目缺 id")
                }
                try await downloadFile(
                    from: streamURL, to: dest, key: job.track.id,
                    estimatedBytes: Self.estimatedBytes(
                        ext: ext, duration: job.track.duration),
                    decryptTrackId: needsDecrypt ? job.track.sourceId : nil)
                if needsDecrypt {
                    AppLog.log("Deezer", "边下边解密完成,像音频=\(Self.looksLikeAudio(dest) ? "是" : "否")")
                }
            }
            // 校验真是音频文件:防把 404 错误页/没解开的加密文件存成歌
            guard Self.looksLikeAudio(dest) else {
                AppLog.error("下载", "下完校验不是音频,删掉:\(dest.lastPathComponent)")
                try? FileManager.default.removeItem(at: dest)
                throw MultiSourceError.unplayable(
                    needsDecrypt ? "Deezer 解密后不是音频(ARL/账号权限问题?)"
                                 : "下载到的不是音频")
            }
        }
        // 歌词顺手存同名 .lrc,拿不到静默
        if let lyrics = await MultiSourceService.lyrics(for: job.track) {
            let lrc = dest.deletingPathExtension().appendingPathExtension("lrc")
            try? lyrics.write(to: lrc, atomically: true, encoding: .utf8)
        }
        return dest
    }

    /// 文件头校验:MP3(ID3/帧同步)/FLAC/Ogg/M4A(ftyp),且大小像一首歌
    private static func looksLikeAudio(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = handle.readData(ofLength: 12)
        guard head.count >= 4 else { return false }
        let size = (try? FileManager.default.attributesOfItem(
            atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 100_000 else { return false }
        if head.starts(with: [0x49, 0x44, 0x33]) { return true } // ID3
        if head[0] == 0xFF, head[1] & 0xE0 == 0xE0 { return true } // MP3 帧
        if head.starts(with: [0x66, 0x4C, 0x61, 0x43]) { return true } // fLaC
        if head.starts(with: [0x4F, 0x67, 0x67, 0x53]) { return true } // OggS
        if head.starts(with: [0x52, 0x49, 0x46, 0x46]) { return true } // RIFF(WAV)
        if head.starts(with: [0x46, 0x4F, 0x52, 0x4D]) { return true } // FORM(AIFF)
        if head.count >= 8,
           Array(head[4..<8]) == [0x66, 0x74, 0x79, 0x70] { return true } // ftyp
        return false
    }

    private func clean(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        return s.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 带进度的单次下载(复用 Qobuz 的下载 delegate)。
    /// 防卡死:请求停滞 20 秒系统超时 + 看门狗——25 秒没收到
    /// 任何新字节就取消报错(走失败/换源),不再无限缓存 0%。
    /// CDN 不给 Content-Length 时按时长估总大小,进度才不会一直 0%
    private static func estimatedBytes(ext: String,
                                       duration: TimeInterval) -> Int64 {
        guard duration > 0 else { return 0 }
        let bytesPerSecond: Double = ext == "flac" ? 112_500 : 40_000
        return Int64(duration * bytesPerSecond)
    }

    /// 直链边下边写 .part(私人服务器/Tidal BTS/Deezer):
    /// 数据一到就写盘(Deezer 先边下边解密),ProgressiveFeed
    /// 写到约 5% 通知起播;下完改名落 dest。进度里程碑
    /// 25/50/75/90;总长未知按估算,封顶 99%。
    private func downloadFile(from url: URL, to dest: URL, key: String,
                              estimatedBytes: Int64 = 0,
                              decryptTrackId: String? = nil) async throws {
        // Deezer 先试 Range 分段并行(单连接慢);不支持
        // Range/探不到总长时回退下面的单连接边下边解密
        if let decryptTrackId,
           try await downloadDeezerParallel(
               from: url, to: dest, key: key,
               estimatedBytes: estimatedBytes,
               trackId: decryptTrackId) {
            return
        }
        AppLog.log("下载", "GET \(AppLog.url(url)) -> \(dest.lastPathComponent) 估算=\(estimatedBytes)B\(decryptTrackId != nil ? " 边下边解密" : "")")
        let part = dest.appendingPathExtension("part")
        let feed = makeFeed(key: key, partURL: part,
                            estimatedBytes: estimatedBytes,
                            ext: dest.pathExtension)
        AppLog.log("下载", "直链边下边播阈值 \(feed.readyThreshold)B(估算 \(estimatedBytes)B)")
        let decryptor = decryptTrackId.map { DeezerStreamDecryptor(trackId: $0) }
        var lastMilestone = 0
        let milestoneLock = NSLock()
        let downloader = StreamingFileDownloader(
            partURL: part, feed: feed,
            transform: decryptor.map { d in { d.feed($0) } },
            finishTransform: decryptor.map { d in { d.finish() } },
            onProgress: { [weak self] written, expected in
                let total = expected > 0 ? expected : estimatedBytes
                if total > 0 {
                    let pct = Int(Double(written) / Double(total) * 100)
                    var milestone = 0
                    milestoneLock.withLock {
                        for mark in [25, 50, 75, 90]
                        where pct >= mark && mark > lastMilestone {
                            milestone = mark
                        }
                        if milestone > 0 { lastMilestone = milestone }
                    }
                    if milestone > 0 {
                        AppLog.log("下载", "\(dest.lastPathComponent) 进度 \(milestone)%(\(written)/\(total)B)")
                    }
                }
                Task { @MainActor in
                    guard let self else { return }
                    guard total > 0 else {
                        self.fractions[key] = 0.01
                        return
                    }
                    self.fractions[key] = min(
                        0.99, Double(written) / Double(total))
                }
            })
        do {
            let total = try await downloader.download(from: url)
            AppLog.log("下载", "下完 \(dest.lastPathComponent)(\(total)B)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: part, to: dest)
            feed.finish(destURL: dest, totalBytes: total)
        } catch {
            feed.fail()
            try? FileManager.default.removeItem(at: part)
            AppLog.error("下载", "下载出错 \(dest.lastPathComponent):\(error.localizedDescription)")
            throw error
        }
    }

    /// Deezer 单段:Range 拉取(复用 fetchSegment 的重试/取消),
    /// 按起始块序号(偏移/2048)条纹解密,返回明文。static
    /// 非隔离,TaskGroup 里多段真并发解密不挤主线程
    private static func fetchDeezerPlain(
        url: URL, range: (offset: Int64, length: Int64),
        index: Int, total: Int, trackId: String,
        session: URLSession) async throws -> Data {
        let segment = HLSSegment(url: url, byteRange: range)
        let cipher = try await fetchSegment(
            segment, index: index, total: total,
            label: "Deezer", session: session)
        guard Int64(cipher.count) == range.length else {
            // 回了整文件(200 不认 Range)或长度不对
            throw MultiSourceError.unplayable(
                "Deezer 分段长度不对(\(cipher.count)/\(range.length))")
        }
        let decryptor = DeezerStreamDecryptor(
            trackId: trackId,
            startChunkIndex: Int(range.offset / 2048))
        var plain = decryptor.feed(cipher)
        plain.append(decryptor.finish())
        return plain
    }

    /// Deezer Range 分段并行下载解密:单连接下 FLAC 慢,改
    /// 6-8 路 Range 并行(起播前 3 路盯前几段、过 5% 阈值
    /// 放开 8 路,同 DASH/HLS)。段大小取 2048 整数倍,每段
    /// 在子任务里按起始块序号(偏移/2048)条纹解密,按序写
    /// .part 并更新 feed,5% 起播不变。HEAD 探不到总长或
    /// 服务器不支持 Range 返回 false,调用方回退单连接;
    /// 并行中途失败且还没起播也回退单连接重下,已起播则
    /// 抛错(回退会截断正在喂播放器的 .part)。
    /// 返回 true=已下完落 dest,false=需回退单连接。
    private func downloadDeezerParallel(from url: URL, to dest: URL,
                                        key: String,
                                        estimatedBytes: Int64,
                                        trackId: String) async throws -> Bool {
        // HEAD 探总长 + 是否支持 Range
        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        head.timeoutInterval = 15
        head.setValue(MultiSourceService.browserUA,
                      forHTTPHeaderField: "User-Agent")
        let total: Int64
        do {
            let (_, response) = try await URLSession.shared.data(for: head)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let acceptRanges = http?.value(forHTTPHeaderField: "Accept-Ranges") ?? ""
            guard status == 200, response.expectedContentLength > 0,
                  acceptRanges.lowercased().contains("bytes") else {
                AppLog.log("Deezer", "HEAD 探 Range 不可用(HTTP \(status) 总长 \(response.expectedContentLength) Accept-Ranges=\(acceptRanges)),回退单连接")
                return false
            }
            total = response.expectedContentLength
        } catch {
            if Task.isCancelled { throw error }
            AppLog.log("Deezer", "HEAD 探 Range 失败(\(error.localizedDescription)),回退单连接")
            return false
        }
        // 段大小:约总长/32,夹在 256KB-2MB,向上取 2048 整数倍
        let rawSegment = min(max(total / 32, 262_144), 2_097_152)
        let segmentSize = (rawSegment + 2047) / 2048 * 2048
        var ranges: [(offset: Int64, length: Int64)] = []
        var offset: Int64 = 0
        while offset < total {
            let length = min(segmentSize, total - offset)
            ranges.append((offset, length))
            offset += length
        }
        AppLog.log("Deezer", "Range 并行下载 \(dest.lastPathComponent) 总长 \(total)B 共 \(ranges.count) 段×\(segmentSize)B")

        let part = dest.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        guard FileManager.default.createFile(atPath: part.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: part) else {
            throw MultiSourceError.unplayable("Deezer 临时文件创建失败")
        }
        let feed = makeFeed(key: key, partURL: part,
                            estimatedBytes: total,
                            ext: dest.pathExtension)
        AppLog.log("下载", "Deezer 并行边下边播阈值 \(feed.readyThreshold)B(总长 \(total)B)")
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 900
        config.httpMaximumConnectionsPerHost = 8
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var downloaded: Int64 = 0
        var written: Int64 = 0
        var lastMilestone = 0
        func noteProgress(completed: Int) {
            let fraction = min(0.99, Double(downloaded) / Double(total))
            fractions[key] = max(fractions[key] ?? 0, fraction)
            let pct = Int(fraction * 100)
            for mark in [25, 50, 75, 90]
            where pct >= mark && mark > lastMilestone {
                lastMilestone = mark
                AppLog.log("下载", "Deezer \(dest.lastPathComponent) 进度 \(mark)%(已下\(downloaded)B 已写\(written)B 阈值\(feed.readyThreshold)B,\(completed)/\(ranges.count) 段)")
            }
        }
        do {
            var concurrency: Int { feed.isReady ? 8 : 3 }
            var maxAhead: Int { feed.isReady ? 16 : 4 }
            var buffer: [Int: Data] = [:]
            var nextWrite = 0
            var nextLaunch = 0
            var inFlight = 0
            var completed = 0
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                func launch() {
                    while nextLaunch < ranges.count,
                          nextLaunch < nextWrite + maxAhead,
                          inFlight < concurrency {
                        let index = nextLaunch
                        let range = ranges[index]
                        let count = ranges.count
                        group.addTask {
                            (index, try await Self.fetchDeezerPlain(
                                url: url, range: range, index: index,
                                total: count, trackId: trackId,
                                session: session))
                        }
                        nextLaunch += 1
                        inFlight += 1
                    }
                }
                launch()
                while let (index, plain) = try await group.next() {
                    inFlight -= 1
                    completed += 1
                    downloaded += Int64(plain.count)
                    buffer[index] = plain
                    while let ready = buffer.removeValue(forKey: nextWrite) {
                        try handle.write(contentsOf: ready)
                        written += Int64(ready.count)
                        nextWrite += 1
                    }
                    if feed.update(written: written) {
                        AppLog.log("下载", "Deezer 已写 \(written)B 过起播阈值(约5%),通知边播")
                    }
                    noteProgress(completed: completed)
                    launch()
                }
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: part)
            if Task.isCancelled || feed.isReady {
                feed.fail()
                throw error
            }
            AppLog.warn("Deezer", "Range 并行失败(\(error.localizedDescription)),还没起播,回退单连接")
            return false
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
        feed.finish(destURL: dest, totalBytes: written)
        AppLog.log("Deezer", "Range 并行下完 \(dest.lastPathComponent)(\(written)B)")
        return true
    }

    // MARK: HLS 下载(Tidal EMU):解析 m3u8 拼 init+分段成 .m4a
    //
    // master playlist 选 BANDWIDTH 最高的一路(无 variant 时
    // 退到 #EXT-X-MEDIA 的 AUDIO URI);media playlist 取
    // #EXT-X-MAP init 段 + 各分段,相对地址按播放列表地址
    // 解析,支持 #EXT-X-BYTERANGE。加密 HLS(AES-128/
    // SAMPLE-AES)拼不了,直接报错走换源。每段 30 秒停滞
    // 超时、失败重试一次;进度按已下字节/估算(封顶 99%)。

    struct HLSSegment {
        let url: URL
        var byteRange: (offset: Int64, length: Int64)?
    }

    private func downloadHLS(from playlistURL: URL, to dest: URL,
                             key: String, estimatedBytes: Int64) async throws {
        AppLog.log("下载", "HLS 解析播放列表 \(AppLog.url(playlistURL)) -> \(dest.lastPathComponent)")
        let segments = try await resolveHLSSegments(playlistURL, depth: 0)
        guard !segments.isEmpty else {
            AppLog.error("下载", "HLS 播放列表里没有分段")
            throw MultiSourceError.unplayable("HLS 播放列表没有分段")
        }
        AppLog.log("下载", "HLS 共 \(segments.count) 段(含 init),开始并行拼接")
        try await downloadSegments(segments, to: dest, key: key,
                                   estimatedBytes: estimatedBytes,
                                   label: "HLS")
    }

    /// 递归解析:master -> 最高码率 variant;media -> 分段列表
    private func resolveHLSSegments(_ url: URL, depth: Int) async throws
        -> [HLSSegment] {
        guard depth <= 3 else {
            throw MultiSourceError.unplayable("HLS 播放列表嵌套太深")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(MultiSourceService.browserUA,
                         forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppLog.log("下载", "HLS GET \(AppLog.url(url)) -> HTTP \(status)(\(body.count)B)")
            guard status == 200 else {
                throw MultiSourceError.unplayable(
                    "HLS 播放列表 HTTP \(status)")
            }
            data = body
        } catch let error as MultiSourceError {
            throw error
        } catch {
            AppLog.error("下载", "HLS 播放列表拉取失败:\(error.localizedDescription)")
            throw MultiSourceError.unplayable(
                "HLS 播放列表拉取失败:\(error.localizedDescription)")
        }
        guard let text = String(data: data, encoding: .utf8),
              text.contains("#EXTM3U") else {
            AppLog.error("下载", "HLS 返回不是播放列表(\(data.count)B)")
            throw MultiSourceError.unplayable("HLS 返回不是播放列表")
        }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        // master:收集 variant(BANDWIDTH + 下一行 URI)
        var variants: [(bandwidth: Int, url: URL)] = []
        var audioRendition: URL?
        var pendingBandwidth: Int?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBandwidth = Self.hlsAttribute(line, "BANDWIDTH")
                    .flatMap { Int($0) } ?? 0
            } else if line.hasPrefix("#EXT-X-MEDIA"),
                      line.contains("TYPE=AUDIO"),
                      audioRendition == nil,
                      let uri = Self.hlsAttribute(line, "URI"),
                      let resolved = URL(string: uri, relativeTo: url)?.absoluteURL {
                audioRendition = resolved
            } else if !line.isEmpty, !line.hasPrefix("#") {
                if let bandwidth = pendingBandwidth,
                   let resolved = URL(string: line, relativeTo: url)?.absoluteURL {
                    variants.append((bandwidth, resolved))
                }
                pendingBandwidth = nil
            }
        }
        if let best = variants.max(by: { $0.bandwidth < $1.bandwidth }) {
            AppLog.log("下载", "HLS master 共 \(variants.count) 路,选最高码率 \(best.bandwidth) \(AppLog.url(best.url))")
            return try await resolveHLSSegments(best.url, depth: depth + 1)
        }
        if let audioRendition {
            AppLog.log("下载", "HLS master 无 variant,用 AUDIO rendition \(AppLog.url(audioRendition))")
            return try await resolveHLSSegments(audioRendition, depth: depth + 1)
        }

        // media:init 段 + 分段(+ BYTERANGE)
        var segments: [HLSSegment] = []
        var pendingRange: (offset: Int64, length: Int64)?
        var lastRangeEnd: Int64 = 0
        for line in lines {
            if line.hasPrefix("#EXT-X-KEY") {
                let method = Self.hlsAttribute(line, "METHOD") ?? ""
                if method.uppercased() != "NONE" {
                    AppLog.error("下载", "HLS 加密(\(method)),拼不了")
                    throw MultiSourceError.unplayable(
                        "HLS 加密(\(method)),无法拼接下载")
                }
            } else if line.hasPrefix("#EXT-X-MAP"),
                      let uri = Self.hlsAttribute(line, "URI"),
                      let resolved = URL(string: uri, relativeTo: url)?.absoluteURL {
                var range: (offset: Int64, length: Int64)?
                if let spec = Self.hlsAttribute(line, "BYTERANGE") {
                    range = Self.parseByteRange(spec, lastEnd: 0)
                }
                segments.append(HLSSegment(url: resolved, byteRange: range))
                AppLog.log("下载", "HLS init 段 \(AppLog.url(resolved))")
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let spec = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                pendingRange = Self.parseByteRange(spec, lastEnd: lastRangeEnd)
            } else if !line.isEmpty, !line.hasPrefix("#"),
                      let resolved = URL(string: line, relativeTo: url)?.absoluteURL {
                segments.append(HLSSegment(url: resolved,
                                           byteRange: pendingRange))
                if let pendingRange {
                    lastRangeEnd = pendingRange.offset + pendingRange.length
                }
                pendingRange = nil
            }
        }
        AppLog.log("下载", "HLS media 解析出 \(segments.count) 段")
        return segments
    }

    /// 属性解析:KEY=value 或 KEY="value"(逗号分隔,引号内可含逗号)
    private static func hlsAttribute(_ line: String, _ name: String) -> String? {
        guard let range = line.range(of: name + "=") else { return nil }
        let rest = line[range.upperBound...]
        if rest.hasPrefix("\"") {
            let inner = rest.dropFirst()
            guard let end = inner.firstIndex(of: "\"") else { return nil }
            return String(inner[..<end])
        }
        return String(rest.prefix(while: { $0 != "," }))
    }

    /// BYTERANGE 形如 "length@offset" 或只有 length(接上一段)
    private static func parseByteRange(_ spec: String, lastEnd: Int64)
        -> (offset: Int64, length: Int64)? {
        let parts = spec.split(separator: "@")
        guard let length = parts.first.flatMap({ Int64($0) }) else { return nil }
        let offset = parts.count > 1 ? (Int64(parts[1]) ?? lastEnd) : lastEnd
        return (offset, length)
    }

    /// 分段并行下载+按序拼接(HLS/DASH 共用)。
    /// 串行一段一段下是缓存慢的主因(每段一个 RTT+慢启动);
    /// 改并发 8 路滑动窗口:init 段先单独下并落盘,其余并行下、
    /// 下完先缓冲、按序号依次写文件。缓冲上限 16 段防内存涨
    /// (首段卡住时不无限往后下)。进度按已下载字节(含缓冲)
    /// 更新,失败段在 fetchSegment 内重试一次,仍失败整首报错。
    private func downloadSegments(_ segments: [HLSSegment], to dest: URL,
                                  key: String, estimatedBytes: Int64,
                                  label: String) async throws {
        let part = dest.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        guard FileManager.default.createFile(atPath: part.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: part) else {
            throw MultiSourceError.unplayable("\(label) 临时文件创建失败")
        }
        // 边缓存边播:拼到约 5% 就通知播放引擎起播。feed 等
        // init 段下完再建:FLAC in MP4 要抽帧拼原生 FLAC 流
        // 喂播放器(见 FMP4FLACExtractor),feed 指向抽帧文件;
        // 非 FLAC(AAC 等)仍喂拼接中的 .part。
        var feed: ProgressiveFeed?
        var progURL: URL?
        var progHandle: FileHandle?
        var progWritten: Int64 = 0
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 900
        config.httpMaximumConnectionsPerHost = 8
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var downloaded: Int64 = 0   // 已下字节(含缓冲未写)
        var written: Int64 = 0      // 已按序写盘字节
        var lastMilestone = 0
        func noteProgress(completed: Int) {
            let fraction = estimatedBytes > 0
                ? min(0.99, Double(downloaded) / Double(estimatedBytes))
                : min(0.99, Double(completed) / Double(segments.count))
            fractions[key] = max(fractions[key] ?? 0, fraction)
            let pct = Int(fraction * 100)
            for mark in [25, 50, 75, 90]
            where pct >= mark && mark > lastMilestone {
                lastMilestone = mark
                // 已下(含缓冲)与已按序写盘分开记:起播看写盘,
                // 两者差太多就是首段卡住、后面段先到了
                AppLog.log("下载", "\(label) \(dest.lastPathComponent) 进度 \(mark)%(已下\(downloaded)B 已写\(written)B 阈值\(feed?.readyThreshold ?? 0)B,\(completed)/\(segments.count) 段)")
            }
        }

        do {
            // init 段先下先写(文件头,也是连通性探针)
            let initData = try await Self.fetchSegment(
                segments[0], index: 0, total: segments.count,
                label: label, session: session)
            try handle.write(contentsOf: initData)
            downloaded += Int64(initData.count)
            written += Int64(initData.count)
            if let header = FMP4FLACExtractor.flacHeader(
                initData: initData) {
                let url = URL(fileURLWithPath: dest.path + ".flacprog")
                try? FileManager.default.removeItem(at: url)
                if FileManager.default.createFile(
                    atPath: url.path, contents: nil),
                   let ph = try? FileHandle(forWritingTo: url) {
                    try ph.write(contentsOf: header)
                    progURL = url
                    progHandle = ph
                    progWritten = Int64(header.count)
                    feed = makeFeed(key: key, partURL: url,
                                    estimatedBytes: estimatedBytes,
                                    ext: "flac")
                    AppLog.log("下载", "\(label) FLAC in MP4,抽帧拼原生 FLAC 边播(头 \(header.count)B)")
                }
            }
            if feed == nil {
                feed = makeFeed(key: key, partURL: part,
                                estimatedBytes: estimatedBytes)
            }
            AppLog.log("下载", "\(label) 边拼边播阈值 \(feed!.readyThreshold)B(估算 \(estimatedBytes)B)")
            if feed!.update(written: progHandle != nil
                            ? progWritten : written) {
                AppLog.log("下载", "\(label) 已拼过起播阈值,通知边播")
            }
            noteProgress(completed: 1)

            if segments.count > 1 {
                // 起播前只并发 3 路盯前几段:8 路齐发时首段
                // 慢一点,后面段全进缓冲,界面进度 27% 但按序
                // 写盘没过 5% 阈值,看着像没起播。过阈值后
                // 放开 8 路/领先 16 段全速拼。
                var concurrency: Int { (feed?.isReady ?? false) ? 8 : 3 }
                var maxAhead: Int { (feed?.isReady ?? false) ? 16 : 4 }
                var buffer: [Int: Data] = [:]
                var nextWrite = 1
                var nextLaunch = 1
                var inFlight = 0
                var completed = 1
                try await withThrowingTaskGroup(
                    of: (Int, Data).self
                ) { group in
                    while nextLaunch < segments.count,
                          nextLaunch < nextWrite + maxAhead,
                          inFlight < concurrency {
                        let index = nextLaunch
                        let segment = segments[index]
                        group.addTask {
                            (index, try await Self.fetchSegment(
                                segment, index: index,
                                total: segments.count,
                                label: label, session: session))
                        }
                        nextLaunch += 1
                        inFlight += 1
                    }
                    while let (index, data) = try await group.next() {
                        inFlight -= 1
                        completed += 1
                        downloaded += Int64(data.count)
                        buffer[index] = data
                        // 能按序写的立刻写,释放缓冲
                        while let ready = buffer.removeValue(
                            forKey: nextWrite) {
                            try handle.write(contentsOf: ready)
                            written += Int64(ready.count)
                            if let progHandle {
                                let frames = FMP4FLACExtractor
                                    .mdatPayload(segment: ready)
                                if !frames.isEmpty {
                                    try progHandle.write(
                                        contentsOf: frames)
                                    progWritten += Int64(frames.count)
                                }
                            }
                            nextWrite += 1
                        }
                        let feedWritten = progHandle != nil
                            ? progWritten : written
                        if feed?.update(written: feedWritten) == true {
                            AppLog.log("下载", "\(label) 已拼 \(feedWritten)B 过起播阈值,通知边播")
                        }
                        noteProgress(completed: completed)
                        while nextLaunch < segments.count,
                              nextLaunch < nextWrite + maxAhead,
                              inFlight < concurrency {
                            let launchIndex = nextLaunch
                            let segment = segments[launchIndex]
                            group.addTask {
                                (launchIndex, try await Self.fetchSegment(
                                    segment, index: launchIndex,
                                    total: segments.count,
                                    label: label, session: session))
                            }
                            nextLaunch += 1
                            inFlight += 1
                        }
                    }
                }
            }
            try handle.close()
            try? progHandle?.close()
        } catch {
            try? handle.close()
            try? progHandle?.close()
            feed?.fail()
            try? FileManager.default.removeItem(at: part)
            if let progURL {
                // 边播可能还在读,延迟删抽帧文件
                DispatchQueue.global().asyncAfter(
                    deadline: .now() + 30) {
                    try? FileManager.default.removeItem(at: progURL)
                }
            }
            throw error
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: part, to: dest)
        if let progURL {
            // feed 继续指抽帧文件(偏移和 FLAC 流一致),播放
            // 引擎随即切本地 dest;抽帧文件延迟清理
            feed?.finish(destURL: progURL, totalBytes: progWritten)
            DispatchQueue.global().asyncAfter(
                deadline: .now() + 120) {
                try? FileManager.default.removeItem(at: progURL)
            }
        } else {
            feed?.finish(destURL: dest, totalBytes: written)
        }
        AppLog.log("下载", "\(label) 拼接完成 \(dest.lastPathComponent)(\(written)B)")
    }

    /// 单段下载(失败重试一次)。static 非隔离,并行 TaskGroup 里
    /// 多段真并发;session 由调用方建好共用(连接复用+限并发)
    private static func fetchSegment(_ segment: HLSSegment, index: Int,
                                     total: Int, label: String,
                                     session: URLSession)
        async throws -> Data {
        final class TaskBox: @unchecked Sendable {
            var task: URLSessionDataTask?
        }
        let segmentTaskBox = TaskBox()
        var lastError: Error?
        for attempt in 1...2 {
            do {
                var request = URLRequest(url: segment.url)
                request.timeoutInterval = 30
                request.setValue(MultiSourceService.browserUA,
                                 forHTTPHeaderField: "User-Agent")
                if let range = segment.byteRange {
                    request.setValue(
                        "bytes=\(range.offset)-\(range.offset + range.length - 1)",
                        forHTTPHeaderField: "Range")
                }
                let (data, response) = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation {
                        (cont: CheckedContinuation<(Data, URLResponse), Error>) in
                        let task = session.dataTask(with: request) {
                            data, response, error in
                            if let error {
                                cont.resume(throwing: error)
                            } else if let data, let response {
                                cont.resume(returning: (data, response))
                            } else {
                                cont.resume(throwing: MultiSourceError
                                    .unplayable("\(label) 分段无响应"))
                            }
                        }
                        // 前几段决定起播,优先级拉满
                        task.priority = index < 4
                            ? URLSessionTask.highPriority
                            : URLSessionTask.defaultPriority
                        segmentTaskBox.task = task
                        task.resume()
                    }
                } onCancel: {
                    segmentTaskBox.task?.cancel()
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 || status == 206 else {
                    AppLog.warn("下载", "\(label) 第 \(index + 1)/\(total) 段 HTTP \(status)(尝试 \(attempt))")
                    throw MultiSourceError.unplayable(
                        "\(label) 分段 HTTP \(status)")
                }
                if index == 0 || (index + 1) % 20 == 0 || index + 1 == total {
                    AppLog.log("下载", "\(label) 第 \(index + 1)/\(total) 段 \(data.count)B \(AppLog.url(segment.url))")
                }
                return data
            } catch {
                if error is CancellationError
                    || (error as? URLError)?.code == .cancelled {
                    throw error // 被抢占取消,不重试
                }
                lastError = error
                AppLog.warn("下载", "\(label) 第 \(index + 1)/\(total) 段失败(尝试 \(attempt)):\(error.localizedDescription)")
            }
        }
        throw lastError
            ?? MultiSourceError.unplayable("\(label) 分段下载失败")
    }
    // MARK: DASH 下载(Tidal PKCE):解析 MPD 拼 init+分段成 .m4a
    //
    // 实机日志(2026-12-18):PKCE 登录后三档都返回
    // manifestMimeType=application/dash+xml,MPD 约 4KB
    // (base64 内嵌)。tidal-dl-ng/tidalapi 同款处理:
    // SegmentTemplate(initialization/media 模板 $Number$/
    // $Time$)+ SegmentTimeline,或 SegmentList/SegmentBase;
    // 分段是 fMP4,init+media 依次拼接即完整 .m4a。
    // ContentProtection(真 DRM)拼不了,报错走换源。

    private func downloadDASH(mpd: Data, to dest: URL,
                              key: String, estimatedBytes: Int64) async throws {
        AppLog.log("下载", "DASH 解析 MPD(\(mpd.count)B) -> \(dest.lastPathComponent)")
        let segments = try DASHManifestParser.parse(mpd)
        guard !segments.isEmpty else {
            AppLog.error("下载", "DASH MPD 里没有分段")
            throw MultiSourceError.unplayable("DASH 清单没有分段")
        }
        AppLog.log("下载", "DASH 共 \(segments.count) 段(含 init),开始并行拼接")
        try await downloadSegments(segments, to: dest, key: key,
                                   estimatedBytes: estimatedBytes,
                                   label: "DASH")
    }

}

// MARK: - DASH MPD 解析

/// 只解析点播音频需要的子集:选最高码率音频 Representation,
/// 展开 SegmentTemplate/SegmentTimeline、SegmentList、
/// SegmentBase,BaseURL 逐层相对解析。加密直接抛错。
enum DASHManifestParser {
    fileprivate struct Representation {
        var id = ""
        var bandwidth = 0
        var codecs = ""
        var mimeType = ""
        var baseURLs: [String] = []
        var template: SegmentTemplate?
        var segmentList: [String] = []
        var segmentBaseInit: String?
        var segmentBaseMedia: String?
    }
    fileprivate struct SegmentTemplate {
        var initialization: String?
        var media: String?
        var startNumber = 1
        var timescale: Double = 1
        var duration: Double = 0
        var timeline: [(t: Int64?, d: Int64, r: Int)] = []
    }
    fileprivate struct AdaptationSet {
        var mimeType = ""
        var contentType = ""
        var codecs = ""
        var baseURLs: [String] = []
        var template: SegmentTemplate?
        var representations: [Representation] = []
    }

    static func parse(_ data: Data) throws -> [MultiSourceStore.HLSSegment] {
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            AppLog.error("下载", "DASH MPD XML 解析失败:\(parser.parserError?.localizedDescription ?? "?")")
            throw MultiSourceError.unplayable("DASH 清单解析失败")
        }
        if delegate.hasContentProtection {
            AppLog.error("下载", "DASH 带 ContentProtection(DRM),拼不了")
            throw MultiSourceError.unplayable(
                "DASH 加密(DRM),无法拼接下载")
        }
        // 选音频 AdaptationSet(没有标记时退到全部)
        let audioSets = delegate.sets.filter {
            $0.mimeType.hasPrefix("audio") || $0.contentType == "audio"
                || $0.codecs.lowercased().contains("flac")
                || $0.codecs.lowercased().contains("mp4a")
                || $0.representations.contains {
                    $0.mimeType.hasPrefix("audio")
                        || $0.codecs.lowercased().contains("flac")
                        || $0.codecs.lowercased().contains("mp4a")
                }
        }
        let pool = (audioSets.isEmpty ? delegate.sets : audioSets)
            .flatMap { set in set.representations.map { (set, $0) } }
        guard let (set, rep) = pool.max(by: {
            $0.1.bandwidth < $1.1.bandwidth
        }) else {
            throw MultiSourceError.unplayable("DASH 清单没有音频轨")
        }
        AppLog.log("下载", "DASH 选轨 id=\(rep.id) bandwidth=\(rep.bandwidth) codecs=\(rep.codecs.isEmpty ? set.codecs : rep.codecs) mime=\(rep.mimeType.isEmpty ? set.mimeType : rep.mimeType) 时长=\(delegate.duration)s")

        // BaseURL 逐层:MPD -> Period -> AdaptationSet -> Representation
        var base: URL?
        for level in [delegate.mpdBaseURLs, delegate.periodBaseURLs,
                      set.baseURLs, rep.baseURLs] {
            for text in level {
                if let resolved = resolve(text, relativeTo: base) {
                    base = resolved
                }
            }
        }

        var segments: [MultiSourceStore.HLSSegment] = []
        func appendSegment(_ template: String, number: Int,
                           time: Int64) {
            let text = expand(template, rep: rep, number: number,
                              time: time)
            if let url = resolve(text, relativeTo: base) {
                segments.append(.init(url: url, byteRange: nil))
            }
        }

        if let template = rep.template ?? set.template,
           let media = template.media {
            if let initialization = template.initialization {
                appendSegment(initialization,
                              number: template.startNumber, time: 0)
                AppLog.log("下载", "DASH init 段 \(segments.first.map { AppLog.url($0.url) } ?? "?")")
            }
            if !template.timeline.isEmpty {
                var time: Int64 = 0
                var number = template.startNumber
                for entry in template.timeline {
                    if let t = entry.t { time = t }
                    // r=-1:重复到 Period 结束
                    var repeats = entry.r
                    if repeats < 0 {
                        let total = delegate.duration * template.timescale
                        repeats = entry.d > 0
                            ? max(0, Int((total - Double(time))
                                         / Double(entry.d)) - 1)
                            : 0
                    }
                    for _ in 0...repeats {
                        appendSegment(media, number: number, time: time)
                        number += 1
                        time += entry.d
                    }
                }
            } else if template.duration > 0, delegate.duration > 0 {
                let segmentSeconds = template.duration / template.timescale
                let count = Int(ceil(delegate.duration / segmentSeconds))
                for i in 0..<count {
                    appendSegment(media,
                                  number: template.startNumber + i,
                                  time: Int64(Double(i) * template.duration))
                }
            }
        } else if !rep.segmentList.isEmpty {
            for text in rep.segmentList {
                if let url = resolve(text, relativeTo: base) {
                    segments.append(.init(url: url, byteRange: nil))
                }
            }
        } else if let media = rep.segmentBaseMedia {
            if let initialization = rep.segmentBaseInit,
               let url = resolve(initialization, relativeTo: base) {
                segments.append(.init(url: url, byteRange: nil))
            }
            if let url = resolve(media, relativeTo: base) {
                segments.append(.init(url: url, byteRange: nil))
            }
        }
        AppLog.log("下载", "DASH 解析出 \(segments.count) 段")
        return segments
    }

    private static func resolve(_ text: String,
                                relativeTo base: URL?) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let base {
            return URL(string: trimmed, relativeTo: base)?.absoluteURL
        }
        return URL(string: trimmed)
    }

    /// 模板展开:$RepresentationID$/$Bandwidth$/$Number$/
    /// $Number%04d$/$Time$,$$ 是转义的 $
    private static func expand(_ template: String,
                               rep: Representation,
                               number: Int, time: Int64) -> String {
        var result = ""
        var rest = Substring(template)
        while let dollar = rest.firstIndex(of: "$") {
            result += rest[..<dollar]
            let after = rest[rest.index(after: dollar)...]
            guard let end = after.firstIndex(of: "$") else {
                result += "$"
                rest = after
                break
            }
            let token = String(after[..<end])
            rest = after[after.index(after: end)...]
            if token.isEmpty {
                result += "$"
            } else if token == "RepresentationID" {
                result += rep.id
            } else if token == "Bandwidth" {
                result += String(rep.bandwidth)
            } else if token.hasPrefix("Number") {
                result += formatNumber(number, token: token)
            } else if token.hasPrefix("Time") {
                result += formatNumber(Int(time), token: token)
            } else {
                result += "$" + token + "$"
            }
        }
        result += rest
        return result
    }

    private static func formatNumber(_ value: Int, token: String) -> String {
        // $Number%04d$ 形:取 % 后宽度补零
        guard let percent = token.firstIndex(of: "%") else {
            return String(value)
        }
        let spec = token[token.index(after: percent)...]
        let width = Int(spec.filter { $0.isNumber }) ?? 0
        let text = String(value)
        guard width > text.count else { return text }
        return String(repeating: "0", count: width - text.count) + text
    }

    /// ISO8601 时长 PT3M29.5S / PT1H2M3S -> 秒
    fileprivate static func parseDuration(_ text: String) -> Double {
        var rest = Substring(text)
        guard rest.hasPrefix("P") else { return 0 }
        rest = rest.dropFirst()
        var total = 0.0
        var inTime = false
        var number = ""
        for ch in rest {
            if ch == "T" {
                inTime = true
            } else if ch.isNumber || ch == "." {
                number.append(ch)
            } else {
                let value = Double(number) ?? 0
                number = ""
                switch ch {
                case "D": total += value * 86_400
                case "H": total += value * 3_600
                case "M": total += value * (inTime ? 60 : 2_592_000)
                case "S": total += value
                default: break
                }
            }
        }
        return total
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        var duration: Double = 0
        var mpdBaseURLs: [String] = []
        var periodBaseURLs: [String] = []
        var sets: [AdaptationSet] = []
        var hasContentProtection = false

        private var stack: [String] = []
        private var textBuffer = ""
        private var currentSet: AdaptationSet?
        private var currentRep: Representation?
        private var currentTemplate: SegmentTemplate?
        private var templateInRep = false
        private var inSegmentList = false

        func parser(_ parser: XMLParser, didStartElement element: String,
                    namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            stack.append(element)
            textBuffer = ""
            switch element {
            case "MPD":
                if let value = attributes["mediaPresentationDuration"] {
                    duration = DASHManifestParser.parseDuration(value)
                }
            case "Period":
                if duration == 0,
                   let value = attributes["duration"] {
                    duration = DASHManifestParser.parseDuration(value)
                }
            case "AdaptationSet":
                currentSet = AdaptationSet(
                    mimeType: attributes["mimeType"] ?? "",
                    contentType: attributes["contentType"] ?? "",
                    codecs: attributes["codecs"] ?? "")
            case "Representation":
                currentRep = Representation(
                    id: attributes["id"] ?? "",
                    bandwidth: Int(attributes["bandwidth"] ?? "") ?? 0,
                    codecs: attributes["codecs"] ?? "",
                    mimeType: attributes["mimeType"] ?? "")
            case "SegmentTemplate":
                currentTemplate = SegmentTemplate(
                    initialization: attributes["initialization"],
                    media: attributes["media"],
                    startNumber: Int(attributes["startNumber"] ?? "") ?? 1,
                    timescale: Double(attributes["timescale"] ?? "") ?? 1,
                    duration: Double(attributes["duration"] ?? "") ?? 0)
                templateInRep = currentRep != nil
            case "S":
                if currentTemplate != nil {
                    currentTemplate?.timeline.append((
                        t: Int64(attributes["t"] ?? ""),
                        d: Int64(attributes["d"] ?? "") ?? 0,
                        r: Int(attributes["r"] ?? "") ?? 0))
                }
            case "SegmentList":
                inSegmentList = true
            case "Initialization":
                if inSegmentList, let source = attributes["sourceURL"] {
                    currentRep?.segmentList.append(source)
                } else {
                    currentRep?.segmentBaseInit = attributes["sourceURL"]
                }
            case "SegmentURL":
                if let media = attributes["media"] {
                    if inSegmentList {
                        currentRep?.segmentList.append(media)
                    } else {
                        currentRep?.segmentBaseMedia = media
                    }
                }
            case "ContentProtection":
                hasContentProtection = true
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            textBuffer += string
        }

        func parser(_ parser: XMLParser, didEndElement element: String,
                    namespaceURI: String?, qualifiedName: String?) {
            let text = textBuffer.trimmingCharacters(
                in: .whitespacesAndNewlines)
            switch element {
            case "BaseURL":
                // 按父元素定层级
                let parent = stack.dropLast().last ?? ""
                switch parent {
                case "MPD": mpdBaseURLs.append(text)
                case "Period": periodBaseURLs.append(text)
                case "AdaptationSet": currentSet?.baseURLs.append(text)
                case "Representation": currentRep?.baseURLs.append(text)
                default: break
                }
            case "SegmentTemplate":
                if templateInRep {
                    currentRep?.template = currentTemplate
                } else {
                    currentSet?.template = currentTemplate
                }
                currentTemplate = nil
            case "SegmentList":
                inSegmentList = false
            case "Representation":
                if let currentRep {
                    currentSet?.representations.append(currentRep)
                }
                currentRep = nil
            case "AdaptationSet":
                if let currentSet { sets.append(currentSet) }
                currentSet = nil
            default:
                break
            }
            if !stack.isEmpty { stack.removeLast() }
            textBuffer = ""
        }
    }
}

// MARK: - 多音源搜索结果行

/// 搜索结果行:封面 + 歌名歌手 + 音质标签 + 下载按钮。
/// 点行边下边播(整区成队列),右侧按钮单独下载进库。
struct SourceTrackRow: View {
    @EnvironmentObject var player: PlayerEngine
    @EnvironmentObject var multi: MultiSourceStore
    let item: SourceTrack
    let onTap: () -> Void

    private var isCurrent: Bool { player.currentTrack?.id == item.id }

    var body: some View {
        HStack(spacing: 12) {
            RemoteCoverView(url: item.coverURL, size: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.subheadline)
                    .foregroundStyle(isCurrent ? Theme.accent : Color(.label))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(Color(.secondaryLabel))
                    .lineLimit(1)
            }
            Spacer()
            if isCurrent {
                EqualizerBars(isPlaying: player.isPlaying)
            }
            TrackActionsView(track: item.playerTrack)
            // 音质小标签
            Text(item.qualityLabel)
                .font(.caption2.bold())
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(.tertiarySystemFill))
                .clipShape(Capsule())
            Button {
                multi.downloadSingle(item.playerTrack)
            } label: {
                badge
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    private var subtitle: String {
        var parts = [item.displayArtist]
        if !item.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(item.displayAlbum) }
        var s = parts.joined(separator: " — ")
        if item.duration > 0 {
            s += " · " + formatTime(item.duration)
        }
        return s
    }

    @ViewBuilder
    private var badge: some View {
        if multi.isDownloaded(key: item.id) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(Color.green)
        } else {
            switch multi.queueState(key: item.id) {
            case .pending:
                Image(systemName: "clock")
                    .foregroundStyle(Color(.secondaryLabel))
            case .downloading:
                ProgressView()
                    .frame(width: 20, height: 20)
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Color.red)
            case .done, .none:
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
            }
        }
    }
}
