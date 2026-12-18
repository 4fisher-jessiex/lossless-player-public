import Foundation
import CryptoKit
import Security
import Combine

// Qobuz 下载整合进无损播放器:API 层 + 下载引擎。
// API 层移植自 Qobuz 下载器(QobuzDownloader-flat/QobuzAPI.swift),逻辑原样保留,
// 只做了三件事:类型加 Q 前缀避免和播放器 Track 等重名;去掉联网抓 app 凭证和
// 邮箱密码登录(Qobuz 已停用,只用内置 fallback 凭证 + USER_ID/token 登录);
// 下载落盘改到播放器音乐库 Documents/Music,下完通知 UI 刷新音乐库。

enum QobuzError: Error, LocalizedError {
    case badResponse
    case httpError(Int, String)
    case noDownloadURL
    case credentialsMissing
    case badLink

    var errorDescription: String? {
        switch self {
        case .badResponse:
            return "服务器返回异常"
        case .httpError(let code, let msg):
            return "请求失败 (\(code)): \(msg)"
        case .noDownloadURL:
            return "拿不到下载地址(可能该音质没有,或 token 过期)"
        case .credentialsMissing:
            return "先填 USER_ID 和 token"
        case .badLink:
            return "链接看不懂:请粘贴 play.qobuz.com 的专辑或单曲链接"
        }
    }
}

struct QLoginUser: Decodable {
    let id: Int?
}

struct QLoginResponse: Decodable {
    let user_auth_token: String?
    let user: QLoginUser?
    let id: Int?
}

struct QFileURLResponse: Decodable {
    let url: String?
    let mime_type: String?
    let sampling_rate: Double?
    let bit_depth: Int?
    let format_id: Int?
}

struct QPerformer: Decodable {
    let id: String?
    let name: String?

    enum CodingKeys: String, CodingKey { case id, name }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try? c.decode(String.self, forKey: .id) }
        name = try? c.decode(String.self, forKey: .name)
    }
    init(name: String?) { id = nil; self.name = name }
}

/// 专辑封面图:Qobuz 返回 small/large/thumbnail 三档
struct QImage: Decodable {
    let small: String?
    let large: String?
    let thumbnail: String?
    var bestURL: URL? {
        for candidate in [large, small, thumbnail] {
            if let candidate, let url = URL(string: candidate) { return url }
        }
        return nil
    }
}

struct QTrack: Decodable {
    let id: String
    let title: String?
    let track_number: Int?
    let duration: Int?
    let performer: QPerformer?

    enum CodingKeys: String, CodingKey { case id, title, track_number, duration, performer }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        title = try? c.decode(String.self, forKey: .title)
        track_number = try? c.decode(Int.self, forKey: .track_number)
        if let d = try? c.decode(Int.self, forKey: .duration) { duration = d }
        else if let d = try? c.decode(Double.self, forKey: .duration) { duration = Int(d) }
        else { duration = nil }
        performer = try? c.decode(QPerformer.self, forKey: .performer)
    }

    /// 边下边播时由播放器曲目信息构造(搜索/榜单点播);
    /// duration 带上,缓存侧估算总大小/5% 阈值才准
    init(id: String, title: String?, trackNumber: Int?,
         performerName: String?, duration: Int? = nil) {
        self.id = id
        self.title = title
        self.track_number = trackNumber
        self.duration = duration
        self.performer = performerName.map { QPerformer(name: $0) }
    }
}

struct QTrackList: Decodable {
    let items: [QTrack]?
}

struct QArtist: Decodable {
    let id: String?
    let name: String?
    let image: QImage?

    enum CodingKeys: String, CodingKey { case id, name, image }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try? c.decode(String.self, forKey: .id) }
        name = try? c.decode(String.self, forKey: .name)
        image = try? c.decode(QImage.self, forKey: .image)
    }
}

struct QAlbum: Decodable {
    let id: String
    let title: String?
    let artist: QArtist?
    let image: QImage?
    let tracks: QTrackList?

    enum CodingKeys: String, CodingKey { case id, title, artist, image, tracks }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        title = try? c.decode(String.self, forKey: .title)
        artist = try? c.decode(QArtist.self, forKey: .artist)
        image = try? c.decode(QImage.self, forKey: .image)
        tracks = try? c.decode(QTrackList.self, forKey: .tracks)
    }
}

// MARK: - 搜索结果:只取展示要用的字段,缺了也不报错。
// track/search 和 album/search 的返回形状以 streamrip 的 Qobuz 客户端为准:
// {"tracks": {"total": N, "items": [...]}} / {"albums": {"total": N, "items": [...]}}。
// /catalog/search 没在 streamrip 里用过,形状没验证过,所以不用它。

struct QSearchAlbumRef: Decodable {
    let id: String?
    let title: String?
    let image: QImage?

    enum CodingKeys: String, CodingKey { case id, title, image }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try? c.decode(String.self, forKey: .id) }
        title = try? c.decode(String.self, forKey: .title)
        image = try? c.decode(QImage.self, forKey: .image)
    }
}

struct QSearchTrackItem: Decodable, Identifiable {
    let id: String
    let title: String?
    let duration: Int?
    let performer: QPerformer?
    let album: QSearchAlbumRef?

    enum CodingKeys: String, CodingKey { case id, title, duration, performer, album }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        title = try? c.decode(String.self, forKey: .title)
        if let d = try? c.decode(Int.self, forKey: .duration) { duration = d }
        else if let d = try? c.decode(Double.self, forKey: .duration) { duration = Int(d) }
        else { duration = nil }
        performer = try? c.decode(QPerformer.self, forKey: .performer)
        album = try? c.decode(QSearchAlbumRef.self, forKey: .album)
    }
}

struct QSearchAlbumItem: Decodable, Identifiable {
    let id: String
    let title: String?
    let artist: QArtist?
    let image: QImage?

    enum CodingKeys: String, CodingKey { case id, title, artist, image }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        title = try? c.decode(String.self, forKey: .title)
        artist = try? c.decode(QArtist.self, forKey: .artist)
        image = try? c.decode(QImage.self, forKey: .image)
    }
}

struct QSearchArtistItem: Decodable, Identifiable {
    let id: String
    let name: String?
    let albumsCount: Int?
    let image: QImage?

    enum CodingKeys: String, CodingKey {
        case id, name, albumsCount = "albums_count", image
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        name = try? c.decode(String.self, forKey: .name)
        albumsCount = try? c.decode(Int.self, forKey: .albumsCount)
        image = try? c.decode(QImage.self, forKey: .image)
    }
}

struct QPlaylistOwner: Decodable {
    let name: String?
}

struct QSearchPlaylistItem: Decodable, Identifiable {
    let id: String
    let name: String?
    let owner: QPlaylistOwner?
    let tracksCount: Int?
    let image: QImage?
    let imageRectangle: [String]?

    enum CodingKeys: String, CodingKey {
        case id, name, owner, tracksCount = "tracks_count", image
        case imageRectangle = "image_rectangle"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        name = try? c.decode(String.self, forKey: .name)
        owner = try? c.decode(QPlaylistOwner.self, forKey: .owner)
        tracksCount = try? c.decode(Int.self, forKey: .tracksCount)
        image = try? c.decode(QImage.self, forKey: .image)
        imageRectangle = try? c.decode([String].self, forKey: .imageRectangle)
    }

    var coverURL: URL? {
        if let url = image?.bestURL { return url }
        if let first = imageRectangle?.first { return URL(string: first) }
        return nil
    }
}

struct QArtistSearchResponse: Decodable {
    let artists: QSearchItems<QSearchArtistItem>?
}

struct QPlaylistSearchResponse: Decodable {
    let playlists: QSearchItems<QSearchPlaylistItem>?
}

// 歌手详情:/artist/get?extra=albums 返回的 albums 项和搜索专辑同形。
struct QArtistDetail: Decodable {
    let id: String
    let name: String?
    let image: QImage?
    let albums: QSearchItems<QSearchAlbumItem>?

    enum CodingKeys: String, CodingKey { case id, name, image, albums }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        name = try? c.decode(String.self, forKey: .name)
        image = try? c.decode(QImage.self, forKey: .image)
        albums = try? c.decode(QSearchItems<QSearchAlbumItem>.self, forKey: .albums)
    }
}

// 歌单:/playlist/get?extra=tracks,track_ids 返回。注意 tracks 有时是空的
// (2026-07 起接口改动),这时只给 track_ids,要逐个调 track/get 拿曲目。
struct QPlaylist: Decodable {
    let id: String
    let name: String?
    let tracks: QTrackList?
    let trackIds: [String]?

    enum CodingKeys: String, CodingKey { case id, name, tracks, trackIds = "track_ids" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let i = try? c.decode(Int.self, forKey: .id) { id = String(i) }
        else { id = try c.decode(String.self, forKey: .id) }
        name = try? c.decode(String.self, forKey: .name)
        tracks = try? c.decode(QTrackList.self, forKey: .tracks)
        if let ints = try? c.decode([Int].self, forKey: .trackIds) { trackIds = ints.map(String.init) }
        else { trackIds = try? c.decode([String].self, forKey: .trackIds) }
    }
}

struct QSearchItems<T: Decodable>: Decodable {
    let total: Int?
    let items: [T]?
}

struct QTrackSearchResponse: Decodable {
    let tracks: QSearchItems<QSearchTrackItem>?
}

struct QAlbumSearchResponse: Decodable {
    let albums: QSearchItems<QSearchAlbumItem>?
}

