import Foundation
import SwiftUI
import WebKit
import CryptoKit

// MARK: - Tidal PKCE 登录(tidalapi 同款)
//
// 网页版 token 取流是 EMU SAMPLE-AES 加密 HLS,播不了;
// PKCE 登录的 token 取流是 BTS 直链。参数与 EbbLabs/python-tidal
// session.py 一致:authorize 在 login.tidal.com,redirect 是
// tidal.com/android/login/auth,换 token/refresh 都 POST
// auth.tidal.com/v1/oauth2/token(form 编码)。
// client 凭证是 tidalapi 公开源码里的双层 base64,运行时解,
// 不在日志/界面出现。

enum TidalAuth {
    static let redirectURI = "https://tidal.com/android/login/auth"
    private static let tokenURL = "https://auth.tidal.com/v1/oauth2/token"

    private static func decode(_ a: String, _ b: String) -> String {
        guard let da = Data(base64Encoded: a),
              let db = Data(base64Encoded: b),
              let joined = Data(base64Encoded: da + db) else { return "" }
        return String(data: joined, encoding: .utf8) ?? ""
    }

    static var clientId: String {
        decode("TmtKRVUxSmtjRXM=", "NWFIRkZRbFJuVlE9PQ==")
    }
    private static var clientSecret: String {
        decode("ZUdWMVVHMVpOMjVpY0ZvNVNVbGlURUZqVVQ=",
               "a3pjMmhyWVRGV1RtaGxWVUZ4VGpaSlkzTjZhbFJIT0QwPQ==")
    }

    struct PKCE {
        let verifier: String
        let challenge: String
        let uniqueKey: String
    }

    static func makePKCE() -> PKCE {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let verifier = base64URL(Data(bytes))
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URL(Data(digest))
        var keyBytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        let uniqueKey = keyBytes.map { String(format: "%02x", $0) }.joined()
        return PKCE(verifier: verifier, challenge: challenge,
                    uniqueKey: uniqueKey)
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func authorizeURL(pkce: PKCE) -> URL? {
        var comps = URLComponents(string: "https://login.tidal.com/authorize")
        comps?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "lang", value: "EN"),
            URLQueryItem(name: "appMode", value: "android"),
            URLQueryItem(name: "client_unique_key", value: pkce.uniqueKey),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "restrict_signup", value: "true"),
        ]
        return comps?.url
    }

    struct TokenResult {
        let accessToken: String
        let refreshToken: String
        let expiresAt: TimeInterval
        let userId: String
        let countryCode: String
    }

    /// authorization_code 换 token(scope 与 tidalapi 一致)
    static func exchange(code: String, pkce: PKCE) async -> TokenResult? {
        AppLog.log("Tidal", "PKCE 换 token")
        return await postToken(form: [
            "code": code,
            "client_id": clientId,
            "grant_type": "authorization_code",
            "redirect_uri": redirectURI,
            "scope": "r_usr+w_usr+w_sub",
            "code_verifier": pkce.verifier,
            "client_unique_key": pkce.uniqueKey,
        ])
    }

    /// refresh_token 续期(client_id+secret 与 tidalapi 一致)
    static func refresh(refreshToken: String) async -> TokenResult? {
        AppLog.log("Tidal", "refresh_token 续期")
        return await postToken(form: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientId,
            "client_secret": clientSecret,
        ])
    }

    private static func postToken(form: [String: String]) async -> TokenResult? {
        guard let url = URL(string: tokenURL) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = form
            .map { "\(formEscape($0.key))=\(formEscape($0.value))" }
            .joined(separator: "&").data(using: .utf8)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            AppLog.log("Tidal", "oauth2/token -> HTTP \(status)(\(data.count)B)")
            guard status == 200, let dict = ExtraJSON.dict(data),
                  let access = ExtraJSON.string(dict["access_token"]) else {
                // 只记 error 字段名,不记响应体(可能含凭证)
                let err = ExtraJSON.dict(data)
                    .flatMap { ExtraJSON.string($0["error"]) } ?? "未知"
                AppLog.error("Tidal", "换 token 失败:error=\(err)")
                return nil
            }
            let expiresIn = ExtraJSON.int(dict["expires_in"]) ?? 14400
            let user = dict["user"] as? [String: Any]
            AppLog.log("Tidal", "换 token 成功,有效期 \(expiresIn)s")
            return TokenResult(
                accessToken: access,
                refreshToken: ExtraJSON.string(dict["refresh_token"]) ?? "",
                expiresAt: Date().timeIntervalSince1970 + TimeInterval(expiresIn),
                userId: ExtraJSON.string(dict["user_id"])
                    ?? user.flatMap { ExtraJSON.string($0["userId"]) } ?? "",
                countryCode: ExtraJSON.string(dict["countryCode"])
                    ?? user.flatMap { ExtraJSON.string($0["countryCode"]) } ?? "")
        } catch {
            AppLog.error("Tidal", "oauth2/token 网络失败:\(error.localizedDescription)")
            return nil
        }
    }

    private static func formEscape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

// MARK: - Tidal / Deezer 音源(用户自己账号凭证,存钥匙串,不内置账号)
//
// 接口依据(公开开源实现,非官方文档):
// - Tidal:tidalapi / tidal-dl-ng 用的 api.tidal.com/v1:
//   搜索 GET /v1/search/tracks?query=&countryCode=&limit=
//   播放 GET /v1/tracks/{id}/playbackinfopostpaywall
//     ?countryCode=&audioquality=HI_RES_LOSSLESS|LOSSLESS|HIGH
//     &playbackmode=STREAM&assetpresentation=FULL,Bearer access token。
//   manifest 是 base64:BTS(JSON,urls 直链)、EMU(JSON,urls[0]
//   是 HLS .m3u8)或 DASH(XML 分片)。实机日志(2026-12-18)
//   定性:LOSSLESS 给 EMU,manifestMimeType=
//   application/vnd.tidal.emu,内层 mimeType=
//   application/vnd.apple.mpegurl,urls[0] 是 759B 的 m3u8
//   播放列表——之前把 m3u8 当音频文件下载,校验必失败。
//   EMU/HLS 处理:流播把 m3u8 直接给 AVPlayer(HLS 原生
//   支持);下载/缓存解析播放列表,init 段+分段依次拼接成
//   .m4a(见 MultiSourceStore.downloadHLS)。但实机确认 EMU
//   是 SAMPLE-AES 加密,AVPlayer 播不了、拼分段也拼不了——
//   网页版 token 取流就是这种。所以加 tidalapi 同款 PKCE
//   登录(login.tidal.com/authorize + android redirect),
//   这种 token 取流是 BTS 直链;过期用 refresh_token 自动续。
//   手动粘 token 入口保留(网页 token 只能搜、播不了)。
//   PKCE 实机取流是 DASH MPD:下载解析拼分段、流播等缓存。
//   直链
//   FLAC-in-MP4 容器 AVPlayer 同样解不了(实机缓存 0% 卡死),
//   那种仍降档。所以优先 LOSSLESS,Hi-Res 次之。
// - Deezer:deemix / streamrip 的 gw-light + media get_url:
//   搜索走公开 api.deezer.com/search(免登录,但本 App 只在
//   填了 ARL 后才显示 Deezer 分区);播放/下载用 ARL cookie 调
//   deezer.getUserData 拿 checkForm + license_token,
//   song.getData 拿 TRACK_TOKEN,再 POST media.deezer.com/v1/get_url
//   (formats 依次 FLAC/MP3_320/MP3_128,BF_CBC_STRIPE),
//   拿到的文件是 Blowfish 条纹加密,边下边解密写 .part,
//   缓存到约 5% 就起播,边听三模式落点不变;
//   纯流模式下到临时目录播,不进库不进缓存索引。
// - Spotify 按 wf 要求不加。

// MARK: 钥匙串(独立 service)

enum EKeychain {
    static let service = "com.losslessplayer.app.extrasources"

