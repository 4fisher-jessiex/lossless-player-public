import Foundation
import SwiftUI

// MARK: - 私人音乐服务器(Subsonic / OpenSubsonic 协议,Navidrome 等)
//
// wf 笔记本改的服务器跑 Navidrome,存自己的歌,手机连上去听。
// 播放器做 Subsonic 客户端:
// - 认证用 token 方式:u + t=md5(密码+salt) + s + v + c + f=json,
//   密码本身不上网(但 http 明文链路上 token 可被截获重放,
//   建议走 Tailscale 组网或 https,设置页有提示)。
// - 搜索 search3、浏览 getAlbumList2/getArtists/getArtist/getAlbum、
//   封面 getCoverArt(走现有 CoverCache)、歌词 getLyricsBySongId/
//   getLyrics(没有就靠联网补全)。
// - 播放/下载走 stream 接口 format=raw,拿原始文件不转码(FLAC 原样)。
// - 作为 TrackSource.subsonic 接入边下边播管线:边听三模式
//   (下载进库/缓存/纯流)、队列混排、已下载标记(subsonic:id)
//   全部复用 MultiSourceStore。私人服务器是换源兜底链第一家:
//   榜单/Qobuz 歌播不了或待匹配时先来服务器搜同名同歌手,
//   没有就跳过换 Qobuz;服务器歌播不了时也换 Qobuz。

/// 服务器配置(地址/用户名/密码,存钥匙串)
struct SubsonicConfig: Equatable {
    var baseURL: String // 如 http://100.x.x.x:4533,已规范化无尾斜杠
    var username: String
    var password: String

    var isValid: Bool {
        !baseURL.isEmpty && !username.isEmpty && !password.isEmpty
    }

    /// 规范化用户输入:没写协议补 http://,去掉尾部斜杠和空白
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

enum SubsonicError: Error {
    case notConfigured
    case badURL
    case network(String)
    case server(code: Int, message: String)

    var userMessage: String {
        switch self {
        case .notConfigured:
            return "还没配置私人服务器"
        case .badURL:
            return "服务器地址不对,检查一下格式(如 http://100.x.x.x:4533)"
        case .network(let detail):
            return "连不上服务器:\(detail)。检查服务器开着没、手机和服务器在不在同一网络(Tailscale 开着没)"
        case .server(let code, let message):
            if code == 40 { return "用户名或密码不对" }
            if code == 41 { return "这个账号不允许 token 登录,去服务器后台打开" }
            return "服务器返回错误(\(code)):\(message)"
        }
    }
}

// MARK: - 钥匙串(播放器自己的 service,和 Qobuz 分开)

enum SKeychain {
    static let service = "com.losslessplayer.app.subsonic"