struct QobuzAPI {
    static let base = "https://www.qobuz.com/api.json/0.2"
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:109.0) Gecko/20100101 Firefox/110.0"
    // Qobuz app 凭证不再硬编码(仓库公开):CI 编译前从 GitHub Secrets
    // 生成 Secrets.generated.swift 注入;无注入时为空,Qobuz 功能降级提示。
    static var fallbackAppId: String { Secrets.qobuzAppId }
    static var fallbackAppSecret: String { Secrets.qobuzAppSecret }

    static func md5Hex(_ s: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(s.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - HTTP

    static func get(path: String, query: [String: String], appId: String, token: String?) async throws -> Data {
        var comps = URLComponents(string: base + path)!
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        var req = URLRequest(url: comps.url!)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(appId, forHTTPHeaderField: "X-App-Id")
        if let token = token {
            req.setValue(token, forHTTPHeaderField: "X-User-Auth-Token")
        }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            AppLog.error("Qobuz", "GET \(path) 网络失败:\(error.localizedDescription)")
            throw error
        }
        guard let http = resp as? HTTPURLResponse else {
            AppLog.error("Qobuz", "GET \(path) 返回不是 HTTP 响应")
            throw QobuzError.badResponse
        }
        AppLog.log("Qobuz", "GET \(path) -> HTTP \(http.statusCode)(\(data.count)B)")
        guard http.statusCode == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw QobuzError.httpError(http.statusCode, msg)
        }
        return data
    }

    // MARK: - API calls

    static func login(userId: String, token: String, appId: String) async throws -> String {
        let data = try await get(path: "/user/login",
                                 query: ["user_id": userId, "user_auth_token": token],
                                 appId: appId, token: nil)
        let resp = try JSONDecoder().decode(QLoginResponse.self, from: data)
        return resp.user_auth_token ?? token
    }

    static func fileURL(trackId: String, formatId: String, appId: String, secret: String, token: String) async throws -> String? {
        let info = try await fileURLInfo(trackId: trackId, formatId: formatId, intent: "stream", appId: appId, secret: secret, token: token)
        return info.url
    }

    // 取下载地址的完整响应。
    static func fileURLInfo(trackId: String, formatId: String, intent: String, appId: String, secret: String, token: String) async throws -> QFileURLResponse {
        let ts = String(Int(Date().timeIntervalSince1970))
        let raw = "trackgetFileUrlformat_id\(formatId)intent\(intent)track_id\(trackId)\(ts)\(secret)"
        let sig = md5Hex(raw)
        AppLog.log("Qobuz", "getFileUrl track=\(trackId) format_id=\(formatId) intent=\(intent)")
        let data = try await get(path: "/track/getFileUrl",
                                 query: ["track_id": trackId, "format_id": formatId,
                                         "intent": intent, "request_ts": ts, "request_sig": sig],
                                 appId: appId, token: token)
        let info = try JSONDecoder().decode(QFileURLResponse.self, from: data)
        AppLog.log("Qobuz", "getFileUrl format_id=\(formatId) 返回 mime=\(info.mime_type ?? "(空)") 采样率=\(info.sampling_rate.map { String($0) } ?? "(空)") 有URL=\(info.url?.isEmpty == false ? "是" : "否")")
        return info
    }

    static func album(albumId: String, appId: String, token: String) async throws -> QAlbum {
        let data = try await get(path: "/album/get",
                                 query: ["album_id": albumId, "limit": "1200"],
                                 appId: appId, token: token)
        return try JSONDecoder().decode(QAlbum.self, from: data)
    }

    static func track(trackId: String, appId: String, token: String) async throws -> QTrack {
        let data = try await get(path: "/track/get",
                                 query: ["track_id": trackId],
                                 appId: appId, token: token)
        return try JSONDecoder().decode(QTrack.self, from: data)
    }

    // MARK: - 搜索:track/search + album/search 各取 20 条,不用签名,只要 X-App-Id + token。
    // 搜索接口偶尔报 400 "check your Algolia Application Id",过 3 秒重试一次就好
    // (streamrip 也是这么处理的)。

    static func searchTracks(query: String, appId: String, token: String) async throws -> [QSearchTrackItem] {
        let data = try await searchData(path: "/track/search", query: query, appId: appId, token: token)
        let resp = try JSONDecoder().decode(QTrackSearchResponse.self, from: data)
        return resp.tracks?.items ?? []
    }

    static func searchAlbums(query: String, appId: String, token: String) async throws -> [QSearchAlbumItem] {
        let data = try await searchData(path: "/album/search", query: query, appId: appId, token: token)
        let resp = try JSONDecoder().decode(QAlbumSearchResponse.self, from: data)
        return resp.albums?.items ?? []
    }

    // 歌手和歌单搜索:和歌曲/专辑一样的 {media_type}/search 形状
    // (streamrip 的 search 就是按 media_type 拼 endpoint,取 "{media_type}s" 下的 items)。
    static func searchArtists(query: String, appId: String, token: String) async throws -> [QSearchArtistItem] {
        let data = try await searchData(path: "/artist/search", query: query, appId: appId, token: token)
        let resp = try JSONDecoder().decode(QArtistSearchResponse.self, from: data)
        return resp.artists?.items ?? []
    }

    static func searchPlaylists(query: String, appId: String, token: String) async throws -> [QSearchPlaylistItem] {
        let data = try await searchData(path: "/playlist/search", query: query, appId: appId, token: token)
        let resp = try JSONDecoder().decode(QPlaylistSearchResponse.self, from: data)
        return resp.playlists?.items ?? []
    }

    // 歌手详情:带专辑列表(extra=albums),streamrip 取歌手全集就是这么调的。
    static func artist(artistId: String, appId: String, token: String) async throws -> QArtistDetail {
        let data = try await get(path: "/artist/get",
                                 query: ["artist_id": artistId, "extra": "albums", "limit": "500", "offset": "0"],
                                 appId: appId, token: token)
        return try JSONDecoder().decode(QArtistDetail.self, from: data)
    }

    // 歌单详情:extra 同时要 tracks 和 track_ids,哪个有就用哪个。
    static func playlist(playlistId: String, appId: String, token: String) async throws -> QPlaylist {
        let data = try await get(path: "/playlist/get",
                                 query: ["playlist_id": playlistId, "extra": "tracks,track_ids", "limit": "500", "offset": "0"],
                                 appId: appId, token: token)
        return try JSONDecoder().decode(QPlaylist.self, from: data)
    }

    // MARK: - 发现页:官方推荐
    // /album/getFeatured?type=new-releases|most-streamed|editor-picks|press-awards
    // /playlist/getFeatured?type=editor-picks。返回形状和搜索一样
    // {"albums":{"items":[...]}} / {"playlists":{"items":[...]}}。
    // 不签名、带 X-App-Id + token;拿不到就抛错,发现页静默隐藏该板块。

    static func featuredAlbums(type: String, limit: Int = 20,
                               appId: String, token: String) async throws -> [QSearchAlbumItem] {
        let data = try await get(path: "/album/getFeatured",
                                 query: ["type": type, "genre_ids": "",
                                         "limit": String(limit), "offset": "0"],
                                 appId: appId, token: token)
        let resp = try JSONDecoder().decode(QAlbumSearchResponse.self, from: data)
        return resp.albums?.items ?? []
    }

    static func featuredPlaylists(type: String, limit: Int = 20,
                                  appId: String, token: String) async throws -> [QSearchPlaylistItem] {
        let data = try await get(path: "/playlist/getFeatured",
                                 query: ["type": type, "genre_ids": "",
                                         "limit": String(limit), "offset": "0"],
                                 appId: appId, token: token)
        let resp = try JSONDecoder().decode(QPlaylistSearchResponse.self, from: data)
        return resp.playlists?.items ?? []
    }

    static func searchData(path: String, query: String, appId: String, token: String) async throws -> Data {
        do {
            return try await get(path: path, query: ["query": query, "limit": "20", "offset": "0"], appId: appId, token: token)
        } catch let e as QobuzError {
            if case .httpError(let code, let msg) = e, code == 400, msg.contains("Algolia") {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                return try await get(path: path, query: ["query": query, "limit": "20", "offset": "0"], appId: appId, token: token)
            }
            throw e
        }
    }

    // MARK: - 歌词
    // Qobuz 的 FLAC 文件里不带歌词,歌词要另外调接口拿,分两步(2026-06-10 由 Joren 的
    // qbz 项目对着真接口实测验证,见其 lyrics DTO 提交):
    //   1. 签名 GET /track/lyricsUrl -> {"track_id": 266725027, "album_id": "...",
    //      "lyrics_url": "https://...cloudfront.net/..."};404 = 这首歌没有歌词。
    //   2. 直接 GET 那个 lyrics_url(预签名的 CloudFront 链接,不带任何鉴权头) ->
    //      {"original": {"type": "wsync"|"plain", "lang": "en", "lines": [...]}}。
    // "wsync" 是逐词同步:每行带毫秒 start/end;空行(段落分隔)没有 start/end。
    // "plain" 是纯文本:每行是 {"line": "..."} 对象(个别情况是裸字符串)。
    // 没有歌词时返回 nil,绝不抛错;只有网络不通等传输错误会抛错,由调用方记一句日志后跳过。

    // 不抛错的原始 GET:返回 (HTTP 状态, 数据)。只在网络不通时抛错,非 200 也照常返回。
    static func getRaw(path: String, query: [String: String], appId: String, token: String?) async throws -> (Int, Data) {
        var comps = URLComponents(string: base + path)!
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        var req = URLRequest(url: comps.url!)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(appId, forHTTPHeaderField: "X-App-Id")
        if let token = token {
            req.setValue(token, forHTTPHeaderField: "X-User-Auth-Token")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    // 直接 GET 一个完整 URL。歌词 CDN 链接是预签名的,不带任何鉴权头(实测裸 GET 能拿到)。
    static func getRawURL(_ urlString: String) async throws -> (Int, Data) {
        guard let url = URL(string: urlString) else { throw QobuzError.badResponse }
        let (data, resp) = try await URLSession.shared.data(from: url)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    // 第 1 步:签名的 /track/lyricsUrl。返回 lyrics_url,没有歌词返回 nil。
    // 401 单独抛出来(让调用方提示 token 可能过期),其他非 200 一律当作没有歌词。
    static func lyricsURL(trackId: String, appId: String, secret: String, token: String) async throws -> String? {
        let ts = String(Int(Date().timeIntervalSince1970))
        let raw = "tracklyricsUrl" + "track_id" + trackId + ts + secret
        let sig = md5Hex(raw)
        let (status, data) = try await getRaw(path: "/track/lyricsUrl",
            query: ["track_id": trackId, "request_ts": ts, "request_sig": sig],
            appId: appId, token: token)
        if status == 401 { throw QobuzError.httpError(401, "token 可能过期了") }
        guard status == 200 else { return nil }
        let env = try? JSONDecoder().decode(QLyricsUrlsEnvelope.self, from: data)
        return env?.lyrics_url
    }

    // 第 1+2 步:拿整份歌词。nil = 这首歌在 Qobuz 上没有歌词(404、无 lyrics_url、
    // 无 original、解析失败都算)。只有网络不通等传输错误会抛错。
    static func lyrics(trackId: String, appId: String, secret: String, token: String) async throws -> QFetchedLyrics? {
        guard let url = try await lyricsURL(trackId: trackId, appId: appId, secret: secret, token: token) else { return nil }
        let (status, data) = try await getRawURL(url)
        guard status == 200 else { return nil }
        guard let doc = try? JSONDecoder().decode(QLyricsDocument.self, from: data),
              let content = doc.original else { return nil }
        switch content {
        case .synced(let lines):
            let synced = lines.compactMap { l -> (Int, String)? in
                guard let s = l.start, !l.line.isEmpty else { return nil }
                return (s, l.line)
            }
            let plain = collapseBlankLines(lines.map { $0.line })
            guard !synced.isEmpty || !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return QFetchedLyrics(syncedLines: synced, plainText: plain)
        case .plain(let lines):
            let plain = collapseBlankLines(lines.map { $0.line })
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return QFetchedLyrics(syncedLines: [], plainText: plain)
        }
    }

    // 纯文本歌词:行间空行保留(段落分隔),连续空行压成一行,首尾去空行。
    static func collapseBlankLines(_ lines: [String]) -> String {
        var out: [String] = []
        var lastBlank = true
        for l in lines {
            if l.trimmingCharacters(in: .whitespaces).isEmpty {
                if !lastBlank { out.append(""); lastBlank = true }
            } else {
                out.append(l)
                lastBlank = false
            }
        }
        while out.last == "" { out.removeLast() }
        return out.joined(separator: "\n")
    }
}

// MARK: - 歌词数据结构

struct QLyricsUrlsEnvelope: Decodable {
    let lyrics_url: String?
    enum CodingKeys: String, CodingKey { case lyrics_url }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lyrics_url = try? c.decode(String.self, forKey: .lyrics_url)
    }
}

struct QLyricsWord: Decodable {
    let word: String
    let start: Int
    let end: Int
    enum CodingKeys: String, CodingKey { case word, start, end }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        word = (try? c.decode(String.self, forKey: .word)) ?? ""
        start = (try? c.decode(Int.self, forKey: .start)) ?? 0
        end = (try? c.decode(Int.self, forKey: .end)) ?? 0
    }
}

