import Foundation

struct LyricLine: Identifiable {
    let id = UUID()
    let time: TimeInterval? // nil = 无时间轴的纯文本行
    let text: String
}

enum LyricsLoader {
    /// 优先同名 .lrc 文件,其次内嵌歌词标签
    static func load(for track: Track) -> [LyricLine] {
        let lrcURL = track.url.deletingPathExtension().appendingPathExtension("lrc")
        if let text = try? String(contentsOf: lrcURL, encoding: .utf8) {
            let lines = parseLRC(text)
            if !lines.isEmpty { return lines }
        }
        if let embedded = track.embeddedLyrics, !embedded.isEmpty {
            let lines = parseLRC(embedded)
            if lines.contains(where: { $0.time != nil }) { return lines }
            return embedded
                .components(separatedBy: .newlines)
                .map { LyricLine(time: nil, text: $0) }
        }
        return []
    }

    static func parseLRC(_ text: String) -> [LyricLine] {
        var result: [LyricLine] = []
        // [mm:ss.xx] 或 [mm:ss] ,一行可有多个时间标签
        let pattern = #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        var offset: TimeInterval = 0
        for rawLine in text.components(separatedBy: .newlines)
        where rawLine.lowercased().hasPrefix("[offset:") {
            let value = rawLine.dropFirst(8)
                .prefix { $0 != "]" }
            offset = (Double(value) ?? 0) / 1000
        }
        for rawLine in text.components(separatedBy: .newlines) {
            let nsLine = rawLine as NSString
            let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }
            let lyricText = regex.stringByReplacingMatches(
                in: rawLine, range: NSRange(location: 0, length: nsLine.length), withTemplate: ""
            ).trimmingCharacters(in: .whitespaces)
            for match in matches {
                let minute = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let second = Double(nsLine.substring(with: match.range(at: 2))) ?? 0
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound {
                    let fracText = nsLine.substring(with: match.range(at: 3))
                    fraction = (Double(fracText) ?? 0) / pow(10.0, Double(fracText.count))
                }
                result.append(LyricLine(time: max(0, minute * 60 + second + fraction + offset), text: lyricText))
            }
        }
        return result.sorted { ($0.time ?? 0) < ($1.time ?? 0) }
    }

    /// 任意歌词文本 -> 行(同步 LRC 或纯文本)
    static func lines(from text: String) -> [LyricLine] {
        let synced = parseLRC(text)
        if synced.contains(where: { $0.time != nil }) { return synced }
        return text.components(separatedBy: .newlines)
            .map { LyricLine(time: nil, text: $0) }
            .filter { !$0.text.trimmingCharacters(
                in: .whitespaces).isEmpty }
    }

    static func isSynced(_ text: String) -> Bool {
        parseLRC(text).filter { $0.time != nil }.count >= 3
    }

    /// 当前时间对应的歌词行下标
    static func currentIndex(lines: [LyricLine], time: TimeInterval) -> Int? {
        var index: Int? = nil
        for (i, line) in lines.enumerated() {
            guard let t = line.time else { continue }
            if t <= time { index = i } else { break }
        }
        return index
    }
}

// MARK: - 播放时歌词补全(多来源 + 本地缓存)
//
// 以前只有本地曲库扫描时补歌词(LRCLIB/网易/QQ),云端
// 点播的歌没下完/纯流模式就没歌词。现在切歌即自动找:
// 原音源自带(私人服务器/Qobuz/Tidal/Deezer 按 id 直取)
// → LRCLIB → 网易云 → QQ,同步歌词优先(纯文本先留作
// 兜底,继续找同步版),结果缓存 Documents/LyricsCache,
// 下次秒开;本地文件顺手写同名 .lrc。都找不到记负缓存
// 3 天,免得每切一次歌就全网查一遍(播放页可手动重试)。

struct ResolvedLyrics {
    var lines: [LyricLine]
    var source: String
    var isSynced: Bool { lines.contains { $0.time != nil } }
}

@MainActor
final class LyricsResolver {
    static let shared = LyricsResolver()
    private var inFlight: [String: Task<ResolvedLyrics?, Never>] = [:]