    static func save(_ value: String, for key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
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

// MARK: 凭证 store(单例,SwiftUI 注入和静态服务层共用)

struct TidalCredentials: Equatable {
    var accessToken: String
    var userId: String
    var countryCode: String
    /// PKCE 登录才有;手动粘 token 为空,过期只能重新粘
    var refreshToken: String = ""
    /// access token 过期时刻(unix 秒),0 = 不知道(手动粘的)
    var expiresAt: TimeInterval = 0
    var isValid: Bool { !accessToken.isEmpty && !countryCode.isEmpty }
    var needsRefresh: Bool {
        !refreshToken.isEmpty && expiresAt > 0
            && Date().timeIntervalSince1970 > expiresAt - 120
    }
}

@MainActor
final class ExtraSourceStore: ObservableObject {
    static let shared = ExtraSourceStore()

    @Published private(set) var tidal: TidalCredentials?
    @Published private(set) var deezerARL: String?

    var tidalConfigured: Bool { tidal?.isValid == true }
    var deezerConfigured: Bool { !(deezerARL ?? "").isEmpty }

    private init() {
        if let token = EKeychain.load("tidal_token"), !token.isEmpty {
            tidal = TidalCredentials(
                accessToken: token,
                userId: EKeychain.load("tidal_user_id") ?? "",
                countryCode: EKeychain.load("tidal_country") ?? "US",
                refreshToken: EKeychain.load("tidal_refresh") ?? "",
                expiresAt: TimeInterval(EKeychain.load("tidal_expires") ?? "") ?? 0)
        }
        if let arl = EKeychain.load("deezer_arl"), !arl.isEmpty {
            deezerARL = arl
        }
    }

    func saveTidal(_ creds: TidalCredentials) {
        tidal = creds
        EKeychain.save(creds.accessToken, for: "tidal_token")
        EKeychain.save(creds.userId, for: "tidal_user_id")
        EKeychain.save(creds.countryCode, for: "tidal_country")
        EKeychain.save(creds.refreshToken, for: "tidal_refresh")
        EKeychain.save(creds.expiresAt > 0 ? String(creds.expiresAt) : "",
                       for: "tidal_expires")
    }

    func clearTidal() {
        tidal = nil
        EKeychain.delete("tidal_token")
        EKeychain.delete("tidal_user_id")
        EKeychain.delete("tidal_country")
        EKeychain.delete("tidal_refresh")
        EKeychain.delete("tidal_expires")
    }

    func saveDeezer(arl: String) {
        deezerARL = arl
        EKeychain.save(arl, for: "deezer_arl")
        Task { await DeezerSession.shared.reset() }
    }

    func clearDeezer() {
        deezerARL = nil
        EKeychain.delete("deezer_arl")
        Task { await DeezerSession.shared.reset() }
    }
}

// MARK: JSON 小工具

enum ExtraJSON {
    static func dict(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func string(_ value: Any?) -> String? {
        if let s = value as? String, !s.isEmpty { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }

    static func bool(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String { return s == "true" || s == "1" }
        return false
    }
}

// MARK: - Tidal

enum TidalService {
    static let base = "https://api.tidal.com/v1"

    static func credentials() async -> TidalCredentials? {
        let creds = await MainActor.run { ExtraSourceStore.shared.tidal }
        guard let creds, creds.needsRefresh else { return creds }
        // PKCE token 过期(或临期)自动 refresh,失败先用旧的试
        guard let result = await TidalAuth.refresh(
            refreshToken: creds.refreshToken) else {
            AppLog.warn("Tidal", "自动续期失败,先用旧 token")
            return creds
        }
        var renewed = creds
        renewed.accessToken = result.accessToken
        if !result.refreshToken.isEmpty {
            renewed.refreshToken = result.refreshToken
        }
        renewed.expiresAt = result.expiresAt
        if !result.userId.isEmpty { renewed.userId = result.userId }
        if !result.countryCode.isEmpty {
            renewed.countryCode = result.countryCode
        }
        await MainActor.run { ExtraSourceStore.shared.saveTidal(renewed) }
        AppLog.log("Tidal", "自动续期成功")
        return renewed
    }

    private static func get(path: String, query: [String: String],
                            token: String) async -> (Int, Data)? {
        guard var comps = URLComponents(string: base + path) else { return nil }
        comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                AppLog.error("Tidal", "GET \(path) 返回不是 HTTP 响应")
                return nil
            }
            AppLog.log("Tidal", "GET \(path) -> HTTP \(http.statusCode)(\(data.count)B)")
            return (http.statusCode, data)
        } catch {
            AppLog.error("Tidal", "GET \(path) 网络失败:\(error.localizedDescription)")
            return nil
        }
    }

    /// 测试连接:GET /v1/sessions 拿 userId/countryCode(顺手校验 token)
    static func validate(token: String) async -> (userId: String, countryCode: String)? {
        AppLog.log("Tidal", "测试连接(/sessions)")
        guard let (status, data) = await get(path: "/sessions", query: [:], token: token),
              status == 200, let dict = ExtraJSON.dict(data) else {
            AppLog.warn("Tidal", "测试连接失败")
            return nil
        }
        let userId = ExtraJSON.string(dict["userId"]) ?? ""
        let country = ExtraJSON.string(dict["countryCode"]) ?? ""
        guard !country.isEmpty else {
            AppLog.warn("Tidal", "测试连接返回里没有 countryCode")
            return nil
        }
        AppLog.log("Tidal", "测试连接成功,地区 \(country)")
        return (userId, country)
    }

    static func search(query: String) async -> [SourceTrack]? {
        guard let creds = await credentials(), creds.isValid else {
            AppLog.warn("Tidal", "搜索跳过:没填 token")
            return nil
        }
        AppLog.log("Tidal", "搜索「\(query)」地区 \(creds.countryCode)")
        guard let (status, data) = await get(
            path: "/search/tracks",
            query: ["query": query, "countryCode": creds.countryCode,
                    "limit": "20", "offset": "0"],
            token: creds.accessToken),
            status == 200, let dict = ExtraJSON.dict(data),
            let items = dict["items"] as? [[String: Any]] else {
            AppLog.warn("Tidal", "搜索失败或返回形状不对")
            return nil
        }
        AppLog.log("Tidal", "搜索返回 \(items.count) 首")
        return items.compactMap { item in
            guard let id = ExtraJSON.string(item["id"]),
                  let title = ExtraJSON.string(item["title"]) else { return nil }
            let artist = (item["artist"] as? [String: Any])
                .flatMap { ExtraJSON.string($0["name"]) }
                ?? ((item["artists"] as? [[String: Any]])?.first
                    .flatMap { ExtraJSON.string($0["name"]) } ?? "")
            let album = item["album"] as? [String: Any]
            let albumTitle = album.flatMap { ExtraJSON.string($0["title"]) } ?? ""
            var coverURL: URL?
            if let cover = album.flatMap({ ExtraJSON.string($0["cover"]) }) {
                let path = cover.replacingOccurrences(of: "-", with: "/")
                coverURL = URL(string:
                    "https://resources.tidal.com/images/\(path)/320x320.jpg")
            }
            let tags = (item["mediaMetadata"] as? [String: Any])?["tags"]
                as? [String] ?? []
            let quality = tags.contains("HIRES_LOSSLESS") ? "Hi-Res FLAC"
                : (ExtraJSON.string(item["audioQuality"]) == "LOSSLESS"
                   ? "FLAC" : "AAC")
            return SourceTrack(
                source: .tidal, sourceId: id, title: title, artist: artist,
                album: albumTitle, coverURL: coverURL,
                duration: TimeInterval(ExtraJSON.int(item["duration"]) ?? 0),
                qualityLabel: quality,
                formatInfo: AudioFormatInfo(
                    format: quality.contains("FLAC") ? "FLAC" : "AAC",
                    sampleRateHz: quality.contains("Hi-Res") ? 96_000 : 44_100,
                    bitDepth: quality.contains("FLAC") ? 24 : nil,
                    bitrateKbps: quality.contains("FLAC") ? nil : 320))
        }
    }

    /// Tidal 歌词:v1 /tracks/{id}/lyrics,subtitles 是同步
    /// LRC,lyrics 是纯文本;没歌词接口回 400/404,静默 nil。
    static func lyrics(trackId: String) async -> String? {
        guard let creds = await credentials(), creds.isValid else {
            return nil
        }
        guard let (status, data) = await get(
            path: "/tracks/\(trackId)/lyrics",
            query: ["countryCode": creds.countryCode,
                    "locale": "en_US", "deviceType": "BROWSER"],
            token: creds.accessToken),
              status == 200, let dict = ExtraJSON.dict(data) else {
            AppLog.log("歌词", "Tidal 没拿到(或这首没歌词)")
            return nil
        }
        if let subtitles = ExtraJSON.string(dict["subtitles"]),
           subtitles.contains("[") {
            return subtitles
        }
        return ExtraJSON.string(dict["lyrics"])
    }

    // MARK: 发现页官方歌单(没登录返回空,板块不显示)

    struct Playlist: Identifiable {
        let id: String // uuid
        let title: String
        let subtitle: String
        let coverURL: URL?
    }

    /// Tidal 图片字段是 uuid,要把横杠换斜杠再拼 CDN 地址。
    /// 歌单封面必须优先 squareImage(方图):image 是宽图,
    /// 按方图尺寸请求 CDN 会拒绝,界面就只剩灰色占位。
    /// 默认 640x640;个别图这个尺寸也被 CDN 拒时,
    /// CoverCache 会自动换 320/750/1080/宽图尺寸重试。
    private static func coverURL(uuid: String?,
                                 size: Int = 640) -> URL? {
        guard var value = uuid?.trimmingCharacters(
            in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        // 个别返回直接给完整 URL(customImageUrl),别再拼一遍
        if value.hasPrefix("http://") || value.hasPrefix("https://") {
            return URL(string: value)
        }
        // 已经是斜杠路径的不要重复处理横杠
        if !value.contains("/") {
            value = value.replacingOccurrences(of: "-", with: "/")
        }
        return URL(string:
            "https://resources.tidal.com/images/\(value)/\(size)x\(size).jpg")
    }

    /// 从歌单对象里挑封面 uuid:squareImage 优先,其次
    /// promotions 的 imageId、嵌套 images、宽图 image。
    private static func playlistCoverURL(
        _ dict: [String: Any]) -> URL? {
        let nested = dict["images"] as? [String: Any]
        return coverURL(uuid:
            ExtraJSON.string(dict["squareImage"])
            ?? nested.flatMap { ExtraJSON.string($0["squareImage"]) }
            ?? ExtraJSON.string(dict["imageId"])
            ?? ExtraJSON.string(dict["customImageUrl"])
            ?? ExtraJSON.string(dict["image"])
            ?? nested.flatMap { ExtraJSON.string($0["image"]) })
    }

    private static func parseTrack(_ item: [String: Any]) -> SourceTrack? {
        guard let id = ExtraJSON.string(item["id"]),
              let title = ExtraJSON.string(item["title"]) else { return nil }
        let artist = (item["artist"] as? [String: Any])
            .flatMap { ExtraJSON.string($0["name"]) }
            ?? ((item["artists"] as? [[String: Any]])?.first
                .flatMap { ExtraJSON.string($0["name"]) } ?? "")
        let album = item["album"] as? [String: Any]
        let tags = (item["mediaMetadata"] as? [String: Any])?["tags"]
            as? [String] ?? []
        let quality = tags.contains("HIRES_LOSSLESS") ? "Hi-Res FLAC"
            : (ExtraJSON.string(item["audioQuality"]) == "LOSSLESS"
               ? "FLAC" : "AAC")
        return SourceTrack(
            source: .tidal, sourceId: id, title: title, artist: artist,
            album: album.flatMap { ExtraJSON.string($0["title"]) } ?? "",
            coverURL: coverURL(uuid: album.flatMap {
                ExtraJSON.string($0["cover"]) }, size: 320),
            duration: TimeInterval(ExtraJSON.int(item["duration"]) ?? 0),
            qualityLabel: quality,
            formatInfo: AudioFormatInfo(
                format: quality.contains("FLAC") ? "FLAC" : "AAC",
                sampleRateHz: quality.contains("Hi-Res") ? 96_000 : 44_100,
                bitDepth: quality.contains("FLAC") ? 24 : nil,
                bitrateKbps: quality.contains("FLAC") ? nil : 320),
            artistId: (item["artist"] as? [String: Any])
                .flatMap { ExtraJSON.string($0["id"]) }
                ?? ((item["artists"] as? [[String: Any]])?.first
                    .flatMap { ExtraJSON.string($0["id"]) }),
            albumId: album.flatMap { ExtraJSON.string($0["id"]) })
    }

    /// 递归收集响应里的歌单对象(uuid/title/numberOfTracks/image),
    /// promotions 与 pages/home 形状不一,统一这么捞
    private static func collectPlaylists(_ value: Any,
                                         into: inout [Playlist],
                                         seen: inout Set<String>) {
        if let dict = value as? [String: Any] {
            if let uuid = ExtraJSON.string(dict["uuid"]),
               let title = ExtraJSON.string(dict["title"]),
               !seen.contains(uuid) {
                seen.insert(uuid)
                let count = ExtraJSON.int(dict["numberOfTracks"]) ?? 0
                into.append(Playlist(
                    id: uuid, title: title,
                    subtitle: count > 0 ? "\(count) 首" : "Tidal 官方歌单",
                    coverURL: playlistCoverURL(dict)))
            }
            // promotions 形状:type=PLAYLIST + artifactId/header
            if ExtraJSON.string(dict["type"]) == "PLAYLIST",
               let uuid = ExtraJSON.string(dict["artifactId"]),
               let title = ExtraJSON.string(dict["header"]),
               !seen.contains(uuid) {
                seen.insert(uuid)
                into.append(Playlist(
                    id: uuid, title: title,
                    subtitle: ExtraJSON.string(dict["text"])
                        ?? "Tidal 官方推荐",
                    coverURL: playlistCoverURL(dict)))
            }
            for child in dict.values {
                collectPlaylists(child, into: &into, seen: &seen)
            }
        } else if let list = value as? [Any] {
            for child in list {
                collectPlaylists(child, into: &into, seen: &seen)
            }
        }
    }

    /// Tidal 官方推荐歌单:先 promotions,没捞到再试 pages/home
    static func featuredPlaylists() async -> [Playlist] {
        guard let creds = await credentials(), creds.isValid else {
            AppLog.log("Tidal", "发现歌单跳过:没登录")
            return []
        }
        for (path, query) in [
            ("/promotions", ["countryCode": creds.countryCode,
                             "limit": "50", "offset": "0"]),
            ("/pages/home", ["countryCode": creds.countryCode,
                             "locale": "en_US", "deviceType": "BROWSER"]),
        ] {
            guard let (status, data) = await get(
                path: path, query: query, token: creds.accessToken),
                status == 200, let dict = ExtraJSON.dict(data) else {
                AppLog.warn("Tidal", "发现歌单 \(path) 失败")
                continue
            }
            var playlists: [Playlist] = []
            var seen: Set<String> = []
            collectPlaylists(dict, into: &playlists, seen: &seen)
            let withCover = playlists.filter { $0.coverURL != nil }.count
            AppLog.log("Tidal", "发现歌单 \(path) 捞到 \(playlists.count) 张,有封面 \(withCover) 张")
            if let sample = playlists.first(where: { $0.coverURL != nil })?.coverURL {
                AppLog.log("Tidal", "封面样例 \(AppLog.url(sample))")
            }
            if !playlists.isEmpty {
                return Array(playlists.prefix(20))
            }
        }
        return []
    }

    /// 中文歌单:官方推荐多英文,按华语关键词搜
    /// /search/playlists,筛掉无关英文单,中文标题排前面。
    /// 没登录返回空,板块不显示。
    static func chinesePlaylists() async -> [Playlist] {
        guard let creds = await credentials(), creds.isValid else {
            AppLog.log("Tidal", "中文歌单跳过:没登录")
            return []
        }
        let batches = await withTaskGroup(
            of: (Int, [Playlist]).self
        ) { group in
            for (index, keyword) in
                ChinesePlaylist.keywords.enumerated() {
                group.addTask {
                    guard let (status, data) = await get(
                        path: "/search/playlists",
                        query: ["query": keyword,
                                "countryCode": creds.countryCode,
                                "limit": "20", "offset": "0"],
                        token: creds.accessToken),
                        status == 200,
                        let dict = ExtraJSON.dict(data) else {
                        return (index, [])
                    }
                    var playlists: [Playlist] = []
                    var seen: Set<String> = []
                    collectPlaylists(dict, into: &playlists,
                                     seen: &seen)
                    return (index, playlists)
                }
            }
            var collected: [(Int, [Playlist])] = []
            for await pair in group { collected.append(pair) }
            return collected.sorted { $0.0 < $1.0 }
        }
        var seen: Set<String> = []
        let merged = batches.flatMap { $0.1 }.filter {
            seen.insert($0.id).inserted
                && ChinesePlaylist.matches($0.title, $0.subtitle)
        }
        let sorted = merged.enumerated().sorted {
            let a = ChinesePlaylist.score($0.element.title)
            let b = ChinesePlaylist.score($1.element.title)
            return a == b ? $0.offset < $1.offset : a < b
        }.map { $0.element }
        AppLog.log("Tidal", "中文歌单搜到 \(sorted.count) 张")
        return Array(sorted.prefix(20))
    }


    // MARK: 歌手页 / 专辑栏 / 歌手栏

    struct Artist: Identifiable {
        let id: String
        let name: String
        let coverURL: URL?
        let subtitle: String
    }

    struct Album: Identifiable {
        let id: String
        let title: String
        let artist: String
        let coverURL: URL?
        let subtitle: String
    }

    private static func parseArtist(_ item: [String: Any]) -> Artist? {
        guard let id = ExtraJSON.string(item["id"]),
              let name = ExtraJSON.string(item["name"]) else { return nil }
        return Artist(
            id: id, name: name,
            coverURL: coverURL(uuid: ExtraJSON.string(item["picture"]),
                               size: 320),
            subtitle: "Tidal 歌手")
    }

    private static func parseAlbum(_ item: [String: Any]) -> Album? {
        guard let id = ExtraJSON.string(item["id"]),
              let title = ExtraJSON.string(item["title"]) else { return nil }
        let artist = (item["artist"] as? [String: Any])
            .flatMap { ExtraJSON.string($0["name"]) }
            ?? ((item["artists"] as? [[String: Any]])?.first
                .flatMap { ExtraJSON.string($0["name"]) } ?? "")
        let year = ExtraJSON.string(item["releaseDate"])
            .map { String($0.prefix(4)) } ?? ""
        let count = ExtraJSON.int(item["numberOfTracks"]) ?? 0
        var parts: [String] = []
        if !artist.isEmpty { parts.append(artist) }
        if !year.isEmpty { parts.append(year) }
        if count > 0 { parts.append("\(count) 首") }
        return Album(
            id: id, title: title, artist: artist,
            coverURL: coverURL(uuid: ExtraJSON.string(item["cover"]),
                               size: 750),
            subtitle: parts.isEmpty ? "Tidal 专辑"
                : parts.joined(separator: " · "))
    }

    private static func searchItems(_ path: String, query: String,
                                    limit: Int = 20)
        async -> [[String: Any]] {
        guard let creds = await credentials(), creds.isValid,
              let (status, data) = await get(
                path: path,
                query: ["query": query,
                        "countryCode": creds.countryCode,
                        "limit": String(limit), "offset": "0"],
                token: creds.accessToken),
              status == 200, let dict = ExtraJSON.dict(data),
              let items = dict["items"] as? [[String: Any]] else {
            return []
        }
        return items
    }

    static func searchArtists(query: String) async -> [Artist] {
        let items = await searchItems("/search/artists", query: query)
        let artists = items.compactMap { parseArtist($0) }
        AppLog.log("Tidal", "搜歌手「\(query)」返回 \(artists.count) 位")
        return artists
    }

    private static func resolveArtistId(name: String,
                                        knownId: String?) async -> String? {
        if let knownId, !knownId.isEmpty { return knownId }
        let artists = await searchArtists(query: name)
        let best = artists.max {
            ArtistMatch.score($0.name, name)
                < ArtistMatch.score($1.name, name)
        }
        guard let best, ArtistMatch.score(best.name, name) >= 2 else {
            return nil
        }
        return best.id
    }

    /// 歌手热门歌曲:artists/{id}/toptracks,拿不到退回搜歌筛歌手
    static func artistTopTracks(name: String,
                                artistId: String?) async -> [SourceTrack] {
        if let id = await resolveArtistId(name: name, knownId: artistId),
           let creds = await credentials(), creds.isValid,
           let (status, data) = await get(
            path: "/artists/\(id)/toptracks",
            query: ["countryCode": creds.countryCode,
                    "limit": "20", "offset": "0"],
            token: creds.accessToken),
           status == 200, let dict = ExtraJSON.dict(data),
           let items = dict["items"] as? [[String: Any]] {
            let tracks = items.compactMap { parseTrack($0) }
            if !tracks.isEmpty {
                AppLog.log("Tidal", "歌手「\(name)」热门歌曲 \(tracks.count) 首")
                return tracks
            }
        }
        let searched = await search(query: name) ?? []
        return Array(searched.filter {
            ArtistMatch.score($0.artist, name) >= 2
        }.prefix(20))
    }

    /// 歌手专辑:artists/{id}/albums,拿不到退回搜专辑筛歌手
    static func artistAlbums(name: String,
                             artistId: String?) async -> [Album] {
        if let id = await resolveArtistId(name: name, knownId: artistId),
           let creds = await credentials(), creds.isValid,
           let (status, data) = await get(
            path: "/artists/\(id)/albums",
            query: ["countryCode": creds.countryCode,
                    "limit": "50", "offset": "0"],
            token: creds.accessToken),
           status == 200, let dict = ExtraJSON.dict(data),
           let items = dict["items"] as? [[String: Any]] {
            let albums = items.compactMap { parseAlbum($0) }
            if !albums.isEmpty {
                AppLog.log("Tidal", "歌手「\(name)」专辑 \(albums.count) 张")
                return albums
            }
        }
        let items = await searchItems("/search/albums", query: name)
        return Array(items.compactMap { parseAlbum($0) }.filter {
            ArtistMatch.score($0.artist, name) >= 2
        }.prefix(20))
    }

    /// 专辑曲目 albums/{id}/items
    static func albumTracks(id: String) async -> [SourceTrack] {
        guard let creds = await credentials(), creds.isValid else {
            return []
        }
        for path in ["/albums/\(id)/items", "/albums/\(id)/tracks"] {
            guard let (status, data) = await get(
                path: path,
                query: ["countryCode": creds.countryCode,
                        "limit": "100", "offset": "0"],
                token: creds.accessToken),
                status == 200, let dict = ExtraJSON.dict(data),
                let items = dict["items"] as? [[String: Any]] else {
                continue
            }
            let tracks = items.compactMap { entry -> SourceTrack? in
                if let inner = entry["item"] as? [String: Any] {
                    return parseTrack(inner)
                }
                return parseTrack(entry)
            }
            if !tracks.isEmpty {
                AppLog.log("Tidal", "专辑曲目返回 \(tracks.count) 首")
                return tracks
            }
        }
        return []
    }

    /// 相关歌单:按歌手名搜歌单,标题带歌手名的排前面
    static func artistRelatedPlaylists(name: String) async -> [Playlist] {
        let items = await searchItems("/search/playlists", query: name)
        var playlists: [Playlist] = []
        var seen: Set<String> = []
        for item in items {
            collectPlaylists(item, into: &playlists, seen: &seen)
        }
        let scored = playlists.map {
            (item: $0, score: ArtistMatch.score($0.title, name))
        }
        let related = scored.filter { $0.score >= 1 }
        let pool = related.isEmpty ? scored : related
        let sorted = pool.enumerated().sorted {
            $0.element.score == $1.element.score
                ? $0.offset < $1.offset
                : $0.element.score > $1.element.score
        }.map { $0.element.item }
        AppLog.log("Tidal", "歌手「\(name)」相关歌单 \(sorted.count) 张")
        return Array(sorted.prefix(20))
    }

    /// 递归收集专辑对象(promotions/pages 形状不一)
    private static func collectAlbums(_ value: Any,
                                      into: inout [Album],
                                      seen: inout Set<String>) {
        if let dict = value as? [String: Any] {
            if ExtraJSON.string(dict["uuid"]) == nil,
               let album = parseAlbum(dict),
               dict["cover"] != nil || dict["releaseDate"] != nil,
               !seen.contains(album.id) {
                seen.insert(album.id)
                into.append(album)
            }
            if ExtraJSON.string(dict["type"]) == "ALBUM",
               let id = ExtraJSON.string(dict["artifactId"]),
               let title = ExtraJSON.string(dict["header"]),
               !seen.contains(id) {
                seen.insert(id)
                into.append(Album(
                    id: id, title: title, artist: "",
                    coverURL: playlistCoverURL(dict),
                    subtitle: ExtraJSON.string(dict["text"])
                        ?? "Tidal 推荐专辑"))
            }
            for child in dict.values {
                collectAlbums(child, into: &into, seen: &seen)
            }
        } else if let list = value as? [Any] {
            for child in list {
                collectAlbums(child, into: &into, seen: &seen)
            }
        }
    }

    private static func collectArtists(_ value: Any,
                                       into: inout [Artist],
                                       seen: inout Set<String>) {
        if let dict = value as? [String: Any] {
            if let artist = parseArtist(dict),
               dict["picture"] != nil,
               !seen.contains(artist.id) {
                seen.insert(artist.id)
                into.append(artist)
            }
            if ExtraJSON.string(dict["type"]) == "ARTIST",
               let id = ExtraJSON.string(dict["artifactId"]),
               let name = ExtraJSON.string(dict["header"]),
               !seen.contains(id) {
                seen.insert(id)
                into.append(Artist(
                    id: id, name: name,
                    coverURL: playlistCoverURL(dict),
                    subtitle: "Tidal 热门"))
            }
            for child in dict.values {
                collectArtists(child, into: &into, seen: &seen)
            }
        } else if let list = value as? [Any] {
            for child in list {
                collectArtists(child, into: &into, seen: &seen)
            }
        }
    }

    private static func promotionDicts() async -> [[String: Any]] {
        guard let creds = await credentials(), creds.isValid else {
            return []
        }
        var dicts: [[String: Any]] = []
        for (path, query) in [
            ("/promotions", ["countryCode": creds.countryCode,
                             "limit": "50", "offset": "0"]),
            ("/pages/home", ["countryCode": creds.countryCode,
                             "locale": "en_US", "deviceType": "BROWSER"]),
        ] {
            if let (status, data) = await get(
                path: path, query: query, token: creds.accessToken),
               status == 200, let dict = ExtraJSON.dict(data) {
                dicts.append(dict)
            }
        }
        return dicts
    }

    /// 推荐专辑:官方 promotions/home 里捞专辑;
    /// 捞不到用官方歌单曲目的专辑去重兜底
    static func featuredAlbums() async -> [Album] {
        var albums: [Album] = []
        var seen: Set<String> = []
        for dict in await promotionDicts() {
            collectAlbums(dict, into: &albums, seen: &seen)
            if albums.count >= 20 { break }
        }
        if albums.isEmpty {
            for playlist in await featuredPlaylists().prefix(3) {
                for track in await playlistTracks(uuid: playlist.id) {
                    guard let albumId = track.albumId,
                          seen.insert(albumId).inserted else { continue }
                    albums.append(Album(
                        id: albumId, title: track.displayAlbum,
                        artist: track.displayArtist,
                        coverURL: track.coverURL,
                        subtitle: "\(track.displayArtist) · Tidal 推荐"))
                    if albums.count >= 20 { break }
                }
                if albums.count >= 20 { break }
            }
        }
        AppLog.log("Tidal", "推荐专辑 \(albums.count) 张")
        return Array(albums.prefix(20))
    }

    /// 热门歌手:官方 promotions/home 捞歌手;
    /// 捞不到用官方歌单曲目的歌手去重兜底
    static func hotArtists() async -> [ArtistCardItem] {
        var artists: [Artist] = []
        var seen: Set<String> = []
        for dict in await promotionDicts() {
            collectArtists(dict, into: &artists, seen: &seen)
            if artists.count >= 20 { break }
        }
        if artists.isEmpty {
            for playlist in await featuredPlaylists().prefix(3) {
                for track in await playlistTracks(uuid: playlist.id) {
                    let key = track.artistId
                        ?? ArtistMatch.normalize(track.displayArtist)
                    guard seen.insert(key).inserted else { continue }
                    artists.append(Artist(
                        id: track.artistId ?? key,
                        name: track.displayArtist,
                        coverURL: track.coverURL,
                        subtitle: "Tidal 热门"))
                    if artists.count >= 20 { break }
                }
                if artists.count >= 20 { break }
            }
        }
        AppLog.log("Tidal", "热门歌手 \(artists.count) 位")
        return artists.prefix(20).map {
            ArtistCardItem(
                id: "tidal-artist:\($0.id)", name: $0.name,
                subtitle: "Tidal 热门", coverURL: $0.coverURL,
                source: .tidal,
                tidalArtistId: $0.id.allSatisfy { $0.isNumber }
                    ? $0.id : nil)
        }
    }

    /// 官方歌单曲目:playlists/{uuid}/items,items[].item 是曲目
    static func playlistTracks(uuid: String) async -> [SourceTrack] {
        guard let creds = await credentials(), creds.isValid else {
            return []
        }
        for path in ["/playlists/\(uuid)/items",
                     "/playlists/\(uuid)/tracks"] {
            guard let (status, data) = await get(
                path: path,
                query: ["countryCode": creds.countryCode,
                        "limit": "100", "offset": "0"],
                token: creds.accessToken),
                status == 200, let dict = ExtraJSON.dict(data),
                let items = dict["items"] as? [[String: Any]] else {
                continue
            }
            let tracks = items.compactMap { entry -> SourceTrack? in
                if let inner = entry["item"] as? [String: Any] {
                    return parseTrack(inner)
                }
                return parseTrack(entry)
            }
            AppLog.log("Tidal", "歌单曲目 \(path) 返回 \(tracks.count) 首")
            if !tracks.isEmpty { return tracks }
        }
        return []
    }

    /// 播放/下载地址:LOSSLESS 优先,HI_RES_LOSSLESS 次之。
    /// 接受三种 manifest:BTS 直链(kind=.direct)、EMU/HLS
    /// (kind=.hls,流播给 AVPlayer、下载拼分段)、DASH
    /// (kind=.dash,PKCE 登录实机三档都是 dash+xml MPD,
    /// AVPlayer 播不了,下载解析 MPD 拼分段、流播等缓存);
    /// 直链 FLAC-in-MP4 仍降档重试。
    /// 从 MPD 里抠格式信息:Representation bandwidth/codecs/
    /// audioSamplingRate,id 形如 "FLAC,44100,16" 带采样率位深
    private static func dashFormatInfo(mpd: Data, quality: String,
                                       duration: TimeInterval)
        -> AudioFormatInfo {
        var info = AudioFormatInfo(
            format: quality == "HIGH" ? "AAC" : "FLAC",
            sampleRateHz: quality == "HI_RES_LOSSLESS" ? 96_000 : 44_100,
            bitDepth: quality == "HIGH" ? nil
                : (quality == "HI_RES_LOSSLESS" ? 24 : 16),
            bitrateKbps: quality == "HIGH" ? 320 : nil)
        guard let text = String(data: mpd, encoding: .utf8) else {
            return info
        }
        func attr(_ name: String) -> String? {
            guard let range = text.range(of: name + "=\"") else { return nil }
            let rest = text[range.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }
        if let bandwidth = attr("bandwidth").flatMap({ Int($0) }),
           bandwidth > 0 {
            info.bitrateKbps = bandwidth / 1000
            if duration > 0 {
                info.fileSizeBytes =
                    Int64(Double(bandwidth) * duration / 8)
                info.fileSizeEstimated = true
            }
        }
        if let rate = attr("audioSamplingRate").flatMap({ Int($0) }),
           rate > 0 {
            info.sampleRateHz = rate
        }
        if let codecs = attr("codecs")?.lowercased() {
            if codecs.contains("flac") { info.format = "FLAC" }
            else if codecs.contains("mp4a") { info.format = "AAC" }
        }
        // Representation id "FLAC,44100,16"
        if let repId = attr("id"), repId.contains(",") {
            let parts = repId.split(separator: ",")
            if parts.count >= 3, let rate = Int(parts[1]),
               let depth = Int(parts[2]) {
                info.sampleRateHz = rate
                info.bitDepth = depth
            }
        }
        return info
    }

    static func streamInfo(for track: Track) async throws -> StreamInfo {
        guard let creds = await credentials(), creds.isValid,
              let id = track.sourceId else {
            AppLog.warn("Tidal", "取流跳过:没填 token 或曲目缺 id")
            throw MultiSourceError.unplayable("Tidal 还没填 token,去设置里填")
        }
        AppLog.log("Tidal", "取流「\(track.title)」id=\(id) 地区 \(creds.countryCode)")
        for quality in ["LOSSLESS", "HI_RES_LOSSLESS", "HIGH"] {
            AppLog.log("Tidal", "请求档位 \(quality)")
            guard let (status, data) = await get(
                path: "/tracks/\(id)/playbackinfopostpaywall",
                query: ["countryCode": creds.countryCode,
                        "audioquality": quality,
                        "playbackmode": "STREAM",
                        "assetpresentation": "FULL"],
                token: creds.accessToken) else {
                AppLog.warn("Tidal", "档位 \(quality) 无响应,降档")
                continue
            }
            guard status == 200, let dict = ExtraJSON.dict(data) else {
                AppLog.warn("Tidal", "档位 \(quality) HTTP \(status) 或返回非 JSON,降档")
                continue
            }
            // 只给试听片段就当这档拿不到,继续降档/最终换源
            if let presentation = ExtraJSON.string(dict["assetPresentation"]),
               presentation != "FULL" {
                AppLog.warn("Tidal", "档位 \(quality) 只给试听(\(presentation)),降档")
                continue
            }
            guard let manifestB64 = ExtraJSON.string(dict["manifest"]),
                  let manifestData = Data(base64Encoded: manifestB64) else {
                AppLog.warn("Tidal", "档位 \(quality) 返回里没有 manifest,降档")
                continue
            }
            let mime = (ExtraJSON.string(dict["manifestMimeType"]) ?? "")
                .lowercased()
            AppLog.log("Tidal", "档位 \(quality) manifestMimeType=\(mime.isEmpty ? "(空)" : mime)")
            // DASH 分段清单(PKCE 登录实机三档都是这个):
            // MPD 原文带走,下载侧解析拼分段,流播等缓存
            if mime.contains("dash") {
                let label: String
                switch quality {
                case "HI_RES_LOSSLESS": label = "Tidal · Hi-Res FLAC"
                case "LOSSLESS": label = "Tidal · FLAC"
                default: label = "Tidal · AAC 320k"
                }
                AppLog.log("Tidal", "取流成功 \(label) kind=DASH ext=m4a MPD=\(manifestData.count)B")
                return StreamInfo(
                    url: URL(string: "tidal-dash://track/\(id)")!,
                    quality: label, ext: "m4a", kind: .dash,
                    manifestData: manifestData,
                    formatInfo: Self.dashFormatInfo(
                        mpd: manifestData, quality: quality,
                        duration: track.duration))
            }
            guard mime.contains("bts") || mime.contains("emu"),
                  let manifest = ExtraJSON.dict(manifestData),
                  let urls = manifest["urls"] as? [String],
                  !urls.isEmpty,
                  let first = urls.first, let url = URL(string: first),
                  first.hasPrefix("http")
            else {
                AppLog.warn("Tidal", "档位 \(quality) manifest 不是 BTS/EMU(mime=\(mime)),降档")
                continue
            } // 不是 BTS/EMU:降一档再试
            let codec = (ExtraJSON.string(manifest["codecs"]) ?? "").lowercased()
            let manifestMime =
                (ExtraJSON.string(manifest["mimeType"]) ?? "").lowercased()
            AppLog.log("Tidal", "档位 \(quality) manifest codec=\(codec.isEmpty ? "(空)" : codec) mimeType=\(manifestMime.isEmpty ? "(空)" : manifestMime) urls=\(urls.count)")
            // EMU/HLS:内层 mimeType 是 mpegurl,或地址本身是
            // .m3u8。m3u8 不是音频文件,绝不能当直链下载;
            // 标 kind=.hls,流播给 AVPlayer、下载拼分段。
            let isHLS = manifestMime.contains("mpegurl")
                || url.pathExtension.lowercased() == "m3u8"
            // 直链 FLAC 装在 MP4 容器里 AVPlayer 解不了(实机
            // 缓存 0% 卡死),当拿不到降档;HLS 里的 fMP4 分段
            // 不在此列(AVPlayer 原生 HLS、下载拼接 .m4a)
            if !isHLS, manifestMime.contains("mp4"), codec.contains("flac") {
                AppLog.warn("Tidal", "档位 \(quality) 是 FLAC-in-MP4 直链,AVPlayer 解不了,降档")
                continue
            }
            // EMU 的 codecs 常为空,按档位判 FLAC
            let isFLAC = codec.contains("flac")
                || manifestMime.contains("flac")
                || quality == "LOSSLESS" || quality == "HI_RES_LOSSLESS"
            let label: String
            switch quality {
            case "HI_RES_LOSSLESS": label = "Tidal · Hi-Res FLAC"
            case "LOSSLESS": label = "Tidal · FLAC"
            default: label = "Tidal · AAC 320k"
            }
            // HLS 拼出来是 fMP4 容器,落盘 .m4a;直链 FLAC 落 .flac
            let ext = isHLS ? "m4a" : (isFLAC ? "flac" : "m4a")
            AppLog.log("Tidal", "取流成功 \(label) kind=\(isHLS ? "HLS" : "直链") ext=\(ext) \(AppLog.url(url))")
            var formatInfo = AudioFormatInfo(
                format: isFLAC ? "FLAC" : "AAC",
                sampleRateHz: quality == "HI_RES_LOSSLESS" ? 96_000 : 44_100,
                bitDepth: isFLAC ? (quality == "HI_RES_LOSSLESS" ? 24 : 16) : nil,
                bitrateKbps: isFLAC ? nil : 320)
            if let kbps = formatInfo.bitrateKbps, track.duration > 0 {
                formatInfo.fileSizeBytes =
                    Int64(Double(kbps) * 1000 * track.duration / 8)
                formatInfo.fileSizeEstimated = true
            }
            return StreamInfo(url: url, quality: label, ext: ext,
                              kind: isHLS ? .hls : .direct,
                              formatInfo: formatInfo)
        }
        AppLog.error("Tidal", "三档全拿不到播放地址(token 过期/没会员/地区限制?)")
        throw MultiSourceError.unplayable(
            "Tidal 拿不到播放地址(token 过期、没会员或地区限制)")
    }
}

// MARK: - Deezer

/// gw-light 会话缓存:sid + checkForm(api_token)+ license_token
/// + 无损权限。checkForm 绑定 deezer.ping 发的 sid 会话:
/// 不先 ping 拿 sid、后续请求不带 sid cookie,网关就以
/// CSRF/VALID_TOKEN_REQUIRED 拒掉带 api_token 的调用
/// (实机:getUserData 成功,song.getData 返回 83B gw error)。
/// deemix/streamrip/sonora 都是 ping -> getUserData -> 带
/// arl+sid 两 cookie 调 gw。
actor DeezerSession {
    static let shared = DeezerSession()
    private var sid: String?
    private var checkForm: String?
    private var licenseToken: String?
    private var canLossless = false
    private var userId: String?

    func reset() {
        sid = nil
        checkForm = nil
        licenseToken = nil
        canLossless = false
        userId = nil
    }

    struct Info {
        let sid: String
        let checkForm: String
        let licenseToken: String
        let canLossless: Bool
        let userId: String
    }

    /// 抛错带步骤名:界面能显示卡在 getUserData 哪一步,
    /// 不再所有失败都吞成 nil 显示缓存 0%。
    func info(arl: String) async throws -> Info {
        if let sid, let checkForm, let licenseToken, let userId {
            AppLog.log("Deezer", "会话缓存命中,无损权限=\(canLossless ? "有" : "无")")
            return Info(sid: sid, checkForm: checkForm,
                        licenseToken: licenseToken,
                        canLossless: canLossless, userId: userId)
        }
        // 先 ping 开会话拿 sid,checkForm 绑这个 sid
        let newSid = try await DeezerService.ping(arl: arl)
        let dict = try await DeezerService.gwLight(
            method: "deezer.getUserData", apiToken: "", arl: arl,
            sid: newSid, body: [:],
            step: "Deezer 登录校验(getUserData)")
        guard let results = dict["results"] as? [String: Any],
              let form = ExtraJSON.string(results["checkForm"]),
              let user = results["USER"] as? [String: Any] else {
            AppLog.error("Deezer", "getUserData 返回里没有 checkForm/USER")
            throw MultiSourceError.unplayable(
                "Deezer 登录校验失败:返回里没有 checkForm,ARL 可能不对")
        }
        let uid = ExtraJSON.string(user["USER_ID"]) ?? "0"
        guard uid != "0" else {
            AppLog.error("Deezer", "getUserData USER_ID=0,ARL 无效或过期")
            throw MultiSourceError.unplayable(
                "Deezer ARL 无效或过期,重新填一下")
        }
        guard let options = user["OPTIONS"] as? [String: Any],
              let license = ExtraJSON.string(options["license_token"]) else {
            AppLog.error("Deezer", "getUserData 没有 license_token(可能不是 Premium)")
            throw MultiSourceError.unplayable(
                "Deezer 登录校验失败:账号没有 license_token(可能不是 Premium)")
        }
        let quality = options["web_sound_quality"] as? [String: Any]
        let lossless = ExtraJSON.bool(quality?["lossless"])
            || ExtraJSON.bool(options["web_lossless"])
        sid = newSid
        checkForm = form
        licenseToken = license
        canLossless = lossless
        userId = uid
        AppLog.log("Deezer", "登录校验成功,无损权限=\(lossless ? "有" : "无")")
        return Info(sid: newSid, checkForm: form,
                    licenseToken: license,
                    canLossless: lossless, userId: uid)
    }
}

enum DeezerService {
    static func arl() async -> String? {
        await MainActor.run { ExtraSourceStore.shared.deezerARL }
    }

    /// 开会话:GET deezer.ping 拿 SESSION(sid)。
    /// checkForm 绑定 sid,后续 gw 请求必须带 sid cookie,
    /// 否则网关以 CSRF/VALID_TOKEN_REQUIRED 拒绝。
    static func ping(arl: String) async throws -> String {
        var comps = URLComponents(
            string: "https://www.deezer.com/ajax/gw-light.php")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: "deezer.ping"),
            URLQueryItem(name: "input", value: "3"),
            URLQueryItem(name: "api_version", value: "1.0"),
            URLQueryItem(name: "api_token", value: ""),
        ]
        guard let url = comps.url else {
            throw MultiSourceError.unplayable("Deezer ping 地址拼不出来")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("arl=\(arl)", forHTTPHeaderField: "Cookie")
        request.setValue("https://www.deezer.com/", forHTTPHeaderField: "Referer")
        request.setValue(MultiSourceService.browserUA,
                         forHTTPHeaderField: "User-Agent")
        AppLog.log("Deezer", "ping 开会话(deezer.ping)")
        let data: Data
        do {
            (data, _) = try await URLSession.shared.data(for: request)
        } catch {
            AppLog.error("Deezer", "ping 网络失败:\(error.localizedDescription)")
            throw MultiSourceError.unplayable(
                "Deezer 登录校验失败:ping 网络失败")
        }
        guard let dict = ExtraJSON.dict(data),
              let results = dict["results"] as? [String: Any],
              let sid = ExtraJSON.string(results["SESSION"]),
              !sid.isEmpty else {
            AppLog.error("Deezer", "ping 返回里没有 SESSION(\(data.count)B)")
            throw MultiSourceError.unplayable(
                "Deezer 登录校验失败:ping 没拿到会话")
        }
        AppLog.log("Deezer", "ping 成功,已拿 sid")
        return sid
    }

    /// gw error 具体内容(脱敏:只留错误键名与短消息,
    /// 长串/疑似 token 一律截断打码)
    static func gwErrorText(_ gwError: Any) -> String {
        func clean(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(
                in: .whitespacesAndNewlines)
            return trimmed.count > 80
                ? String(trimmed.prefix(80)) + "…" : trimmed
        }
        if let dict = gwError as? [String: Any] {
            return dict.keys.sorted().map { key in
                let value = dict[key]
                if let text = value as? String {
                    return "\(key): \(clean(text))"
                }
                if let nested = value as? [String: Any] {
                    let message = ExtraJSON.string(nested["message"])
                        ?? ExtraJSON.string(nested["code"]) ?? ""
                    return message.isEmpty ? key
                        : "\(key): \(clean(message))"
                }
                return key
            }.joined(separator: "; ")
        }
        if let list = gwError as? [Any] {
            return list.compactMap { ($0 as? String).map(clean) }
                .joined(separator: "; ")
        }
        if let text = gwError as? String { return clean(text) }
        return "未知 gw error"
    }

    /// 带会话的 gw 调用:失败先刷新会话(ping+getUserData)
    /// 重试一次——checkForm 过期就是这么表现的
    static func gwAuthed(method: String, arl: String,
                         body: [String: Any], step: String) async throws
        -> [String: Any] {
        let session = try await DeezerSession.shared.info(arl: arl)
        do {
            return try await gwLight(
                method: method, apiToken: session.checkForm, arl: arl,
                sid: session.sid, body: body, step: step)
        } catch {
            AppLog.warn("Deezer", "\(step)失败,刷新会话重试一次")
            await DeezerSession.shared.reset()
            let fresh = try await DeezerSession.shared.info(arl: arl)
            return try await gwLight(
                method: method, apiToken: fresh.checkForm, arl: arl,
                sid: fresh.sid, body: body, step: step)
        }
    }

    /// gw-light 调用:POST,arl+sid 两 cookie,body 是 JSON
    /// (Content-Type 按网页播放器用 text/plain)。
    /// 15 秒超时;网络/HTTP/gw error 都抛带步骤名的错,
    /// gw error 具体内容记日志(脱敏),不吞成 nil。
    static func gwLight(method: String, apiToken: String, arl: String,
                        sid: String, body: [String: Any],
                        step: String) async throws
        -> [String: Any] {
        var comps = URLComponents(string: "https://www.deezer.com/ajax/gw-light.php")!
        comps.queryItems = [
            URLQueryItem(name: "method", value: method),
            URLQueryItem(name: "input", value: "3"),
            URLQueryItem(name: "api_version", value: "1.0"),
            URLQueryItem(name: "api_token", value: apiToken),
            URLQueryItem(name: "cid",
                         value: String(Int(Date().timeIntervalSince1970
                                           * 1000) % 1_000_000_000)),
        ]
        guard let url = comps.url else {
            throw MultiSourceError.unplayable("\(step):地址拼不出来")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("arl=\(arl); sid=\(sid)",
                         forHTTPHeaderField: "Cookie")
        request.setValue("text/plain;charset=UTF-8",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.deezer.com/", forHTTPHeaderField: "Referer")
        request.setValue(MultiSourceService.browserUA,
                         forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        AppLog.log("Deezer", "\(step) 请求 method=\(method)")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            let timedOut = (error as? URLError)?.code == .timedOut
            AppLog.error("Deezer", "\(step)\(timedOut ? "超时" : "网络失败"):\(error.localizedDescription)")
            throw MultiSourceError.unplayable(
                timedOut ? "\(step)超时(15 秒没响应),检查网络/代理"
                         : "\(step)网络失败:\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        AppLog.log("Deezer", "\(step) -> HTTP \(status)(\(data.count)B)")
        guard status == 200 else {
            throw MultiSourceError.unplayable("\(step)失败:HTTP \(status)")
        }
        guard let dict = ExtraJSON.dict(data) else {
            AppLog.error("Deezer", "\(step)返回不是 JSON")
            throw MultiSourceError.unplayable("\(step)失败:返回不是 JSON")
        }
        // gw-light 业务错误在 error 字段(空数组/空字典算没错)
        if let gwError = dict["error"] {
            let hasError = (gwError as? [String: Any])?.isEmpty == false
                || (gwError as? [Any])?.isEmpty == false
                || (gwError as? String).map { !$0.isEmpty } == true
            if hasError {
                let detail = gwErrorText(gwError)
                AppLog.error("Deezer", "\(step)gw error: \(detail)")
                throw MultiSourceError.unplayable(
                    "\(step)失败:\(detail)")
            }
        }
        return dict
    }

    /// Deezer 歌词:gw-light song.getLyrics(要 ARL 会话),
    /// LYRICS_SYNC_JSON 是带时间戳的行,拼成 LRC;
    /// 没有同步就退 LYRICS_TEXT 纯文本。失败静默 nil。
    static func lyrics(trackId: String) async -> String? {
        guard let arl = await arl() else { return nil }
        let dict: [String: Any]
        do {
            dict = try await gwAuthed(
                method: "song.getLyrics", arl: arl,
                body: ["sng_id": trackId],
                step: "Deezer 取歌词(song.getLyrics)")
        } catch {
            AppLog.log("歌词", "Deezer 没拿到:\(error.localizedDescription)")
            return nil
        }
        guard let results = dict["results"] as? [String: Any] else {
            return nil
        }
        if let sync = results["LYRICS_SYNC_JSON"] as? [[String: Any]],
           !sync.isEmpty {
            let lines: [String] = sync.compactMap { item in
                guard let text = ExtraJSON.string(item["line"]),
                      !text.trimmingCharacters(
                          in: .whitespaces).isEmpty else { return nil }
                if let stamp = ExtraJSON.string(item["lrc_timestamp"]),
                   !stamp.isEmpty {
                    return stamp.hasPrefix("[") ? "\(stamp)\(text)"
                        : "[\(stamp)]\(text)"
                }
                if let ms = ExtraJSON.int(item["milliseconds"]) {
                    let total = ms / 1000
                    return String(format: "[%02d:%02d.%02d]%@",
                                  total / 60, total % 60,
                                  (ms % 1000) / 10, text)
                }
                return nil
            }
            if lines.count >= 3 {
                return lines.joined(separator: "\n")
            }
        }
        return ExtraJSON.string(results["LYRICS_TEXT"])
    }

    /// 测试 ARL:返回用户 id,无效返回 nil
    static func validate(arl: String) async -> String? {
        AppLog.log("Deezer", "测试 ARL")
        await DeezerSession.shared.reset()
        let uid = try? await DeezerSession.shared.info(arl: arl).userId
        AppLog.log("Deezer", "测试 ARL 结果:\(uid == nil ? "失败" : "成功")")
        return uid
    }

    /// 搜索走公开接口(免登录);分区只在填了 ARL 后出现
    static func search(query: String) async -> [SourceTrack]? {
        guard await arl() != nil else {
            AppLog.warn("Deezer", "搜索跳过:没填 ARL")
            return nil
        }
        AppLog.log("Deezer", "搜索「\(query)」")
        var comps = URLComponents(string: "https://api.deezer.com/search")!
        comps.queryItems = [URLQueryItem(name: "q", value: query),
                            URLQueryItem(name: "limit", value: "20")]
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            AppLog.error("Deezer", "搜索网络失败")
            return nil
        }
        let searchStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard searchStatus == 200,
              let dict = ExtraJSON.dict(data),
              let items = dict["data"] as? [[String: Any]] else {
            AppLog.warn("Deezer", "搜索 HTTP \(searchStatus) 或返回形状不对")
            return nil
        }
        AppLog.log("Deezer", "搜索返回 \(items.count) 首")
        return items.compactMap { item in
            guard let id = ExtraJSON.string(item["id"]),
                  let title = ExtraJSON.string(item["title"]) else { return nil }
            let artist = (item["artist"] as? [String: Any])
                .flatMap { ExtraJSON.string($0["name"]) } ?? ""
            let album = item["album"] as? [String: Any]
            let albumTitle = album.flatMap { ExtraJSON.string($0["title"]) } ?? ""
            let cover = album.flatMap {
                ExtraJSON.string($0["cover_medium"]) ?? ExtraJSON.string($0["cover"])
            }
            return SourceTrack(
                source: .deezer, sourceId: id, title: title, artist: artist,
                album: albumTitle,
                coverURL: cover.flatMap { URL(string: $0) },
                duration: TimeInterval(ExtraJSON.int(item["duration"]) ?? 0),
                qualityLabel: "FLAC",
                formatInfo: AudioFormatInfo(
                    format: "FLAC", sampleRateHz: 44_100, bitDepth: 16))
        }
    }

    // MARK: 发现页官方榜单/歌单(公开接口,没填 ARL 也显示;
    // 点歌播放才需要 ARL)

    struct Playlist: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let coverURL: URL?
    }

    private static func parseTrack(_ item: [String: Any]) -> SourceTrack? {
        guard let id = ExtraJSON.string(item["id"]),
              let title = ExtraJSON.string(item["title"]) else { return nil }
        let artist = (item["artist"] as? [String: Any])
            .flatMap { ExtraJSON.string($0["name"]) } ?? ""
        let album = item["album"] as? [String: Any]
        let cover = album.flatMap {
            ExtraJSON.string($0["cover_medium"])
                ?? ExtraJSON.string($0["cover"])
        }
        return SourceTrack(
            source: .deezer, sourceId: id, title: title, artist: artist,
            album: album.flatMap { ExtraJSON.string($0["title"]) } ?? "",
            coverURL: cover.flatMap { URL(string: $0) },
            duration: TimeInterval(ExtraJSON.int(item["duration"]) ?? 0),
            qualityLabel: "FLAC",
            formatInfo: AudioFormatInfo(
                format: "FLAC", sampleRateHz: 44_100, bitDepth: 16),
            artistId: (item["artist"] as? [String: Any])
                .flatMap { ExtraJSON.string($0["id"]) },
            albumId: album.flatMap { ExtraJSON.string($0["id"]) })
    }

    private static func publicGET(_ path: String,
                                  query: [String: String] = [:])
        async -> [String: Any]? {
        var comps = URLComponents(string: "https://api.deezer.com" + path)!
        if !query.isEmpty {
            comps.queryItems = query.map {
                URLQueryItem(name: $0.key, value: $0.value)
            }
        }
        guard let url = comps.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) =
                try? await URLSession.shared.data(for: request) else {
            AppLog.error("Deezer", "公开接口 \(path) 网络失败")
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        AppLog.log("Deezer", "GET \(path) -> HTTP \(status)(\(data.count)B)")
        guard status == 200, let dict = ExtraJSON.dict(data) else {
            return nil
        }
        if let error = dict["error"] as? [String: Any], !error.isEmpty {
            AppLog.warn("Deezer", "公开接口 \(path) 返回 error")
            return nil
        }
        return dict
    }

    /// Deezer 官方热门单曲榜 chart/0/tracks
    static func chartTracks() async -> [SourceTrack] {
        guard let dict = await publicGET("/chart/0/tracks",
                                         query: ["limit": "20"]),
              let items = dict["data"] as? [[String: Any]] else {
            return []
        }
        let tracks = items.compactMap { parseTrack($0) }
        AppLog.log("Deezer", "官方榜单返回 \(tracks.count) 首")
        return tracks
    }

    /// Deezer 官方热门歌单 chart/0/playlists
    static func chartPlaylists() async -> [Playlist] {
        guard let dict = await publicGET("/chart/0/playlists",
                                         query: ["limit": "20"]),
              let items = dict["data"] as? [[String: Any]] else {
            return []
        }
        let playlists = items.compactMap { item -> Playlist? in
            guard let id = ExtraJSON.string(item["id"]),
                  let title = ExtraJSON.string(item["title"]) else {
                return nil
            }
            let count = ExtraJSON.int(item["nb_tracks"]) ?? 0
            let cover = ExtraJSON.string(item["picture_medium"])
                ?? ExtraJSON.string(item["picture"])
            return Playlist(
                id: id, title: title,
                subtitle: count > 0 ? "\(count) 首" : "Deezer 官方歌单",
                coverURL: cover.flatMap { URL(string: $0) })
        }
        AppLog.log("Deezer", "官方歌单返回 \(playlists.count) 张")
        return playlists
    }

    /// 中文歌单:官方榜单多英文,按华语关键词搜
    /// 公开 /search/playlist,筛掉无关英文单,中文标题
    /// 排前面。没填 ARL 也显示,点歌播放才需要 ARL。
    static func chinesePlaylists() async -> [Playlist] {
        let batches = await withTaskGroup(
            of: (Int, [Playlist]).self
        ) { group in
            for (index, keyword) in
                ChinesePlaylist.keywords.enumerated() {
                group.addTask {
                    guard let dict = await publicGET(
                        "/search/playlist",
                        query: ["q": keyword, "limit": "20"]),
                        let items = dict["data"]
                            as? [[String: Any]] else {
                        return (index, [])
                    }
                    let playlists = items.compactMap {
                        item -> Playlist? in
                        guard let id = ExtraJSON.string(item["id"]),
                              let title = ExtraJSON.string(
                                item["title"]),
                              ChinesePlaylist.matches(
                                title,
                                ExtraJSON.string(
                                    item["description"])) else {
                            return nil
                        }
                        let count = ExtraJSON.int(
                            item["nb_tracks"]) ?? 0
                        let cover = ExtraJSON.string(
                            item["picture_medium"])
                            ?? ExtraJSON.string(item["picture"])
                        return Playlist(
                            id: id, title: title,
                            subtitle: count > 0 ? "\(count) 首"
                                : "Deezer 中文歌单",
                            coverURL: cover.flatMap {
                                URL(string: $0) })
                    }
                    return (index, playlists)
                }
            }
            var collected: [(Int, [Playlist])] = []
            for await pair in group { collected.append(pair) }
            return collected.sorted { $0.0 < $1.0 }
        }
        var seen: Set<String> = []
        let merged = batches.flatMap { $0.1 }.filter {
            seen.insert($0.id).inserted
        }
        let sorted = merged.enumerated().sorted {
            let a = ChinesePlaylist.score($0.element.title)
            let b = ChinesePlaylist.score($1.element.title)
            return a == b ? $0.offset < $1.offset : a < b
        }.map { $0.element }
        AppLog.log("Deezer", "中文歌单搜到 \(sorted.count) 张")
        return Array(sorted.prefix(20))
    }


    // MARK: 歌手页 / 专辑栏 / 歌手栏(公开接口)

    struct Artist: Identifiable {
        let id: String
        let name: String
        let coverURL: URL?
        let subtitle: String
    }

    struct Album: Identifiable {
        let id: String
        let title: String
        let artist: String
        let coverURL: URL?
        let subtitle: String
    }

    private static func parseArtist(_ item: [String: Any]) -> Artist? {
        guard let id = ExtraJSON.string(item["id"]),
              let name = ExtraJSON.string(item["name"]) else { return nil }
        let cover = ExtraJSON.string(item["picture_medium"])
            ?? ExtraJSON.string(item["picture"])
        let fans = ExtraJSON.int(item["nb_fan"]) ?? 0
        return Artist(
            id: id, name: name,
            coverURL: cover.flatMap { URL(string: $0) },
            subtitle: fans > 0 ? "\(fans) 粉丝" : "Deezer 歌手")
    }

    private static func parseAlbum(_ item: [String: Any]) -> Album? {
        guard let id = ExtraJSON.string(item["id"]),
              let title = ExtraJSON.string(item["title"]) else { return nil }
        let artist = (item["artist"] as? [String: Any])
            .flatMap { ExtraJSON.string($0["name"]) } ?? ""
        let cover = ExtraJSON.string(item["cover_medium"])
            ?? ExtraJSON.string(item["cover"])
        let count = ExtraJSON.int(item["nb_tracks"]) ?? 0
        let year = ExtraJSON.string(item["release_date"])
            .map { String($0.prefix(4)) } ?? ""
        var parts: [String] = []
        if !artist.isEmpty { parts.append(artist) }
        if !year.isEmpty { parts.append(year) }
        if count > 0 { parts.append("\(count) 首") }
        return Album(
            id: id, title: title, artist: artist,
            coverURL: cover.flatMap { URL(string: $0) },
            subtitle: parts.isEmpty ? "Deezer 专辑"
                : parts.joined(separator: " · "))
    }

    private static func publicItems(_ path: String,
                                    query: [String: String] = [:])
        async -> [[String: Any]] {
        guard let dict = await publicGET(path, query: query),
              let items = dict["data"] as? [[String: Any]] else {
            return []
        }
        return items
    }

    static func searchArtists(query: String) async -> [Artist] {
        let items = await publicItems(
            "/search/artist", query: ["q": query, "limit": "20"])
        let artists = items.compactMap { parseArtist($0) }
        AppLog.log("Deezer", "搜歌手「\(query)」返回 \(artists.count) 位")
        return artists
    }

    private static func resolveArtistId(name: String,
                                        knownId: String?) async -> String? {
        if let knownId, !knownId.isEmpty { return knownId }
        let artists = await searchArtists(query: name)
        let best = artists.max {
            ArtistMatch.score($0.name, name)
                < ArtistMatch.score($1.name, name)
        }
        guard let best, ArtistMatch.score(best.name, name) >= 2 else {
            return nil
        }
        return best.id
    }

    /// 歌手热门歌曲 artist/{id}/top
    static func artistTopTracks(name: String,
                                artistId: String?) async -> [SourceTrack] {
        if let id = await resolveArtistId(name: name, knownId: artistId) {
            let items = await publicItems(
                "/artist/\(id)/top", query: ["limit": "20"])
            let tracks = items.compactMap { parseTrack($0) }
            if !tracks.isEmpty {
                AppLog.log("Deezer", "歌手「\(name)」热门歌曲 \(tracks.count) 首")
                return tracks
            }
        }
        let searched = await search(query: name) ?? []
        return Array(searched.filter {
            ArtistMatch.score($0.artist, name) >= 2
        }.prefix(20))
    }

    /// 歌手专辑 artist/{id}/albums
    static func artistAlbums(name: String,
                             artistId: String?) async -> [Album] {
        if let id = await resolveArtistId(name: name, knownId: artistId) {
            let items = await publicItems(
                "/artist/\(id)/albums", query: ["limit": "50"])
            let albums = items.compactMap { parseAlbum($0) }
            if !albums.isEmpty {
                AppLog.log("Deezer", "歌手「\(name)」专辑 \(albums.count) 张")
                return albums
            }
        }
        let items = await publicItems(
            "/search/album", query: ["q": name, "limit": "20"])
        return Array(items.compactMap { parseAlbum($0) }.filter {
            ArtistMatch.score($0.artist, name) >= 2
        }.prefix(20))
    }

    /// 专辑曲目 album/{id}/tracks
    static func albumTracks(id: String) async -> [SourceTrack] {
        let items = await publicItems(
            "/album/\(id)/tracks", query: ["limit": "100"])
        let tracks = items.compactMap { parseTrack($0) }
        AppLog.log("Deezer", "专辑曲目返回 \(tracks.count) 首")
        return tracks
    }

    /// 相关歌单:按歌手名搜歌单,标题/描述带歌手名的排前面
    static func artistRelatedPlaylists(name: String) async -> [Playlist] {
        let items = await publicItems(
            "/search/playlist", query: ["q": name, "limit": "20"])
        let scored = items.compactMap { item -> (Playlist, Int)? in
            guard let id = ExtraJSON.string(item["id"]),
                  let title = ExtraJSON.string(item["title"]) else {
                return nil
            }
            let count = ExtraJSON.int(item["nb_tracks"]) ?? 0
            let cover = ExtraJSON.string(item["picture_medium"])
                ?? ExtraJSON.string(item["picture"])
            let playlist = Playlist(
                id: id, title: title,
                subtitle: count > 0 ? "\(count) 首" : "Deezer 歌单",
                coverURL: cover.flatMap { URL(string: $0) })
            let score = max(
                ArtistMatch.score(title, name),
                ArtistMatch.score(
                    ExtraJSON.string(item["description"]) ?? "", name))
            return (playlist, score)
        }
        let related = scored.filter { $0.1 >= 1 }
        let pool = related.isEmpty ? scored : related
        let sorted = pool.enumerated().sorted {
            $0.element.1 == $1.element.1
                ? $0.offset < $1.offset
                : $0.element.1 > $1.element.1
        }.map { $0.element.0 }
        AppLog.log("Deezer", "歌手「\(name)」相关歌单 \(sorted.count) 张")
        return Array(sorted.prefix(20))
    }

    /// 热门专辑 chart/0/albums
    static func chartAlbums() async -> [Album] {
        let items = await publicItems(
            "/chart/0/albums", query: ["limit": "20"])
        let albums = items.compactMap { parseAlbum($0) }
        AppLog.log("Deezer", "热门专辑 \(albums.count) 张")
        return albums
    }

    /// 热门歌手 chart/0/artists
    static func hotArtists() async -> [ArtistCardItem] {
        let items = await publicItems(
            "/chart/0/artists", query: ["limit": "20"])
        let artists = items.compactMap { parseArtist($0) }
        AppLog.log("Deezer", "热门歌手 \(artists.count) 位")
        return artists.map {
            ArtistCardItem(
                id: "deezer-artist:\($0.id)", name: $0.name,
                subtitle: "Deezer 热门", coverURL: $0.coverURL,
                source: .deezer, deezerArtistId: $0.id)
        }
    }

    /// 官方歌单曲目 playlist/{id}/tracks
    static func playlistTracks(id: String) async -> [SourceTrack] {
        guard let dict = await publicGET("/playlist/\(id)/tracks",
                                         query: ["limit": "100"]),
              let items = dict["data"] as? [[String: Any]] else {
            return []
        }
        let tracks = items.compactMap { parseTrack($0) }
        AppLog.log("Deezer", "歌单曲目返回 \(tracks.count) 首")
        return tracks
    }

    struct DownloadInfo {
        let url: URL
        let format: String // FLAC / MP3_320 / MP3_128
        var fileSizeBytes: Int64? = nil
        var formatInfo: AudioFormatInfo {
            switch format {
            case "FLAC":
                return AudioFormatInfo(
                    format: "FLAC", sampleRateHz: 44_100, bitDepth: 16,
                    fileSizeBytes: fileSizeBytes)
            case "MP3_320":
                return AudioFormatInfo(
                    format: "MP3", sampleRateHz: 44_100, bitrateKbps: 320,
                    fileSizeBytes: fileSizeBytes)
            default:
                return AudioFormatInfo(
                    format: "MP3", sampleRateHz: 44_100, bitrateKbps: 128,
                    fileSizeBytes: fileSizeBytes)
            }
        }
        var ext: String { format == "FLAC" ? "flac" : "mp3" }
        var qualityLabel: String {
            format == "FLAC" ? "Deezer · FLAC"
                : (format == "MP3_320" ? "Deezer · MP3 320k" : "Deezer · MP3 128k")
        }
    }

    /// 拿加密文件下载地址:getUserData -> song.getData(TRACK_TOKEN)
    /// -> media get_url。每步 15 秒超时、抛带步骤名的错;
    /// get_url 先一次要 FLAC/MP3_320/MP3_128,被拒(没无损权限
    /// 时整单报错)就逐档降:MP3_320 -> MP3_128 单独再要。
    static func downloadInfo(for track: Track) async throws -> DownloadInfo {
        guard let arl = await arl(), let id = track.sourceId else {
            AppLog.warn("Deezer", "取下载地址跳过:没填 ARL 或曲目缺 id")
            throw MultiSourceError.unplayable("Deezer 还没填 ARL,去设置里填")
        }
        AppLog.log("Deezer", "取下载地址「\(track.title)」id=\(id)")
        let session = try await DeezerSession.shared.info(arl: arl)
        // body 键名大写 SNG_ID、值字符串(deemix/streamrip 同款;
        // 小写 sng_id 数字会被网关拒)
        let songDict = try await gwAuthed(
            method: "song.getData", arl: arl,
            body: ["SNG_ID": id],
            step: "Deezer 取歌曲凭证(song.getData)")
        guard let results = songDict["results"] as? [String: Any] else {
            AppLog.error("Deezer", "song.getData 返回里没有 results")
            throw MultiSourceError.unplayable(
                "Deezer 取歌曲凭证失败:返回里没有 results")
        }
        // TRACK_TOKEN 正常在 results 顶层;地区锁曲目在
        // FALLBACK(同歌另一发行版)里,个别在 DATA 里
        let fallback = results["FALLBACK"] as? [String: Any]
        if fallback != nil {
            AppLog.log("Deezer", "song.getData 带 FALLBACK(地区锁),用替代版")
        }
        let trackToken = ExtraJSON.string(results["TRACK_TOKEN"])
            ?? fallback.flatMap { ExtraJSON.string($0["TRACK_TOKEN"]) }
            ?? (results["DATA"] as? [String: Any])
                .flatMap { ExtraJSON.string($0["TRACK_TOKEN"]) }
        guard let trackToken else {
            AppLog.error("Deezer", "song.getData 没有 TRACK_TOKEN(地区限制或已下架)")
            throw MultiSourceError.unplayable(
                "Deezer 取歌曲凭证失败:没有 TRACK_TOKEN(地区限制或已下架)")
        }
        AppLog.log("Deezer", "拿到 TRACK_TOKEN,开始 get_url 逐档要")
        var lastError = "Deezer 拿下载地址失败"
        for formats in [["FLAC", "MP3_320", "MP3_128"],
                        ["MP3_320", "MP3_128"], ["MP3_128"]] {
            do {
                var info = try await mediaURL(licenseToken: session.licenseToken,
                                              trackToken: trackToken,
                                              formats: formats)
                // song.getData 带各档文件大小
                let sizeKey = info.format == "FLAC" ? "FILESIZE_FLAC"
                    : (info.format == "MP3_320" ? "FILESIZE_MP3_320"
                       : "FILESIZE_MP3_128")
                if let size = ExtraJSON.int(results[sizeKey])
                    ?? fallback.flatMap({ ExtraJSON.int($0[sizeKey]) }),
                   size > 0 {
                    info.fileSizeBytes = Int64(size)
                }
                AppLog.log("Deezer", "下载地址成功 format=\(info.format) 大小=\(info.fileSizeBytes.map { String($0) } ?? "?")B \(AppLog.url(info.url))")
                return info
            } catch let error as MultiSourceError {
                if case .unplayable(let message) = error {
                    lastError = message
                    AppLog.warn("Deezer", "要 \(formats.joined(separator: "/")) 失败:\(message)")
                }
            }
        }
        AppLog.error("Deezer", "get_url 三档全失败:\(lastError)")
        throw MultiSourceError.unplayable(lastError)
    }

    /// media.deezer.com get_url 一次请求,失败抛带步骤名的错
    private static func mediaURL(licenseToken: String, trackToken: String,
                                 formats: [String]) async throws
        -> DownloadInfo {
        let payload: [String: Any] = [
            "license_token": licenseToken,
            "media": [["type": "FULL",
                       "formats": formats.map {
                           ["cipher": "BF_CBC_STRIPE", "format": $0]
                       }]],
            "track_tokens": [trackToken],
        ]
        var request = URLRequest(
            url: URL(string: "https://media.deezer.com/v1/get_url")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://www.deezer.com/", forHTTPHeaderField: "Origin")
        request.setValue("https://www.deezer.com/", forHTTPHeaderField: "Referer")
        request.setValue(MultiSourceService.browserUA,
                         forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        let step = "Deezer 拿下载地址(get_url \(formats.first ?? ""))"
        AppLog.log("Deezer", "\(step) 请求 formats=\(formats.joined(separator: "/"))")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            let timedOut = (error as? URLError)?.code == .timedOut
            AppLog.error("Deezer", "\(step)\(timedOut ? "超时" : "网络失败"):\(error.localizedDescription)")
            throw MultiSourceError.unplayable(
                timedOut ? "\(step)超时(15 秒没响应),检查网络/代理"
                         : "\(step)网络失败:\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        AppLog.log("Deezer", "\(step) -> HTTP \(status)(\(data.count)B)")
        guard status == 200 else {
            throw MultiSourceError.unplayable("\(step)失败:HTTP \(status)")
        }
        guard let dict = ExtraJSON.dict(data),
              let first = (dict["data"] as? [[String: Any]])?.first else {
            AppLog.error("Deezer", "\(step)返回里没有 data")
            throw MultiSourceError.unplayable(
                "\(step)失败:返回里没有 data")
        }
        if let errors = first["errors"] as? [[String: Any]], !errors.isEmpty {
            let code = errors.first
                .flatMap { ExtraJSON.int($0["code"]) } ?? 0
            AppLog.warn("Deezer", "\(step)被拒,错误码 \(code)")
            // 2002 = 地区/版权限制;其余多半是没对应音质权限,上层降档
            throw MultiSourceError.unplayable(
                code == 2002
                    ? "Deezer 这首地区限制播不了(错误 2002)"
                    : "\(step)被拒(错误 \(code),账号可能没这个音质权限)")
        }
        guard let media = (first["media"] as? [[String: Any]])?.first,
              let sources = media["sources"] as? [[String: Any]],
              let urlString = sources.first
                  .flatMap({ ExtraJSON.string($0["url"]) }),
              urlString.hasPrefix("http"),
              let url = URL(string: urlString) else {
            AppLog.error("Deezer", "\(step)返回里没有下载链接")
            throw MultiSourceError.unplayable(
                "\(step)失败:返回里没有下载链接")
        }
        let format = ExtraJSON.string(media["format"])
            ?? formats.first ?? "MP3_128"
        return DownloadInfo(url: url, format: format)
    }

}

// MARK: - Blowfish(纯 Swift,Deezer 条纹解密用)
//
// 常量表是圆周率十六进制位,已用标准测试向量校验
// (零密钥/零明文 -> 4EF997456198DD78)。
// Deezer 加密方式:文件按 2048 字节分块,下标 %3==0 的整块
// 用 Blowfish-CBC(IV 固定 00..07,每块重新初始化)加密,
// 尾部不满 2048 的块不加密。密钥由歌曲 id 派生:
// md5(id) 十六进制串前 16 字符与后 16 字符、再与固定串
// "g4el58wc0zvf9na1" 逐字 XOR。

struct Blowfish {
    private var p: [UInt32]
    private var s: [UInt32] // 4 个 S 盒拼成一维,下标 box*256+i

    init(key: [UInt8]) {
        p = Self.pInit
        s = Self.sInit
        var j = 0
        for i in 0..<18 {
            var v: UInt32 = 0
            for _ in 0..<4 {
                v = (v << 8) | UInt32(key[j % key.count])
                j += 1
            }
            p[i] ^= v
        }
        var l: UInt32 = 0
        var r: UInt32 = 0
        for i in stride(from: 0, to: 18, by: 2) {
            (l, r) = encrypt(l, r)
            p[i] = l
            p[i + 1] = r
        }
        for i in stride(from: 0, to: 1024, by: 2) {
            (l, r) = encrypt(l, r)
            s[i] = l
            s[i + 1] = r
        }
    }

    private func f(_ x: UInt32) -> UInt32 {
        let a = s[Int(x >> 24)]
        let b = s[256 + Int((x >> 16) & 0xFF)]
        let c = s[512 + Int((x >> 8) & 0xFF)]
        let d = s[768 + Int(x & 0xFF)]
        return ((a &+ b) ^ c) &+ d
    }

    private func encrypt(_ l0: UInt32, _ r0: UInt32) -> (UInt32, UInt32) {
        var l = l0
        var r = r0
        for i in 0..<16 {
            l ^= p[i]
            r ^= f(l)
            swap(&l, &r)
        }
        swap(&l, &r)
        r ^= p[16]
        l ^= p[17]
        return (l, r)
    }

    private func decrypt(_ l0: UInt32, _ r0: UInt32) -> (UInt32, UInt32) {
        var l = l0
        var r = r0
        for i in stride(from: 17, through: 2, by: -1) {
            l ^= p[i]
            r ^= f(l)
            swap(&l, &r)
        }
        swap(&l, &r)
        r ^= p[1]
        l ^= p[0]
        return (l, r)
    }

    /// CBC 解密一整块(长度须为 8 的倍数),IV 固定 00 01 … 07
    func decryptCBC(_ data: Data) -> Data {
        // 先攒字节数组再转 Data:逐 8 字节 append Data 几十 MB 会很慢
        var outBytes: [UInt8] = []
        outBytes.reserveCapacity(data.count)
        var prevL: UInt32 = 0x00010203
        var prevR: UInt32 = 0x04050607
        let bytes = [UInt8](data)
        var offset = 0
        while offset + 8 <= bytes.count {
            let cl = UInt32(bytes[offset]) << 24
                | UInt32(bytes[offset + 1]) << 16
                | UInt32(bytes[offset + 2]) << 8
                | UInt32(bytes[offset + 3])
            let cr = UInt32(bytes[offset + 4]) << 24
                | UInt32(bytes[offset + 5]) << 16
                | UInt32(bytes[offset + 6]) << 8
                | UInt32(bytes[offset + 7])
            let (dl, dr) = decrypt(cl, cr)
            let pl = dl ^ prevL
            let pr = dr ^ prevR
            outBytes.append(contentsOf: [
                UInt8((pl >> 24) & 0xFF), UInt8((pl >> 16) & 0xFF),
                UInt8((pl >> 8) & 0xFF), UInt8(pl & 0xFF),
                UInt8((pr >> 24) & 0xFF), UInt8((pr >> 16) & 0xFF),
                UInt8((pr >> 8) & 0xFF), UInt8(pr & 0xFF),
            ])
            prevL = cl
            prevR = cr
            offset += 8
        }
        if offset < bytes.count {
            outBytes.append(contentsOf: bytes[offset...])
        }
        return Data(outBytes)
    }

    /// Deezer 密钥派生:md5(歌曲 id) 十六进制串折叠 XOR 固定串
    static func deezerKey(trackId: String) -> [UInt8] {
        let hex = Array(QobuzAPI.md5Hex(trackId).utf8)
        let secret = Array("g4el58wc0zvf9na1".utf8)
        guard hex.count == 32 else { return secret }
        return (0..<16).map { hex[$0] ^ hex[$0 + 16] ^ secret[$0] }
    }

    /// 条纹解密整个文件(原地替换):每 3 块的第一块解密
    static func decryptDeezerFile(at url: URL, trackId: String) throws {
        let data = try Data(contentsOf: url)
        let cipher = Blowfish(key: deezerKey(trackId: trackId))
        var out = Data(capacity: data.count)
        let chunkSize = 2048
        var index = 0
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            let chunk = data.subdata(in: offset..<end)
            if index % 3 == 0, chunk.count == chunkSize {
                out.append(cipher.decryptCBC(chunk))
            } else {
                out.append(chunk)
            }
            offset = end
            index += 1
        }
        try out.write(to: url, options: .atomic)
    }
    static let pInit: [UInt32] = [
        0x243F6A88, 0x85A308D3, 0x13198A2E, 0x03707344, 0xA4093822, 0x299F31D0,
        0x082EFA98, 0xEC4E6C89, 0x452821E6, 0x38D01377, 0xBE5466CF, 0x34E90C6C,
        0xC0AC29B7, 0xC97C50DD, 0x3F84D5B5, 0xB5470917, 0x9216D5D9, 0x8979FB1B,
    ]
    static let sInit: [UInt32] = [
        0xD1310BA6, 0x98DFB5AC, 0x2FFD72DB, 0xD01ADFB7, 0xB8E1AFED, 0x6A267E96, 0xBA7C9045, 0xF12C7F99,
        0x24A19947, 0xB3916CF7, 0x0801F2E2, 0x858EFC16, 0x636920D8, 0x71574E69, 0xA458FEA3, 0xF4933D7E,
        0x0D95748F, 0x728EB658, 0x718BCD58, 0x82154AEE, 0x7B54A41D, 0xC25A59B5, 0x9C30D539, 0x2AF26013,
        0xC5D1B023, 0x286085F0, 0xCA417918, 0xB8DB38EF, 0x8E79DCB0, 0x603A180E, 0x6C9E0E8B, 0xB01E8A3E,
        0xD71577C1, 0xBD314B27, 0x78AF2FDA, 0x55605C60, 0xE65525F3, 0xAA55AB94, 0x57489862, 0x63E81440,
        0x55CA396A, 0x2AAB10B6, 0xB4CC5C34, 0x1141E8CE, 0xA15486AF, 0x7C72E993, 0xB3EE1411, 0x636FBC2A,
        0x2BA9C55D, 0x741831F6, 0xCE5C3E16, 0x9B87931E, 0xAFD6BA33, 0x6C24CF5C, 0x7A325381, 0x28958677,
        0x3B8F4898, 0x6B4BB9AF, 0xC4BFE81B, 0x66282193, 0x61D809CC, 0xFB21A991, 0x487CAC60, 0x5DEC8032,
        0xEF845D5D, 0xE98575B1, 0xDC262302, 0xEB651B88, 0x23893E81, 0xD396ACC5, 0x0F6D6FF3, 0x83F44239,
        0x2E0B4482, 0xA4842004, 0x69C8F04A, 0x9E1F9B5E, 0x21C66842, 0xF6E96C9A, 0x670C9C61, 0xABD388F0,
        0x6A51A0D2, 0xD8542F68, 0x960FA728, 0xAB5133A3, 0x6EEF0B6C, 0x137A3BE4, 0xBA3BF050, 0x7EFB2A98,
        0xA1F1651D, 0x39AF0176, 0x66CA593E, 0x82430E88, 0x8CEE8619, 0x456F9FB4, 0x7D84A5C3, 0x3B8B5EBE,
        0xE06F75D8, 0x85C12073, 0x401A449F, 0x56C16AA6, 0x4ED3AA62, 0x363F7706, 0x1BFEDF72, 0x429B023D,
        0x37D0D724, 0xD00A1248, 0xDB0FEAD3, 0x49F1C09B, 0x075372C9, 0x80991B7B, 0x25D479D8, 0xF6E8DEF7,
        0xE3FE501A, 0xB6794C3B, 0x976CE0BD, 0x04C006BA, 0xC1A94FB6, 0x409F60C4, 0x5E5C9EC2, 0x196A2463,
        0x68FB6FAF, 0x3E6C53B5, 0x1339B2EB, 0x3B52EC6F, 0x6DFC511F, 0x9B30952C, 0xCC814544, 0xAF5EBD09,
        0xBEE3D004, 0xDE334AFD, 0x660F2807, 0x192E4BB3, 0xC0CBA857, 0x45C8740F, 0xD20B5F39, 0xB9D3FBDB,
        0x5579C0BD, 0x1A60320A, 0xD6A100C6, 0x402C7279, 0x679F25FE, 0xFB1FA3CC, 0x8EA5E9F8, 0xDB3222F8,
        0x3C7516DF, 0xFD616B15, 0x2F501EC8, 0xAD0552AB, 0x323DB5FA, 0xFD238760, 0x53317B48, 0x3E00DF82,
        0x9E5C57BB, 0xCA6F8CA0, 0x1A87562E, 0xDF1769DB, 0xD542A8F6, 0x287EFFC3, 0xAC6732C6, 0x8C4F5573,
        0x695B27B0, 0xBBCA58C8, 0xE1FFA35D, 0xB8F011A0, 0x10FA3D98, 0xFD2183B8, 0x4AFCB56C, 0x2DD1D35B,
        0x9A53E479, 0xB6F84565, 0xD28E49BC, 0x4BFB9790, 0xE1DDF2DA, 0xA4CB7E33, 0x62FB1341, 0xCEE4C6E8,
        0xEF20CADA, 0x36774C01, 0xD07E9EFE, 0x2BF11FB4, 0x95DBDA4D, 0xAE909198, 0xEAAD8E71, 0x6B93D5A0,
        0xD08ED1D0, 0xAFC725E0, 0x8E3C5B2F, 0x8E7594B7, 0x8FF6E2FB, 0xF2122B64, 0x8888B812, 0x900DF01C,
        0x4FAD5EA0, 0x688FC31C, 0xD1CFF191, 0xB3A8C1AD, 0x2F2F2218, 0xBE0E1777, 0xEA752DFE, 0x8B021FA1,
        0xE5A0CC0F, 0xB56F74E8, 0x18ACF3D6, 0xCE89E299, 0xB4A84FE0, 0xFD13E0B7, 0x7CC43B81, 0xD2ADA8D9,
        0x165FA266, 0x80957705, 0x93CC7314, 0x211A1477, 0xE6AD2065, 0x77B5FA86, 0xC75442F5, 0xFB9D35CF,
        0xEBCDAF0C, 0x7B3E89A0, 0xD6411BD3, 0xAE1E7E49, 0x00250E2D, 0x2071B35E, 0x226800BB, 0x57B8E0AF,
        0x2464369B, 0xF009B91E, 0x5563911D, 0x59DFA6AA, 0x78C14389, 0xD95A537F, 0x207D5BA2, 0x02E5B9C5,
        0x83260376, 0x6295CFA9, 0x11C81968, 0x4E734A41, 0xB3472DCA, 0x7B14A94A, 0x1B510052, 0x9A532915,
        0xD60F573F, 0xBC9BC6E4, 0x2B60A476, 0x81E67400, 0x08BA6FB5, 0x571BE91F, 0xF296EC6B, 0x2A0DD915,
        0xB6636521, 0xE7B9F9B6, 0xFF34052E, 0xC5855664, 0x53B02D5D, 0xA99F8FA1, 0x08BA4799, 0x6E85076A,
        0x4B7A70E9, 0xB5B32944, 0xDB75092E, 0xC4192623, 0xAD6EA6B0, 0x49A7DF7D, 0x9CEE60B8, 0x8FEDB266,
        0xECAA8C71, 0x699A17FF, 0x5664526C, 0xC2B19EE1, 0x193602A5, 0x75094C29, 0xA0591340, 0xE4183A3E,
        0x3F54989A, 0x5B429D65, 0x6B8FE4D6, 0x99F73FD6, 0xA1D29C07, 0xEFE830F5, 0x4D2D38E6, 0xF0255DC1,
        0x4CDD2086, 0x8470EB26, 0x6382E9C6, 0x021ECC5E, 0x09686B3F, 0x3EBAEFC9, 0x3C971814, 0x6B6A70A1,
        0x687F3584, 0x52A0E286, 0xB79C5305, 0xAA500737, 0x3E07841C, 0x7FDEAE5C, 0x8E7D44EC, 0x5716F2B8,
        0xB03ADA37, 0xF0500C0D, 0xF01C1F04, 0x0200B3FF, 0xAE0CF51A, 0x3CB574B2, 0x25837A58, 0xDC0921BD,
        0xD19113F9, 0x7CA92FF6, 0x94324773, 0x22F54701, 0x3AE5E581, 0x37C2DADC, 0xC8B57634, 0x9AF3DDA7,
        0xA9446146, 0x0FD0030E, 0xECC8C73E, 0xA4751E41, 0xE238CD99, 0x3BEA0E2F, 0x3280BBA1, 0x183EB331,
        0x4E548B38, 0x4F6DB908, 0x6F420D03, 0xF60A04BF, 0x2CB81290, 0x24977C79, 0x5679B072, 0xBCAF89AF,
        0xDE9A771F, 0xD9930810, 0xB38BAE12, 0xDCCF3F2E, 0x5512721F, 0x2E6B7124, 0x501ADDE6, 0x9F84CD87,
        0x7A584718, 0x7408DA17, 0xBC9F9ABC, 0xE94B7D8C, 0xEC7AEC3A, 0xDB851DFA, 0x63094366, 0xC464C3D2,
        0xEF1C1847, 0x3215D908, 0xDD433B37, 0x24C2BA16, 0x12A14D43, 0x2A65C451, 0x50940002, 0x133AE4DD,
        0x71DFF89E, 0x10314E55, 0x81AC77D6, 0x5F11199B, 0x043556F1, 0xD7A3C76B, 0x3C11183B, 0x5924A509,
        0xF28FE6ED, 0x97F1FBFA, 0x9EBABF2C, 0x1E153C6E, 0x86E34570, 0xEAE96FB1, 0x860E5E0A, 0x5A3E2AB3,
        0x771FE71C, 0x4E3D06FA, 0x2965DCB9, 0x99E71D0F, 0x803E89D6, 0x5266C825, 0x2E4CC978, 0x9C10B36A,
        0xC6150EBA, 0x94E2EA78, 0xA5FC3C53, 0x1E0A2DF4, 0xF2F74EA7, 0x361D2B3D, 0x1939260F, 0x19C27960,
        0x5223A708, 0xF71312B6, 0xEBADFE6E, 0xEAC31F66, 0xE3BC4595, 0xA67BC883, 0xB17F37D1, 0x018CFF28,
        0xC332DDEF, 0xBE6C5AA5, 0x65582185, 0x68AB9802, 0xEECEA50F, 0xDB2F953B, 0x2AEF7DAD, 0x5B6E2F84,
        0x1521B628, 0x29076170, 0xECDD4775, 0x619F1510, 0x13CCA830, 0xEB61BD96, 0x0334FE1E, 0xAA0363CF,
        0xB5735C90, 0x4C70A239, 0xD59E9E0B, 0xCBAADE14, 0xEECC86BC, 0x60622CA7, 0x9CAB5CAB, 0xB2F3846E,
        0x648B1EAF, 0x19BDF0CA, 0xA02369B9, 0x655ABB50, 0x40685A32, 0x3C2AB4B3, 0x319EE9D5, 0xC021B8F7,
        0x9B540B19, 0x875FA099, 0x95F7997E, 0x623D7DA8, 0xF837889A, 0x97E32D77, 0x11ED935F, 0x16681281,
        0x0E358829, 0xC7E61FD6, 0x96DEDFA1, 0x7858BA99, 0x57F584A5, 0x1B227263, 0x9B83C3FF, 0x1AC24696,
        0xCDB30AEB, 0x532E3054, 0x8FD948E4, 0x6DBC3128, 0x58EBF2EF, 0x34C6FFEA, 0xFE28ED61, 0xEE7C3C73,
        0x5D4A14D9, 0xE864B7E3, 0x42105D14, 0x203E13E0, 0x45EEE2B6, 0xA3AAABEA, 0xDB6C4F15, 0xFACB4FD0,
        0xC742F442, 0xEF6ABBB5, 0x654F3B1D, 0x41CD2105, 0xD81E799E, 0x86854DC7, 0xE44B476A, 0x3D816250,
        0xCF62A1F2, 0x5B8D2646, 0xFC8883A0, 0xC1C7B6A3, 0x7F1524C3, 0x69CB7492, 0x47848A0B, 0x5692B285,
        0x095BBF00, 0xAD19489D, 0x1462B174, 0x23820E00, 0x58428D2A, 0x0C55F5EA, 0x1DADF43E, 0x233F7061,
        0x3372F092, 0x8D937E41, 0xD65FECF1, 0x6C223BDB, 0x7CDE3759, 0xCBEE7460, 0x4085F2A7, 0xCE77326E,
        0xA6078084, 0x19F8509E, 0xE8EFD855, 0x61D99735, 0xA969A7AA, 0xC50C06C2, 0x5A04ABFC, 0x800BCADC,
        0x9E447A2E, 0xC3453484, 0xFDD56705, 0x0E1E9EC9, 0xDB73DBD3, 0x105588CD, 0x675FDA79, 0xE3674340,
        0xC5C43465, 0x713E38D8, 0x3D28F89E, 0xF16DFF20, 0x153E21E7, 0x8FB03D4A, 0xE6E39F2B, 0xDB83ADF7,
        0xE93D5A68, 0x948140F7, 0xF64C261C, 0x94692934, 0x411520F7, 0x7602D4F7, 0xBCF46B2E, 0xD4A20068,
        0xD4082471, 0x3320F46A, 0x43B7D4B7, 0x500061AF, 0x1E39F62E, 0x97244546, 0x14214F74, 0xBF8B8840,
        0x4D95FC1D, 0x96B591AF, 0x70F4DDD3, 0x66A02F45, 0xBFBC09EC, 0x03BD9785, 0x7FAC6DD0, 0x31CB8504,
        0x96EB27B3, 0x55FD3941, 0xDA2547E6, 0xABCA0A9A, 0x28507825, 0x530429F4, 0x0A2C86DA, 0xE9B66DFB,
        0x68DC1462, 0xD7486900, 0x680EC0A4, 0x27A18DEE, 0x4F3FFEA2, 0xE887AD8C, 0xB58CE006, 0x7AF4D6B6,
        0xAACE1E7C, 0xD3375FEC, 0xCE78A399, 0x406B2A42, 0x20FE9E35, 0xD9F385B9, 0xEE39D7AB, 0x3B124E8B,
        0x1DC9FAF7, 0x4B6D1856, 0x26A36631, 0xEAE397B2, 0x3A6EFA74, 0xDD5B4332, 0x6841E7F7, 0xCA7820FB,
        0xFB0AF54E, 0xD8FEB397, 0x454056AC, 0xBA489527, 0x55533A3A, 0x20838D87, 0xFE6BA9B7, 0xD096954B,
        0x55A867BC, 0xA1159A58, 0xCCA92963, 0x99E1DB33, 0xA62A4A56, 0x3F3125F9, 0x5EF47E1C, 0x9029317C,
        0xFDF8E802, 0x04272F70, 0x80BB155C, 0x05282CE3, 0x95C11548, 0xE4C66D22, 0x48C1133F, 0xC70F86DC,
        0x07F9C9EE, 0x41041F0F, 0x404779A4, 0x5D886E17, 0x325F51EB, 0xD59BC0D1, 0xF2BCC18F, 0x41113564,
        0x257B7834, 0x602A9C60, 0xDFF8E8A3, 0x1F636C1B, 0x0E12B4C2, 0x02E1329E, 0xAF664FD1, 0xCAD18115,
        0x6B2395E0, 0x333E92E1, 0x3B240B62, 0xEEBEB922, 0x85B2A20E, 0xE6BA0D99, 0xDE720C8C, 0x2DA2F728,
        0xD0127845, 0x95B794FD, 0x647D0862, 0xE7CCF5F0, 0x5449A36F, 0x877D48FA, 0xC39DFD27, 0xF33E8D1E,
        0x0A476341, 0x992EFF74, 0x3A6F6EAB, 0xF4F8FD37, 0xA812DC60, 0xA1EBDDF8, 0x991BE14C, 0xDB6E6B0D,
        0xC67B5510, 0x6D672C37, 0x2765D43B, 0xDCD0E804, 0xF1290DC7, 0xCC00FFA3, 0xB5390F92, 0x690FED0B,
        0x667B9FFB, 0xCEDB7D9C, 0xA091CF0B, 0xD9155EA3, 0xBB132F88, 0x515BAD24, 0x7B9479BF, 0x763BD6EB,
        0x37392EB3, 0xCC115979, 0x8026E297, 0xF42E312D, 0x6842ADA7, 0xC66A2B3B, 0x12754CCC, 0x782EF11C,
        0x6A124237, 0xB79251E7, 0x06A1BBE6, 0x4BFB6350, 0x1A6B1018, 0x11CAEDFA, 0x3D25BDD8, 0xE2E1C3C9,
        0x44421659, 0x0A121386, 0xD90CEC6E, 0xD5ABEA2A, 0x64AF674E, 0xDA86A85F, 0xBEBFE988, 0x64E4C3FE,
        0x9DBC8057, 0xF0F7C086, 0x60787BF8, 0x6003604D, 0xD1FD8346, 0xF6381FB0, 0x7745AE04, 0xD736FCCC,
        0x83426B33, 0xF01EAB71, 0xB0804187, 0x3C005E5F, 0x77A057BE, 0xBDE8AE24, 0x55464299, 0xBF582E61,
        0x4E58F48F, 0xF2DDFDA2, 0xF474EF38, 0x8789BDC2, 0x5366F9C3, 0xC8B38E74, 0xB475F255, 0x46FCD9B9,
        0x7AEB2661, 0x8B1DDF84, 0x846A0E79, 0x915F95E2, 0x466E598E, 0x20B45770, 0x8CD55591, 0xC902DE4C,
        0xB90BACE1, 0xBB8205D0, 0x11A86248, 0x7574A99E, 0xB77F19B6, 0xE0A9DC09, 0x662D09A1, 0xC4324633,
        0xE85A1F02, 0x09F0BE8C, 0x4A99A025, 0x1D6EFE10, 0x1AB93D1D, 0x0BA5A4DF, 0xA186F20F, 0x2868F169,
        0xDCB7DA83, 0x573906FE, 0xA1E2CE9B, 0x4FCD7F52, 0x50115E01, 0xA70683FA, 0xA002B5C4, 0x0DE6D027,
        0x9AF88C27, 0x773F8641, 0xC3604C06, 0x61A806B5, 0xF0177A28, 0xC0F586E0, 0x006058AA, 0x30DC7D62,
        0x11E69ED7, 0x2338EA63, 0x53C2DD94, 0xC2C21634, 0xBBCBEE56, 0x90BCB6DE, 0xEBFC7DA1, 0xCE591D76,
        0x6F05E409, 0x4B7C0188, 0x39720A3D, 0x7C927C24, 0x86E3725F, 0x724D9DB9, 0x1AC15BB4, 0xD39EB8FC,
        0xED545578, 0x08FCA5B5, 0xD83D7CD3, 0x4DAD0FC4, 0x1E50EF5E, 0xB161E6F8, 0xA28514D9, 0x6C51133C,
        0x6FD5C7E7, 0x56E14EC4, 0x362ABFCE, 0xDDC6C837, 0xD79A3234, 0x92638212, 0x670EFA8E, 0x406000E0,
        0x3A39CE37, 0xD3FAF5CF, 0xABC27737, 0x5AC52D1B, 0x5CB0679E, 0x4FA33742, 0xD3822740, 0x99BC9BBE,
        0xD5118E9D, 0xBF0F7315, 0xD62D1C7E, 0xC700C47B, 0xB78C1B6B, 0x21A19045, 0xB26EB1BE, 0x6A366EB4,
        0x5748AB2F, 0xBC946E79, 0xC6A376D2, 0x6549C2C8, 0x530FF8EE, 0x468DDE7D, 0xD5730A1D, 0x4CD04DC6,
        0x2939BBDB, 0xA9BA4650, 0xAC9526E8, 0xBE5EE304, 0xA1FAD5F0, 0x6A2D519A, 0x63EF8CE2, 0x9A86EE22,
        0xC089C2B8, 0x43242EF6, 0xA51E03AA, 0x9CF2D0A4, 0x83C061BA, 0x9BE96A4D, 0x8FE51550, 0xBA645BD6,
        0x2826A2F9, 0xA73A3AE1, 0x4BA99586, 0xEF5562E9, 0xC72FEFD3, 0xF752F7DA, 0x3F046F69, 0x77FA0A59,
        0x80E4A915, 0x87B08601, 0x9B09E6AD, 0x3B3EE593, 0xE990FD5A, 0x9E34D797, 0x2CF0B7D9, 0x022B8B51,
        0x96D5AC3A, 0x017DA67D, 0xD1CF3ED6, 0x7C7D2D28, 0x1F9F25CF, 0xADF2B89B, 0x5AD6B472, 0x5A88F54C,
        0xE029AC71, 0xE019A5E6, 0x47B0ACFD, 0xED93FA9B, 0xE8D3C48D, 0x283B57CC, 0xF8D56629, 0x79132E28,
        0x785F0191, 0xED756055, 0xF7960E44, 0xE3D35E8C, 0x15056DD4, 0x88F46DBA, 0x03A16125, 0x0564F0BD,
        0xC3EB9E15, 0x3C9057A2, 0x97271AEC, 0xA93A072A, 0x1B3F6D9B, 0x1E6321F5, 0xF59C66FB, 0x26DCF319,
        0x7533D928, 0xB155FDF5, 0x03563482, 0x8ABA3CBB, 0x28517711, 0xC20AD9F8, 0xABCC5167, 0xCCAD925F,
        0x4DE81751, 0x3830DC8E, 0x379D5862, 0x9320F991, 0xEA7A90C2, 0xFB3E7BCE, 0x5121CE64, 0x774FBE32,
        0xA8B6E37E, 0xC3293D46, 0x48DE5369, 0x6413E680, 0xA2AE0810, 0xDD6DB224, 0x69852DFD, 0x09072166,
        0xB39A460A, 0x6445C0DD, 0x586CDECF, 0x1C20C8AE, 0x5BBEF7DD, 0x1B588D40, 0xCCD2017F, 0x6BB4E3BB,
        0xDDA26A7E, 0x3A59FF45, 0x3E350A44, 0xBCB4CDD5, 0x72EACEA8, 0xFA6484BB, 0x8D6612AE, 0xBF3C6F47,
        0xD29BE463, 0x542F5D9E, 0xAEC2771B, 0xF64E6370, 0x740E0D8D, 0xE75B1357, 0xF8721671, 0xAF537D5D,
        0x4040CB08, 0x4EB4E2CC, 0x34D2466A, 0x0115AF84, 0xE1B00428, 0x95983A1D, 0x06B89FB4, 0xCE6EA048,
        0x6F3F3B82, 0x3520AB82, 0x011A1D4B, 0x277227F8, 0x611560B1, 0xE7933FDC, 0xBB3A792B, 0x344525BD,
        0xA08839E1, 0x51CE794B, 0x2F32C9B7, 0xA01FBAC9, 0xE01CC87E, 0xBCC7D1F6, 0xCF0111C3, 0xA1E8AAC7,
        0x1A908749, 0xD44FBD9A, 0xD0DADECB, 0xD50ADA38, 0x0339C32A, 0xC6913667, 0x8DF9317C, 0xE0B12B4F,
        0xF79E59B7, 0x43F5BB3A, 0xF2D519FF, 0x27D9459C, 0xBF97222C, 0x15E6FC2A, 0x0F91FC71, 0x9B941525,
        0xFAE59361, 0xCEB69CEB, 0xC2A86459, 0x12BAA8D1, 0xB6C1075E, 0xE3056A0C, 0x10D25065, 0xCB03A442,
        0xE0EC6E0E, 0x1698DB3B, 0x4C98A0BE, 0x3278E964, 0x9F1F9532, 0xE0D392DF, 0xD3A0342B, 0x8971F21E,
        0x1B0A7441, 0x4BA3348C, 0xC5BE7120, 0xC37632D8, 0xDF359F8D, 0x9B992F2E, 0xE60B6F47, 0x0FE3F11D,
        0xE54CDA54, 0x1EDAD891, 0xCE6279CF, 0xCD3E7E6F, 0x1618B166, 0xFD2C1D05, 0x848FD2C5, 0xF6FB2299,
        0xF523F357, 0xA6327623, 0x93A83531, 0x56CCCD02, 0xACF08162, 0x5A75EBB5, 0x6E163697, 0x88D273CC,
        0xDE966292, 0x81B949D0, 0x4C50901B, 0x71C65614, 0xE6C6C7BD, 0x327A140A, 0x45E1D006, 0xC3F27B9A,
        0xC9AA53FD, 0x62A80F00, 0xBB25BFE2, 0x35BDD2F6, 0x71126905, 0xB2040222, 0xB6CBCF7C, 0xCD769C2B,
        0x53113EC0, 0x1640E3D3, 0x38ABBD60, 0x2547ADF0, 0xBA38209C, 0xF746CE76, 0x77AFA1C5, 0x20756060,
        0x85CBFE4E, 0x8AE88DD8, 0x7AAAF9B0, 0x4CF9AA7E, 0x1948C25C, 0x02FB8A8C, 0x01C36AE4, 0xD6EBE1F9,
        0x90D4F869, 0xA65CDEA0, 0x3F09252D, 0xC208E69F, 0xB74E6132, 0xCE77E25B, 0x578FDFE3, 0x3AC372E6,
    ]
}

/// Deezer 边下边解密:下载数据一块块喂进来,攒满 2048 字节
/// 就按条纹规则解密吐出明文写 .part,解到约 5% 就能边播,
/// 不用等整文件下完再解密。尾部不满 2048 的块不加密,
/// finish 时原样吐出。只在下载 delegate 串行队列上用。
final class DeezerStreamDecryptor: @unchecked Sendable {
    private let cipher: Blowfish
    private var buffer = Data()
    private var chunkIndex = 0

    /// startChunkIndex:Range 分段并行下载时,本段在整文件里
    /// 的起始 2048 块序号(段偏移/2048),条纹解密按它判断
    /// 哪块加密;单连接从头下传 0
    init(trackId: String, startChunkIndex: Int = 0) {
        cipher = Blowfish(key: Blowfish.deezerKey(trackId: trackId))
        chunkIndex = startChunkIndex
    }

    /// 喂一段下载数据,返回可写盘的明文(可能为空,等攒满一块)
    func feed(_ data: Data) -> Data {
        buffer.append(data)
        var out = Data()
        while buffer.count >= 2048 {
            let chunk = buffer.prefix(2048)
            buffer.removeFirst(2048)
            if chunkIndex % 3 == 0 {
                out.append(cipher.decryptCBC(Data(chunk)))
            } else {
                out.append(chunk)
            }
            chunkIndex += 1
        }
        return out
    }

    /// 下载结束:尾巴不满一块,不加密原样吐出
    func finish() -> Data {
        defer { buffer.removeAll() }
        return buffer
    }
}

// MARK: - 设置页(Tidal / Deezer 账号区)

struct TidalSettingsView: View {
    @EnvironmentObject var extra: ExtraSourceStore
    @State private var token = ""
    @State private var userId = ""
    @State private var country = "US"
    @State private var status: String?
    @State private var testing = false
    @State private var showClearConfirm = false
    @State private var showLogin = false
    @State private var loggingIn = false

    var body: some View {
        List {
            Section {
                Button {
                    showLogin = true
                } label: {
                    HStack {
                        Label("登录 Tidal(推荐)", systemImage: "person.crop.circle")
                            .foregroundStyle(Color(.label))
                        Spacer()
                        if loggingIn { ProgressView() }
                    }
                }
                .disabled(loggingIn)
            } header: {
                Text("Tidal 登录")
            } footer: {
                Text("在 App 里登录你自己的 Tidal 账号,这种 token 取流是无损直链、能播能下,过期自动续期。网页版抠的 token 取流是加密的,只能搜、播不了。")
            }
            Section {
                SecureField("Access Token", text: $token)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                TextField("User ID(可空,测试连接自动填)", text: $userId)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                    .keyboardType(.numberPad)
                TextField("国家代码,如 US / GB / HK", text: $country)
                    .textInputAutocapitalization(.characters)
                    .disableAutocorrection(true)
            } header: {
                Text("Tidal 账号")
            } footer: {
                Text("填你自己 Tidal 账号的 access token,存钥匙串。也可以直接粘贴整段 oauth2/token 的 JSON 响应,会自动提取 access_token、user_id 和地区。token 会过期,过期了重新填。填好后首页搜索会多一个「Tidal」分区,能搜能播能下(FLAC 优先)。")
            }
            Section {
                Button {
                    save()
                } label: {
                    Label("保存", systemImage: "checkmark.circle")
                        .foregroundStyle(Color(.label))
                }
                .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
                Button {
                    test()
                } label: {
                    HStack {
                        Label("测试连接", systemImage: "antenna.radiowaves.left.and.right")
                            .foregroundStyle(Color(.label))
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing
                          || token.trimmingCharacters(in: .whitespaces).isEmpty)
                if extra.tidalConfigured {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清除 Tidal 账号", systemImage: "trash")
                    }
                }
            }
            if let status {
                Section {
                    Text(status)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                }
            }
        }
        .background(Theme.background)
        .navigationTitle("Tidal")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: token) { _, newValue in
            // 粘贴整段 JSON 时立刻提取,输入框只留纯 token
            if newValue.contains("access_token") {
                normalizePastedToken()
                status = "已从 JSON 提取 token,点保存或测试连接"
            }
        }
        .onAppear {
            if let creds = extra.tidal {
                token = creds.accessToken
                userId = creds.userId
                country = creds.countryCode
            }
        }
        .confirmationDialog("清除 Tidal 账号?", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                extra.clearTidal()
                token = ""
                userId = ""
                status = "已清除"
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showLogin) {
            TidalLoginSheet { code, pkce in
                showLogin = false
                guard let code, let pkce else {
                    status = "登录已取消"
                    return
                }
                finishLogin(code: code, pkce: pkce)
            }
        }
    }

    private func finishLogin(code: String, pkce: TidalAuth.PKCE) {
        loggingIn = true
        status = "登录中,换 token…"
        Task {
            let result = await TidalAuth.exchange(code: code, pkce: pkce)
            guard let result else {
                await MainActor.run {
                    loggingIn = false
                    status = "登录失败:换 token 没成功,看日志"
                }
                return
            }
            // userId/地区响应里不全就用 /sessions 补
            var uid = result.userId
            var cc = result.countryCode
            if uid.isEmpty || cc.isEmpty,
               let session = await TidalService.validate(
                   token: result.accessToken) {
                if uid.isEmpty { uid = session.userId }
                if cc.isEmpty { cc = session.countryCode }
            }
            await MainActor.run {
                loggingIn = false
                let creds = TidalCredentials(
                    accessToken: result.accessToken,
                    userId: uid,
                    countryCode: cc.isEmpty ? "US" : cc.uppercased(),
                    refreshToken: result.refreshToken,
                    expiresAt: result.expiresAt)
                extra.saveTidal(creds)
                token = creds.accessToken
                userId = creds.userId
                country = creds.countryCode
                status = "登录成功:用户 \(creds.userId),地区 \(creds.countryCode),过期自动续期"
                AppLog.log("Tidal", "PKCE 登录成功,地区 \(creds.countryCode)")
            }
        }
    }

    /// 归一化粘贴内容:整段 oauth2/token JSON 自动提取 access_token/user_id/地区;
    /// "Bearer xxx" 去前缀。提取后回填输入框,保存的永远是纯 token。
    @discardableResult
    private func normalizePastedToken() -> String {
        var raw = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.contains("access_token"),
           let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let extracted = obj["access_token"] as? String, !extracted.isEmpty {
            raw = extracted
            if let uid = obj["user_id"] as? NSNumber {
                userId = uid.stringValue
            } else if let uid = obj["user_id"] as? String, !uid.isEmpty {
                userId = uid
            }
            let user = obj["user"] as? [String: Any]
            if userId.isEmpty, let uid = user?["userId"] as? NSNumber {
                userId = uid.stringValue
            }
            if let cc = (obj["countryCode"] as? String)
                ?? (user?["countryCode"] as? String), !cc.isEmpty {
                country = cc.uppercased()
            }
        }
        if raw.lowercased().hasPrefix("bearer ") {
            raw = String(raw.dropFirst(7))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        token = raw
        return raw
    }

    private func save() {
        let raw = normalizePastedToken()
        // token 没变就保留 PKCE 的 refresh/过期时间,别手动保存把续期清了
        let keep = extra.tidal?.accessToken == raw ? extra.tidal : nil
        let creds = TidalCredentials(
            accessToken: raw,
            userId: userId.trimmingCharacters(in: .whitespaces),
            countryCode: country.trimmingCharacters(in: .whitespaces)
                .uppercased(),
            refreshToken: keep?.refreshToken ?? "",
            expiresAt: keep?.expiresAt ?? 0)
        extra.saveTidal(creds)
        status = "已保存,回首页搜歌试试"
    }

    private func test() {
        testing = true
        status = nil
        let rawToken = normalizePastedToken()
        Task {
            let result = await TidalService.validate(token: rawToken)
            await MainActor.run {
                testing = false
                if let result {
                    if userId.isEmpty { userId = result.userId }
                    country = result.countryCode
                    save()
                    status = "连接成功:用户 \(result.userId),地区 \(result.countryCode),已保存"
                } else {
                    status = "连接失败:token 不对或已过期"
                }
            }
        }
    }
}

struct DeezerSettingsView: View {
    @EnvironmentObject var extra: ExtraSourceStore
    @State private var arl = ""
    @State private var status: String?
    @State private var testing = false
    @State private var showClearConfirm = false

    var body: some View {
        List {
            Section {
                SecureField("ARL", text: $arl)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            } header: {
                Text("Deezer 账号")
            } footer: {
                Text("填你自己 Deezer 账号的 ARL(网页版登录后 Cookie 里的 arl 值),存钥匙串。需要 Premium 才有 FLAC/320k。填好后首页搜索会多一个「Deezer」分区;Deezer 的歌边下边解密,缓存到约 5% 就开播。")
            }
            Section {
                Button {
                    extra.saveDeezer(
                        arl: arl.trimmingCharacters(in: .whitespacesAndNewlines))
                    status = "已保存,回首页搜歌试试"
                } label: {
                    Label("保存", systemImage: "checkmark.circle")
                        .foregroundStyle(Color(.label))
                }
                .disabled(arl.trimmingCharacters(in: .whitespaces).isEmpty)
                Button {
                    test()
                } label: {
                    HStack {
                        Label("测试连接", systemImage: "antenna.radiowaves.left.and.right")
                            .foregroundStyle(Color(.label))
                        Spacer()
                        if testing { ProgressView() }
                    }
                }
                .disabled(testing
                          || arl.trimmingCharacters(in: .whitespaces).isEmpty)
                if extra.deezerConfigured {
                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清除 Deezer 账号", systemImage: "trash")
                    }
                }
            }
            if let status {
                Section {
                    Text(status)
                        .font(.subheadline)
                        .foregroundStyle(Color(.label))
                }
            }
        }
        .background(Theme.background)
        .navigationTitle("Deezer")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            arl = extra.deezerARL ?? ""
        }
        .confirmationDialog("清除 Deezer 账号?", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                extra.clearDeezer()
                arl = ""
                status = "已清除"
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func test() {
        testing = true
        status = nil
        let rawARL = arl.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let userId = await DeezerService.validate(arl: rawARL)
            await MainActor.run {
                testing = false
                if let userId {
                    extra.saveDeezer(arl: rawARL)
                    status = "连接成功:用户 \(userId),已保存"
                } else {
                    status = "连接失败:ARL 不对或已过期"
                }
            }
        }
    }
}

// MARK: - Tidal 登录页(WKWebView 拦截 redirect 拿 code)

struct TidalLoginSheet: View {
    /// code 为 nil = 用户取消
    let onFinish: (String?, TidalAuth.PKCE?) -> Void
    @State private var pkce = TidalAuth.makePKCE()

    var body: some View {
        NavigationStack {
            Group {
                if let url = TidalAuth.authorizeURL(pkce: pkce) {
                    TidalLoginWebView(url: url) { code in
                        onFinish(code, pkce)
                    }
                } else {
                    Text("登录地址拼不出来")
                        .foregroundStyle(Color(.label))
                }
            }
            .navigationTitle("登录 Tidal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onFinish(nil, nil) }
                }
            }
            .onAppear { AppLog.log("Tidal", "打开 PKCE 登录页") }
        }
    }
}

struct TidalLoginWebView: UIViewRepresentable {
    let url: URL
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onCode: (String) -> Void
        private var delivered = false

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url,
               url.host == "tidal.com",
               url.path.hasPrefix("/android/login/auth") {
                // 登录成功跳回 redirect,code 在 query 里;拦下不加载
                decisionHandler(.cancel)
                let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "code" }?.value
                if let code, !code.isEmpty, !delivered {
                    delivered = true
                    AppLog.log("Tidal", "PKCE 登录拿到 code,开始换 token")
                    onCode(code)
                } else {
                    AppLog.warn("Tidal", "redirect 里没有 code")
                }
                return
            }
            decisionHandler(.allow)
        }
    }
}