struct QLyricsSyncedLine: Decodable {
    let line: String
    let words: [QLyricsWord]
    let start: Int?
    let end: Int?
    enum CodingKeys: String, CodingKey { case line, words, start, end }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        line = (try? c.decode(String.self, forKey: .line)) ?? ""
        words = (try? c.decode([QLyricsWord].self, forKey: .words)) ?? []
        start = try? c.decode(Int.self, forKey: .start)
        end = try? c.decode(Int.self, forKey: .end)
    }
}

struct QLyricsPlainLine: Decodable {
    let line: String
    enum CodingKeys: String, CodingKey { case line }
    init(from decoder: Decoder) throws {
        // 实测 Qobuz 返回的是 {"line": "..."} 对象;个别情况是裸字符串。
        if let c = try? decoder.container(keyedBy: CodingKeys.self) {
            line = (try? c.decode(String.self, forKey: .line)) ?? ""
            return
        }
        line = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
    }
}

enum QLyricsContent: Decodable {
    case synced([QLyricsSyncedLine])
    case plain([QLyricsPlainLine])
    enum CodingKeys: String, CodingKey { case type, lines }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = (try? c.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "wsync", "lsync":
            self = .synced((try? c.decode([QLyricsSyncedLine].self, forKey: .lines)) ?? [])
        default:
            self = .plain((try? c.decode([QLyricsPlainLine].self, forKey: .lines)) ?? [])
        }
    }
}

struct QLyricsDocument: Decodable {
    let original: QLyricsContent?
    enum CodingKeys: String, CodingKey { case original }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        original = try? c.decode(QLyricsContent.self, forKey: .original)
    }
}

// 拿到的歌词(已规整好):syncedLines 是带时间戳的行(空行已排除,段落分隔只留
// 在纯文本里);plainText 是全部行用换行连起来的纯文本。
struct QFetchedLyrics {
    let syncedLines: [(startMs: Int, text: String)]
    let plainText: String
    var isSynced: Bool { !syncedLines.isEmpty }
    // .lrc 边车文件内容:[mm:ss.xx]歌词。空行没有时间戳,写不进 LRC,直接跳过。
    var lrcText: String {
        syncedLines.map { "[\(Self.lrcTimestamp($0.startMs))]\($0.text)" }.joined(separator: "\n") + "\n"
    }
    static func lrcTimestamp(_ ms: Int) -> String {
        let total = ms / 1000
        return String(format: "%02d:%02d.%02d", total / 60, total % 60, (ms % 1000) / 10)
    }
}

// MARK: - FLAC 歌词标签
// 把纯文本歌词写进 FLAC 文件的 Vorbis comment LYRICS 标签。
// FLAC 文件结构:4 字节 "fLaC" + 若干元数据块 + 音频帧。每个元数据块:
// 1 字节头(最高位 = last-block 标志,低 7 位 = 块类型)+ 3 字节大端长度 + 负载。
// 块类型:0 STREAMINFO(34 字节,必须是第 1 块)、4 VORBIS_COMMENT。
// Vorbis comment 负载:4 字节小端 vendor 长度 + vendor 字符串 + 4 字节小端标签数
// + 每条标签(4 字节小端长度 + "KEY=value" UTF-8)。
// 做法:解析块结构 -> 保留全部原有标签、只替换/新增 LYRICS -> 写同目录临时文件
// (元数据块重建 + 音频帧分块原样拷贝) -> 校验(标记、块结构、STREAMINFO、LYRICS 读回、
// 音频帧逐字节一致)通过后才替换原文件。任何一步失败都保留原文件不动,返回 false。
// MP3 不走这里(只存 .lrc 边车文件)。
enum FLACTagger {
    private static let chunkSize = 1024 * 1024

    static func embedLyrics(into url: URL, lyrics: String) -> Bool {
        guard !lyrics.isEmpty else { return false }
        let fm = FileManager.default
        guard let src = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? src.close() }

        // 1. 读标记,走一遍元数据块,记下每块的位置和 STREAMINFO、VORBIS_COMMENT 的内容。
        guard let marker = try? src.read(upToCount: 4), marker.count == 4,
              marker[0] == 0x66, marker[1] == 0x6C, marker[2] == 0x61, marker[3] == 0x43 else { return false } // "fLaC"
        struct Block { let type: Int; let length: Int; let payloadOffset: UInt64 }
        var blocks: [Block] = []
        var streamInfo: Data? = nil
        var commentIndex: Int? = nil
        var commentPayload: Data? = nil
        var offset: UInt64 = 4
        var sawLast = false
        while !sawLast {
            guard let hb = try? src.read(upToCount: 4), hb.count == 4 else { return false }
            let type = Int(hb[0]) & 0x7F
            sawLast = (hb[0] & 0x80) != 0
            let length = (Int(hb[1]) << 16) | (Int(hb[2]) << 8) | Int(hb[3])
            let payloadOffset = offset + 4
            if type == 0 {
                guard length == 34, blocks.isEmpty else { return false } // STREAMINFO 必须是第 1 块
                guard let s = try? src.read(upToCount: length), s.count == length else { return false }
                streamInfo = s
            } else if type == 4 {
                guard commentIndex == nil, length <= 16 * 1024 * 1024 else { return false }
                guard let p = try? src.read(upToCount: length), p.count == length else { return false }
                commentIndex = blocks.count
                commentPayload = p
            } else {
                // 其他块(封面、seek 表、padding 等)不读进内存,直接跳过,写文件时再从原文件分块拷贝。
                do { try src.seek(toOffset: payloadOffset + UInt64(length)) } catch { return false }
            }
            blocks.append(Block(type: type, length: length, payloadOffset: payloadOffset))
            offset = payloadOffset + UInt64(length)
        }
        let audioOffset = offset
        guard let streamInfo = streamInfo, !blocks.isEmpty else { return false }
        guard let fileSize = try? src.seekToEnd(), fileSize >= audioOffset else { return false }

        // 2. 解析原有标签(解析失败 -> 不写,保原文件)。保留全部标签,只替换/新增 LYRICS。
        var vendor = "LosslessPlayer"
        var comments: [(String, String)] = []
        if let payload = commentPayload {
            guard let parsed = parseVorbisComment(payload) else { return false }
            vendor = parsed.vendor
            comments = parsed.comments
        }
        comments.removeAll { $0.0.uppercased() == "LYRICS" }
        comments.append(("LYRICS", lyrics))
        let newCommentPayload = buildVorbisComment(vendor: vendor, comments: comments)

