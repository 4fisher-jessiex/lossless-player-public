import Foundation
import SwiftUI
import CommonCrypto

// MARK: - 多音源(网易云 / QQ 音乐 / 酷狗 / 咪咕)
//
// 四家都用公开非官方接口,不用登录:
// - 搜索:网易云 music.163.com/api/search/get、
//   QQ c.y.qq.com/soso/fcgi-bin/client_search_cp、
//   酷狗 mobilecdn.kugou.com/api/v3/search/song、
//   咪咕 pd.musicapp.migu.cn search_all.do
// - 播放地址:网易云 api/song/enhance/player/url(登录后带会员 cookie:
//   hires/lossless/exhigh 降档;未登录上限 320k,VIP 歌只给试听或不给,
//   见 NetEaseLogin.swift)、
//   QQ u.y.qq.com vkey 接口(登录后带会员 cookie:F000 FLAC/M800 320k/
//   M500 128k 降档;未登录 VIP 歌 purl 为空,见 QQMusicLogin.swift)、
//   酷狗 wwwapi play/getdata(多为 128k,部分 320k)+ trackercdn 兜底、
//   咪咕 app.c.nf.migu.cn listen-url(toneFlag SQ/HQ/PQ 降档)
// 播不了(VIP/无版权)时抛 unplayable,播放引擎会按
// Qobuz 优先,按 Qobuz->网易云->QQ->酷狗->咪咕 顺序自动换源找同名歌。
// Spotify / Apple Music 是 DRM 加密,拿不到音频文件,不做音源;
// 汽水音乐没有公开接口,做不了。

/// 搜索结果里的一首在线歌曲(网易云/QQ/酷狗/咪咕统一形状)
struct SourceTrack: Identifiable {
    let source: TrackSource
    let sourceId: String // 网易云 id / QQ songmid / 酷狗 hash / 咪咕 contentId
    let title: String
    let artist: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
    /// 行内音质标签,如 "最高320k" / "128k" / "VIP"(实际音质播时再更新)
    let qualityLabel: String
    /// 酷狗 album_id(拿播放地址要用)
    var extra: String? = nil

    var id: String { "\(source.rawValue):\(sourceId)" }

    /// 显示兜底:任何音源字段为空都不显示空白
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
              sourceExtra: extra)
    }
}

enum MultiSourceError: Error {
    /// VIP/无版权/试听,本音源播不了(播放引擎会自动换其他音源)
    case unplayable(String)
    case network
}

enum MultiSourceService {
    static let browserUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    // MARK: 通用请求

    static func fetchJSON(_ request: URLRequest) async -> [String: Any]? {
        var request = request
        request.timeoutInterval = 10
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        return dict
    }

    static func getJSON(_ urlString: String, referer: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(referer, forHTTPHeaderField: "Referer")
        return await fetchJSON(request)
    }

