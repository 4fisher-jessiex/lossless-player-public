import Foundation

/// 联网补全封面/专辑/歌词(任一来源成功即停,失败静默跳过下一家):
/// - 封面+专辑:iTunes Search → MusicBrainz + Cover Art Archive → Deezer(均免费免 key)
/// - 歌词:LRCLIB → 网易云音乐 → QQ 音乐,优先同步歌词存同名 .lrc
/// 专辑名先到先得:某来源只有专辑名没封面时保留专辑名,继续找下一家要封面。
/// 结果缓存到沙盒 Documents/Covers/ 与同名 .lrc;
/// 匹配状态(专辑名/无结果记录)存 Documents/.match-state.json,避免重复联网。
enum MetadataMatcher {

    struct MatchState: Codable {
        var album: String?
        var coverDone: Bool = false   // 已拿到封面(内嵌或缓存)
        var lyricsDone: Bool = false  // 已拿到歌词(.lrc 或内嵌)
        var noCover: Bool = false     // 联网查过,没结果,别再重试
        var noLyrics: Bool = false
    }

    struct Result {
        var album: String?
        var coverData: Data?
        var gotLyrics: Bool = false
        var coverSearched: Bool = false
        var lyricsSearched: Bool = false
    }

    // MARK: - 路径

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var coversURL: URL {
        let url = documentsURL.appendingPathComponent("Covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func cachedCoverURL(for trackURL: URL) -> URL {
        coversURL.appendingPathComponent(
            trackURL.deletingPathExtension().lastPathComponent + ".jpg")
    }
    static func lrcURL(for trackURL: URL) -> URL {
        trackURL.deletingPathExtension().appendingPathExtension("lrc")
    }
    private static var stateURL: URL {
        documentsURL.appendingPathComponent(".match-state.json")
    }

    // MARK: - 状态存取(以文件名为 key)

    static func loadStates() -> [String: MatchState] {
        guard let data = try? Data(contentsOf: stateURL),
              let states = try? JSONDecoder().decode([String: MatchState].self, from: data)
        else { return [:] }
        return states
    }

    static func saveStates(_ states: [String: MatchState]) {
        guard let data = try? JSONEncoder().encode(states) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    // MARK: - 单首匹配

    /// needCover/needLyrics 由调用方按现状决定;失败静默,返回已拿到的部分
    static func match(track: Track, needCover: Bool, needLyrics: Bool) async -> Result {
        var result = Result()
        let artist = track.artist == "未知歌手" ? "" : track.artist
        let title = track.title

        if needCover {
            result.coverSearched = true
            // 封面顺序:iTunes → MusicBrainz/Cover Art Archive → Deezer
            let itunesOutcome = await resolveCover(
                await searchITunes(artist: artist, title: title),
                trackURL: track.url)
            var coverDone = mergeCoverOutcome(itunesOutcome, into: &result)
            if !coverDone {
                let musicBrainzOutcome = await resolveCover(
                    await searchMusicBrainz(artist: artist, title: title),
                    trackURL: track.url)
                coverDone = mergeCoverOutcome(musicBrainzOutcome, into: &result)
            }
            if !coverDone {
                let deezerOutcome = await resolveCover(
                    await searchDeezer(artist: artist, title: title),
                    trackURL: track.url)
                _ = mergeCoverOutcome(deezerOutcome, into: &result)
            }
        }

        if needLyrics {
            result.lyricsSearched = true
            // 歌词顺序:LRCLIB → 网易云 → QQ 音乐;每家都清洗+校验后再算成功
            var lyrics = await lrclibLyrics(track: track)
            if lyrics == nil {
                lyrics = await neteaseLyrics(track: track)
            }
            if lyrics == nil {
                lyrics = await qqLyrics(track: track)
            }
            if let lyrics, !lyrics.isEmpty {
                try? lyrics.write(to: lrcURL(for: track.url),
                                  atomically: true, encoding: .utf8)
                result.gotLyrics = true
            }
        }
        return result
    }

    // MARK: - 播放时歌词补全入口(LyricsResolver 逐家试,同步优先)

    static func lrclibLyrics(track: Track) async -> String? {
        let artist = track.artist == "未知歌手" ? "" : track.artist
        return cleanedLyrics(await fetchLyrics(
            artist: artist, title: track.displayTitle,
            duration: track.duration))
    }

    static func neteaseLyrics(track: Track) async -> String? {
        let artist = track.artist == "未知歌手" ? "" : track.artist
        return cleanedLyrics(await fetchNeteaseLyrics(
            artist: artist, title: track.displayTitle,
            duration: track.duration))
    }

    static func qqLyrics(track: Track) async -> String? {
        let artist = track.artist == "未知歌手" ? "" : track.artist
        return cleanedLyrics(await fetchQQLyrics(
            artist: artist, title: track.displayTitle,
            duration: track.duration))
    }

    /// 清洗任意来源歌词(去信息行/校验行数),播放补全共用
    static func cleaned(_ raw: String?) -> String? {
        cleanedLyrics(raw)
    }

    // MARK: - 封面命中处理

    /// 一家来源的命中:专辑名 + 封面(待下载的 URL,或已下载好的数据)
    private struct CoverHit {
        var album: String?
        var coverURL: URL?
        var coverData: Data? = nil
    }

    private struct CoverOutcome {
        var album: String? = nil
        var coverData: Data? = nil
    }

    /// 下载(或接收已下载的)封面并落缓存;只有拿到像样的图片数据才算封面成功
    private static func resolveCover(_ hit: CoverHit?, trackURL: URL) async -> CoverOutcome {
        guard let hit else { return CoverOutcome() }
        var outcome = CoverOutcome(album: nonEmpty(hit.album))
        if let data = hit.coverData, isImageData(data) {
            try? data.write(to: cachedCoverURL(for: trackURL), options: .atomic)
            outcome.coverData = data
            return outcome
        }
        if let coverURL = hit.coverURL,
           let data = await download(coverURL), isImageData(data) {
            try? data.write(to: cachedCoverURL(for: trackURL), options: .atomic)
            outcome.coverData = data
        }
        return outcome
    }

    /// 专辑名只在 result 还没有时填(先到先得);返回封面是否已成功
    private static func mergeCoverOutcome(_ outcome: CoverOutcome,
                                          into result: inout Result) -> Bool {
        if (result.album?.isEmpty ?? true), let album = outcome.album {
            result.album = album
        }
        if let data = outcome.coverData {
            result.coverData = data
            return true
        }
        return false
    }

    /// 按文件头判断是不是图片,避免把错误页 HTML 之类缓存成封面
    private static func isImageData(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(12))
        guard bytes.count >= 3 else { return false }
        // JPEG
        if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return true }
        // PNG
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50,
           bytes[2] == 0x4E, bytes[3] == 0x47 { return true }
        // GIF
        if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49,
           bytes[2] == 0x46, bytes[3] == 0x38 { return true }
        // BMP
        if bytes[0] == 0x42, bytes[1] == 0x4D { return true }
        // WebP:RIFF....WEBP
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return true
        }
        return false
    }

    // MARK: - iTunes Search(封面来源 1)

    private static func searchITunes(artist: String, title: String) async -> CoverHit? {
        // 繁简各查一次:文件名歌手常是繁体(許嵩),iTunes 库里多为简体/英文
        for term in searchTerms(artist: artist, title: title) {
            var components = URLComponents(string: "https://itunes.apple.com/search")!
            components.queryItems = [
                URLQueryItem(name: "term", value: term),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "10"),
                URLQueryItem(name: "country", value: "CN"),
            ]
            guard let url = components.url,
                  let data = await download(url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]], !results.isEmpty
            else { continue }

            // 挑 artistName/trackName 与目标最接近的一条,别乱配
            let scored = results.map { item -> (score: Int, item: [String: Any]) in
                let a = (item["artistName"] as? String) ?? ""
                let t = (item["trackName"] as? String) ?? ""
                return (similarity(a, artist) + similarity(t, title) * 2, item)
            }.sorted { $0.score > $1.score }

            guard let best = scored.first, best.score >= 2 else { continue }
            let album = best.item["collectionName"] as? String
            var coverURL: URL?
            if let art = best.item["artworkUrl100"] as? String {
                coverURL = URL(string: art.replacingOccurrences(
                    of: "100x100bb", with: "600x600bb"))
            }
            return CoverHit(album: album, coverURL: coverURL)
        }
        return nil
    }

    // MARK: - MusicBrainz + Cover Art Archive(封面来源 2)

    /// MusicBrainz 限速 1 请求/秒:用 actor 预约时间槽串行化搜索请求,
    /// 并发补全(每批 3 首)时也不会同时打过去;被限/失败静默跳过。
    /// actor 在 sleep 处可重入:每个调用先把自己的时间槽写进 lastRequest 再睡,
    /// 后来者据此排到再下一个槽,不会撞车。
    private actor MusicBrainzRateLimiter {
        private var lastRequest: Date?

        func waitTurn() async {
            let now = Date()
            let earliest = lastRequest?.addingTimeInterval(1.05) ?? now
            let start = max(now, earliest)
            lastRequest = start
            let delay = start.timeIntervalSince(now)
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private static let musicBrainzLimiter = MusicBrainzRateLimiter()

    private struct MusicBrainzCandidate {
        var score: Int
        var preference: Int  // 专辑 > EP > 单曲,官方版加分,精选/现场/混音减分
        var date: String     // 同分时取发行更早的(原版优先于再版)
        var mbid: String
        var album: String?
    }

    /// 用 recording 搜索(按歌名查曲目)再取其 releases——直接按 release 查歌名
    /// 只能命中与歌同名的专辑/单曲,覆盖差得多。打分同 iTunes(阈值 >=2,歌名 x2),
    /// 候选发行版按分排序后逐个试 Cover Art Archive 的 front 封面(307 跳转图片,
    /// URLSession 默认跟随;404 = 没封面),最多试 3 个;全没封面则只带回专辑名。
    private static func searchMusicBrainz(artist: String, title: String) async -> CoverHit? {
        var albumOnlyHit: CoverHit?
        var triedCoverMBIDs: Set<String> = []

        // 原名 + 简体都试
        for (variantArtist, variantTitle) in nameVariants(artist: artist, title: title) {
            var queryParts = ["recording:\"\(luceneEscape(variantTitle))\""]
            if !variantArtist.isEmpty {
                queryParts.append("artist:\"\(luceneEscape(variantArtist))\"")
            }
            guard var components = URLComponents(
                string: "https://musicbrainz.org/ws/2/recording/") else { continue }
            components.queryItems = [
                URLQueryItem(name: "query", value: queryParts.joined(separator: " AND ")),
                URLQueryItem(name: "fmt", value: "json"),
                URLQueryItem(name: "limit", value: "10"),
            ]
            guard let url = components.url else { continue }
            await musicBrainzLimiter.waitTurn()
            guard let data = await download(url),
                  let json = jsonDictionary(data),
                  let recordings = json["recordings"] as? [[String: Any]],
                  !recordings.isEmpty
            else { continue }

            var candidates: [MusicBrainzCandidate] = []
            for recording in recordings {
                guard let recordingTitle = recording["title"] as? String else { continue }
                let credits = recording["artist-credit"] as? [[String: Any]] ?? []
                let creditNames: [String] = credits.compactMap { credit in
                    if let name = credit["name"] as? String { return name }
                    if let artistDict = credit["artist"] as? [String: Any] {
                        return artistDict["name"] as? String
                    }
                    return nil
                }
                let artistScore = artist.isEmpty ? 0 : max(
                    bestArtistSimilarity(creditNames, target: artist),
                    similarity(creditNames.joined(separator: " "), artist))
                let score = artistScore + similarity(recordingTitle, title) * 2
                guard score >= 2,
                      let releases = recording["releases"] as? [[String: Any]]
                else { continue }

                for release in releases {
                    guard let mbid = release["id"] as? String,
                          isValidMBID(mbid) else { continue }
                    var preference = 0
                    if let group = release["release-group"] as? [String: Any] {
                        switch group["primary-type"] as? String {
                        case "Album": preference += 6
                        case "EP": preference += 4
                        case "Single": preference += 2
                        default: break
                        }
                        if let secondary = group["secondary-types"] as? [String] {
                            if secondary.contains("Compilation") { preference -= 4 }
                            if secondary.contains("Live") { preference -= 2 }
                            if secondary.contains("Remix") { preference -= 2 }
                        }
                    }
                    if (release["status"] as? String) == "Official" { preference += 1 }
                    candidates.append(MusicBrainzCandidate(
                        score: score,
                        preference: preference,
                        date: (release["date"] as? String) ?? "9999",
                        mbid: mbid,
                        album: release["title"] as? String))
                }
            }

            candidates.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.preference != rhs.preference { return lhs.preference > rhs.preference }
                return lhs.date < rhs.date
            }
            var seen: Set<String> = []
            let unique = candidates.filter { seen.insert($0.mbid).inserted }
            guard let first = unique.first else { continue }
            if albumOnlyHit == nil {
                albumOnlyHit = CoverHit(album: first.album, coverURL: nil)
            }
            for candidate in unique.prefix(3)
            where !triedCoverMBIDs.contains(candidate.mbid) {
                triedCoverMBIDs.insert(candidate.mbid)
                guard let coverURL = URL(
                    string: "https://coverartarchive.org/release/\(candidate.mbid)/front")
                else { continue }
                if let data = await download(coverURL), isImageData(data) {
                    return CoverHit(album: candidate.album,
                                    coverURL: nil, coverData: data)
                }
            }
            // 这个变体没拿到封面,继续试下一个变体;专辑名已先记下
        }
        return albumOnlyHit
    }

    /// Lucene 短语转义:反斜杠和引号
    private static func luceneEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func isValidMBID(_ mbid: String) -> Bool {
        mbid.count >= 32 && mbid.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    // MARK: - Deezer(封面来源 3)

    private static func searchDeezer(artist: String, title: String) async -> CoverHit? {
        var albumOnlyHit: CoverHit?
        // 原名 + 简体都试
        for term in searchTerms(artist: artist, title: title) {
            guard var components = URLComponents(
                string: "https://api.deezer.com/search") else { continue }
            components.queryItems = [
                URLQueryItem(name: "q", value: term),
                URLQueryItem(name: "limit", value: "10"),
            ]
            guard let url = components.url,
                  let data = await download(url),
                  let json = jsonDictionary(data),
                  let results = json["data"] as? [[String: Any]], !results.isEmpty
            else { continue }

            let scored = results.map {
                item -> (score: Int, album: String?, coverURL: URL?) in
                let candidateTitle = (item["title"] as? String) ?? ""
                let candidateArtist =
                    ((item["artist"] as? [String: Any])?["name"] as? String) ?? ""
                let albumDict = item["album"] as? [String: Any]
                let album = albumDict?["title"] as? String
                let coverText = (albumDict?["cover_xl"] as? String)
                    ?? (albumDict?["cover_big"] as? String)
                    ?? (albumDict?["cover_medium"] as? String)
                var coverURL: URL?
                if let coverText, !coverText.isEmpty {
                    coverURL = URL(string: coverText)
                }
                let score = similarity(candidateArtist, artist)
                    + similarity(candidateTitle, title) * 2
                return (score, album, coverURL)
            }.sorted { $0.score > $1.score }

            guard let best = scored.first, best.score >= 2 else { continue }
            let hit = CoverHit(album: best.album, coverURL: best.coverURL)
            if hit.coverURL != nil { return hit }
            if albumOnlyHit == nil { albumOnlyHit = hit }
        }
        return albumOnlyHit
    }

    // MARK: - LRCLIB(歌词来源 1)

    private static func fetchLyrics(artist: String, title: String,
                                    duration: TimeInterval) async -> String? {
        for (a, t) in nameVariants(artist: artist, title: title) {
            var components = URLComponents(string: "https://lrclib.net/api/get")!
            var items = [
                URLQueryItem(name: "artist_name", value: a),
                URLQueryItem(name: "track_name", value: t),
            ]
            if duration > 0 {
                items.append(URLQueryItem(name: "duration",
                                          value: String(Int(duration.rounded()))))
            }
            components.queryItems = items
            guard let url = components.url,
                  let data = await download(url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if let synced = json["syncedLyrics"] as? String, !synced.isEmpty {
                return synced
            }
            if let plain = json["plainLyrics"] as? String, !plain.isEmpty {
                return plain
            }
        }
        // 精确查询没命中,再用 search 接口模糊查一次
        for term in searchTerms(artist: artist, title: title) {
            var components = URLComponents(string: "https://lrclib.net/api/search")!
            components.queryItems = [URLQueryItem(name: "q", value: term)]
            guard let url = components.url,
                  let data = await download(url),
                  let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { continue }
            let scored = list.map { item -> (score: Int, item: [String: Any]) in
                let a = (item["artistName"] as? String) ?? ""
                let t = (item["trackName"] as? String) ?? ""
                var score = similarity(a, artist) + similarity(t, title) * 2
                if duration > 0, let d = item["duration"] as? Double,
                   abs(d - duration) <= 3 { score += 2 }
                return (score, item)
            }.sorted { $0.score > $1.score }
            guard let best = scored.first, best.score >= 3 else { continue }
            if let synced = best.item["syncedLyrics"] as? String, !synced.isEmpty {
                return synced
            }
            if let plain = best.item["plainLyrics"] as? String, !plain.isEmpty {
                return plain
            }
        }
        return nil
    }

    // MARK: - 网易云音乐(歌词来源 2)

    private struct LyricsCandidate {
        var score: Int
        var id: String
    }

    /// 网易云歌词请求统一机型 iPhone 16 Pro(QQDevice),不带登录 cookie
    private static var neteaseHeaders: [String: String] {
        ["Referer": "https://music.163.com",
         "User-Agent": QQDevice.userAgent]
    }

    /// QQ 歌词请求统一机型 iPhone 16 Pro(QQDevice),不带登录 cookie
    private static var qqHeaders: [String: String] {
        ["Referer": "https://y.qq.com/",
         "User-Agent": QQDevice.userAgent]
    }

    /// 简体名优先查(网易/QQ 库里以简体为主);打分阈值 >=3(同 LRCLIB search),
    /// 时长差 <=3 秒加 2 分;过线候选按分试前 3 个,拿到像样歌词才算成功。
    private static func fetchNeteaseLyrics(artist: String, title: String,
                                           duration: TimeInterval) async -> String? {
        for term in simplifiedFirstSearchTerms(artist: artist, title: title) {
            guard var components = URLComponents(
                string: "https://music.163.com/api/search/get/web") else { continue }
            components.queryItems = [
                URLQueryItem(name: "csrf_token", value: ""),
                URLQueryItem(name: "type", value: "1"),
                URLQueryItem(name: "s", value: term),
                URLQueryItem(name: "offset", value: "0"),
                URLQueryItem(name: "limit", value: "10"),
            ]
            guard let url = components.url,
                  let data = await download(url, headers: neteaseHeaders),
                  let json = jsonDictionary(data),
                  let result = json["result"] as? [String: Any],
                  let songs = result["songs"] as? [[String: Any]], !songs.isEmpty
            else { continue }

            var candidates: [LyricsCandidate] = []
            for song in songs {
                guard let id = stringID(song["id"]) else { continue }
                let candidateTitle = (song["name"] as? String) ?? ""
                // 旧接口 artists,新接口 ar;都认
                let artistList = (song["artists"] as? [[String: Any]])
                    ?? (song["ar"] as? [[String: Any]]) ?? []
                let artistNames = artistList.compactMap { $0["name"] as? String }
                var score = bestArtistSimilarity(artistNames, target: artist)
                    + similarity(candidateTitle, title) * 2
                // duration 毫秒(新接口 dt)
                if duration > 0,
                   let durationMs = doubleValue(song["duration"] ?? song["dt"]),
                   abs(durationMs / 1000 - duration) <= 3 {
                    score += 2
                }
                candidates.append(LyricsCandidate(score: score, id: id))
            }
            candidates.sort { $0.score > $1.score }

            for candidate in candidates.filter({ $0.score >= 3 }).prefix(3) {
                guard var lyricComponents = URLComponents(
                    string: "https://music.163.com/api/song/lyric") else { continue }
                lyricComponents.queryItems = [
                    URLQueryItem(name: "id", value: candidate.id),
                    URLQueryItem(name: "lv", value: "1"),
                    URLQueryItem(name: "kv", value: "1"),
                    URLQueryItem(name: "tv", value: "-1"),
                ]
                guard let lyricURL = lyricComponents.url,
                      let lyricData = await download(lyricURL, headers: neteaseHeaders),
                      let lyricJSON = jsonDictionary(lyricData),
                      let lrc = lyricJSON["lrc"] as? [String: Any],
                      let lyric = lrc["lyric"] as? String,
                      let cleaned = cleanedLyrics(lyric)
                else { continue }
                return cleaned
            }
        }
        return nil
    }

    // MARK: - QQ 音乐(歌词来源 3)

    /// 简体名优先查;打分/阈值/时长加分同网易云。
    /// 歌词 nobase64=1 时为明文,但仍做 HTML 实体解码 + base64 兜底判断。
    private static func fetchQQLyrics(artist: String, title: String,
                                      duration: TimeInterval) async -> String? {
        for term in simplifiedFirstSearchTerms(artist: artist, title: title) {
            guard var components = URLComponents(
                string: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp")
            else { continue }
            components.queryItems = [
                URLQueryItem(name: "format", value: "json"),
                URLQueryItem(name: "p", value: "1"),
                URLQueryItem(name: "n", value: "10"),
                URLQueryItem(name: "w", value: term),
            ]
            guard let url = components.url,
                  let data = await download(url, headers: qqHeaders),
                  let json = jsonDictionaryAllowingJSONP(data),
                  let dataDict = json["data"] as? [String: Any],
                  let songDict = dataDict["song"] as? [String: Any],
                  let list = songDict["list"] as? [[String: Any]], !list.isEmpty
            else { continue }

            var candidates: [LyricsCandidate] = []
            for song in list {
                guard let songmid = song["songmid"] as? String,
                      !songmid.isEmpty else { continue }
                let candidateTitle = (song["songname"] as? String) ?? ""
                let singerList = song["singer"] as? [[String: Any]] ?? []
                let singerNames = singerList.compactMap { $0["name"] as? String }
                var score = bestArtistSimilarity(singerNames, target: artist)
                    + similarity(candidateTitle, title) * 2
                // interval 为秒
                if duration > 0, let interval = doubleValue(song["interval"]),
                   abs(interval - duration) <= 3 {
                    score += 2
                }
                candidates.append(LyricsCandidate(score: score, id: songmid))
            }
            candidates.sort { $0.score > $1.score }

            for candidate in candidates.filter({ $0.score >= 3 }).prefix(3) {
                guard var lyricComponents = URLComponents(
                    string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")
                else { continue }
                lyricComponents.queryItems = [
                    URLQueryItem(name: "songmid", value: candidate.id),
                    URLQueryItem(name: "format", value: "json"),
                    URLQueryItem(name: "nobase64", value: "1"),
                ]
                guard let lyricURL = lyricComponents.url,
                      let lyricData = await download(lyricURL, headers: qqHeaders),
                      let lyricJSON = jsonDictionaryAllowingJSONP(lyricData),
                      let lyric = lyricJSON["lyric"] as? String,
                      let cleaned = cleanedLyrics(decodePossibleBase64(lyric))
                else { continue }
                return cleaned
            }
        }
        return nil
    }

    // MARK: - 歌词清洗

    /// 去掉信息行(作词/作曲/编曲/制作人等)与 [ti:]/[ar:] 等元数据标签
    /// ([offset:] 保留,它影响时间轴),保留时间轴行;纯文本歌词也接受。
    /// 校验:清洗后至少 3 行有内容,否则视为没拿到(避免存空壳误判已补全)。
    private static func cleanedLyrics(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let decoded = decodeHTMLEntities(raw)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var kept: [String] = []
        var contentLines = 0
        for line in decoded.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if isMetadataTagLine(trimmed) {
                if trimmed.lowercased().hasPrefix("[offset:") {
                    kept.append(trimmed)
                }
                continue
            }
            let content = stripTimestamps(trimmed)
                .trimmingCharacters(in: .whitespaces)
            if content.isEmpty { continue }  // 只有时间轴没有字的行
            if isCreditLine(content) { continue }
            kept.append(trimmed)
            contentLines += 1
        }
        guard contentLines >= 3 else { return nil }
        return kept.joined(separator: "\n")
    }

    /// 整行是 [ti:...]/[ar:...] 这类字母键元数据标签(时间轴 [00:12] 不算)
    private static func isMetadataTagLine(_ line: String) -> Bool {
        guard line.hasPrefix("["),
              let close = line.firstIndex(of: "]"),
              close == line.index(before: line.endIndex)
        else { return false }
        let inside = line[line.index(after: line.startIndex)..<close]
        guard let colon = inside.firstIndex(of: ":") else { return false }
        let key = inside[..<colon]
        return !key.isEmpty && key.allSatisfy { $0.isLetter || $0 == "#" }
    }

    /// 去掉行首一个或多个时间轴 [mm:ss.xx],返回歌词内容部分
    private static func stripTimestamps(_ line: String) -> String {
        var rest = Substring(line)
        while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
            let inside = rest[rest.index(after: rest.startIndex)..<close]
            guard let first = inside.first, first.isNumber,
                  inside.contains(":") else { break }
            rest = rest[rest.index(after: close)...]
            while rest.hasPrefix(" ") || rest.hasPrefix("\t") {
                rest = rest.dropFirst()
            }
        }
        return String(rest)
    }

    /// 作词/作曲/编曲/制作人等信息行:关键词开头且后面跟冒号/空格/斜杠才算,
    /// 避免误伤「词不达意」这类正常歌词行(单字「词/曲」只认冒号)。
    private static func isCreditLine(_ content: String) -> Bool {
        if content.contains("未经许可") || content.contains("版权所有") {
            return true
        }
        let lowered = content.lowercased()
        for prefix in ["lyrics by", "music by", "produced by",
                       "arranged by", "composed by", "written by"] {
            if lowered.hasPrefix(prefix) { return true }
        }
        let keywords = [
            "作词人", "作曲人", "作词", "作曲", "编曲", "制作人", "制作",
            "词曲", "填词", "谱曲", "混音师", "混音", "母带工程师", "母带",
            "录音师", "录音", "演唱", "歌手", "专辑", "歌曲",
            "发行公司", "发行", "出品公司", "出品", "监制", "统筹", "企划",
            "和声", "吉他", "贝斯", "鼓手", "键盘", "弦乐", "版权",
            "OP", "SP", "词", "曲",
        ]
        for keyword in keywords where content.hasPrefix(keyword) {
            let rest = String(content.dropFirst(keyword.count))
            if rest.isEmpty || rest.hasPrefix(":") || rest.hasPrefix("：")
                || rest.hasPrefix("/") {
                return true
            }
            if keyword.count > 1,
               rest.hasPrefix(" ") || rest.hasPrefix("\t") {
                return true
            }
        }
        return false
    }

    /// 解码 HTML 实体:&#58; &#10; &#x3A; &amp; 等(QQ 歌词常见)
    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        for (entity, replacement) in [
            ("&nbsp;", " "), ("&quot;", "\""), ("&apos;", "'"),
            ("&#39;", "'"), ("&lt;", "<"), ("&gt;", ">"),
        ] {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        if let regex = try? NSRegularExpression(
            pattern: "&#(x[0-9A-Fa-f]+|[0-9]+);") {
            let nsText = result as NSString
            var output = ""
            var lastLocation = 0
            let matches = regex.matches(
                in: result,
                range: NSRange(location: 0, length: nsText.length))
            for match in matches {
                output += nsText.substring(with: NSRange(
                    location: lastLocation,
                    length: match.range.location - lastLocation))
                let codeText = nsText.substring(with: match.range(at: 1))
                let value: UInt32?
                if codeText.hasPrefix("x") || codeText.hasPrefix("X") {
                    value = UInt32(String(codeText.dropFirst()), radix: 16)
                } else {
                    value = UInt32(codeText)
                }
                if let value, let scalar = UnicodeScalar(value) {
                    output.append(Character(scalar))
                } else {
                    output += nsText.substring(with: match.range)
                }
                lastLocation = match.range.location + match.range.length
            }
            output += nsText.substring(from: lastLocation)
            result = output
        }
        // &amp; 最后解,避免把 &amp;#58; 二次解码
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// QQ 歌词兜底:nobase64=1 本应是明文,若仍像 base64(单行、无时间轴、
    /// 解出来是多行文本)就解一层,否则原样返回
    private static func decodePossibleBase64(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 40,
              !trimmed.contains("\n"), !trimmed.contains("[")
        else { return text }
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.allSatisfy({
                  $0.isLetter || $0.isNumber || "+/=".contains(String($0))
              }),
              let data = Data(base64Encoded: compact),
              let decoded = String(data: data, encoding: .utf8),
              decoded.contains("\n") || decoded.contains("[")
        else { return text }
        return decoded
    }

    // MARK: - 工具

    /// 原名 + 繁转简,去重
    private static func nameVariants(artist: String, title: String) -> [(String, String)] {
        var variants: [(String, String)] = [(artist, title)]
        let sArtist = toSimplified(artist)
        let sTitle = toSimplified(title)
        if sArtist != artist || sTitle != title {
            variants.append((sArtist, sTitle))
        }
        return variants
    }

    private static func searchTerms(artist: String, title: String) -> [String] {
        nameVariants(artist: artist, title: title)
            .map { $0.0.isEmpty ? $0.1 : "\($0.0) \($0.1)" }
    }

    /// 简体优先的搜索词(网易/QQ 用),与原名相同则只查一次
    private static func simplifiedFirstSearchTerms(artist: String,
                                                   title: String) -> [String] {
        let sArtist = toSimplified(artist)
        let sTitle = toSimplified(title)
        var variants: [(String, String)] = [(sArtist, sTitle)]
        if sArtist != artist || sTitle != title {
            variants.append((artist, title))
        }
        return variants.map { $0.0.isEmpty ? $0.1 : "\($0.0) \($0.1)" }
    }

    static func toSimplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }

    /// 粗略相似度:繁简归一后,相等=3,互相包含=2,共同前缀>=2字=1
    private static func similarity(_ a: String, _ b: String) -> Int {
        let x = toSimplified(a).lowercased().trimmingCharacters(in: .whitespaces)
        let y = toSimplified(b).lowercased().trimmingCharacters(in: .whitespaces)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        if x == y { return 3 }
        if x.contains(y) || y.contains(x) { return 2 }
        let prefix = zip(x, y).prefix(while: { $0 == $1 }).count
        return prefix >= 2 ? 1 : 0
    }

    /// 多个候选歌手名(合唱/feat)取与目标最像的一个
    private static func bestArtistSimilarity(_ names: [String], target: String) -> Int {
        names.map { similarity($0, target) }.max() ?? 0
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func jsonDictionary(_ data: Data?) -> [String: Any]? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data)
                  as? [String: Any]
        else { return nil }
        return object
    }

    /// QQ 接口偶尔返回 JSONP 包裹 MusicJsonCallback({...}),兜底剥一层
    private static func jsonDictionaryAllowingJSONP(_ data: Data?) -> [String: Any]? {
        if let dictionary = jsonDictionary(data) { return dictionary }
        guard let data,
              let text = String(data: data, encoding: .utf8),
              let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"), start < end
        else { return nil }
        return jsonDictionary(String(text[start...end]).data(using: .utf8))
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func stringID(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    /// headers 可覆盖默认 UA(网易/QQ 需要 Referer + 浏览器 UA)
    private static func download(_ url: URL,
                                 headers: [String: String] = [:]) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("LosslessPlayer/1.0", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return data
    }
}