        // 3. 写临时文件:块顺序不变;没有 comment 块就插在 STREAMINFO 后面。
        // 每个块要么带新负载,要么从原文件指定位置分块拷贝(封面等大块不进内存)。
        struct WriteBlock { let type: Int; let newPayload: Data?; let srcOffset: UInt64; let srcLength: Int }
        var writeBlocks: [WriteBlock] = []
        for (i, b) in blocks.enumerated() {
            if i == commentIndex {
                writeBlocks.append(WriteBlock(type: 4, newPayload: newCommentPayload, srcOffset: 0, srcLength: 0))
            } else if b.type == 0 {
                writeBlocks.append(WriteBlock(type: 0, newPayload: streamInfo, srcOffset: 0, srcLength: 0))
            } else {
                writeBlocks.append(WriteBlock(type: b.type, newPayload: nil, srcOffset: b.payloadOffset, srcLength: b.length))
            }
            if i == 0 && commentIndex == nil {
                writeBlocks.append(WriteBlock(type: 4, newPayload: newCommentPayload, srcOffset: 0, srcLength: 0))
            }
        }
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".lyrics-tmp")
        try? fm.removeItem(at: tmpURL)
        guard fm.createFile(atPath: tmpURL.path, contents: nil) else { return false }
        guard let dst = try? FileHandle(forWritingTo: tmpURL) else { return false }
        defer { try? dst.close() }
        var ok = true
        func writeData(_ d: Data) {
            guard ok else { return }
            do { try dst.write(contentsOf: d) } catch { ok = false }
        }
        func copyBytes(offset srcOffset: UInt64, length: Int) {
            guard ok, length > 0 else { return }
            do { try src.seek(toOffset: srcOffset) } catch { ok = false; return }
            var remaining = length
            while remaining > 0 && ok {
                let n = min(chunkSize, remaining)
                guard let chunk = try? src.read(upToCount: n), chunk.count == n else { ok = false; return }
                writeData(chunk)
                remaining -= chunk.count
            }
        }
        writeData(Data([0x66, 0x6C, 0x61, 0x43]))
        var newAudioOffset: UInt64 = 4
        for (i, wb) in writeBlocks.enumerated() {
            let payloadLength = wb.newPayload?.count ?? wb.srcLength
            var h0 = UInt8(wb.type & 0x7F)
            if i == writeBlocks.count - 1 { h0 |= 0x80 }
            writeData(Data([h0, UInt8((payloadLength >> 16) & 0xFF), UInt8((payloadLength >> 8) & 0xFF), UInt8(payloadLength & 0xFF)]))
            if let p = wb.newPayload {
                writeData(p)
            } else {
                copyBytes(offset: wb.srcOffset, length: wb.srcLength)
            }
            newAudioOffset += UInt64(4 + payloadLength)
        }
        // 音频帧:从原文件分块原样拷贝。
        copyBytes(offset: audioOffset, length: Int(fileSize - audioOffset))
        guard ok else { try? fm.removeItem(at: tmpURL); return false }
        try? dst.synchronize()

        // 4. 校验临时文件:标记、块结构、STREAMINFO、LYRICS 读回、音频帧逐字节一致。
        // 任何一步不过都保留原文件,返回 false。
        guard verifyTaggedFile(tmpURL, streamInfo: streamInfo, expectedTypes: writeBlocks.map { $0.type },
                               lyrics: lyrics, audioOffset: newAudioOffset,
                               sourceURL: url, sourceAudioOffset: audioOffset,
                               sourceAudioLength: Int(fileSize - audioOffset)) else {
            try? fm.removeItem(at: tmpURL)
            return false
        }

        // 5. 替换原文件(带备份名,失败时原文件不动)。
        let bakURL = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".lyrics-bak")
        try? fm.removeItem(at: bakURL)
        do {
            _ = try fm.replaceItemAt(url, withItemAt: tmpURL, backupItemName: bakURL.lastPathComponent)
            try? fm.removeItem(at: bakURL)
            return true
        } catch {
            try? fm.removeItem(at: tmpURL)
            return false
        }
    }

    // 解析 Vorbis comment 负载。格式不对就返回 nil(调用方放弃写标签,保原文件)。
    private static func parseVorbisComment(_ payload: Data) -> (vendor: String, comments: [(String, String)])? {
        var pos = 0
        func u32le() -> Int? {
            guard pos + 4 <= payload.count else { return nil }
            let v = Int(payload[pos]) | (Int(payload[pos + 1]) << 8) | (Int(payload[pos + 2]) << 16) | (Int(payload[pos + 3]) << 24)
            pos += 4
            return v
        }
        func bytes(_ n: Int) -> Data? {
            guard n >= 0, pos + n <= payload.count else { return nil }
            let d = payload[pos..<(pos + n)]
            pos += n
            return Data(d)
        }
        guard let vendorLen = u32le(), let vendorData = bytes(vendorLen) else { return nil }
        let vendor = String(data: vendorData, encoding: .utf8) ?? ""
        guard let count = u32le(), count >= 0, count <= 10000 else { return nil }
        var comments: [(String, String)] = []
        for _ in 0..<count {
            guard let len = u32le(), let d = bytes(len),
                  let s = String(data: d, encoding: .utf8) else { return nil }
            if let eq = s.firstIndex(of: "=") {
                comments.append((String(s[..<eq]), String(s[s.index(after: eq)...])))
            } else {
                comments.append((s, ""))
            }
        }
        return (vendor, comments)
    }

    private static func buildVorbisComment(vendor: String, comments: [(String, String)]) -> Data {
        var out = Data()
        func u32le(_ v: Int) {
            out.append(UInt8(v & 0xFF)); out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF)); out.append(UInt8((v >> 24) & 0xFF))
        }
        let vendorData = Data(vendor.utf8)
        u32le(vendorData.count)
        out.append(vendorData)
        u32le(comments.count)
        for (k, v) in comments {
            let d = Data("\(k)=\(v)".utf8)
            u32le(d.count)
            out.append(d)
        }
        return out
    }

    // 校验:临时文件的标记、块结构(类型和顺序与写入时一致)、STREAMINFO 与原文件一致、
    // VORBIS_COMMENT 里 LYRICS 能读回原值、音频帧与原文件逐字节一致。
    private static func verifyTaggedFile(_ tmpURL: URL, streamInfo: Data, expectedTypes: [Int], lyrics: String,
                                         audioOffset: UInt64, sourceURL: URL, sourceAudioOffset: UInt64,
                                         sourceAudioLength: Int) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: tmpURL) else { return false }
        defer { try? h.close() }
        guard let marker = try? h.read(upToCount: 4), marker.count == 4,
              marker[0] == 0x66, marker[1] == 0x6C, marker[2] == 0x61, marker[3] == 0x43 else { return false }
        var types: [Int] = []
        var gotStreamInfo: Data? = nil
        var gotLyrics: String? = nil
        var sawLast = false
        var offset: UInt64 = 4
        while !sawLast {
            guard let hb = try? h.read(upToCount: 4), hb.count == 4 else { return false }
            let type = Int(hb[0]) & 0x7F
            sawLast = (hb[0] & 0x80) != 0
            let length = (Int(hb[1]) << 16) | (Int(hb[2]) << 8) | Int(hb[3])
            let payloadOffset = offset + 4
            types.append(type)
            if type == 0 {
                guard length == 34 else { return false }
                guard let s = try? h.read(upToCount: length), s.count == length else { return false }
                gotStreamInfo = s
            } else if type == 4 {
                guard let p = try? h.read(upToCount: length), p.count == length else { return false }
                guard let parsed = parseVorbisComment(p) else { return false }
                gotLyrics = parsed.comments.first { $0.0.uppercased() == "LYRICS" }?.1
            } else {
                do { try h.seek(toOffset: payloadOffset + UInt64(length)) } catch { return false }
            }
            offset = payloadOffset + UInt64(length)
        }
        guard offset == audioOffset else { return false }
        guard types == expectedTypes else { return false }
        guard gotStreamInfo == streamInfo else { return false }
        guard gotLyrics == lyrics else { return false }
        // 音频帧逐字节比对(分块读,内存占用固定)。
        guard let src = try? FileHandle(forReadingFrom: sourceURL) else { return false }
        defer { try? src.close() }
        do {
            try src.seek(toOffset: sourceAudioOffset)
            try h.seek(toOffset: audioOffset)
        } catch { return false }
        var remaining = sourceAudioLength
        while remaining > 0 {
            let n = min(chunkSize, remaining)
            guard let a = try? src.read(upToCount: n), a.count == n,
                  let b = try? h.read(upToCount: n), b.count == n, a == b else { return false }
            remaining -= n
        }
        return true
    }
}

// MARK: - 显示层专用:繁体转简体(只改界面文字,不改 ID、查询和接口参数)

func qHans(_ s: String) -> String {
    s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s
}

// MARK: - 钥匙串:USER_ID 和 token 存这里,重装也不丢(播放器自己的 service)

enum QKeychain {
    static let service = "com.losslessplayer.app.qobuz"

    static func save(_ value: String, for key: String) {
        guard let data = value.data(using: .utf8), !value.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func load(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 带进度的文件下载(前台会话)
//
// 注意:下载器实测的坑——后台会话(URLSessionConfiguration.background)所有下载都
// 失败,报错 Cannot create file(-3000),文件落不进 App 的文件夹。所以下载保持
// 前台会话(.default),下歌时别切后台。

final class QDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    var onProgress: ((Int64, Int64, Double) -> Void)?
    var onFinish: ((URL) -> Void)?
    var onError: ((Error) -> Void)?

    private var lastBytes: Int64 = 0
    private var lastTime = Date()
    private var lastSpeed: Double = 0
    private var didResume = false

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTime)
        if elapsed >= 0.25 {
            lastSpeed = Double(totalBytesWritten - lastBytes) / elapsed
            lastBytes = totalBytesWritten
            lastTime = now
        }
        onProgress?(totalBytesWritten, totalBytesExpectedToWrite, lastSpeed)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard !didResume else { return }
        didResume = true
        onFinish?(location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !didResume, let error = error else { return }
        didResume = true
        onError?(error)
    }
}

// MARK: - 下载队列状态

enum QDownloadState {
    case pending, downloading, done, failed
}

struct QDownloadItem: Identifiable {
    let id = UUID()
    let trackId: String
    let name: String
    var state: QDownloadState = .pending
    var fraction: Double = 0
    var detail: String = ""
    /// 边听边缓存(落 Cache,不进库)还是手动/边听边下载进库;
    /// 界面标注用,免得缓存被看成自动下载进音乐库
    var isCacheOnly = false
    var isPrecache = false
}

/// 一首待下载的歌:曲目信息 + 落盘文件夹 + 文件名编号(歌单按顺序编号时指定)
private struct QDownloadJob {
    let track: QTrack
    let folder: URL
    let number: Int?
    /// true = 边听边缓存模式:落 Documents/Cache,不进音乐库、不标记已下载
    var isCacheOnly = false
    /// 预缓存下一首(可被点播抢占取消)
    var isPrecache = false
}

/// 边听模式(设置页三选一,默认边听边缓存)
enum StreamCacheMode: String, CaseIterable, Identifiable {
    case download   // 边听边下载进音乐库
    case cache      // 边听边缓存到 Documents/Cache
    case streamOnly // 纯流媒体,只播不存
    var id: String { rawValue }
}

// MARK: - Qobuz 下载器(状态全放这里,切标签页不中断)

@MainActor
final class QobuzDownloader: ObservableObject {
    // 登录
    @Published var isLoggedIn = false
    @Published var isLoggingIn = false
    @Published var userId = ""
    // 搜索
    @Published var searchTrackResults: [QSearchTrackItem] = []
    @Published var searchAlbumResults: [QSearchAlbumItem] = []
    @Published var searchArtistResults: [QSearchArtistItem] = []
    @Published var searchPlaylistResults: [QSearchPlaylistItem] = []
    @Published var isSearching = false
    @Published var searchHasRun = false
    // 下载队列与进度
    @Published var queue: [QDownloadItem] = []
    @Published var isDownloading = false
    @Published var currentName = ""
    @Published var progressFraction: Double = 0
    @Published var progressDetail = ""
    // 已下载标记(trackId 集合,持久化在 Documents/.qobuz-downloaded.json)
    @Published var downloadedTrackIds: Set<String> = []
    // 每下完一首 +1,UI 监听它触发 library.rescan() 刷新音乐库
    @Published var downloadFinishedCount = 0
    // 错误提示(短句,界面内显示一条,可手动关掉,不刷屏)
    @Published var errorMessage: String?
    // 边听模式:下载进库 / 缓存到 Cache / 纯流媒体(UserDefaults 持久化)
    @Published var streamMode: StreamCacheMode = .cache {
        didSet {
            UserDefaults.standard.set(streamMode.rawValue, forKey: "stream_cache_mode")
        }
    }

    private var token: String?
    private var pendingJobs: [UUID: QDownloadJob] = [:]
    private var activeJobId: UUID?
    private var activeJob: QDownloadJob?
    private var activeJobTask: Task<URL, Error>?
    private var activeSession: URLSession?
    private var currentTask: URLSessionDataTask?
    /// 边下边播喂数通道:trackId -> feed / 等 5% 起播的回调
    private var feeds: [String: ProgressiveFeed] = [:]
    private var progressiveHandlers: [String: [(ProgressiveFeed) -> Void]] = [:]
    // trackId -> 相对 Documents 的文件路径(如 Music/歌手 - 专辑/01 - 歌手 - 歌名.flac)
    private var downloadedFiles: [String: String] = [:]
    // 歌词 401 提示每轮下载只提示一次
    private var lyricsAuthWarned = false
    // 边下边播:trackId -> 缓存完成回调(成功给本地文件 URL,失败给 nil)
    private var cacheHandlers: [String: [(URL?) -> Void]] = [:]
    // 边听边缓存:trackId -> 相对 Documents 的缓存文件路径(Cache/xxx.flac)
    private var cachedFiles: [String: String] = [:]