    static func save(_ value: String, for key: String) {
        guard let data = value.data(using: .utf8), !value.isEmpty else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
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
            kSecMatchLimit as String: kSecMatchLimitOne,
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
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 配置 store(单例:SwiftUI 注入和静态服务层共用一份)

@MainActor
final class SubsonicStore: ObservableObject {
    static let shared = SubsonicStore()

    @Published private(set) var config: SubsonicConfig?
    /// ping 成功后记下的服务器信息,如 "Navidrome 0.54.5"
    @Published private(set) var serverInfo: String?

    var isConfigured: Bool { config?.isValid == true }

    private init() {
        if let url = SKeychain.load("url"),
           let user = SKeychain.load("user"),
           let pass = SKeychain.load("pass") {
            config = SubsonicConfig(baseURL: url, username: user, password: pass)
        }
        serverInfo = UserDefaults.standard.string(forKey: "subsonic_server_info")
    }

    func save(_ newConfig: SubsonicConfig, serverInfo info: String?) {
        config = newConfig
        SKeychain.save(newConfig.baseURL, for: "url")
        SKeychain.save(newConfig.username, for: "user")
        SKeychain.save(newConfig.password, for: "pass")
        if let info {
            serverInfo = info
            UserDefaults.standard.set(info, forKey: "subsonic_server_info")
        }
    }

    /// 自检 ping 成功后更新服务器信息显示
    func setServerInfo(_ info: String) {
        serverInfo = info
        UserDefaults.standard.set(info, forKey: "subsonic_server_info")
    }

    func clear() {
        config = nil
        serverInfo = nil
        SKeychain.delete("url")
        SKeychain.delete("user")
        SKeychain.delete("pass")
        UserDefaults.standard.removeObject(forKey: "subsonic_server_info")
    }
}

// MARK: - Subsonic API

enum SubsonicService {
    /// 当前配置(服务层静态方法从单例取,免得层层传参)
    static func currentConfig() async -> SubsonicConfig? {
        await MainActor.run { SubsonicStore.shared.config }
    }

    /// 组装带认证参数的接口 URL。salt 每次随机,token = md5(密码+salt)
    static func apiURL(config: SubsonicConfig, endpoint: String,
                       params: [String: String] = [:]) -> URL? {
        guard var comps = URLComponents(string: config.baseURL) else { return nil }
        // 支持反向代理子路径(如 https://example.com/music)
        let basePath = comps.path.hasSuffix("/")
            ? String(comps.path.dropLast()) : comps.path
        comps.path = basePath + "/rest/" + endpoint
        let salt = String((0..<8).map { _ in
            "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()!
        })
        var query: [String: String] = [
            "u": config.username,
            "t": QobuzAPI.md5Hex(config.password + salt),
            "s": salt,
            "v": "1.16.1",
            "c": "LosslessPlayer",
            "f": "json",
        ]
        for (key, value) in params { query[key] = value }
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        return comps.url
    }

    /// 调接口拿 subsonic-response 字典;失败抛 SubsonicError
    static func call(config: SubsonicConfig, endpoint: String,
                     params: [String: String] = [:],
                     timeout: TimeInterval = 15) async throws -> [String: Any] {
        guard let url = apiURL(config: config, endpoint: endpoint, params: params)
        else {
            AppLog.error("私人服务器", "接口地址拼不出来 endpoint=\(endpoint)")
            throw SubsonicError.badURL
        }
        // 只记域名+路径:查询串里有认证 token/salt,绝不入日志
        AppLog.log("私人服务器", "GET \(AppLog.url(url))")
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppLog.log("私人服务器", "\(endpoint) -> HTTP \(status)(\(body.count)B)")
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw SubsonicError.network("HTTP \(http.statusCode)")
            }
            data = body
        } catch let error as SubsonicError {
            throw error
        } catch {
            AppLog.error("私人服务器", "\(endpoint) 网络失败:\(error.localizedDescription)")
            throw SubsonicError.network(error.localizedDescription)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let resp = root["subsonic-response"] as? [String: Any] else {
            AppLog.error("私人服务器", "\(endpoint) 返回不是 Subsonic 协议数据")
            throw SubsonicError.network("服务器返回的不是 Subsonic 协议数据,地址可能填错了")
        }
        if (resp["status"] as? String) != "ok" {
            let err = resp["error"] as? [String: Any]
            let code = (err?["code"] as? NSNumber)?.intValue ?? 0
            let message = err?["message"] as? String ?? "未知错误"
            AppLog.error("私人服务器", "\(endpoint) 服务器报错 code=\(code):\(message)")
            throw SubsonicError.server(code: code, message: message)
        }
        return resp
    }

    /// 测试连接:ping 成功返回服务器信息文字(如 "Navidrome 0.54.5")
    static func ping(config: SubsonicConfig) async throws -> String {
        let resp = try await call(config: config, endpoint: "ping.view")
        let type = (resp["type"] as? String)?.capitalized
        let serverVersion = resp["serverVersion"] as? String
        let apiVersion = resp["version"] as? String
        switch (type, serverVersion, apiVersion) {
        case let (type?, version?, _): return "\(type) \(version)"
        case let (type?, nil, api?): return "\(type)(协议 \(api))"
        case let (nil, nil, api?): return "Subsonic 协议 \(api)"
        default: return "连接成功"
        }
    }

    // MARK: 搜索 / 浏览

    /// search3 搜歌;失败返回 nil(搜索区静默隐藏)。
    /// 换源匹配时传短超时,服务器连不上不拖住换 Qobuz。
    static func search(query: String,
                       timeout: TimeInterval = 15) async -> [SourceTrack]? {
        guard let config = await currentConfig(), config.isValid else {
            AppLog.warn("私人服务器", "搜索跳过:没配置")
            return nil
        }
        AppLog.log("私人服务器", "搜索「\(query)」超时=\(Int(timeout))s")
        guard let resp = try? await call(
            config: config, endpoint: "search3.view",
            params: ["query": query, "songCount": "50",
                     "artistCount": "0", "albumCount": "0"],
            timeout: timeout),
              let result = resp["searchResult3"] as? [String: Any] else {
            return nil
        }
        let songs = result["song"] as? [[String: Any]] ?? []
        AppLog.log("私人服务器", "搜索返回 \(songs.count) 首")
        return songs.compactMap { songTrack(from: $0, config: config) }
    }

    struct Album: Identifiable {
        let id: String
        let name: String
        let artist: String
        let coverURL: URL?
        let songCount: Int
        let year: Int
    }

    struct Artist: Identifiable {
        let id: String
        let name: String
        let coverURL: URL?
        let albumCount: Int
    }

    /// 专辑列表:type = newest(最新入库)/ random(随机)/ alphabeticalByName(全部按名)
    static func albums(type: String, size: Int = 100) async throws -> [Album] {
        guard let config = await currentConfig(), config.isValid else {
            throw SubsonicError.notConfigured
        }
        let resp = try await call(
            config: config, endpoint: "getAlbumList2.view",
            params: ["type": type, "size": String(size)])
        let list = (resp["albumList2"] as? [String: Any])?["album"]
            as? [[String: Any]] ?? []
        return list.compactMap { album(from: $0, config: config) }
    }

    /// 华语专辑:扫一批专辑(按名+最新),只留专辑名/
    /// 歌手带汉字的,发现页中文板块用。没配置抛错,
    /// 调用方静默隐藏。
    static func chineseAlbums() async throws -> [Album] {
        async let byName = albums(
            type: "alphabeticalByName", size: 200)
        async let newest = albums(type: "newest", size: 50)
        let (nameList, newestList) = try await (byName, newest)
        var seen: Set<String> = []
        let merged = (newestList + nameList).filter {
            seen.insert($0.id).inserted
                && (ChinesePlaylist.containsCJK($0.name)
                    || ChinesePlaylist.containsCJK($0.artist))
        }
        AppLog.log("私人服务器", "华语专辑筛出 \(merged.count) 张")
        return Array(merged.prefix(20))
    }

    static func artists() async throws -> [Artist] {
        guard let config = await currentConfig(), config.isValid else {
            throw SubsonicError.notConfigured
        }
        let resp = try await call(config: config, endpoint: "getArtists.view")
        let indexes = (resp["artists"] as? [String: Any])?["index"]
            as? [[String: Any]] ?? []
        var result: [Artist] = []
        for index in indexes {
            for item in index["artist"] as? [[String: Any]] ?? [] {
                guard let id = Self.idString(item["id"]) else { continue }
                result.append(Artist(
                    id: id,
                    name: Self.str(item, ["name", "title"]) ?? "未知歌手",
                    coverURL: coverURL(config: config,
                                       coverArt: item["coverArt"] as? String),
                    albumCount: (item["albumCount"] as? NSNumber)?.intValue ?? 0))
            }
        }
        return result
    }

    /// 某歌手的专辑
    static func artistAlbums(artistId: String) async throws -> [Album] {
        guard let config = await currentConfig(), config.isValid else {
            throw SubsonicError.notConfigured
        }
        let resp = try await call(
            config: config, endpoint: "getArtist.view",
            params: ["id": artistId])
        let list = (resp["artist"] as? [String: Any])?["album"]
            as? [[String: Any]] ?? []
        return list.compactMap { album(from: $0, config: config) }
    }

    /// 某专辑的曲目
    static func albumSongs(albumId: String) async throws -> [SourceTrack] {
        guard let config = await currentConfig(), config.isValid else {
            throw SubsonicError.notConfigured
        }
        let resp = try await call(
            config: config, endpoint: "getAlbum.view",
            params: ["id": albumId])
        let songs = (resp["album"] as? [String: Any])?["song"]
            as? [[String: Any]] ?? []
        return songs.compactMap { songTrack(from: $0, config: config) }
    }


    // MARK: 歌手页 / 专辑栏 / 歌手栏

    struct Playlist: Identifiable {
        let id: String
        let name: String
        let subtitle: String
        let coverURL: URL?
        let songCount: Int
    }

    /// 搜歌手/专辑(search3 带 artistCount/albumCount)
    static func searchArtistsAlbums(query: String)
        async -> (artists: [Artist], albums: [Album]) {
        guard let config = await currentConfig(), config.isValid,
              let resp = try? await call(
                config: config, endpoint: "search3.view",
                params: ["query": query, "songCount": "0",
                         "artistCount": "20", "albumCount": "20"]),
              let result = resp["searchResult3"] as? [String: Any] else {
            return ([], [])
        }
        let artists = (result["artist"] as? [[String: Any]] ?? [])
            .compactMap { item -> Artist? in
                guard let id = idString(item["id"]) else { return nil }
                return Artist(
                    id: id,
                    name: str(item, ["name", "title"]) ?? "未知歌手",
                    coverURL: coverURL(
                        config: config,
                        coverArt: item["coverArt"] as? String),
                    albumCount: (item["albumCount"] as? NSNumber)?
                        .intValue ?? 0)
            }
        let albums = (result["album"] as? [[String: Any]] ?? [])
            .compactMap { album(from: $0, config: config) }
        AppLog.log("私人服务器",
                   "搜「\(query)」歌手 \(artists.count) 位专辑 \(albums.count) 张")
        return (artists, albums)
    }

    /// 歌手热门歌曲 getTopSongs;服务器不支持就退回搜歌筛歌手
    static func artistTopTracks(name: String) async -> [SourceTrack] {
        if let config = await currentConfig(), config.isValid,
           let resp = try? await call(
            config: config, endpoint: "getTopSongs.view",
            params: ["artist": name, "count": "20"]),
           let songs = (resp["topSongs"] as? [String: Any])?["song"]
            as? [[String: Any]] {
            let tracks = songs.compactMap {
                songTrack(from: $0, config: config)
            }
            if !tracks.isEmpty {
                AppLog.log("私人服务器",
                           "歌手「\(name)」热门歌曲 \(tracks.count) 首")
                return tracks
            }
        }
        let searched = await search(query: name) ?? []
        return Array(searched.filter {
            ArtistMatch.score($0.artist, name) >= 2
        }.prefix(20))
    }

    /// 歌手专辑:有 id 直接拉;没有按名在歌手列表里找,
    /// 再不行退回搜专辑筛歌手
    static func artistAlbums(name: String,
                             artistId: String?) async -> [Album] {
        var resolvedId = artistId
        if resolvedId == nil {
            let found = await searchArtistsAlbums(query: name).artists
            let best = found.max {
                ArtistMatch.score($0.name, name)
                    < ArtistMatch.score($1.name, name)
            }
            if let best, ArtistMatch.score(best.name, name) >= 2 {
                resolvedId = best.id
            }
        }
        if let resolvedId,
           let albums = try? await artistAlbums(artistId: resolvedId),
           !albums.isEmpty {
            AppLog.log("私人服务器",
                       "歌手「\(name)」专辑 \(albums.count) 张")
            return albums
        }
        let searched = await searchArtistsAlbums(query: name).albums
        return Array(searched.filter {
            ArtistMatch.score($0.artist, name) >= 2
        }.prefix(20))
    }

    static func playlists() async -> [Playlist] {
        guard let config = await currentConfig(), config.isValid,
              let resp = try? await call(
                config: config, endpoint: "getPlaylists.view"),
              let list = (resp["playlists"] as? [String: Any])?["playlist"]
                as? [[String: Any]] else {
            return []
        }
        return list.compactMap { item -> Playlist? in
            guard let id = idString(item["id"]) else { return nil }
            let count = (item["songCount"] as? NSNumber)?.intValue ?? 0
            let comment = str(item, ["comment"]) ?? ""
            return Playlist(
                id: id,
                name: str(item, ["name", "title"]) ?? "歌单",
                subtitle: count > 0 ? "\(count) 首"
                    : (comment.isEmpty ? "私人服务器歌单" : comment),
                coverURL: coverURL(
                    config: config,
                    coverArt: item["coverArt"] as? String),
                songCount: count)
        }
    }

    static func playlistSongs(playlistId: String) async -> [SourceTrack] {
        guard let config = await currentConfig(), config.isValid,
              let resp = try? await call(
                config: config, endpoint: "getPlaylist.view",
                params: ["id": playlistId]),
              let songs = (resp["playlist"] as? [String: Any])?["entry"]
                as? [[String: Any]] else {
            return []
        }
        return songs.compactMap { songTrack(from: $0, config: config) }
    }

    /// 相关歌单:歌单名带歌手名的优先;没有就翻一遍歌单
    /// (最多 15 张)看里面有没有这位歌手的歌
    static func artistRelatedPlaylists(name: String) async -> [Playlist] {
        let all = await playlists()
        let named = all.filter {
            ArtistMatch.score($0.name, name) >= 1
                || ArtistMatch.score($0.subtitle, name) >= 1
        }
        if !named.isEmpty {
            AppLog.log("私人服务器",
                       "歌手「\(name)」相关歌单 \(named.count) 张(按名)")
            return Array(named.prefix(20))
        }
        var containing: [Playlist] = []
        for playlist in all.prefix(15) {
            let songs = await playlistSongs(playlistId: playlist.id)
            if songs.contains(where: {
                ArtistMatch.score($0.artist, name) >= 2
            }) {
                containing.append(playlist)
            }
        }
        AppLog.log("私人服务器",
                   "歌手「\(name)」相关歌单 \(containing.count) 张(按曲目)")
        return containing
    }

    /// 推荐专辑:最新入库 + 常听(frequent)去重
    static func recommendedAlbums() async -> [Album] {
        async let newest = try? albums(type: "newest", size: 20)
        async let frequent = try? albums(type: "frequent", size: 20)
        let merged = await (newest ?? []) + (frequent ?? [])
        var seen: Set<String> = []
        let result = merged.filter { seen.insert($0.id).inserted }
        AppLog.log("私人服务器", "推荐专辑 \(result.count) 张")
        return Array(result.prefix(20))
    }

    /// 热门歌手:歌手列表按专辑数排(服务器自己的热度)
    static func hotArtists() async -> [ArtistCardItem] {
        let all = (try? await artists()) ?? []
        let sorted = all.sorted { $0.albumCount > $1.albumCount }
        AppLog.log("私人服务器", "歌手 \(sorted.count) 位")
        return sorted.prefix(20).map {
            ArtistCardItem(
                id: "subsonic-artist:\($0.id)", name: $0.name,
                subtitle: $0.albumCount > 0
                    ? "\($0.albumCount) 张专辑" : "私人服务器",
                coverURL: $0.coverURL, source: .subsonic,
                subsonicArtistId: $0.id)
        }
    }

    // MARK: 播放地址 / 歌词

    /// stream 接口 format=raw:原始文件不转码(FLAC 原样)。
    /// 返回 (地址, 音质文字, 扩展名),由 MultiSourceService.streamInfo 包成直链
    static func streamURL(for track: Track) async throws -> (URL, String, String) {
        guard let config = await currentConfig(), config.isValid else {
            AppLog.warn("私人服务器", "取流跳过:没配置")
            throw SubsonicError.notConfigured
        }
        guard let songId = track.sourceId,
              let url = apiURL(config: config, endpoint: "stream.view",
                               params: ["id": songId, "format": "raw",
                                        "estimateContentLength": "true"])
        else {
            AppLog.error("私人服务器", "stream 地址拼不出来(缺 id?)")
            throw SubsonicError.badURL
        }
        let ext = (track.sourceExtra ?? "flac").lowercased()
        AppLog.log("私人服务器", "取流「\(track.title)」id=\(songId) format=raw ext=\(ext) \(AppLog.url(url))")
        return (url, track.qualityText, ext)
    }

    /// 歌词:先试 OpenSubsonic 同步歌词(getLyricsBySongId),
    /// 再试经典 getLyrics;都没有返回 nil,靠联网补全兜底
    static func lyrics(for track: Track) async -> String? {
        guard let config = await currentConfig(), config.isValid,
              let songId = track.sourceId else { return nil }
        if let resp = try? await call(
            config: config, endpoint: "getLyricsBySongId.view",
            params: ["id": songId]),
           let list = (resp["lyricsList"] as? [String: Any])?["structuredLyrics"]
            as? [[String: Any]],
           let lines = list.first?["line"] as? [[String: Any]],
           !lines.isEmpty {
            let lrc: [String] = lines.compactMap { line in
                guard let text = line["value"] as? String else { return nil }
                let startMs = (line["start"] as? NSNumber)?.doubleValue ?? 0
                let total = startMs / 1000
                let m = Int(total) / 60
                let s = total - Double(m * 60)
                return String(format: "[%02d:%05.2f]%@", m, s, text)
            }
            if !lrc.isEmpty { return lrc.joined(separator: "\n") }
        }
        if let resp = try? await call(
            config: config, endpoint: "getLyrics.view",
            params: ["artist": track.artist, "title": track.title]),
           let text = (resp["lyrics"] as? [String: Any])?["value"] as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return nil
    }

    // MARK: 解析小工具

    static func coverURL(config: SubsonicConfig, coverArt: String?,
                         size: Int = 600) -> URL? {
        guard let coverArt, !coverArt.isEmpty else { return nil }
        return apiURL(config: config, endpoint: "getCoverArt.view",
                      params: ["id": coverArt, "size": String(size)])
    }

    /// 取第一个非空字符串字段(去空白);都没有返回 nil
    private static func str(_ item: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let v = item[key] as? String {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    /// id 可能是字符串也可能是数字(不同服务器实现不一)
    private static func idString(_ value: Any?) -> String? {
        if let v = value as? String {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    /// path 兜底:文件名去扩展名(如 "陈奕迅 - 十年.flac" -> "陈奕迅 - 十年")
    private static func fileName(fromPath path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let last = (path as NSString).lastPathComponent
        let name = (last as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// path 兜底:上一级文件夹名(常是专辑名)
    private static func parentFolder(fromPath path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let parent = ((path as NSString).deletingLastPathComponent as NSString)
            .lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return parent.isEmpty ? nil : parent
    }

    private static func album(from item: [String: Any],
                              config: SubsonicConfig) -> Album? {
        guard let id = idString(item["id"]) else { return nil }
        return Album(
            id: id,
            // 专辑名兜底:name -> title -> 未知专辑,绝不空白/丢弃
            name: str(item, ["name", "title"]) ?? "未知专辑",
            artist: str(item, ["artist", "displayArtist", "albumArtist"])
                ?? "未知歌手",
            coverURL: coverURL(config: config,
                               coverArt: item["coverArt"] as? String),
            songCount: (item["songCount"] as? NSNumber)?.intValue ?? 0,
            year: (item["year"] as? NSNumber)?.intValue ?? 0)
    }

    private static func songTrack(from item: [String: Any],
                                  config: SubsonicConfig) -> SourceTrack? {
        guard let id = idString(item["id"]) else { return nil }
        let path = item["path"] as? String
        let suffix = (str(item, ["suffix"]) ?? "flac").lowercased()
        let bitRate = (item["bitRate"] as? NSNumber)?.intValue ?? 0
        let lossless = ["flac", "wav", "aiff", "aif", "alac", "ape"].contains(suffix)
        let label = lossless
            ? suffix.uppercased()
            : "\(suffix.uppercased())\(bitRate > 0 ? " \(bitRate)k" : "")"
        // OpenSubsonic/Navidrome 可能带采样率/位深/大小/声道
        var formatInfo = AudioFormatInfo(format: suffix.uppercased())
        if bitRate > 0 { formatInfo.bitrateKbps = bitRate }
        if let size = (item["size"] as? NSNumber)?.int64Value, size > 0 {
            formatInfo.fileSizeBytes = size
        }
        if let rate = (item["samplingRate"] as? NSNumber)?.intValue,
           rate > 0 {
            formatInfo.sampleRateHz = rate
        }
        if let depth = (item["bitDepth"] as? NSNumber)?.intValue,
           depth > 0 {
            formatInfo.bitDepth = depth
        }
        if let channels = (item["channelCount"] as? NSNumber)?.intValue,
           channels > 0 {
            formatInfo.channels = channels
        }
        return SourceTrack(
            source: .subsonic,
            sourceId: id,
            // 歌名兜底:title -> name -> path 文件名 -> 未知歌曲
            title: str(item, ["title", "name"])
                ?? fileName(fromPath: path) ?? "未知歌曲",
            artist: str(item, ["artist", "displayArtist", "albumArtist"])
                ?? "未知歌手",
            // 专辑兜底:album -> albumName -> path 上级文件夹 -> 未知专辑
            album: str(item, ["album", "albumName"])
                ?? parentFolder(fromPath: path) ?? "未知专辑",
            coverURL: coverURL(config: config,
                               coverArt: item["coverArt"] as? String),
            duration: TimeInterval(
                (item["duration"] as? NSNumber)?.intValue ?? 0),
            qualityLabel: label,
            extra: suffix,
            formatInfo: formatInfo,
            artistId: idString(item["artistId"]),
            albumId: idString(item["albumId"]))
    }
}

// MARK: - 设置页:私人服务器配置

struct SubsonicSettingsView: View {
    @EnvironmentObject var subsonic: SubsonicStore
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var isTesting = false
    @State private var statusText: String?
    @State private var statusIsError = false
    @State private var showClearConfirm = false

    var body: some View {
        List {
            Section {
                TextField("服务器地址,如 http://100.x.x.x:4533", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                SecureField("密码", text: $password)
            } header: {
                Text("服务器")
            } footer: {
                Text("服务器跑 Navidrome 这类 Subsonic 协议的音乐服务。地址可以是局域网 IP、Tailscale 的 100.x 地址或域名。密码只存手机钥匙串,登录用 token 方式,密码本身不上网;但 http 是明文链路,建议走 Tailscale 组网或 https。")
            }

            Section {
                Button {
                    Task { await testAndSave() }
                } label: {
                    HStack(spacing: 8) {
                        if isTesting { ProgressView() }
                        Text(isTesting ? "正在连接…" : "测试连接并保存")
                            .foregroundStyle(Theme.accent)
                    }
                }
                .disabled(isTesting || address.isEmpty
                          || username.isEmpty || password.isEmpty)
                if let statusText {
                    Label(statusText,
                          systemImage: statusIsError
                            ? "exclamationmark.circle" : "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(statusIsError ? Color.red : Color.green)
                }
            }

            if subsonic.isConfigured {
                Section {
                    NavigationLink {
                        SubsonicLibraryView()
                    } label: {
                        Label("浏览服务器曲库", systemImage: "server.rack")
                            .foregroundStyle(Color(.label))
                    }
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("断开并清除配置", systemImage: "xmark.circle")
                    }
                } footer: {
                    Text("清除后首页搜索不再搜私人服务器,已经下载进音乐库的歌不受影响。")
                }
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .background(Theme.background)
        .navigationTitle("私人服务器")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if let config = subsonic.config {
                address = config.baseURL
                username = config.username
                password = config.password
            }
            if let info = subsonic.serverInfo {
                statusText = "已连接:\(info)"
                statusIsError = false
            }
        }
        .confirmationDialog("断开私人服务器?", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("断开并清除", role: .destructive) {
                subsonic.clear()
                address = ""
                username = ""
                password = ""
                statusText = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("地址、用户名、密码会从钥匙串删掉。")
        }
    }

    @MainActor
    private func testAndSave() async {
        isTesting = true
        statusText = nil
        let config = SubsonicConfig(
            baseURL: SubsonicConfig.normalize(address),
            username: username.trimmingCharacters(in: .whitespaces),
            password: password)
        do {
            let info = try await SubsonicService.ping(config: config)
            subsonic.save(config, serverInfo: info)
            address = config.baseURL
            statusText = "连接成功:\(info),已保存"
            statusIsError = false
        } catch let error as SubsonicError {
            statusText = error.userMessage
            statusIsError = true
        } catch {
            statusText = "连接失败:\(error.localizedDescription)"
            statusIsError = true
        }
        isTesting = false
    }
}

// MARK: - 浏览曲库(专辑/歌手)

struct SubsonicLibraryView: View {
    @EnvironmentObject var player: PlayerEngine
    @State private var tab = 0 // 0 最新 1 随机 2 全部专辑 3 歌手
    @State private var albums: [SubsonicService.Album] = []
    @State private var artists: [SubsonicService.Artist] = []
    @State private var isLoading = false
    @State private var errorText: String?

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        VStack(spacing: 0) {
            Picker("浏览方式", selection: $tab) {
                Text("最新").tag(0)
                Text("随机").tag(1)
                Text("专辑").tag(2)
                Text("歌手").tag(3)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            content
        }
        .background(Theme.background)
        .navigationTitle("私人服务器")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: tab) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading && albums.isEmpty && artists.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                Text("正在读取服务器曲库…")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText {
            VStack(spacing: 10) {
                Image(systemName: "wifi.slash")
                    .font(.largeTitle)
                    .foregroundStyle(Color(.secondaryLabel))
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(Color(.label))
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tab == 3 {
            artistList
        } else if albums.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "music.note")
                    .font(.largeTitle)
                    .foregroundStyle(Color(.secondaryLabel))
                Text("服务器里还没有专辑")
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                Text("把歌放进服务器的音乐文件夹,等它扫描完下拉刷新。")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            albumGrid
        }
    }

    private var albumGrid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(albums) { album in
                    NavigationLink {
                        SubsonicAlbumView(album: album)
                    } label: {
                        SubsonicAlbumCell(album: album)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            MiniPlayerSpacer()
        }
        .refreshable { await load() }
    }

    private var artistList: some View {
        List {
            ForEach(artists) { artist in
                NavigationLink {
                    ArtistPageView(name: artist.name, subsonicArtistId: artist.id)
                } label: {
                    HStack(spacing: 12) {
                        RemoteCoverView(url: artist.coverURL, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artist.name)
                                .foregroundStyle(Color(.label))
                                .lineLimit(1)
                            Text("\(artist.albumCount) 张专辑")
                                .font(.caption)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(Theme.separator)
            }
            MiniPlayerSpacer()
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .refreshable { await load() }
    }

    @MainActor
    private func load() async {
        isLoading = true
        errorText = nil
        do {
            switch tab {
            case 0: albums = try await SubsonicService.albums(type: "newest")
            case 1: albums = try await SubsonicService.albums(type: "random")
            case 2:
                albums = try await SubsonicService.albums(
                    type: "alphabeticalByName", size: 500)
            default: artists = try await SubsonicService.artists()
            }
        } catch let error as SubsonicError {
            errorText = error.userMessage
        } catch {
            errorText = "读取失败:\(error.localizedDescription)"
        }
        isLoading = false
    }
}

struct SubsonicAlbumCell: View {
    let album: SubsonicService.Album

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RemoteCoverView(url: album.coverURL, size: 150)
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
            Text(album.name)
                .font(.subheadline.bold())
                .foregroundStyle(Color(.label))
                .lineLimit(1)
            Text(album.artist
                 + (album.year > 0 ? " · \(album.year)" : "")
                 + " · \(album.songCount) 首")
                .font(.caption)
                .foregroundStyle(Color(.secondaryLabel))
                .lineLimit(1)
        }
    }
}

struct SubsonicArtistView: View {
    let artist: SubsonicService.Artist
    @State private var albums: [SubsonicService.Album] = []
    @State private var isLoading = false
    @State private var errorText: String?

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        ScrollView {
            if isLoading && albums.isEmpty {
                ProgressView()
                    .padding(.vertical, 40)
            } else if let errorText {
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(Color(.secondaryLabel))
                    .multilineTextAlignment(.center)
                    .padding(24)
            } else {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(albums) { album in
                        NavigationLink {
                            SubsonicAlbumView(album: album)
                        } label: {
                            SubsonicAlbumCell(album: album)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            MiniPlayerSpacer()
        }
        .background(Theme.background)
        .navigationTitle(artist.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            do {
                albums = try await SubsonicService.artistAlbums(
                    artistId: artist.id)
            } catch let error as SubsonicError {
                errorText = error.userMessage
            } catch {
                errorText = "读取失败:\(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}

struct SubsonicAlbumView: View {
    @EnvironmentObject var player: PlayerEngine
    let album: SubsonicService.Album
    @State private var songs: [SourceTrack] = []
    @State private var isLoading = false
    @State private var errorText: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    RemoteCoverView(url: album.coverURL, size: 84)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(album.name)
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                            .lineLimit(2)
                        Text(album.artist
                             + (album.year > 0 ? " · \(album.year)" : ""))
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                            .lineLimit(1)
                        Text("\(songs.count) 首 · 私人服务器")
                            .font(.caption)
                            .foregroundStyle(Color(.secondaryLabel))
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
                Button {
                    play(from: 0)
                } label: {
                    Label("播放整张", systemImage: "play.circle.fill")
                        .font(.body.bold())
                        .foregroundStyle(Theme.accent)
                }
                .disabled(songs.isEmpty)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if isLoading && songs.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取曲目…")
                        .font(.caption)
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if let errorText {
                Text(errorText)
                    .font(.subheadline)
                    .foregroundStyle(Color(.secondaryLabel))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, item in
                    SourceTrackRow(item: item) {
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
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            isLoading = true
            do {
                songs = try await SubsonicService.albumSongs(albumId: album.id)
            } catch let error as SubsonicError {
                errorText = error.userMessage
            } catch {
                errorText = "读取失败:\(error.localizedDescription)"
            }
            isLoading = false
        }
    }

    private func play(from index: Int) {
        guard songs.indices.contains(index) else { return }
        let queue = songs.map { $0.playerTrack }
        player.play(track: songs[index].playerTrack, in: queue)
    }
}