    private var cacheDirectory: URL {
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent(
            "LyricsCache", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 缓存键:云端按音源 id(换文件路径也不变),
    /// 本地按相对路径,都没有按歌手+歌名+时长
    private func cacheKey(for track: Track) -> String {
        let identity: String
        switch track.effectiveSource {
        case .qobuz:
            identity = "qobuz:\(track.qobuzId ?? track.sourceId ?? track.id)"
        case .subsonic, .tidal, .deezer:
            identity = "\(track.effectiveSource.rawValue):\(track.sourceId ?? track.id)"
        case .local:
            identity = "local:\(track.url.path)"
        }
        // FNV-1a,够做文件名,不引 CryptoKit
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in identity.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    private func cacheURL(for track: Track) -> URL {
        cacheDirectory.appendingPathComponent(
            cacheKey(for: track) + ".lrc")
    }

    private func missURL(for track: Track) -> URL {
        cacheDirectory.appendingPathComponent(
            cacheKey(for: track) + ".miss")
    }

    /// 切歌时预取(不阻塞播放),播放页打开时直接命中缓存
    func prefetch(track: Track, qobuz: QobuzDownloader?) {
        Task { _ = await resolve(track: track, qobuz: qobuz) }
    }

    func resolve(track: Track, qobuz: QobuzDownloader?,
                 force: Bool = false) async -> ResolvedLyrics? {
        let key = cacheKey(for: track)
        if !force, let existing = inFlight[key] {
            return await existing.value
        }
        let task = Task<ResolvedLyrics?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.performResolve(
                track: track, qobuz: qobuz, force: force)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        return result
    }

    private func performResolve(track: Track,
                                qobuz: QobuzDownloader?,
                                force: Bool) async -> ResolvedLyrics? {
        // 1) 本地同名 .lrc / 内嵌(同步版直接用)
        let localLines = LyricsLoader.load(for: track)
        if localLines.contains(where: { $0.time != nil }) {
            return ResolvedLyrics(lines: localLines, source: "本地")
        }
        // 2) 本地缓存(上次补全的结果)
        if !force,
           let text = try? String(contentsOf: cacheURL(for: track),
                                  encoding: .utf8),
           !text.isEmpty {
            let lines = LyricsLoader.lines(from: text)
            if !lines.isEmpty {
                return ResolvedLyrics(lines: lines, source: "缓存")
            }
        }
        // 3) 负缓存:3 天内查过没有,别反复全网查
        if !force,
           let attrs = try? FileManager.default.attributesOfItem(
               atPath: missURL(for: track).path),
           let modified = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(modified) < 3 * 24 * 3600 {
            return localLines.isEmpty ? nil
                : ResolvedLyrics(lines: localLines, source: "本地")
        }

        AppLog.log("歌词",
                   "补全「\(track.displayTitle)」- \(track.displayArtist) 音源=\(track.effectiveSource.label)")
        var plainFallback: (source: String, text: String)?
        if !localLines.isEmpty {
            plainFallback = ("本地", localLines.map { $0.text }
                .joined(separator: "\n"))
        }

        // 4) 原音源自带歌词(按 id 直取,最准)
        var native: (source: String, text: String?)?
        switch track.effectiveSource {
        case .subsonic:
            native = ("私人服务器",
                      await SubsonicService.lyrics(for: track))
        case .qobuz:
            if let qid = track.qobuzId ?? track.sourceId {
                native = ("Qobuz", await qobuz?.lyricsText(trackId: qid))
            }
        case .tidal:
            if let id = track.sourceId {
                native = ("Tidal", await TidalService.lyrics(trackId: id))
            }
        case .deezer:
            if let id = track.sourceId {
                native = ("Deezer", await DeezerService.lyrics(trackId: id))
            }
        case .local:
            break
        }
        if let native, let text = MetadataMatcher.cleaned(native.1) {
            if LyricsLoader.isSynced(text) {
                return finish(track: track, source: native.0, text: text)
            }
            plainFallback = plainFallback ?? (native.0, text)
        }

        // 5) 联网补全:LRCLIB → 网易云 → QQ,同步优先
        let online: [(String, () async -> String?)] = [
            ("LRCLIB", { await MetadataMatcher.lrclibLyrics(track: track) }),
            ("网易云", { await MetadataMatcher.neteaseLyrics(track: track) }),
            ("QQ音乐", { await MetadataMatcher.qqLyrics(track: track) }),
        ]
        for (source, fetch) in online {
            guard let text = await fetch(), !text.isEmpty else {
                AppLog.log("歌词", "\(source) 没找到")
                continue
            }
            if LyricsLoader.isSynced(text) {
                return finish(track: track, source: source, text: text)
            }
            plainFallback = plainFallback ?? (source, text)
            AppLog.log("歌词", "\(source) 只有纯文本,继续找同步版")
        }

        if let plainFallback {
            return finish(track: track, source: plainFallback.0,
                          text: plainFallback.1)
        }
        AppLog.warn("歌词", "六个来源都没找到「\(track.displayTitle)」")
        try? Data().write(to: missURL(for: track), options: .atomic)
        return nil
    }

    private func finish(track: Track, source: String,
                        text: String) -> ResolvedLyrics {
        let lines = LyricsLoader.lines(from: text)
        try? text.write(to: cacheURL(for: track),
                        atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: missURL(for: track))
        // 本地文件顺手写同名 .lrc,曲库/其他播放器也能用
        if track.url.isFileURL {
            let sidecar = track.url.deletingPathExtension()
                .appendingPathExtension("lrc")
            if !FileManager.default.fileExists(atPath: sidecar.path)
                || LyricsLoader.isSynced(text) {
                try? text.write(to: sidecar, atomically: true,
                                encoding: .utf8)
            }
        }
        AppLog.log("歌词",
                   "拿到歌词 来源=\(source) \(lines.count) 行 同步=\(lines.contains { $0.time != nil } ? "是" : "否")")
        return ResolvedLyrics(lines: lines, source: source)
    }
}