    // 和下载器一致:内置默认 app 凭证直接用,不联网抓取,不用填 app id/secret
    private var appId: String { QobuzAPI.fallbackAppId }
    private var appSecret: String { QobuzAPI.fallbackAppSecret }

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    /// 下载落盘目录:和播放器音乐库同目录(LibraryManager.musicURL 同款路径)
    var musicURL: URL {
        let url = documentsURL.appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var downloadedIndexURL: URL {
        documentsURL.appendingPathComponent(".qobuz-downloaded.json")
    }
    /// 边听边缓存的落盘目录:Documents 根目录下的 Cache 文件夹(不进音乐库)
    var cacheURL: URL {
        let url = documentsURL.appendingPathComponent("Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var cachedIndexURL: URL {
        documentsURL.appendingPathComponent(".qobuz-cache.json")
    }

    init() {
        if let raw = UserDefaults.standard.string(forKey: "stream_cache_mode"),
           let mode = StreamCacheMode(rawValue: raw) {
            streamMode = mode
        }
        loadDownloadedIndex()
        loadCachedIndex()
        // 钥匙串里有 USER_ID + token 就自动登录(先按已登录显示,后台验证;
        // 只有 401 才判定 token 过期,网络问题不踢人)
        if let savedId = QKeychain.load("user_id"), !savedId.isEmpty,
           let savedToken = QKeychain.load("token"), !savedToken.isEmpty {
            userId = savedId
            token = savedToken
            isLoggedIn = true
            Task { await validateSavedLogin() }
        }
    }

    // MARK: 登录

    private func validateSavedLogin() async {
        guard Secrets.hasQobuzCredentials else { return }
        guard let savedToken = token, !userId.isEmpty else { return }
        do {
            let newToken = try await QobuzAPI.login(userId: userId, token: savedToken, appId: appId)
            token = newToken
            QKeychain.save(newToken, for: "token")
        } catch {
            if case QobuzError.httpError(let code, _) = error, code == 401 {
                isLoggedIn = false
                token = nil
                errorMessage = "token 过期了,重新在浏览器里登录 play.qobuz.com 取新的 token 再填。"
            }
            // 其他错误多半是网络问题,保持已登录状态,真操作时再报错
        }
    }

    /// 账号自检:token 还有效吗。401 判过期并踢下线,
    /// 网络问题不误判(待确认,保持已登录)。
    func checkLoginStatus() async -> AccountStatus {
        guard isLoggedIn, let savedToken = token, !userId.isEmpty else {
            return .notConfigured
        }
        guard Secrets.hasQobuzCredentials else {
            return .unknown("安装包没注入 Qobuz app 凭证")
        }
        do {
            let newToken = try await QobuzAPI.login(
                userId: userId, token: savedToken, appId: appId)
            token = newToken
            QKeychain.save(newToken, for: "token")
            return .ok("token 有效")
        } catch {
            if case QobuzError.httpError(let code, _) = error, code == 401 {
                isLoggedIn = false
                token = nil
                errorMessage = "token 过期了,重新在浏览器里登录 play.qobuz.com 取新的 token 再填。"
                return .expired("token 已过期,请去 Qobuz 页重新填 token")
            }
            return .unknown("网络问题没测出来:\(error.localizedDescription)")
        }
    }

    func login(userId inputId: String, token inputToken: String) async {
        let cleanId = inputId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = inputToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty, !cleanToken.isEmpty, !isLoggingIn else { return }
        guard Secrets.hasQobuzCredentials else {
            errorMessage = "这个安装包没注入 Qobuz app 凭证,Qobuz 功能不可用(私人服务器不受影响)。"
            return
        }
        isLoggingIn = true
        defer { isLoggingIn = false }
        do {
            let newToken = try await QobuzAPI.login(userId: cleanId, token: cleanToken, appId: appId)
            userId = cleanId
            token = newToken
            isLoggedIn = true
            errorMessage = nil
            QKeychain.save(cleanId, for: "user_id")
            QKeychain.save(newToken, for: "token")
        } catch {
            isLoggedIn = false
            errorMessage = friendlyError(error, action: "登录失败")
        }
    }

    func logout() {
        QKeychain.delete("user_id")
        QKeychain.delete("token")
        token = nil
        userId = ""
        isLoggedIn = false
        errorMessage = nil
        searchTrackResults = []
        searchAlbumResults = []
        searchArtistResults = []
        searchPlaylistResults = []
        searchHasRun = false
    }

    /// 把错误压成一句短提示:401 单独说 token 过期,其他不贴服务器原文
    func friendlyError(_ error: Error, action: String) -> String {
        if let e = error as? QobuzError {
            switch e {
            case .httpError(let code, _):
                if code == 401 {
                    return "\(action):token 过期或不对(401),重新在浏览器里登录 play.qobuz.com 取新的 token。"
                }
                return "\(action):请求失败(\(code)),稍后再试。"
            case .noDownloadURL:
                return "\(action):拿不到下载地址(可能该音质没有,或 token 过期)。"
            case .credentialsMissing:
                return "先填 USER_ID 和 token 登录。"
            case .badResponse, .badLink:
                return "\(action):服务器返回异常,稍后再试。"
            }
        }
        if error is URLError {
            return "\(action):网络不通,检查网络再试。"
        }
        return "\(action):\(error.localizedDescription)"
    }

    private func requireToken() throws -> String {
        guard isLoggedIn, let token, !token.isEmpty else {
            throw QobuzError.credentialsMissing
        }
        return token
    }

    // MARK: 搜索(歌曲/歌手/专辑/歌单各 20 条,和下载器一致)

    func search(query: String) async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !isSearching else { return }
        isSearching = true
        searchHasRun = false
        searchTrackResults = []
        searchAlbumResults = []
        searchArtistResults = []
        searchPlaylistResults = []
        defer { isSearching = false }
        do {
            let token = try requireToken()
            let tracks = dedupTracks(try await QobuzAPI.searchTracks(query: q, appId: appId, token: token))
            let artists = dedupById(try await QobuzAPI.searchArtists(query: q, appId: appId, token: token))
            let albums = dedupById(try await QobuzAPI.searchAlbums(query: q, appId: appId, token: token))
            let playlists = dedupById(try await QobuzAPI.searchPlaylists(query: q, appId: appId, token: token))
            searchTrackResults = tracks
            searchArtistResults = artists
            searchAlbumResults = albums
            searchPlaylistResults = playlists
            searchHasRun = true
            errorMessage = nil
        } catch {
            searchHasRun = true
            errorMessage = friendlyError(error, action: "搜索失败")
        }
    }

    /// 首页搜索只搜歌曲:一条请求出结果快,也不动 Qobuz 页的四类搜索结果。
    /// 返回 nil = 未登录或搜索失败,空数组 = 没搜到。
    func searchTracksOnly(query: String) async -> [QSearchTrackItem]? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, isLoggedIn else { return nil }
        do {
            let token = try requireToken()
            return dedupTracks(try await QobuzAPI.searchTracks(
                query: q, appId: appId, token: token))
        } catch {
            return nil
        }
    }

    // 去重:同一首歌有时返回两条(同 id,或同名同歌手同专辑同时长),只去完全相同的
    func dedupTracks(_ items: [QSearchTrackItem]) -> [QSearchTrackItem] {
        var seenIds = Set<String>()
        var seenKeys = Set<String>()
        var out: [QSearchTrackItem] = []
        for t in items {
            if seenIds.contains(t.id) { continue }
            seenIds.insert(t.id)
            let key = "\(t.title ?? "")|\(t.performer?.name ?? "")|\(t.album?.title ?? "")|\(t.duration ?? -1)"
            if seenKeys.contains(key) { continue }
            seenKeys.insert(key)
            out.append(t)
        }
        return out
    }

