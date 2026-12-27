// DownloaderKit 模块:私人服务器(Subsonic)服务(界面在 App 层)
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
// - 作为 TrackSource.subsonic 接入现有多音源管线:边听三模式
//   (下载进库/缓存/纯流)、队列混排、已下载标记(subsonic:id)
//   全部复用 MultiSourceStore。私人服务器不进自动换源兜底链
//   (不拿自己曲库去匹配榜单歌);但服务器连不上播不了时,
//   会走现有兜底去 Qobuz/网易云等其他音源找同名歌。

/// 服务器配置(地址/用户名/密码,存钥匙串)
public struct SubsonicConfig: Equatable {
    public var baseURL: String // 如 http://100.x.x.x:4533,已规范化无尾斜杠
    public var username: String
    public var password: String

    public init(baseURL: String, username: String, password: String) {
        self.baseURL = baseURL
        self.username = username
        self.password = password
    }

    public var isValid: Bool {
        !baseURL.isEmpty && !username.isEmpty && !password.isEmpty
    }

    /// 规范化用户输入:没写协议补 http://,去掉尾部斜杠和空白
    public static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
}

public enum SubsonicError: Error {
    case notConfigured
    case badURL
    case network(String)
    case server(code: Int, message: String)

    public var userMessage: String {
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

public enum SKeychain {
    public static let service = "com.losslessplayer.app.subsonic"

    public static func save(_ value: String, for key: String) {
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

    public static func load(_ key: String) -> String? {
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

    public static func delete(_ key: String) {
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
public final class SubsonicStore: ObservableObject {
    public static let shared = SubsonicStore()

    @Published public private(set) var config: SubsonicConfig?
    /// ping 成功后记下的服务器信息,如 "Navidrome 0.54.5"
    @Published public private(set) var serverInfo: String?

    public var isConfigured: Bool { config?.isValid == true }

    private init() {
        if let url = SKeychain.load("url"),
           let user = SKeychain.load("user"),
           let pass = SKeychain.load("pass") {
            config = SubsonicConfig(baseURL: url, username: user, password: pass)
        }
        serverInfo = UserDefaults.standard.string(forKey: "subsonic_server_info")
    }

    public func save(_ newConfig: SubsonicConfig, serverInfo info: String?) {
        config = newConfig
        SKeychain.save(newConfig.baseURL, for: "url")
        SKeychain.save(newConfig.username, for: "user")
        SKeychain.save(newConfig.password, for: "pass")
        if let info {
            serverInfo = info
            UserDefaults.standard.set(info, forKey: "subsonic_server_info")
        }
    }

    public func clear() {
        config = nil
        serverInfo = nil
        SKeychain.delete("url")
        SKeychain.delete("user")
        SKeychain.delete("pass")
        UserDefaults.standard.removeObject(forKey: "subsonic_server_info")
    }
}

// MARK: - Subsonic API

public enum SubsonicService {
    /// 当前配置(服务层静态方法从单例取,免得层层传参)
    public static func currentConfig() async -> SubsonicConfig? {
        await MainActor.run { SubsonicStore.shared.config }
    }

    /// 组装带认证参数的接口 URL。salt 每次随机,token = md5(密码+salt)
    public static func apiURL(config: SubsonicConfig, endpoint: String,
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
    public static func call(config: SubsonicConfig, endpoint: String,
                     params: [String: String] = [:]) async throws -> [String: Any] {
        guard let url = apiURL(config: config, endpoint: endpoint, params: params)
        else { throw SubsonicError.badURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw SubsonicError.network("HTTP \(http.statusCode)")
            }
            data = body
        } catch let error as SubsonicError {
            throw error
        } catch {
            throw SubsonicError.network(error.localizedDescription)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let resp = root["subsonic-response"] as? [String: Any] else {
            throw SubsonicError.network("服务器返回的不是 Subsonic 协议数据,地址可能填错了")
        }
        if (resp["status"] as? String) != "ok" {
            let err = resp["error"] as? [String: Any]
            let code = (err?["code"] as? NSNumber)?.intValue ?? 0
            let message = err?["message"] as? String ?? "未知错误"
            throw SubsonicError.server(code: code, message: message)
        }
        return resp
    }

    /// 测试连接:ping 成功返回服务器信息文字(如 "Navidrome 0.54.5")
    public static func ping(config: SubsonicConfig) async throws -> String {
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

    /// search3 搜歌;失败返回 nil(搜索区静默隐藏,和多音源一致)
    public static func search(query: String) async -> [SourceTrack]? {
        guard let config = await currentConfig(), config.isValid else { return nil }
        guard let resp = try? await call(
            config: config, endpoint: "search3.view",
            params: ["query": query, "songCount": "50",
                     "artistCount": "0", "albumCount": "0"]),
              let result = resp["searchResult3"] as? [String: Any] else {
            return nil
        }
        let songs = result["song"] as? [[String: Any]] ?? []
        return songs.compactMap { songTrack(from: $0, config: config) }
    }

    public struct Album: Identifiable {
        public let id: String
        public let name: String
        public let artist: String
        public let coverURL: URL?
        public let songCount: Int
        public let year: Int
    }

    public struct Artist: Identifiable {
        public let id: String
        public let name: String
        public let coverURL: URL?
        public let albumCount: Int
    }

    /// 专辑列表:type = newest(最新入库)/ random(随机)/ alphabeticalByName(全部按名)
    public static func albums(type: String, size: Int = 100) async throws -> [Album] {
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

    public static func artists() async throws -> [Artist] {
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
    public static func artistAlbums(artistId: String) async throws -> [Album] {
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
    public static func albumSongs(albumId: String) async throws -> [SourceTrack] {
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

    // MARK: 播放地址 / 歌词

    /// stream 接口 format=raw:原始文件不转码(FLAC 原样)。
    /// 返回 (地址, 音质文字, 扩展名),和多音源 streamURL 同形状
    public static func streamURL(for track: Track) async throws -> (URL, String, String) {
        guard let config = await currentConfig(), config.isValid else {
            throw SubsonicError.notConfigured
        }
        guard let songId = track.sourceId,
              let url = apiURL(config: config, endpoint: "stream.view",
                               params: ["id": songId, "format": "raw",
                                        "estimateContentLength": "true"])
        else { throw SubsonicError.badURL }
        let ext = (track.sourceExtra ?? "flac").lowercased()
        return (url, track.qualityText, ext)
    }

    /// 歌词:先试 OpenSubsonic 同步歌词(getLyricsBySongId),
    /// 再试经典 getLyrics;都没有返回 nil,靠联网补全兜底
    public static func lyrics(for track: Track) async -> String? {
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

    public static func coverURL(config: SubsonicConfig, coverArt: String?,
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
            extra: suffix)
    }
}