    /// QQ 专用 GET:机型写死 iPhone 16 Pro 的 UA + 登录 cookie(已登录时)
    @MainActor
    static func qqRequest(_ urlString: String) -> URLRequest? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        if let cookie = QQMusicStore.shared.cookieHeader {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private static func qqGetJSON(_ urlString: String) async -> [String: Any]? {
        guard let request = await qqRequest(urlString) else { return nil }
        return await fetchJSON(request)
    }

    /// 网易云专用请求:机型写死 iPhone 16 Pro 的 UA + 登录 cookie(已登录时)
    @MainActor
    static func neteaseRequest(_ urlString: String) -> URLRequest? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        if let cookie = NetEaseStore.shared.cookieHeader {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private static func neteaseGetJSON(_ urlString: String) async -> [String: Any]? {
        guard let request = await neteaseRequest(urlString) else { return nil }
        let dict = await fetchJSON(request)
        // 301 = 登录失效,已登录时标记设置页提示重新扫码
        if let dict, Int(num(dict["code"])) == 301 {
            NetEaseStore.shared.markNeedsRelogin()
        }
        return dict
    }

    // MARK: 网易云 eapi(会员完整版播放地址走这条)
    //
    // 明文 /api/song/enhance/player/url/v1 不认网页扫码的 MUSIC_U,
    // 登录了也只给试听片段(freeTrialInfo)——wf 实机「只能听一半」
    // 就是这个。开源实现(NeteaseCloudMusicApi song_url_v1 / yt-dlp)
    // 走 interface3.music.163.com/eapi + AES-128-ECB 加密参数,
    // body 里 header 带 MUSIC_U,服务端才认会员态给完整版。

    /// eapi 请求:apiPath 形如 /api/song/enhance/player/url/v1
    private static func neteaseEAPI(
        _ apiPath: String, body: [String: Any]) async -> [String: Any]? {
        let (musicU, csrf) = await MainActor.run {
            (NetEaseStore.shared.cookies["MUSIC_U"] ?? "",
             NetEaseStore.shared.cookies["__csrf"] ?? "")
        }
        // header 与开源实现一致,机型写死 iPhone 16 Pro
        var header: [String: Any] = [
            "osver": "undefined", "deviceId": "undefined",
            "appver": "8.0.0", "versioncode": "140",
            "mobilename": "iPhone 16 Pro", "buildver": "1623435496",
            "resolution": "1920x1080", "__csrf": csrf, "os": "ios",
            "channel": "undefined",
            "requestId": "\(Int(Date().timeIntervalSince1970 * 1000))_"
                + String(format: "%04d", Int.random(in: 0...1000))
        ]
        if !musicU.isEmpty { header["MUSIC_U"] = musicU }
        var payload = body
        payload["header"] = header
        guard let jsonData = try? JSONSerialization.data(
                withJSONObject: payload),
              let json = String(data: jsonData, encoding: .utf8)
        else { return nil }
        let digest = QobuzAPI.md5Hex(
            "nobody\(apiPath)use\(json)md5forencrypt")
        let plain = "\(apiPath)-36cd479b6b5-\(json)-36cd479b6b5-\(digest)"
        guard let cipher = aesECB(Data(plain.utf8), encrypt: true)
        else { return nil }
        let hex = cipher.map { String(format: "%02X", $0) }.joined()
        let eapiPath = apiPath.replacingOccurrences(
            of: "/api/", with: "/eapi/")
        guard let url = URL(
            string: "https://interface3.music.163.com\(eapiPath)")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com",
                         forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent,
                         forHTTPHeaderField: "User-Agent")
        // Cookie 头同样带全集(含 MUSIC_U),与 body header 双保险
        if let cookie = await NetEaseStore.shared.cookieHeader {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = "params=\(hex)".data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared
                .data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        // eapi 响应可能是明文 JSON,也可能是同密钥 AES-ECB 密文
        if let dict = try? JSONSerialization.jsonObject(with: data)
            as? [String: Any] {
            if Int(num(dict["code"])) == 301 {
                NetEaseStore.shared.markNeedsRelogin()
            }
            return dict
        }
        guard let decrypted = aesECB(data, encrypt: false),
              let dict = try? JSONSerialization.jsonObject(with: decrypted)
                as? [String: Any] else { return nil }
        if Int(num(dict["code"])) == 301 {
            NetEaseStore.shared.markNeedsRelogin()
        }
        return dict
    }

    /// AES-128-ECB + PKCS7,eapi 固定密钥
    private static func aesECB(_ data: Data, encrypt: Bool) -> Data? {
        let key = Array("e82ckenh8dichen8".utf8)
        var out = [UInt8](repeating: 0,
                           count: data.count + kCCBlockSizeAES128)
        var outLength = 0
        let status = data.withUnsafeBytes { input in
            CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                    key, key.count, nil,
                    input.baseAddress, data.count,
                    &out, out.count, &outLength)
        }
        guard status == kCCSuccess else { return nil }
        return Data(out.prefix(outLength))
    }

    private static func encoded(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private static func num(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? 0
    }

    // MARK: 搜索(失败返回 nil,界面静默隐藏该区)

    static func search(_ source: TrackSource, query: String) async -> [SourceTrack]? {
        switch source {
        case .netease: return await searchNetease(query)
        case .qq: return await searchQQ(query)
        case .kugou: return await searchKugou(query)
        case .migu: return await searchMigu(query)
        case .subsonic: return await SubsonicService.search(query: query)
        case .local, .qobuz: return nil
        }
    }

    /// 换源兜底用:在某一家搜同名同歌手,挑最像的一首。
    /// 分数门槛和 Qobuz 匹配一致(歌名至少像、总分过线),
    /// 宁可说没找到,也不乱播错歌。
    static func resolveMatch(source: TrackSource, title: String,
                             artist: String) async -> SourceTrack? {
        let query = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        guard let results = await search(source, query: query),
              !results.isEmpty else { return nil }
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
              best.score >= 5 else { return nil }
        return best.item
    }

    private static func searchNetease(_ query: String) async -> [SourceTrack]? {
        // 带登录 cookie + iPhone 16 Pro UA(已登录时 VIP 歌也搜得到全)
        guard var request = await neteaseRequest(
            "https://music.163.com/api/search/get") else { return nil }
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        let body = "s=\(encoded(query))&type=1&offset=0&limit=20"
        request.httpBody = body.data(using: .utf8)
        guard let dict = await fetchJSON(request),
              let result = dict["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]] else { return nil }
        // 搜索结果没封面没音质档位:批量查一次详情补 picUrl 和最高码率
        let ids = songs.compactMap { ($0["id"] as? NSNumber)?.stringValue }
        var covers: [String: String] = [:]
        var topBitrates: [String: Int] = [:]
        if !ids.isEmpty {
            let detailURL = "https://music.163.com/api/song/detail?ids=%5B"
                + ids.joined(separator: ",") + "%5D"
            if let detail = await neteaseGetJSON(detailURL),
               let detailSongs = detail["songs"] as? [[String: Any]] {
                for item in detailSongs {
                    guard let id = (item["id"] as? NSNumber)?.stringValue
                    else { continue }
                    if let album = item["album"] as? [String: Any],
                       let pic = album["picUrl"] as? String {
                        covers[id] = pic
                    }
                    for key in ["hrMusic", "sqMusic", "hMusic", "mMusic", "lMusic"] {
                        if let music = item[key] as? [String: Any] {
                            topBitrates[id] = Int(num(music["bitrate"])) / 1000
                            break
                        }
                    }
                }
            }
        }
        let loggedIn = await NetEaseStore.shared.isLoggedIn
        return songs.compactMap { song in
            guard let id = song["id"] as? NSNumber,
                  let title = song["name"] as? String, !title.isEmpty else { return nil }
            let artists = song["artists"] as? [[String: Any]] ?? []
            let artist = artists.compactMap { $0["name"] as? String }
                .joined(separator: " / ")
            let album = song["album"] as? [String: Any] ?? [:]
            // fee:0 免费 / 1 VIP / 4 付费专辑 / 8 免费低音质
            // 已登录会员时 VIP 歌可播,标签按最高档如实显示,不再标红
            let fee = Int(num(song["fee"]))
            let top = topBitrates[id.stringValue] ?? 0
            let label: String
            if fee == 1, !loggedIn {
                label = "VIP"
            } else if fee == 4 {
                label = "付费专辑"
            } else if top >= 700 {
                label = "无损"
            } else if top > 0 {
                label = "最高\(top)k"
            } else if fee == 1 {
                label = "会员可播"
            } else {
                label = "128k"
            }
            return SourceTrack(
                source: .netease,
                sourceId: id.stringValue,
                title: title,
                artist: artist.isEmpty ? "未知歌手" : artist,
                album: album["name"] as? String ?? "",
                coverURL: ((album["picUrl"] as? String) ?? covers[id.stringValue])
                    .flatMap { URL(string: $0) },
                duration: num(song["duration"]) / 1000,
                qualityLabel: label)
        }
    }

    private static func searchQQ(_ query: String) async -> [SourceTrack]? {
        let url = "https://c.y.qq.com/soso/fcgi-bin/client_search_cp"
            + "?p=1&n=20&w=\(encoded(query))&format=json&inCharset=utf-8"
            + "&outCharset=utf-8&notice=0&platform=h5&needNewCode=1"
        guard let dict = await qqGetJSON(url),
              let data = dict["data"] as? [String: Any],
              let song = data["song"] as? [String: Any],
              let list = song["list"] as? [[String: Any]] else { return nil }
        return list.compactMap { item in
            guard let mid = item["songmid"] as? String, !mid.isEmpty,
                  let title = item["songname"] as? String, !title.isEmpty
            else { return nil }
            let singers = item["singer"] as? [[String: Any]] ?? []
            let artist = singers.compactMap { $0["name"] as? String }
                .joined(separator: " / ")
            var cover: URL?
            if let albummid = item["albummid"] as? String, !albummid.isEmpty {
                cover = URL(string:
                    "https://y.gtimg.cn/music/photo_new/T002R300x300M000\(albummid).jpg")
            }
            let pay = item["pay"] as? [String: Any] ?? [:]
            let label: String
            if Int(num(pay["payplay"])) == 1 {
                label = "VIP"
            } else if num(item["size320"]) > 0 {
                label = "最高320k"
            } else {
                label = "128k"
            }
            return SourceTrack(
                source: .qq,
                sourceId: mid,
                title: title,
                artist: artist.isEmpty ? "未知歌手" : artist,
                album: item["albumname"] as? String ?? "",
                coverURL: cover,
                duration: num(item["interval"]),
                qualityLabel: label)
        }
    }

    private static func searchKugou(_ query: String) async -> [SourceTrack]? {
        let url = "https://mobilecdn.kugou.com/api/v3/search/song"
            + "?format=json&keyword=\(encoded(query))&page=1&pagesize=20&showtype=1"
        guard let dict = await getJSON(url, referer: "https://www.kugou.com/"),
              let data = dict["data"] as? [String: Any],
              let info = data["info"] as? [[String: Any]] else { return nil }
        return info.compactMap { kugouTrack(from: $0) }
    }

    /// 酷狗搜索/榜单条目 -> SourceTrack(字段名两处基本一致)
    static func kugouTrack(from item: [String: Any]) -> SourceTrack? {
        guard let hash = item["hash"] as? String, !hash.isEmpty,
              let title = (item["songname"] as? String)
                ?? (item["filename"] as? String), !title.isEmpty
        else { return nil }
        var cover: URL?
        if let img = (item["imgurl"] as? String) ?? (item["img"] as? String)
            ?? (item["album_sizable_cover"] as? String), !img.isEmpty {
            // 酷狗图床常给 http,升 https 免得 ATS 拦
            let https = img.replacingOccurrences(of: "{size}", with: "400")
                .replacingOccurrences(of: "http://", with: "https://")
            cover = URL(string: https)
        }
        // 榜单条目没有 singername,歌手在 filename「歌手 - 歌名」里
        var artist = item["singername"] as? String ?? ""
        if artist.isEmpty, let filename = item["filename"] as? String,
           let range = filename.range(of: " - ") {
            artist = String(filename[..<range.lowerBound])
        }
        let bitrate = Int(num(item["bitrate"]))
        let albumId = item["album_id"].map { "\($0)" }
        return SourceTrack(
            source: .kugou,
            sourceId: hash,
            title: title,
            artist: artist.isEmpty ? "未知歌手" : artist,
            album: item["album_name"] as? String ?? "",
            coverURL: cover,
            duration: num(item["duration"]),
            qualityLabel: bitrate > 0 ? "\(bitrate)k" : "128k",
            extra: albumId)
    }

    private static func searchMigu(_ query: String) async -> [SourceTrack]? {
        // 咪咕搜索(公开接口,境外 IP 实测只回空壳,真机国内网络为准;
        // 字段按业界通用形状多路兜底解析,挂了静默隐藏该区)
        let switchJSON = "{\"song\":1,\"album\":0,\"singer\":0,"
            + "\"tagSong\":1,\"mvSong\":0,\"songlist\":0,\"bestShow\":1}"
        let url = "https://pd.musicapp.migu.cn/MIGUM3.0/v1.0/content/search_all.do"
            + "?isCorrect=1&isCopyright=1"
            + "&searchSwitch=\(encoded(switchJSON))"
            + "&pageSize=20&text=\(encoded(query))&pageNo=1&sort=0&sid=USS"
            + "&channel=0146951"
        guard let urlObj = URL(string: url) else { return nil }
        var request = URLRequest(url: urlObj)
        request.setValue("https://music.migu.cn/", forHTTPHeaderField: "Referer")
        request.setValue("0146951", forHTTPHeaderField: "channel")
        guard let dict = await fetchJSON(request),
              let data = dict["data"] as? [String: Any] else { return nil }
        let songData = (data["songResultData"] as? [String: Any]) ?? data
        guard let result = songData["result"] as? [[String: Any]]
        else { return nil }
        return result.compactMap { item in
            guard let contentId = (item["contentId"] as? String)
                    ?? (item["copyrightId"] as? String),
                  !contentId.isEmpty,
                  let title = (item["name"] as? String)
                    ?? (item["songName"] as? String), !title.isEmpty
            else { return nil }
            let singers = item["singers"] as? [[String: Any]] ?? []
            var artist = singers.compactMap { $0["name"] as? String }
                .joined(separator: " / ")
            if artist.isEmpty {
                artist = item["singerName"] as? String ?? "未知歌手"
            }
            let albums = item["albums"] as? [[String: Any]] ?? []
            let album = albums.first?["name"] as? String
                ?? item["albumName"] as? String ?? ""
            var cover: URL?
            if let imgs = item["imgItems"] as? [[String: Any]],
               let img = imgs.first?["img"] as? String, !img.isEmpty {
                cover = URL(string: img.replacingOccurrences(
                    of: "http://", with: "https://"))
            }
            // 音质档位:rateFormats 里 formatType PQ=128/HQ=320/SQ=无损
            let formats = item["rateFormats"] as? [[String: Any]] ?? []
            let types = formats.compactMap { $0["formatType"] as? String }
            let isVIP = (item["vipFlag"] as? NSNumber)?.intValue == 1
            let label: String
            if isVIP {
                label = "VIP"
            } else if types.contains("SQ") || types.contains("HQ") {
                label = "最高320k"
            } else {
                label = "128k"
            }
            return SourceTrack(
                source: .migu,
                sourceId: contentId,
                title: title,
                artist: artist,
                album: album,
                coverURL: cover,
                duration: num(item["duration"]),
                qualityLabel: label)
        }
    }

    // MARK: 播放地址(流播和下载共用;拿不到抛 unplayable)

    /// 返回 (播放地址, 实际音质文字, 文件扩展名)
    static func streamURL(for track: Track) async throws -> (URL, String, String) {
        guard let sourceId = track.sourceId else {
            throw MultiSourceError.unplayable("缺曲目 id")
        }
        switch track.effectiveSource {
        case .netease: return try await neteaseStreamURL(id: sourceId)
        case .qq: return try await qqStreamURL(mid: sourceId)
        case .kugou:
            return try await kugouStreamURL(hash: sourceId,
                                            albumId: track.sourceExtra)
        case .migu: return try await miguStreamURL(contentId: sourceId)
        case .subsonic: return try await SubsonicService.streamURL(for: track)
        case .local, .qobuz:
            throw MultiSourceError.unplayable("不是多音源曲目")
        }
    }

    private static func neteaseStreamURL(id: String) async throws -> (URL, String, String) {
        let loggedIn = await NetEaseStore.shared.isLoggedIn
        var sawTrial = false
        // 1) eapi 加密接口(会员完整版走这条):hires -> lossless -> exhigh
        for level in ["hires", "lossless", "exhigh"] {
            guard let dict = await neteaseEAPI(
                    "/api/song/enhance/player/url/v1",
                    body: ["ids": "[\(id)]", "level": level,
                           "encodeType": "flac"]),
                  let data = dict["data"] as? [[String: Any]],
                  let first = data.first else { continue }
            if neteaseIsTrial(first) { sawTrial = true; continue }
            if let result = neteasePlayable(first) { return result }
        }
        // 2) 明文 v1 兜底(免费歌够用;会员歌可能只给试听,试听不播)
        if loggedIn {
            for level in ["lossless", "exhigh"] {
                let url = "https://music.163.com/api/song/enhance/player/url/v1"
                    + "?ids=%5B\(id)%5D&level=\(level)&encodeType=flac"
                guard let dict = await neteaseGetJSON(url),
                      let data = dict["data"] as? [[String: Any]],
                      let first = data.first else { continue }
                if neteaseIsTrial(first) { sawTrial = true; continue }
                if let result = neteasePlayable(first) { return result }
            }
        }
        // 3) 旧接口按码率要:登录后先试无损码率,再降 320k/128k
        let bitrates = loggedIn ? [999000, 320000, 128000] : [320000, 128000]
        for br in bitrates {
            let url = "https://music.163.com/api/song/enhance/player/url"
                + "?id=\(id)&ids=%5B\(id)%5D&br=\(br)"
            guard let dict = await neteaseGetJSON(url),
                  let data = dict["data"] as? [[String: Any]],
                  let first = data.first else { continue }
            if neteaseIsTrial(first) { sawTrial = true; continue }
            if let result = neteasePlayable(first) { return result }
        }
        // 只拿到试听版:明确报错走换源,绝不默默播一半
        if sawTrial {
            throw MultiSourceError.unplayable(
                "网易云只给了试听版,可能登录过期或无版权")
        }
        if loggedIn {
            throw MultiSourceError.unplayable(
                "网易云 VIP/无版权(或登录已过期,请到设置重新扫码)")
        }
        // 兜底:outer/url 直链(免费歌完整版;上面已确认不是试听才走)
        if let stream = URL(string:
            "https://music.163.com/song/media/outer/url?id=\(id).mp3") {
            return (stream, "网易云 · 128kbps", "mp3")
        }
        throw MultiSourceError.unplayable("网易云 VIP/无版权")
    }

    /// 是否试听片段:freeTrialInfo 非空,或试听特权可消费
    private static func neteaseIsTrial(_ first: [String: Any]) -> Bool {
        if let info = first["freeTrialInfo"], !(info is NSNull) {
            return true
        }
        for key in ["freeTrialPrivilege", "freeTimeTrialPrivilege"] {
            if let privilege = first[key] as? [String: Any],
               (privilege["resConsumable"] as? NSNumber)?.boolValue == true {
                return true
            }
        }
        return false
    }

    /// 播放地址条目 -> (地址, 音质文字, 扩展名);试听/无地址返回 nil
    private static func neteasePlayable(
        _ first: [String: Any]) -> (URL, String, String)? {
        if neteaseIsTrial(first) { return nil }
        guard let urlString = first["url"] as? String, !urlString.isEmpty,
              let stream = URL(string: urlString) else { return nil }
        let type = (first["type"] as? String)?.lowercased() ?? "mp3"
        let ext = ["flac", "mp3", "m4a"].contains(type) ? type : "mp3"
        let level = (first["level"] as? String) ?? ""
        let actualBr = Int(num(first["br"])) / 1000
        let label: String
        switch level {
        case "hires": label = "网易云 · Hi-Res"
        case "lossless": label = "网易云 · 无损FLAC"
        case "exhigh": label = "网易云 · 320kbps"
        case "standard": label = "网易云 · 128kbps"
        default:
            if ext == "flac" {
                label = "网易云 · 无损FLAC"
            } else {
                label = "网易云 · \(actualBr > 0 ? actualBr : 128)kbps"
            }
        }
        return (stream, label, ext)
    }

    private static func qqStreamURL(mid: String) async throws -> (URL, String, String) {
        // 登录后带会员 cookie,音质优先 FLAC(F000),再降 320k/128k;
        // 未登录保持原样(M800/M500,VIP 歌 purl 为空播不了)
        let loggedIn = await QQMusicStore.shared.isLoggedIn
        let tiers: [(String, String, String)] = loggedIn
            ? [("F000", "QQ音乐 · FLAC", "flac"),
               ("M800", "QQ音乐 · 320kbps", "mp3"),
               ("M500", "QQ音乐 · 128kbps", "mp3")]
            : [("M800", "QQ音乐 · 320kbps", "mp3"),
               ("M500", "QQ音乐 · 128kbps", "mp3")]
        for (prefix, label, ext) in tiers {
            if let url = await qqVKeyURL(mid: mid,
                                         filename: "\(prefix)\(mid).\(ext)") {
                return (url, label, ext)
            }
        }
        throw MultiSourceError.unplayable(
            loggedIn ? "QQ音乐 VIP/无版权(或登录已过期,请到设置重新扫码)"
                     : "QQ音乐 VIP/无版权")
    }

    private static func qqVKeyURL(mid: String, filename: String) async -> URL? {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (cookie, uin, musicKey) = await MainActor.run {
            (QQMusicStore.shared.cookieHeader,
             QQMusicStore.shared.uin,
             QQMusicStore.shared.musicKey)
        }
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        let guid = String(Int.random(in: 100_000_000...999_999_999))
        let body: [String: Any] = [
            "req_0": [
                "module": "vkey.GetVkeyServer",
                "method": "CgiGetVkey",
                "param": [
                    "guid": guid,
                    "songmid": [mid],
                    "songtype": [0],
                    "uin": uin.isEmpty ? "0" : uin,
                    "loginflag": 1,
                    "platform": "20",
                    "filename": [filename],
                ],
            ],
            "comm": QQDevice.comm(uin: uin, authst: musicKey),
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let dict = await fetchJSON(request),
              let req = dict["req_0"] as? [String: Any] else { return nil }
        // 明确报登录失效(常见 code: 1000/104003 等非 0 且无 data)时
        // 标记设置页提示重新扫码;普通无版权 purl 为空不误报
        let reqCode = Int(num(req["code"]))
        if cookie != nil, reqCode != 0 {
            QQMusicStore.shared.markNeedsRelogin()
        }
        guard let data = req["data"] as? [String: Any],
              let sip = (data["sip"] as? [String])?.first, !sip.isEmpty,
              let infos = data["midurlinfo"] as? [[String: Any]],
              let purl = infos.first?["purl"] as? String, !purl.isEmpty
        else { return nil }
        return URL(string: sip + purl)
    }

    private static func kugouStreamURL(hash: String,
                                       albumId: String?) async throws -> (URL, String, String) {
        // 主接口:wwwapi play/getdata
        let albumParam = albumId.map { "&album_id=\($0)" } ?? ""
        let url = "https://wwwapi.kugou.com/yy/index.php?r=play/getdata"
            + "&hash=\(hash)\(albumParam)&mid=\(hash)&platid=4"
        if let dict = await getJSON(url, referer: "https://www.kugou.com/"),
           let data = dict["data"] as? [String: Any],
           let playURL = data["play_url"] as? String, !playURL.isEmpty,
           let stream = URL(string: playURL) {
            let br = Int(num(data["bit_rate"]))
            return (stream, "酷狗 · \(br > 0 ? br : 128)kbps", "mp3")
        }
        // 兜底:trackercdn,key = md5(hash + "kgcloudv2")
        let key = QobuzAPI.md5Hex(hash + "kgcloudv2")
        let tracker = "https://trackercdn.kugou.com/i/v2/?key=\(key)&hash=\(hash)"
            + "&appid=1005&pid=2&cmd=25&behavior=play\(albumParam)"
        if let dict = await getJSON(tracker, referer: "https://www.kugou.com/"),
           let urls = dict["url"] as? [String],
           let first = urls.first, !first.isEmpty,
           let stream = URL(string: first) {
            let br = Int(num(dict["bitRate"]))
            return (stream, "酷狗 · \(br > 0 ? br : 128)kbps", "mp3")
        }
        throw MultiSourceError.unplayable("酷狗 VIP/无版权")
    }

    private static func miguStreamURL(contentId: String) async throws -> (URL, String, String) {
        // listen-url:toneFlag SQ(无损)/HQ(320)/PQ(128) 依次降档,
        // 无账号时 SQ/HQ 常被拒,能拿到哪档算哪档
        for (tone, label, ext) in [("SQ", "咪咕 · 无损", "flac"),
                                   ("HQ", "咪咕 · 320kbps", "mp3"),
                                   ("PQ", "咪咕 · 128kbps", "mp3")] {
            let url = "https://app.c.nf.migu.cn/MIGUM2.0/strategy/listen-url/v2.2"
                + "?netType=01&resourceType=E&songId=\(contentId)"
                + "&toneFlag=\(tone)&userId=&ua=Android_migu&version=5.0.1"
                + "&channel=0146951"
            guard let urlObj = URL(string: url) else { continue }
            var request = URLRequest(url: urlObj)
            request.setValue("https://music.migu.cn/", forHTTPHeaderField: "Referer")
            request.setValue("0146951", forHTTPHeaderField: "channel")
            guard let dict = await fetchJSON(request),
                  let data = dict["data"] as? [String: Any] else { continue }
            let urlString = (data["url"] as? String)
                ?? (data["playUrl"] as? String) ?? ""
            guard !urlString.isEmpty,
                  let stream = URL(string: urlString.replacingOccurrences(
                    of: "http://", with: "https://")) else { continue }
            // 实际扩展名以地址为准,防 SQ 拿到 mp3 却存成 .flac
            let realExt = stream.pathExtension.lowercased()
            return (stream, label,
                    ["mp3", "flac", "m4a"].contains(realExt) ? realExt : ext)
        }
        throw MultiSourceError.unplayable("咪咕 VIP/无版权")
    }

    // MARK: 歌词(下载落库时顺手存同名 .lrc,拿不到静默)

    static func lyrics(for track: Track) async -> String? {
        guard let sourceId = track.sourceId else { return nil }
        switch track.effectiveSource {
        case .netease:
            let url = "https://music.163.com/api/song/lyric"
                + "?id=\(sourceId)&lv=1&kv=1&tv=-1"
            guard let dict = await neteaseGetJSON(url),
                  let lrc = dict["lrc"] as? [String: Any],
                  let text = lrc["lyric"] as? String, !text.isEmpty
            else { return nil }
            return text
        case .qq:
            let url = "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg"
                + "?songmid=\(sourceId)&format=json&nobase64=1"
            guard let dict = await qqGetJSON(url),
                  let text = dict["lyric"] as? String, !text.isEmpty
            else { return nil }
            return text
        case .kugou:
            let albumParam = track.sourceExtra.map { "&album_id=\($0)" } ?? ""
            let url = "https://wwwapi.kugou.com/yy/index.php?r=play/getdata"
                + "&hash=\(sourceId)\(albumParam)&mid=\(sourceId)&platid=4"
            guard let dict = await getJSON(url, referer: "https://www.kugou.com/"),
                  let data = dict["data"] as? [String: Any],
                  let text = data["lyrics"] as? String, !text.isEmpty
            else { return nil }
            return text
        case .subsonic:
            // 服务器自带歌词(同步歌词优先),没有靠联网补全
            return await SubsonicService.lyrics(for: track)
        case .migu, .local, .qobuz:
            // 咪咕歌词接口不稳定,靠播放器联网补全(LRCLIB/网易/QQ)兜底
            return nil
        }
    }
}

// MARK: - 多音源下载/缓存 store
//
// 和 Qobuz 一样的边听三模式落点:下载进 Music 库 / 缓存进 Cache /
// 纯流不存。索引按「音源:id」存,和 Qobuz 的索引分开文件,
// 已下载标记互不干扰。手动下载按钮始终进库。

@MainActor
final class MultiSourceStore: ObservableObject {
    @Published var downloadedKeys: Set<String> = []
    @Published var downloadFinishedCount = 0
    @Published private(set) var states: [String: QDownloadState] = [:]
    @Published var errorMessage: String?

    private var downloadedFiles: [String: String] = [:]
    private var cachedFiles: [String: String] = [:]
    private var fractions: [String: Double] = [:]
    private var handlers: [String: [(URL?) -> Void]] = [:]

    private struct Job {
        let track: Track
        let cacheOnly: Bool
    }
    private var pending: [Job] = []
    private var isProcessing = false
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
    func cacheTrack(_ track: Track, mode: StreamCacheMode, priority: Bool,
                    completion: @escaping (URL?) -> Void) {
        let key = track.id
        if let local = localFileURL(key: key) {
            completion(local)
            return
        }
        guard mode != .streamOnly else { return }
        handlers[key, default: []].append(completion)
        enqueue(Job(track: track, cacheOnly: mode == .cache), priority: priority)
    }

    /// 手动点下载按钮:始终进音乐库
    func downloadSingle(_ track: Track) {
        let key = track.id
        if isDownloaded(key: key) { return }
        enqueue(Job(track: track, cacheOnly: false), priority: false)
    }

    private func enqueue(_ job: Job, priority: Bool) {
        let key = job.track.id
        if states[key] == .pending || states[key] == .downloading {
            if priority, let idx = pending.firstIndex(where: { $0.track.id == key }),
               idx > 0 {
                let item = pending.remove(at: idx)
                pending.insert(item, at: 0)
            }
            return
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
            do {
                let dest = try await download(job)
                record(key: key, fileURL: dest, cacheOnly: job.cacheOnly)
                states[key] = .done
                fractions[key] = 1
                if !job.cacheOnly {
                    downloadFinishedCount += 1
                }
                fireHandlers(key: key, url: dest)
            } catch {
                states[key] = .failed
                let hadHandlers = handlers[key] != nil
                fireHandlers(key: key, url: nil)
                if !hadHandlers {
                    // 手动下载失败才弹提示;边听缓存失败由播放引擎处理
                    if job.track.effectiveSource == .subsonic {
                        errorMessage = "「\(job.track.title)」从私人服务器下不下来,"
                            + "检查服务器开着没、网络通不通。"
                    } else {
                        errorMessage = "「\(job.track.title)」在\(job.track.effectiveSource.label)"
                            + "下不下来,可能是 VIP 或无版权。"
                    }
                }
            }
        }
        isProcessing = false
    }

    private func fireHandlers(key: String, url: URL?) {
        let list = handlers.removeValue(forKey: key) ?? []
        for handler in list { handler(url) }
    }

    private func download(_ job: Job) async throws -> URL {
        let (streamURL, _, ext) = try await MultiSourceService.streamURL(for: job.track)
        let folder = job.cacheOnly ? cacheURL : musicURL
        let name = "\(clean(job.track.artist)) - \(clean(job.track.title)).\(ext)"
        let dest = folder.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try await downloadFile(from: streamURL, to: dest, key: job.track.id)
            // 校验真是音频文件:防把 404 错误页/VIP 提示页存成歌
            guard Self.looksLikeAudio(dest) else {
                try? FileManager.default.removeItem(at: dest)
                throw MultiSourceError.unplayable("下载到的不是音频")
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

    /// 带进度的单次下载(复用 Qobuz 的下载 delegate)
    private func downloadFile(from url: URL, to dest: URL, key: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = QDownloadDelegate()
            let session = URLSession(configuration: .default,
                                     delegate: delegate, delegateQueue: nil)
            activeSession = session
            delegate.onProgress = { [weak self] written, expected, _ in
                Task { @MainActor in
                    guard let self, expected > 0 else { return }
                    self.fractions[key] = Double(written) / Double(expected)
                }
            }
            delegate.onFinish = { [weak self] location in
                do {
                    try FileManager.default.moveItem(at: location, to: dest)
                    Task { @MainActor in self?.activeSession = nil }
                    cont.resume()
                } catch {
                    Task { @MainActor in self?.activeSession = nil }
                    cont.resume(throwing: error)
                }
            }
            delegate.onError = { [weak self] error in
                Task { @MainActor in self?.activeSession = nil }
                cont.resume(throwing: error)
            }
            session.downloadTask(with: url).resume()
        }
    }
}

// MARK: - 多音源搜索结果行

/// 网易云/QQ/酷狗搜索结果行:封面 + 歌名歌手 + 音质标签 + 下载按钮。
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
            // 音质小标签(VIP 的标红提醒播不了的可能性)
            Text(item.qualityLabel)
                .font(.caption2.bold())
                .foregroundStyle(item.qualityLabel.contains("VIP")
                    ? Color.red : Theme.accent)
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