    func dedupById<T: Identifiable>(_ items: [T]) -> [T] where T.ID == String {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    // MARK: 详情加载(专辑/歌手/歌单页用,失败返回 nil 并给短提示)

    func loadAlbum(albumId: String) async -> QAlbum? {
        do {
            let token = try requireToken()
            return try await QobuzAPI.album(albumId: albumId, appId: appId, token: token)
        } catch {
            errorMessage = friendlyError(error, action: "打开专辑失败")
            return nil
        }
    }

    func loadArtist(artistId: String) async -> QArtistDetail? {
        do {
            let token = try requireToken()
            return try await QobuzAPI.artist(artistId: artistId, appId: appId, token: token)
        } catch {
            errorMessage = friendlyError(error, action: "打开歌手失败")
            return nil
        }
    }

    /// 歌单详情 + 曲目:tracks 有就直接用;只有 track_ids 时逐个拉,最多 100 首
    func loadPlaylist(playlistId: String) async -> (playlist: QPlaylist, tracks: [QTrack])? {
        do {
            let token = try requireToken()
            let pl = try await QobuzAPI.playlist(playlistId: playlistId, appId: appId, token: token)
            if let items = pl.tracks?.items, !items.isEmpty {
                return (pl, items)
            }
            var tracks: [QTrack] = []
            for id in (pl.trackIds ?? []).prefix(100) {
                if let t = try? await QobuzAPI.track(trackId: id, appId: appId, token: token) {
                    tracks.append(t)
                }
            }
            return (pl, tracks)
        } catch {
            errorMessage = friendlyError(error, action: "打开歌单失败")
            return nil
        }
    }

    // MARK: 已下载标记

    private func loadDownloadedIndex() {
        guard let data = try? Data(contentsOf: downloadedIndexURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        // 文件已被删掉的记录清掉,免得界面还显示「已下载」
        downloadedFiles = decoded.filter { _, relPath in
            FileManager.default.fileExists(
                atPath: documentsURL.appendingPathComponent(relPath).path)
        }
        downloadedTrackIds = Set(downloadedFiles.keys)
        if downloadedFiles.count != decoded.count { saveDownloadedIndex() }
    }

    private func saveDownloadedIndex() {
        guard let data = try? JSONEncoder().encode(downloadedFiles) else { return }
        try? data.write(to: downloadedIndexURL, options: .atomic)
    }

    private func recordDownloaded(trackId: String, fileURL: URL) {
        let docPath = documentsURL.path
        let relPath = fileURL.path.hasPrefix(docPath + "/")
            ? String(fileURL.path.dropFirst(docPath.count + 1))
            : fileURL.lastPathComponent
        downloadedFiles[trackId] = relPath
        downloadedTrackIds.insert(trackId)
        saveDownloadedIndex()
    }

    // MARK: 边听边缓存索引(Cache 文件夹,不进库、不标记已下载)

    private func loadCachedIndex() {
        guard let data = try? Data(contentsOf: cachedIndexURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        cachedFiles = decoded.filter { _, relPath in
            FileManager.default.fileExists(
                atPath: documentsURL.appendingPathComponent(relPath).path)
        }
        if cachedFiles.count != decoded.count { saveCachedIndex() }
    }

    private func saveCachedIndex() {
        guard let data = try? JSONEncoder().encode(cachedFiles) else { return }
        try? data.write(to: cachedIndexURL, options: .atomic)
    }

    private func recordCached(trackId: String, fileURL: URL) {
        let docPath = documentsURL.path
        let relPath = fileURL.path.hasPrefix(docPath + "/")
            ? String(fileURL.path.dropFirst(docPath.count + 1))
            : fileURL.lastPathComponent
        cachedFiles[trackId] = relPath
        saveCachedIndex()
    }

    /// 缓存文件夹占用大小(字节),设置页显示用
    func cacheSizeBytes() -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: cacheURL, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    /// 清除全部缓存文件和索引(音乐库里的下载不受影响;
    /// 正在播的缓存歌文件被删后当前播放不受影响,下次播重新流/缓存)
    func clearCache() {
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: cacheURL, includingPropertiesForKeys: nil) {
            for url in contents {
                try? FileManager.default.removeItem(at: url)
            }
        }
        cachedFiles = [:]
        saveCachedIndex()
    }

    /// 是否已下载:有记录且文件还在(文件被删了就不算)
    func isDownloaded(trackId: String) -> Bool {
        guard downloadedTrackIds.contains(trackId),
              let relPath = downloadedFiles[trackId] else { return false }
        return FileManager.default.fileExists(
            atPath: documentsURL.appendingPathComponent(relPath).path)
    }

    /// 队列里这首歌的最新状态(没有则 nil);界面行状态用
    func queueState(trackId: String) -> QDownloadState? {
        queue.last(where: { $0.trackId == trackId })?.state
    }

    // MARK: 下载入口(入队后顺序下,切页面不中断)

    // MARK: 边下边播(播放引擎用)

    /// 本地已有这首歌的文件则返回其 URL(已下载进库的优先,其次 Cache 缓存)
    func localFileURL(forTrackId trackId: String) -> URL? {
        for relPath in [downloadedFiles[trackId], cachedFiles[trackId]] {
            guard let relPath else { continue }
            let url = documentsURL.appendingPathComponent(relPath)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// 这首歌的缓存下载进度 0~1;没在下返回 nil
    func cacheFraction(forTrackId trackId: String) -> Double? {
        guard let item = queue.last(where: {
            $0.trackId == trackId && ($0.state == .pending || $0.state == .downloading)
        }) else { return nil }
        return item.state == .pending ? 0 : item.fraction
    }

    /// 边听时把这首歌存下来,落点看设置里的边听模式:
    /// 下载模式进音乐库(Music),缓存模式进 Documents/Cache(不进库)。
    /// 纯流媒体模式直接返回不存(也不回调,播放引擎只走流播)。
    /// 已有本地文件(下载或缓存)直接回调;已在队列就挂上回调不重复下。
    func cacheTrack(_ track: QTrack, priority: Bool,
                    precache: Bool = false,
                    onProgressive: ((ProgressiveFeed) -> Void)? = nil,
                    completion: @escaping (URL?) -> Void) {
        if let local = localFileURL(forTrackId: track.id) {
            AppLog.log("Qobuz", "缓存「\(track.title ?? track.id)」本地已有 \(local.lastPathComponent)")
            completion(local)
            return
        }
        guard streamMode != .streamOnly else {
            AppLog.log("Qobuz", "纯流模式不缓存「\(track.title ?? track.id)」")
            return
        }
        if let onProgressive {
            if let feed = feeds[track.id], feed.isReady {
                onProgressive(feed)
            } else {
                progressiveHandlers[track.id, default: []].append(onProgressive)
            }
        }
        cacheHandlers[track.id, default: []].append(completion)
        if priority,
           let idx = queue.firstIndex(where: {
               $0.trackId == track.id && $0.state == .pending
           }),
           let firstPending = queue.firstIndex(where: { $0.state == .pending }),
           idx > firstPending {
            // 已在等待队列里:提到最前面先下
            let item = queue.remove(at: idx)
            queue.insert(item, at: firstPending)
        }
        let cacheOnly = streamMode == .cache
        enqueue([QDownloadJob(track: track,
                              folder: cacheOnly ? cacheURL : musicURL,
                              number: nil,
                              isCacheOnly: cacheOnly,
                              isPrecache: precache)],
                priority: priority)
        // 没登录等原因没入队:立刻回调失败,免得播放器干等
        let queued = queue.contains {
            $0.trackId == track.id && ($0.state == .pending || $0.state == .downloading)
        }
        if !queued {
            AppLog.warn("Qobuz", "缓存没入队(没登录?)「\(track.title ?? track.id)」")
            fireCacheHandlers(trackId: track.id, url: nil)
        }
    }

    /// 当前进行中的喂数通道(播放引擎 tick 兜底轮询用)
    func progressiveFeed(trackId: String) -> ProgressiveFeed? {
        feeds[trackId]
    }

    private func fireCacheHandlers(trackId: String, url: URL?) {
        let handlers = cacheHandlers.removeValue(forKey: trackId) ?? []
        for handler in handlers { handler(url) }
    }

    /// 边下边播建喂数通道;写到约 5% 触发等着的回调
    private func makeFeed(trackId: String, partURL: URL,
                          estimatedBytes: Int64,
                          ext: String) -> ProgressiveFeed {
        let feed = ProgressiveFeed(partURL: partURL,
                                   estimatedBytes: estimatedBytes, ext: ext)
        feeds[trackId] = feed
        feed.observe { [weak self, weak feed] in
            guard let feed, feed.isReady else { return }
            Task { @MainActor in
                guard let self,
                      let list = self.progressiveHandlers.removeValue(
                        forKey: trackId) else { return }
                for handler in list { handler(feed) }
            }
        }
        return feed
    }

    /// 拿流播地址:和下载同一套 getFileUrl,音质 27->7->6->5 降档
    func streamURL(trackId: String) async throws
        -> (url: URL, formatId: String, formatInfo: AudioFormatInfo) {
        let token = try requireToken()
        AppLog.log("Qobuz", "取流地址 track=\(trackId)")
        for formatId in ["27", "7", "6", "5"] {
            do {
                let info = try await QobuzAPI.fileURLInfo(
                    trackId: trackId, formatId: formatId, intent: "stream",
                    appId: appId, secret: appSecret, token: token)
                if let u = info.url, !u.isEmpty, let url = URL(string: u) {
                    AppLog.log("Qobuz", "取流成功 format_id=\(formatId) \(AppLog.url(url))")
                    // 档位名义值兜底,响应里的采样率/位深优先
                    var formatInfo = AudioFormatInfo()
                    switch formatId {
                    case "27":
                        formatInfo = AudioFormatInfo(
                            format: "FLAC", sampleRateHz: 192_000, bitDepth: 24)
                    case "7":
                        formatInfo = AudioFormatInfo(
                            format: "FLAC", sampleRateHz: 96_000, bitDepth: 24)
                    case "6":
                        formatInfo = AudioFormatInfo(
                            format: "FLAC", sampleRateHz: 44_100, bitDepth: 16)
                    default:
                        formatInfo = AudioFormatInfo(
                            format: "MP3", sampleRateHz: 44_100,
                            bitrateKbps: 320)
                    }
                    if let rate = info.sampling_rate, rate > 0 {
                        // sampling_rate 可能是 kHz(44.1)或 Hz(44100)
                        formatInfo.sampleRateHz = rate < 1000
                            ? Int(rate * 1000) : Int(rate)
                    }
                    if let depth = info.bit_depth, depth > 0 {
                        formatInfo.bitDepth = depth
                    }
                    return (url, formatId, formatInfo)
                }
                AppLog.warn("Qobuz", "format_id=\(formatId) 没给 URL,降档")
            } catch {
                AppLog.warn("Qobuz", "format_id=\(formatId) 失败:\(error.localizedDescription),降档")
            }
        }
        AppLog.error("Qobuz", "四档全拿不到流地址 track=\(trackId)")
        throw QobuzError.noDownloadURL
    }

    /// 榜单歌匹配:按「歌名 歌手」搜 Qobuz,挑最像的一首;
    /// 分数不够返回 nil(宁可提示没找到,不乱播错歌)。
    /// quiet=true 时未登录不弹提示(换源兜底链里用)
    func resolveTrack(title: String, artist: String,
                      quiet: Bool = false) async -> QSearchTrackItem? {
        guard let token = try? requireToken() else {
            AppLog.warn("换源", "Qobuz 没登录,跳过匹配「\(title)」")
            if !quiet {
                errorMessage = "先在 Qobuz 标签页登录,才能播榜单里的歌。"
            }
            return nil
        }
        AppLog.log("换源", "在 Qobuz 找「\(title)」- \(artist)")
        let query = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        guard let results = try? await QobuzAPI.searchTracks(
            query: query, appId: appId, token: token) else {
            AppLog.warn("换源", "Qobuz 搜索失败")
            return nil
        }
        AppLog.log("换源", "Qobuz 搜到 \(results.count) 首,挑最像的")
        var best: (item: QSearchTrackItem, score: Int)?
        for item in results {
            let titleScore = Self.nameScore(item.title ?? "", title)
            let artistScore = Self.nameScore(item.performer?.name ?? "", artist)
            let score = titleScore * 2 + artistScore
            if best == nil || score > best!.score {
                best = (item, score)
            }
        }
        // 歌名至少要像(>=2),总分过线才算找到
        guard let best, Self.nameScore(best.item.title ?? "", title) >= 2,
              best.score >= 5 else {
            AppLog.warn("换源", "Qobuz 最像的「\(best?.item.title ?? "?")」分数不够(best=\(best?.score ?? -1)),不乱播")
            return nil
        }
        AppLog.log("换源", "Qobuz 匹配上「\(best.item.title ?? "")」id=\(best.item.id)(score=\(best.score))")
        return best.item
    }

    /// 名字相似度:繁简归一后相等 3 / 包含 2 / 共同前缀>=2 给 1
    nonisolated static func nameScore(_ a: String, _ b: String) -> Int {
        let x = normalizeName(a)
        let y = normalizeName(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        if x == y { return 3 }
        if x.contains(y) || y.contains(x) { return 2 }
        var common = 0
        for (cx, cy) in zip(x, y) {
            if cx == cy { common += 1 } else { break }
        }
        return common >= 2 ? 1 : 0
    }

    nonisolated static func normalizeName(_ s: String) -> String {
        let simplified = qHans(s).lowercased()
        let stripped = simplified.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
                || ($0.value >= 0x4E00 && $0.value <= 0x9FFF)
        }
        return String(String.UnicodeScalarView(stripped))
    }

    // MARK: 发现页数据(失败返回空数组,界面静默隐藏该板块)

    func featuredAlbums(type: String) async -> [QSearchAlbumItem] {
        guard let token = try? requireToken() else { return [] }
        let items = (try? await QobuzAPI.featuredAlbums(
            type: type, appId: appId, token: token)) ?? []
        return dedupById(items)
    }

    func featuredPlaylists(type: String) async -> [QSearchPlaylistItem] {
        guard let token = try? requireToken() else { return [] }
        let items = (try? await QobuzAPI.featuredPlaylists(
            type: type, appId: appId, token: token)) ?? []
        return dedupById(items)
    }

    /// 中文歌单:官方推荐多英文,按华语关键词搜歌单,
    /// 筛掉无关英文单,中文标题排前面。失败返回空静默隐藏。
    func chinesePlaylists() async -> [QSearchPlaylistItem] {
        guard let token = try? requireToken() else { return [] }
        let appId = self.appId
        let batches = await withTaskGroup(
            of: (Int, [QSearchPlaylistItem]).self
        ) { group in
            for (index, keyword) in
                ChinesePlaylist.keywords.enumerated() {
                group.addTask {
                    let items = (try? await QobuzAPI.searchPlaylists(
                        query: keyword, appId: appId,
                        token: token)) ?? []
                    return (index, items)
                }
            }
            var collected: [(Int, [QSearchPlaylistItem])] = []
            for await pair in group { collected.append(pair) }
            return collected.sorted { $0.0 < $1.0 }
        }
        let merged = dedupById(batches.flatMap { $0.1 }.filter {
            ChinesePlaylist.matches($0.name, $0.owner?.name)
        })
        let sorted = merged.enumerated().sorted {
            let a = ChinesePlaylist.score($0.element.name ?? "")
            let b = ChinesePlaylist.score($1.element.name ?? "")
            return a == b ? $0.offset < $1.offset : a < b
        }.map { $0.element }
        AppLog.log("Qobuz", "中文歌单搜到 \(sorted.count) 张")
        return Array(sorted.prefix(20))
    }


    // MARK: 歌手页 / 专辑栏 / 歌手栏(失败返回空,界面静默隐藏)

    func searchArtistsOnly(query: String) async -> [QSearchArtistItem] {
        guard let token = try? requireToken() else { return [] }
        let items = (try? await QobuzAPI.searchArtists(
            query: query, appId: appId, token: token)) ?? []
        return dedupById(items)
    }

    func searchAlbumsOnly(query: String) async -> [QSearchAlbumItem] {
        guard let token = try? requireToken() else { return [] }
        let items = (try? await QobuzAPI.searchAlbums(
            query: query, appId: appId, token: token)) ?? []
        return dedupById(items)
    }

    func searchPlaylistsOnly(query: String) async -> [QSearchPlaylistItem] {
        guard let token = try? requireToken() else { return [] }
        let items = (try? await QobuzAPI.searchPlaylists(
            query: query, appId: appId, token: token)) ?? []
        return dedupById(items)
    }

    /// 歌手热门歌曲:按歌手名搜歌,只留演唱者对得上的,
    /// 搜索相关性顺序即热门顺序
    func artistTopTracks(name: String) async -> [QSearchTrackItem] {
        let items = await searchTracksOnly(query: name) ?? []
        let matched = items.filter {
            ArtistMatch.score($0.performer?.name ?? "", name) >= 2
        }
        AppLog.log("Qobuz", "歌手「\(name)」热门歌曲 \(matched.count) 首")
        return Array(matched.prefix(20))
    }

    /// 歌手专辑:有 id 直接拉详情;没有先按名解析歌手,
    /// 再不行退回搜专辑筛歌手
    func artistAlbums(name: String,
                      artistId: String?) async -> [QSearchAlbumItem] {
        var resolvedId = artistId
        if resolvedId == nil {
            let artists = await searchArtistsOnly(query: name)
            resolvedId = artists.max {
                ArtistMatch.score($0.name ?? "", name)
                    < ArtistMatch.score($1.name ?? "", name)
            }.flatMap {
                ArtistMatch.score($0.name ?? "", name) >= 2 ? $0.id : nil
            }
        }
        if let resolvedId, let detail = await loadArtist(artistId: resolvedId),
           let albums = detail.albums?.items, !albums.isEmpty {
            AppLog.log("Qobuz", "歌手「\(name)」专辑 \(albums.count) 张")
            return dedupById(albums)
        }
        let searched = await searchAlbumsOnly(query: name).filter {
            ArtistMatch.score($0.artist?.name ?? "", name) >= 2
        }
        return Array(searched.prefix(20))
    }

    /// 相关歌单:按歌手名搜歌单,标题/创建者带歌手名的排前面
    func artistRelatedPlaylists(name: String) async -> [QSearchPlaylistItem] {
        let items = await searchPlaylistsOnly(query: name)
        let scored = items.map {
            (item: $0, score: max(
                ArtistMatch.score($0.name ?? "", name),
                ArtistMatch.score($0.owner?.name ?? "", name)))
        }
        let related = scored.filter { $0.score >= 1 }
        let pool = related.isEmpty ? scored : related
        let sorted = pool.enumerated().sorted {
            $0.element.score == $1.element.score
                ? $0.offset < $1.offset
                : $0.element.score > $1.element.score
        }.map { $0.element.item }
        AppLog.log("Qobuz", "歌手「\(name)」相关歌单 \(sorted.count) 张")
        return Array(sorted.prefix(20))
    }

    /// 热门歌手:官方热门/新专辑的歌手去重(没有单独的
    /// 热门歌手接口,用官方推荐专辑反推,顺序即热度)
    func hotArtists() async -> [ArtistCardItem] {
        async let hot = featuredAlbums(type: "most-streamed")
        async let fresh = featuredAlbums(type: "new-releases")
        let albums = await hot + fresh
        var seen: Set<String> = []
        var result: [ArtistCardItem] = []
        for album in albums {
            guard let artist = album.artist,
                  let name = artist.name, !name.isEmpty else { continue }
            let key = ArtistMatch.normalize(name)
            guard seen.insert(key).inserted else { continue }
            result.append(ArtistCardItem(
                id: "qobuz-artist:\(artist.id ?? key)",
                name: qHans(name), subtitle: "Qobuz 热门",
                coverURL: artist.image?.bestURL ?? album.image?.bestURL,
                source: .qobuz, qobuzArtistId: artist.id))
            if result.count >= 20 { break }
        }
        AppLog.log("Qobuz", "热门歌手 \(result.count) 位")
        return result
    }

    /// 搜索结果点单曲:直接下这一首到 Music 根目录
    func downloadSingle(_ item: QSearchTrackItem) async {
        guard !item.id.isEmpty else { return }
        do {
            let token = try requireToken()
            let track = try await QobuzAPI.track(trackId: item.id, appId: appId, token: token)
            enqueue([QDownloadJob(track: track, folder: musicURL, number: nil)])
        } catch {
            errorMessage = friendlyError(error, action: "下载失败")
        }
    }

    /// 专辑里单首:下到专辑子文件夹,编号用专辑曲目号
    func downloadAlbumTrack(_ track: QTrack, album: QAlbum) {
        enqueue([QDownloadJob(track: track, folder: albumFolder(album), number: nil)])
    }

    /// 下载整张专辑:Music/歌手 - 专辑名/
    func downloadAlbum(_ album: QAlbum) {
        let folder = albumFolder(album)
        let jobs = (album.tracks?.items ?? []).map {
            QDownloadJob(track: $0, folder: folder, number: nil)
        }
        enqueue(jobs)
    }

    /// 歌单里单首:下到歌单子文件夹,编号按歌单顺序
    func downloadPlaylistTrack(_ track: QTrack, playlist: QPlaylist, number: Int) {
        enqueue([QDownloadJob(track: track, folder: playlistFolder(playlist), number: number)])
    }

    /// 下载整张歌单:Music/歌单名/,按歌单顺序编号
    func downloadPlaylist(_ playlist: QPlaylist, tracks: [QTrack]) {
        let folder = playlistFolder(playlist)
        let jobs = tracks.enumerated().map { i, t in
            QDownloadJob(track: t, folder: folder, number: i + 1)
        }
        enqueue(jobs)
    }

    private func albumFolder(_ album: QAlbum) -> URL {
        let artist = album.artist?.name ?? ""
        let title = album.title ?? album.id
        return musicURL.appendingPathComponent(
            clean("\(artist) - \(title)"), isDirectory: true)
    }

    private func playlistFolder(_ playlist: QPlaylist) -> URL {
        musicURL.appendingPathComponent(
            clean(playlist.name ?? playlist.id), isDirectory: true)
    }

    private func enqueue(_ jobs: [QDownloadJob], priority: Bool = false) {
        guard !jobs.isEmpty else { return }
        do {
            _ = try requireToken()
        } catch {
            errorMessage = friendlyError(error, action: "下载失败")
            return
        }
        errorMessage = nil
        if priority, let active = activeJob, active.isPrecache,
           !jobs.contains(where: { $0.track.id == active.track.id }) {
            // 点播抢占预缓存:取消正在下的预缓存那首
            AppLog.log("Qobuz", "点播抢占预缓存:取消「\(active.track.title ?? active.track.id)」")
            activeJobTask?.cancel()
        }
        for job in jobs {
            // 同一首已在队列里等/下,就不重复入队;
            // 点播的正是预缓存那首时升级为点播,别被取消
            let alreadyQueued = queue.contains {
                $0.trackId == job.track.id && ($0.state == .pending || $0.state == .downloading)
            }
            if alreadyQueued, priority, !job.isPrecache {
                if activeJob?.track.id == job.track.id {
                    activeJob?.isPrecache = false
                }
                if let i = queue.firstIndex(where: {
                    $0.trackId == job.track.id
                        && ($0.state == .pending || $0.state == .downloading)
                }) {
                    queue[i].isPrecache = false
                }
                for (id, pending) in pendingJobs
                where pending.track.id == job.track.id {
                    pendingJobs[id]?.isPrecache = false
                }
            }
            guard !alreadyQueued else { continue }
            var item = QDownloadItem(trackId: job.track.id, name: displayName(job.track))
            item.isCacheOnly = job.isCacheOnly
            item.isPrecache = job.isPrecache
            if priority, let firstPending = queue.firstIndex(where: { $0.state == .pending }) {
                // 点播的歌插到等待队列最前面(正在下的那首不打断)
                queue.insert(item, at: firstPending)
            } else {
                queue.append(item)
            }
            pendingJobs[item.id] = job
        }
        guard !isDownloading else { return }
        isDownloading = true
        lyricsAuthWarned = false
        Task { await processQueue() }
    }

    /// 清掉队列里已完成/失败的记录(界面「清空」按钮)
    func clearFinishedQueue() {
        queue.removeAll { $0.state == .done || $0.state == .failed }
    }

    private func processQueue() async {
        while let index = queue.firstIndex(where: { $0.state == .pending }) {
            let itemId = queue[index].id
            guard let job = pendingJobs[itemId] else {
                queue[index].state = .failed
                continue
            }
            pendingJobs[itemId] = nil
            queue[index].state = .downloading
            currentName = queue[index].name
            progressFraction = 0
            progressDetail = "准备中..."
            activeJobId = itemId
            activeJob = job
            do {
                let token = try requireToken()
                try FileManager.default.createDirectory(
                    at: job.folder, withIntermediateDirectories: true)
                let task = Task {
                    try await self.downloadTrack(
                        job.track, folder: job.folder, token: token,
                        number: job.number, itemId: itemId)
                }
                activeJobTask = task
                let dest = try await task.value
                if job.isCacheOnly {
                    // 边听边缓存:只记缓存索引,不进库、不标记已下载、不刷音乐库
                    recordCached(trackId: job.track.id, fileURL: dest)
                } else {
                    recordDownloaded(trackId: job.track.id, fileURL: dest)
                    // 通知 UI 刷新音乐库(下完一首就能在歌曲列表里看到)
                    downloadFinishedCount += 1
                }
                feeds.removeValue(forKey: job.track.id)
                progressiveHandlers.removeValue(forKey: job.track.id)
                fireCacheHandlers(trackId: job.track.id, url: dest)
                if let i = queue.firstIndex(where: { $0.id == itemId }) {
                    queue[i].state = .done
                    queue[i].fraction = 1
                    queue[i].detail = "完成"
                }
            } catch {
                let cancelled = error is CancellationError
                    || (error as? URLError)?.code == .cancelled
                if cancelled, job.isPrecache {
                    // 被点播抢占的预缓存:不算失败,不弹错
                    AppLog.log("Qobuz", "预缓存已取消「\(job.track.title ?? job.track.id)」")
                    if let i = queue.firstIndex(where: { $0.id == itemId }) {
                        queue.remove(at: i)
                    }
                    feeds.removeValue(forKey: job.track.id)?.fail()
                    progressiveHandlers.removeValue(forKey: job.track.id)
                    fireCacheHandlers(trackId: job.track.id, url: nil)
                } else {
                    if let i = queue.firstIndex(where: { $0.id == itemId }) {
                        queue[i].state = .failed
                        queue[i].detail = "失败"
                    }
                    feeds.removeValue(forKey: job.track.id)?.fail()
                    progressiveHandlers.removeValue(forKey: job.track.id)
                    fireCacheHandlers(trackId: job.track.id, url: nil)
                    errorMessage = friendlyError(
                        error, action: "下载失败:\(qHans(job.track.title ?? job.track.id))")
                }
            }
            activeJobId = nil
            activeJob = nil
            activeJobTask = nil
        }
        isDownloading = false
        currentName = ""
        progressFraction = 0
        progressDetail = ""
    }

    func displayName(_ t: QTrack) -> String {
        let num = t.track_number ?? 0
        let performer = qHans(t.performer?.name ?? "")
        let title = qHans(t.title ?? t.id)
        if num > 0 { return String(format: "%02d", num) + " - " + performer + " - " + title }
        return performer + " - " + title
    }

    func clean(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        return s.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
    }

    static func formatBytes(_ n: Int64) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 { return String(format: "%.1f KB", Double(n) / 1024) }
        if n < 1024 * 1024 * 1024 { return String(format: "%.1f MB", Double(n) / (1024 * 1024)) }
        return String(format: "%.2f GB", Double(n) / (1024 * 1024 * 1024))
    }

    static func formatSpeed(_ bytesPerSec: Double) -> String {
        formatBytes(Int64(bytesPerSec)) + "/s"
    }

    // MARK: 单曲下载(音质降档 27->7->6->5,重试 3 次 + 断点续传,照下载器逻辑)

    /// 返回落盘文件 URL;已存在则跳过下载但补歌词,同样返回该文件
    private func downloadTrack(_ track: QTrack, folder: URL, token: String,
                               number: Int?, itemId: UUID) async throws -> URL {
        let title = track.title ?? track.id
        let performer = track.performer?.name ?? ""
        let num = number ?? track.track_number ?? 0
        var url: String? = nil
        var fid = "27"
        // 默认 FLAC 24/192 最高档,拿不到就往下降:27->7->6->5
        AppLog.log("Qobuz", "下载取地址「\(title)」track=\(track.id)")
        for f in ["27", "7", "6", "5"] {
            do {
                if let u = try await QobuzAPI.fileURL(
                    trackId: track.id, formatId: f,
                    appId: appId, secret: appSecret, token: token), !u.isEmpty {
                    url = u
                    fid = f
                    AppLog.log("Qobuz", "下载档位 format_id=\(f) 拿到地址")
                    break
                }
                AppLog.warn("Qobuz", "下载 format_id=\(f) 没给 URL,降档")
            } catch {
                AppLog.warn("Qobuz", "下载 format_id=\(f) 失败:\(error.localizedDescription),降档")
                continue
            }
        }
        guard let urlString = url, let fileURL = URL(string: urlString) else {
            AppLog.error("Qobuz", "下载四档全拿不到地址「\(title)」")
            throw QobuzError.noDownloadURL
        }
        let ext = fid == "5" ? "mp3" : "flac"
        let name = String(format: "%02d", num) + " - " + clean(performer)
            + " - " + clean(title) + "." + ext
        let dest = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: dest.path) {
            AppLog.log("Qobuz", "文件已存在跳过下载 \(dest.lastPathComponent)")
            // 文件早就在了:跳过下载,顺手把歌词补上
            await attachLyrics(trackId: track.id, audioURL: dest, formatId: fid, token: token)
            return dest
        }
        updateProgress(itemId: itemId, fraction: 0, detail: "准备中...")

        // 边下边写 .part,写到约 5% 通知播放引擎起播;
        // 重试带 Range 从 .part 已下字节续下,地址过期就换新地址。
        let part = dest.appendingPathExtension("part")
        let estimated: Int64 = (track.duration ?? 0) > 0
            ? Int64(track.duration!) * (fid == "5" ? 40_000 : 250_000) : 0
        let feed = makeFeed(trackId: track.id, partURL: part,
                            estimatedBytes: estimated, ext: ext)
        AppLog.log("Qobuz", "边下边播阈值 \(feed.readyThreshold)B(估算 \(estimated)B)")
        var currentURL = fileURL
        var lastError: Error? = nil
        for attempt in 1...3 {
            let resumeOffset = (try? FileManager.default.attributesOfItem(
                atPath: part.path)[.size] as? NSNumber)?.int64Value ?? 0
            do {
                AppLog.log("Qobuz", "下载尝试 \(attempt)/3 \(dest.lastPathComponent) 断点续下=\(resumeOffset > 0 ? "是(\(resumeOffset)B)" : "否") \(AppLog.url(currentURL))")
                let total = try await downloadFile(
                    from: currentURL, part: part, feed: feed,
                    resumeOffset: resumeOffset, itemId: itemId)
                AppLog.log("Qobuz", "下载完成 \(dest.lastPathComponent)(\(total)B)")
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: part, to: dest)
                feed.finish(destURL: dest, totalBytes: total)
                await attachLyrics(trackId: track.id, audioURL: dest, formatId: fid, token: token)
                return dest
            } catch {
                if error is CancellationError
                    || (error as? URLError)?.code == .cancelled {
                    feed.fail()
                    throw error // 被抢占取消,不重试
                }
                AppLog.warn("Qobuz", "下载尝试 \(attempt)/3 失败:\(error.localizedDescription)")
                lastError = error
                if let fresh = try? await QobuzAPI.fileURL(
                    trackId: track.id, formatId: fid,
                    appId: appId, secret: appSecret, token: token),
                   !fresh.isEmpty, let freshURL = URL(string: fresh) {
                    currentURL = freshURL
                }
                if attempt < 3 {
                    updateProgress(itemId: itemId, fraction: progressFraction,
                                   detail: "断了,从断点续下...")
                }
            }
        }
        feed.fail()
        try? FileManager.default.removeItem(at: part)
        throw lastError ?? QobuzError.badResponse
    }

    private var lastProgressPublish = Date.distantPast
    private func updateProgress(itemId: UUID, fraction: Double, detail: String) {
        // 节流:下载回调一秒来很多次,每次都改 @Published 会让整个首页
        // 跟着重渲染、滚动掉帧。进度变化够大或间隔够久才发布。
        let now = Date()
        guard fraction >= 1 || fraction == 0
            || now.timeIntervalSince(lastProgressPublish) >= 0.25
        else { return }
        lastProgressPublish = now
        progressFraction = fraction
        progressDetail = detail
        if let i = queue.firstIndex(where: { $0.id == itemId }) {
            queue[i].fraction = fraction
            queue[i].detail = detail
        }
    }

    /// 播放时歌词补全:走 Qobuz 官方歌词接口,同步歌词
    /// 返回 LRC 文本,只有纯文本就返回纯文本;没有/失败 nil。
    func lyricsText(trackId: String) async -> String? {
        guard isLoggedIn, let token else { return nil }
        let fetched = try? await QobuzAPI.lyrics(
            trackId: trackId, appId: appId, secret: appSecret,
            token: token)
        guard let fetched = fetched ?? nil else { return nil }
        return fetched.isSynced ? fetched.lrcText : fetched.plainText
    }

    // 音频存好之后再拿歌词:歌词绝不能拖慢或搞坏音频下载。
    // 同步歌词 -> 同名 .lrc 边车文件;纯文本 -> 写进 FLAC 的 LYRICS 标签。
    // MP3 只存 .lrc,不写标签。没有歌词/拿不到都静默跳过(401 每轮只提示一次)。
    private func attachLyrics(trackId: String, audioURL: URL, formatId: String, token: String) async {
        let lyrics: QFetchedLyrics?
        do {
            lyrics = try await QobuzAPI.lyrics(
                trackId: trackId, appId: appId, secret: appSecret, token: token)
        } catch {
            if case QobuzError.httpError(let code, _) = error, code == 401, !lyricsAuthWarned {
                lyricsAuthWarned = true
                errorMessage = "歌词没拿到:token 可能过期了(401),音频不受影响。"
            }
            return
        }
        guard let lyrics = lyrics else { return }
        let base = audioURL.deletingPathExtension()
        if lyrics.isSynced {
            try? lyrics.lrcText.write(
                to: base.appendingPathExtension("lrc"), atomically: true, encoding: .utf8)
        }
        if formatId != "5" {
            if !FLACTagger.embedLyrics(into: audioURL, lyrics: lyrics.plainText),
               !lyrics.isSynced {
                // 只有纯文本、标签又写不进去时,另外存一份 .txt,歌词不丢
                try? lyrics.plainText.write(
                    to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
            }
        }
    }

    /// 单次边下边写 .part:数据一到就写盘更新 feed,
    /// 约 5% 起播;resumeOffset>0 带 Range 续下。
    private func downloadFile(from url: URL, part: URL,
                              feed: ProgressiveFeed,
                              resumeOffset: Int64,
                              itemId: UUID) async throws -> Int64 {
        AppLog.log("Qobuz", "GET \(AppLog.url(url)) -> \(part.lastPathComponent)")
        var lastMilestone = 0
        let milestoneLock = NSLock()
        var lastBytes: Int64 = resumeOffset
        var lastTime = Date()
        var lastSpeed: Double = 0
        let speedLock = NSLock()
        let downloader = StreamingFileDownloader(
            partURL: part, feed: feed,
            onProgress: { [weak self] written, expected in
                if expected > 0 {
                    let pct = Int(Double(written) / Double(expected) * 100)
                    var milestone = 0
                    milestoneLock.withLock {
                        for mark in [25, 50, 75, 90]
                        where pct >= mark && mark > lastMilestone {
                            milestone = mark
                        }
                        if milestone > 0 { lastMilestone = milestone }
                    }
                    if milestone > 0 {
                        AppLog.log("Qobuz", "\(part.lastPathComponent) 进度 \(milestone)%(\(written)/\(expected)B)")
                    }
                }
                let speed: Double = speedLock.withLock {
                    let now = Date()
                    let elapsed = now.timeIntervalSince(lastTime)
                    if elapsed >= 0.25 {
                        lastSpeed = Double(written - lastBytes) / elapsed
                        lastBytes = written
                        lastTime = now
                    }
                    return lastSpeed
                }
                Task { @MainActor in
                    guard let self else { return }
                    let frac = expected > 0
                        ? min(0.99, Double(written) / Double(expected)) : 0
                    var detail = "已下 \(Self.formatBytes(written))"
                    if expected > 0 {
                        detail += " / \(Self.formatBytes(expected)) · \(Int(frac * 100))%"
                    }
                    if speed > 0 {
                        detail += " · \(Self.formatSpeed(speed))"
                    }
                    self.updateProgress(itemId: itemId, fraction: frac,
                                        detail: detail)
                }
            })
        return try await downloader.download(from: url,
                                             resumeOffset: resumeOffset)
    }
}
