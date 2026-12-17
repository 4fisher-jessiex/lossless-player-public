import Foundation
import SwiftUI

// MARK: - QQ 音乐会员扫码登录(微信 / QQ 双通道,弹窗顶部切换,默认微信)
//
// 微信链路(和 QQ 音乐网页版微信登录同一条):
// 1. open.weixin.qq.com/connect/qrconnect(appid=wx48db31d50e334801,
//    QQ 音乐网页版的微信 appid,scope=snsapi_login,
//    redirect_uri 回 y.qq.com/portal/wx_redirect.html)拿页面里的 uuid,
//    二维码图取 open.weixin.qq.com/connect/qrcode/<uuid>
// 2. 长轮询 lp.open.weixin.qq.com/connect/l/qrconnect?uuid=...:
//    408 等待扫码 / 404 已扫码待确认 / 405 成功带 wx_code /
//    402 过期 / 403 取消
// 3. u.y.qq.com musicu.fcg music.login.LoginServer.Login
//    (param {code, strAppid},comm tmeLoginType=1)换 musickey;
//    账号 id 必须用 str_musicid(19 位,musicid 数字会丢精度),
//    cookie 写 wxuin/uin=str_musicid、qm_keyst/qqmusic_key=musickey、
//    euin=encryptUin
//
// QQ 链路(和 QQ 音乐网页版 QQ 登录同一条):
// 1. ssl.ptlogin2.qq.com/ptqrshow 拿二维码图 + qrsig cookie
// 2. 轮询 ptqrlogin(hash33(qrsig) 作 ptqrtoken):
//    66 等待扫码 / 67 已扫码待确认 / 65 二维码过期 / 0 成功
// 3. 跟 jumpUrl(check_sig)拿 uin/skey/p_skey,graph.qq.com
//    oauth2.0/authorize 换 code,再 musicu.fcg
//    QQConnectLogin.LoginServer/QQLogin 用 code 换 musickey
//
// 两条链登录态都存钥匙串(含登录方式),重启自动恢复;
// vkey/搜索/歌词请求带 cookie,VIP 歌拿会员播放地址。
// 过期时提示重新扫码。
//
// 机型写死 iPhone 16 Pro:QQ 会识别机型,所有相关请求
// (微信扫码/QQ 扫码/搜索/vkey/歌词)的 UA 和设备参数统一从
// QQDevice 取,全工程只定义这一处,别在别处再拼 UA。

/// 登录方式:微信扫码 / QQ 扫码
enum QQLoginMethod: String, CaseIterable, Identifiable {
    case wechat
    case qq

    var id: String { rawValue }
    var label: String {
        switch self {
        case .wechat: return "微信扫码"
        case .qq: return "QQ扫码"
        }
    }
}

/// QQ 相关请求统一机型:iPhone 16 Pro 写死,不读真机型号
enum QQDevice {
    static let modelName = "iPhone 16 Pro"
    /// iPhone 16 Pro 的机型标识
    static let modelIdentifier = "iPhone17,1"
    static let systemVersion = "18_5"
    /// 登录/搜索/歌词用的 Safari UA(iPhone 16 Pro + iOS 18.5)
    static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS \(systemVersion) like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 "
        + "Mobile/15E148 Safari/604.1"
    /// vkey 等 musicu 接口的 comm 设备参数,机型同样写死。
    /// uin 用字符串:微信登录的 str_musicid 有 19 位,Int 会溢出丢精度。
    /// tmeLoginType:微信换 key 时传 1,其余请求不传。
    static func comm(uin: String, authst: String?,
                     tmeLoginType: Int? = nil) -> [String: Any] {
        var comm: [String: Any] = [
            "uin": uin.isEmpty ? "0" : uin,
            "format": "json",
            "ct": 24,
            "cv": 0,
            "platform": "iphone",
            "deviceModel": modelIdentifier,
            "deviceName": modelName,
            "osVersion": systemVersion.replacingOccurrences(of: "_", with: "."),
        ]
        if let authst, !authst.isEmpty {
            comm["authst"] = authst
        }
        if let tmeLoginType {
            comm["tmeLoginType"] = tmeLoginType
        }
        return comm
    }
}

// MARK: - 钥匙串(cookie 存这里,重装也不丢)

enum QQKeychain {
    static let service = "com.losslessplayer.app.qqmusic"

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

// MARK: - 登录态 store(单例:静态服务层 MultiSource 也要读 cookie)

@MainActor
final class QQMusicStore: ObservableObject {
    static let shared = QQMusicStore()

    @Published private(set) var uin: String = ""
    @Published private(set) var nickname: String = ""
    /// 当前登录方式(微信/QQ),已登录状态展示用;未登录为 nil
    @Published private(set) var loginMethod: QQLoginMethod?
    /// vkey 明确报登录失效时置 true,设置页提示重新扫码
    @Published var needsRelogin = false

    /// 全部 cookie(name -> value),含 uin/wxuin/qm_keyst/qqmusic_key 等
    private(set) var cookies: [String: String] = [:]

    var isLoggedIn: Bool {
        !uin.isEmpty && (cookies["qm_keyst"] != nil
                         || cookies["qqmusic_key"] != nil
                         || cookies["p_skey"] != nil)
    }

    var displayName: String {
        if !nickname.isEmpty { return nickname }
        // 微信登录的 str_musicid 是 19 位长串,别直接展示
        if uin.isEmpty || uin.count > 12 { return "QQ 音乐" }
        return "QQ \(uin)"
    }

    /// 「微信扫码登录」/「QQ扫码登录」,未登录返回空串
    var loginMethodText: String {
        guard isLoggedIn, let loginMethod else { return "" }
        return "\(loginMethod.label)登录"
    }

    /// 给请求头用的 Cookie 串;未登录返回 nil
    var cookieHeader: String? {
        guard isLoggedIn else { return nil }
        return cookies
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    var musicKey: String? {
        cookies["qm_keyst"] ?? cookies["qqmusic_key"]
    }

    private init() {
        if let json = QQKeychain.load("cookies"),
           let data = json.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data)
               as? [String: String] {
            cookies = dict
        }
        uin = QQKeychain.load("uin") ?? ""
        nickname = QQKeychain.load("nickname") ?? ""
        if let raw = QQKeychain.load("loginMethod") {
            loginMethod = QQLoginMethod(rawValue: raw)
        }
    }

    func saveLogin(cookies newCookies: [String: String],
                   uin newUin: String, nickname newNickname: String,
                   method: QQLoginMethod) {
        cookies = newCookies
        uin = newUin
        nickname = newNickname
        loginMethod = method
        needsRelogin = false
        if let data = try? JSONSerialization.data(withJSONObject: newCookies),
           let json = String(data: data, encoding: .utf8) {
            QQKeychain.save(json, for: "cookies")
        }
        QQKeychain.save(uin, for: "uin")
        QQKeychain.save(method.rawValue, for: "loginMethod")
        if nickname.isEmpty {
            QQKeychain.delete("nickname")
        } else {
            QQKeychain.save(nickname, for: "nickname")
        }
    }

    func logout() {
        cookies = [:]
        uin = ""
        nickname = ""
        loginMethod = nil
        needsRelogin = false
        QQKeychain.delete("cookies")
        QQKeychain.delete("uin")
        QQKeychain.delete("nickname")
        QQKeychain.delete("loginMethod")
    }

    /// vkey 报登录失效时由服务层调用(可在任意线程调)
    nonisolated func markNeedsRelogin() {
        Task { @MainActor in
            if self.isLoggedIn { self.needsRelogin = true }
        }
    }
}

// MARK: - 扫码登录服务(微信 / QQ 双通道,切换即取消另一条轮询)

enum QQLoginStatus: Equatable {
    case loading          // 正在拿二维码
    case waitingScan      // 等待扫码
    case scanned          // 已扫码,待手机确认
    case expired          // 二维码过期(自动刷新中)
    case exchanging       // 已确认,换取登录态中
    case success
    case failed(String)

    func text(method: QQLoginMethod) -> String {
        switch self {
        case .loading: return "正在生成二维码…"
        case .waitingScan:
            return method == .wechat
                ? "用微信「扫一扫」扫码登录"
                : "用手机 QQ「扫一扫」扫码登录"
        case .scanned: return "已扫码,请在手机上确认登录"
        case .expired: return "二维码已过期,正在刷新…"
        case .exchanging: return "登录成功,正在换取会员登录态…"
        case .success: return "登录成功"
        case .failed(let message): return message
        }
    }
}

@MainActor
final class QQQRLoginModel: ObservableObject {
    @Published var qrImage: UIImage?
    @Published var status: QQLoginStatus = .loading
    /// 当前通道,默认微信;切换走 switchMethod,会取消旧轮询
    @Published private(set) var method: QQLoginMethod = .wechat

    private var pollTask: Task<Void, Never>?
    /// 切换代数:旧轮询即使没及时取消,也不许再回写界面/登录态
    private var generation = 0
    /// 登录全程手工维护 cookie(URLSession 不自动存,免得串号)
    private var jar: [String: String] = [:]
    private var nickname = ""

    // 微信:QQ 音乐网页版的微信开放平台 appid
    private static let wxAppId = "wx48db31d50e334801"
    // QQ:ptlogin appid / daid / QQ 音乐第三方 appid
    private static let qqAppId = "716027609"
    private static let qqDaid = "383"
    private static let qqThirdAid = "100497308"

    func start() {
        pollTask?.cancel()
        pollTask = nil
        generation &+= 1
        let gen = generation
        let current = method
        pollTask = Task { @MainActor in
            // 延迟一帧再启动:切换发生在 Picker 的视图更新里,
            // 立刻改 @Published / 发请求容易和 SwiftUI 更新重入。
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled, gen == self.generation else { return }
            await self.run(method: current, generation: gen)
        }
    }

    /// 切换扫码方式:先停旧轮询,状态修改推迟到下一轮 runloop,
    /// 不在 Picker 的视图更新过程中同步改 @Published。
    /// 待切换的目标通道(快速来回切换时以最后一次为准)
    private var pendingMethod: QQLoginMethod?

    func switchMethod(_ newMethod: QQLoginMethod) {
        guard newMethod != (pendingMethod ?? method) else { return }
        pendingMethod = newMethod
        pollTask?.cancel()
        pollTask = nil
        generation &+= 1
        DispatchQueue.main.async { [weak self] in
            guard let self, let target = self.pendingMethod else { return }
            self.pendingMethod = nil
            guard target != self.method else { return }
            self.method = target
            self.qrImage = nil
            self.status = .loading
            self.start()
        }
    }

    func stop() {
        pendingMethod = nil
        generation &+= 1
        pollTask?.cancel()
        pollTask = nil
    }

    /// 当前代数是否仍有效(旧轮询/旧请求回来时先查这个再回写)
    private func isCurrent(_ gen: Int) -> Bool {
        gen == generation && !Task.isCancelled
    }

    private enum PollOutcome {
        case expired
        case confirmed(String) // 微信:wx_code;QQ:check_sig jumpUrl
        case cancelled
        case failed(String)
    }

    private func run(method: QQLoginMethod, generation gen: Int) async {
        while !Task.isCancelled, gen == generation {
            status = .loading
            jar = [:]
            nickname = ""
            let challenge: String?
            switch method {
            case .wechat: challenge = await fetchWeChatQRCode(generation: gen)
            case .qq: challenge = await fetchQQQRCode(generation: gen)
            }
            guard !Task.isCancelled, gen == generation else { return }
            guard let challenge else {
                status = .failed("二维码获取失败,检查网络后重试")
                return
            }
            status = .waitingScan
            let outcome: PollOutcome
            switch method {
            case .wechat: outcome = await pollWeChat(uuid: challenge, generation: gen)
            case .qq: outcome = await pollQQ(qrsig: challenge, generation: gen)
            }
            guard !Task.isCancelled, gen == generation else { return }
            switch outcome {
            case .expired:
                status = .expired
                qrImage = nil
                try? await Task.sleep(nanoseconds: 800_000_000)
                continue // 自动刷新二维码
            case .confirmed(let payload):
                status = .exchanging
                let ok: Bool
                switch method {
                case .wechat: ok = await exchangeWeChat(code: payload, generation: gen)
                case .qq: ok = await exchangeQQ(jumpURL: payload, generation: gen)
                }
                guard !Task.isCancelled, gen == generation else { return }
                status = ok ? .success
                    : .failed("换取登录态失败,请重新扫码")
                return
            case .cancelled:
                return
            case .failed(let message):
                status = .failed(message)
                return
            }
        }
    }

    // MARK: 微信第一步:qrconnect 页面取 uuid + 二维码图

    private func fetchWeChatQRCode(generation gen: Int) async -> String? {
        let redirectURI = "https://y.qq.com/portal/wx_redirect.html"
            + "?login_type=2&surl=https://y.qq.com/"
        let encodedRedirect = redirectURI.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? redirectURI
        let href = "https://y.qq.com/mediastyle/music_v17/src/css/"
            + "popup_wechat.css#wechat_redirect"
        let encodedHref = href.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? href
        let urlString = "https://open.weixin.qq.com/connect/qrconnect"
            + "?appid=\(Self.wxAppId)&redirect_uri=\(encodedRedirect)"
            + "&response_type=code&scope=snsapi_login&state=STATE"
            + "&href=\(encodedHref)"
        guard let (data, response) = await rawRequest(
            urlString, referer: "https://open.weixin.qq.com/"),
              response.statusCode == 200 else { return nil }
        absorbCookies(from: response)
        let html = String(data: data, encoding: .utf8) ?? ""
        guard let uuid = Self.extractWeChatUUID(html) else { return nil }
        // 二维码图:open.weixin.qq.com/connect/qrcode/<uuid>
        if let (imageData, imageResponse) = await rawRequest(
            "https://open.weixin.qq.com/connect/qrcode/\(uuid)",
            referer: "https://open.weixin.qq.com/"),
           imageResponse.statusCode == 200,
           imageData.count > 0, imageData.count < 2_000_000,
           let image = UIImage(data: imageData) {
            if gen == generation { qrImage = image }
        } else if let image = Self.makeQRCode(
            "https://open.weixin.qq.com/connect/confirm?uuid=\(uuid)") {
            // 图拿不到就本地生成(二维码里编的就是 confirm 地址)
            if gen == generation { qrImage = image }
        } else {
            return nil
        }
        return uuid
    }

    // MARK: 微信第二步:长轮询扫码状态

    private func pollWeChat(uuid: String, generation gen: Int) async -> PollOutcome {
        while isCurrent(gen) {
            let stamp = Self.millisSince1970()
            let urlString = "https://lp.open.weixin.qq.com/connect/l/qrconnect"
                + "?uuid=\(uuid)&_=\(stamp)"
            // 长轮询:服务端会挂住约 15 秒才回 408,超时按还在等处理
            if let (data, response) = await rawRequest(
                urlString, referer: "https://open.weixin.qq.com/",
                timeout: 30) {
                if isCurrent(gen) { absorbCookies(from: response) }
                let text = String(data: data, encoding: .utf8) ?? ""
                // window.wx_errcode=405;window.wx_code='xxx';
                if let (errcode, wxCode) = Self.parseWeChatPoll(text) {
                    switch errcode {
                    case 408:
                        if isCurrent(gen) { status = .waitingScan }
                    case 404:
                        if isCurrent(gen) { status = .scanned }
                    case 402:
                        return .expired
                    case 403:
                        return .failed("已取消登录,请重新扫码")
                    case 405:
                        if !wxCode.isEmpty {
                            return .confirmed(wxCode)
                        }
                    default:
                        break
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return .cancelled
    }

    // MARK: 微信第三步:code 换 musickey

    private func exchangeWeChat(code: String, generation gen: Int) async -> Bool {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")
        else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !jar.isEmpty {
            request.setValue(cookieString(), forHTTPHeaderField: "Cookie")
        }
        let body: [String: Any] = [
            "comm": QQDevice.comm(uin: "0", authst: nil, tmeLoginType: 1),
            "req_1": [
                "module": "music.login.LoginServer",
                "method": "Login",
                "param": ["code": code, "strAppid": Self.wxAppId],
            ],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = await rawRequest(request, follow: false)
        else { return false }
        absorbCookies(from: response)
        guard let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let req = dict["req_1"] as? [String: Any],
              let payload = req["data"] as? [String: Any],
              let musicKey = payload["musickey"] as? String,
              !musicKey.isEmpty else { return false }
        // 账号 id 用 str_musicid(19 位);musicid 数字会丢精度,不能用
        let musicId = (payload["str_musicid"] as? String)
            ?? (payload["uin"] as? String) ?? ""
        guard !musicId.isEmpty else { return false }
        jar["wxuin"] = musicId
        jar["uin"] = musicId
        jar["qm_keyst"] = musicKey
        jar["qqmusic_key"] = musicKey
        if let euin = payload["encryptUin"] as? String, !euin.isEmpty {
            jar["euin"] = euin
        }
        // 刷新凭证一并存下,以后过期刷新用得上
        for key in ["refresh_token", "refresh_key", "unionid", "openid"] {
            if let value = payload[key] as? String, !value.isEmpty {
                jar[key] = value
            }
        }
        nickname = (payload["nick"] as? String)
            ?? (payload["nickname"] as? String) ?? ""
        guard isCurrent(gen) else { return false }
        QQMusicStore.shared.saveLogin(cookies: jar, uin: musicId,
                                      nickname: nickname, method: .wechat)
        return true
    }

    // MARK: QQ 第一步:拿二维码

    private func fetchQQQRCode(generation gen: Int) async -> String? {
        let t = String(Double.random(in: 0..<1))
        let urlString = "https://ssl.ptlogin2.qq.com/ptqrshow"
            + "?appid=\(Self.qqAppId)&e=2&l=M&s=3&d=72&v=4&t=\(t)"
            + "&daid=\(Self.qqDaid)&pt_3rd_aid=\(Self.qqThirdAid)"
        guard let (data, response) = await rawRequest(urlString),
              response.statusCode == 200,
              data.count > 0, data.count < 2_000_000,
              let image = UIImage(data: data) else { return nil }
        absorbCookies(from: response)
        guard let qrsig = jar["qrsig"], !qrsig.isEmpty else { return nil }
        if gen == generation { qrImage = image }
        return qrsig
    }

    // MARK: QQ 第二步:轮询扫码状态

    private func pollQQ(qrsig: String, generation gen: Int) async -> PollOutcome {
        let token = Self.hash33(qrsig)
        while isCurrent(gen) {
            let action = "0-0-\(Self.millisSince1970())"
            let urlString = "https://ssl.ptlogin2.qq.com/ptqrlogin"
                + "?u1=https%3A%2F%2Fgraph.qq.com%2Foauth2.0%2Flogin_jump"
                + "&ptqrtoken=\(token)&ptredirect=0&h=1&t=1&g=1&from_ui=1"
                + "&ptlang=2052&action=\(action)&js_ver=24082715&js_type=1"
                + "&login_sig=&pt_uistyle=40&aid=\(Self.qqAppId)"
                + "&daid=\(Self.qqDaid)&pt_3rd_aid=\(Self.qqThirdAid)&"
            if let (data, response) = await rawRequest(
                urlString, referer: "https://xui.ptlogin2.qq.com/") {
                if isCurrent(gen) { absorbCookies(from: response) }
                let text = String(data: data, encoding: .utf8) ?? ""
                // ptuiCB('66','0','','0','二维码未失效。(...)','')
                let fields = Self.parsePtuiCB(text)
                switch fields.first {
                case "66":
                    if isCurrent(gen) { status = .waitingScan }
                case "67":
                    if isCurrent(gen) { status = .scanned }
                case "65":
                    return .expired
                case "0":
                    if isCurrent(gen), fields.count > 5 {
                        nickname = fields[5]
                    }
                    let jump = fields.count > 2 ? fields[2] : ""
                    return .confirmed(jump)
                case "68":
                    return .failed("已取消登录,请重新扫码")
                default:
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return .cancelled
    }

    // MARK: QQ 第三步:check_sig + OAuth code + 换 musickey

    private func exchangeQQ(jumpURL: String, generation gen: Int) async -> Bool {
        // 3a. 跟 check_sig 跳转,拿 uin/skey/p_skey
        if !jumpURL.isEmpty {
            await followRedirects(jumpURL)
        }
        var uin = (jar["uin"] ?? "").filter(\.isNumber)
        // 3b. OAuth 授权换 code(不跟跳转,从 Location 里取)
        var code: String?
        let redirectURI = "https://y.qq.com/portal/wx_redirect.html"
            + "?login_type=1&surl=https://y.qq.com/"
        let encodedRedirect = redirectURI.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? redirectURI
        let authorize = "https://graph.qq.com/oauth2.0/authorize"
            + "?response_type=code&client_id=\(Self.qqThirdAid)"
            + "&redirect_uri=\(encodedRedirect)&state=state&display=pc"
        if let (data, response) = await rawRequest(
            authorize, referer: "https://graph.qq.com/", follow: false) {
            absorbCookies(from: response)
            let location = response.value(forHTTPHeaderField: "Location") ?? ""
            code = Self.queryValue("code", in: location)
                ?? Self.queryValue("code", in: String(data: data, encoding: .utf8) ?? "")
        }
        // 3c. 用 code 换 musickey(qm_keyst)
        if let code, !code.isEmpty {
            if let (musicId, musicKey, nick) = await exchangeQQMusicKey(code: code) {
                if uin.isEmpty { uin = musicId }
                jar["qm_keyst"] = musicKey
                jar["qqmusic_key"] = musicKey
                if nickname.isEmpty { nickname = nick }
            }
        }
        // 3d. 兜底:访问 y.qq.com 首页,有些情况下 Set-Cookie 直接给 qm_keyst
        if jar["qm_keyst"] == nil {
            await followRedirects("https://y.qq.com/")
        }
        if uin.isEmpty {
            uin = (jar["uin"] ?? "").filter(\.isNumber)
        }
        guard !uin.isEmpty,
              jar["qm_keyst"] != nil || jar["p_skey"] != nil else {
            return false
        }
        jar["uin"] = "o\(uin)"
        // 昵称没拿到就查一次资料页(拿不到不挡登录)
        if nickname.isEmpty {
            nickname = await fetchNickname(uin: uin) ?? ""
        }
        guard isCurrent(gen) else { return false }
        QQMusicStore.shared.saveLogin(cookies: jar, uin: uin,
                                      nickname: nickname, method: .qq)
        return true
    }

    private func exchangeQQMusicKey(code: String) async -> (String, String, String)? {
        guard let url = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !jar.isEmpty {
            request.setValue(cookieString(), forHTTPHeaderField: "Cookie")
        }
        let body: [String: Any] = [
            "comm": QQDevice.comm(uin: (jar["uin"] ?? "").filter(\.isNumber),
                                  authst: nil),
            "req": [
                "module": "QQConnectLogin.LoginServer",
                "method": "QQLogin",
                "param": ["code": code],
            ],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = await rawRequest(request, follow: false)
        else { return nil }
        absorbCookies(from: response)
        guard let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let req = dict["req"] as? [String: Any],
              let payload = req["data"] as? [String: Any],
              let musicKey = (payload["musickey"] as? String)
                ?? (payload["musicKey"] as? String),
              !musicKey.isEmpty else { return nil }
        let musicId = (payload["str_musicid"] as? String)
            ?? (payload["musicid"] as? NSNumber)?.stringValue
            ?? (payload["musicid"] as? String) ?? ""
        let nick = (payload["nick"] as? String)
            ?? (payload["nickname"] as? String) ?? ""
        return (musicId.filter(\.isNumber), musicKey, nick)
    }

    private func fetchNickname(uin: String) async -> String? {
        let urlString = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg"
            + "?cid=205360838&userid=\(uin)&reqfrom=1&reqtype=0&format=json"
        guard let (data, _) = await rawRequest(
            urlString, referer: "https://y.qq.com/"),
              let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any],
              let payload = dict["data"] as? [String: Any] else { return nil }
        if let creator = payload["creator"] as? [String: Any],
           let nick = creator["nick"] as? String, !nick.isEmpty {
            return nick
        }
        return payload["nick"] as? String
    }

    // MARK: 请求工具(手工 cookie 罐 + 可控跳转)

    private func cookieString() -> String {
        jar.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    private func absorbCookies(from response: HTTPURLResponse) {
        guard let header = response.value(forHTTPHeaderField: "Set-Cookie"),
              header.count < 65_536 else { return }
        // Set-Cookie 可能多条拼在一起,按 ", 名=" 切分再逐条取首段
        for part in Self.splitSetCookie(header) {
            let pair = part.split(separator: ";").first ?? ""
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2, let rawName = kv.first,
                  let rawValue = kv.last else { continue }
            let name = rawName.trimmingCharacters(in: .whitespaces)
            let value = rawValue.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !value.isEmpty, value != "deleted" {
                jar[name] = value
            }
        }
    }

    private static func splitSetCookie(_ header: String) -> [String] {
        // expires=Wed, 21 Oct ... 里的逗号不能切;只在 ", xxx=" 处切
        var parts: [String] = []
        var current = ""
        let chars = Array(header.prefix(65_536))
        var i = 0
        while i < chars.count {
            if chars[i] == ",", i + 2 < chars.count, chars[i + 1] == " " {
                // 向后看是否像 "name=" 形状
                var j = i + 2
                var name = ""
                while j < chars.count, chars[j] != "=", chars[j] != ";",
                      chars[j] != " ", name.count < 40 {
                    name.append(chars[j])
                    j += 1
                }
                if j < chars.count, chars[j] == "=", !name.isEmpty {
                    parts.append(current)
                    current = ""
                    i += 2
                    continue
                }
            }
            current.append(chars[i])
            i += 1
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private func followRedirects(_ urlString: String) async {
        var current = urlString
        for _ in 0..<6 {
            guard let (_, response) = await rawRequest(current, follow: false)
            else { return }
            absorbCookies(from: response)
            guard (300..<400).contains(response.statusCode),
                  let location = response.value(forHTTPHeaderField: "Location"),
                  !location.isEmpty else { return }
            if location.hasPrefix("http") {
                current = location
            } else if let base = URL(string: current),
                      let next = URL(string: location, relativeTo: base) {
                current = next.absoluteString
            } else {
                return
            }
        }
    }

    private func rawRequest(_ urlString: String,
                            referer: String? = nil,
                            follow: Bool = true,
                            timeout: TimeInterval = 15)
        async -> (Data, HTTPURLResponse)? {
        guard let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            return nil
        }
        var request = URLRequest(url: url)
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return await rawRequest(request, follow: follow, timeout: timeout)
    }

    private func rawRequest(_ request: URLRequest,
                            follow: Bool,
                            timeout: TimeInterval = 15)
        async -> (Data, HTTPURLResponse)? {
        var request = request
        request.timeoutInterval = timeout
        // 机型写死 iPhone 16 Pro:微信/QQ 扫码请求也统一走 QQDevice UA
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        if request.value(forHTTPHeaderField: "Cookie") == nil, !jar.isEmpty {
            request.setValue(cookieString(), forHTTPHeaderField: "Cookie")
        }
        // 不用系统 cookie 存储,全程手工罐,免得和别的请求串
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = timeout
        let delegate = follow ? nil : NoRedirectDelegate()
        let session = URLSession(configuration: config,
                                 delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        // 响应体上限:二维码/轮询/JSON 都很小,异常大包直接截断防爆内存
        if data.count > 4_000_000 {
            return (data.prefix(4_000_000), http)
        }
        return (data, http)
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // MARK: 小工具

    /// 从 qrconnect 页面里提取 uuid(二维码图地址/轮询都要用)
    static func extractWeChatUUID(_ html: String) -> String? {
        // 页面里形如 /connect/qrcode/021xxx 或 uuid=021xxx
        for marker in ["/connect/qrcode/", "uuid="] {
            guard let range = html.range(of: marker) else { continue }
            let rest = html[range.upperBound...]
            let uuid = rest.prefix {
                $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
            }
            if uuid.count >= 8 { return String(uuid) }
        }
        return nil
    }

    /// 解析长轮询返回:window.wx_errcode=405;window.wx_code='xxx';
    static func parseWeChatPoll(_ text: String) -> (Int, String)? {
        guard let codeText = queryValue("wx_errcode", in: text),
              let errcode = Int(codeText.filter(\.isNumber)) else {
            return nil
        }
        // wx_code 在单引号里,单独抠
        var wxCode = ""
        if let range = text.range(of: "wx_code='") {
            let rest = text[range.upperBound...]
            wxCode = String(rest.prefix { $0 != "'" })
        }
        return (errcode, wxCode)
    }

    /// 本地生成二维码图(微信二维码图接口拿不到时的兜底)
    static func makeQRCode(_ content: String) -> UIImage? {
        guard let data = content.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage,
              output.extent.width > 0, output.extent.height > 0,
              output.extent.width < 10_000,
              output.extent.height < 10_000 else { return nil }
        let scaled = output.transformed(
            by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent)
        else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// ptlogin 的 hash33:ptqrtoken = hash33(qrsig)
    /// 注意:不能照 JS 写 e += (e << 5) + code——JS 是双精度不溢出,
    /// Swift Int 溢出直接 trap 闪退(qrsig 很长,累加十几轮就爆)。
    /// 每轮用 wrapping 加法并掩到 31 位,结果与 JS 最后 & 0x7fffffff 一致。
    static func hash33(_ s: String) -> Int {
        var e: UInt32 = 0
        for scalar in s.unicodeScalars {
            e = (e &+ (e &<< 5) &+ scalar.value) & 0x7fff_ffff
        }
        return Int(e)
    }

    /// 毫秒时间戳(Int64,避免 Int 乘法溢出)
    static func millisSince1970() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    /// 解析 ptuiCB('66','0','','0','...','昵称') 的单引号字段
    static func parsePtuiCB(_ text: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuote = false
        var previous: Character = " "
        for ch in text {
            if ch == "'", previous != "\\" {
                if inQuote {
                    fields.append(current)
                    current = ""
                }
                inQuote.toggle()
            } else if inQuote {
                current.append(ch)
            }
            previous = ch
        }
        return fields
    }

    static func queryValue(_ name: String, in text: String) -> String? {
        guard let range = text.range(of: "\(name)=") else { return nil }
        let rest = text[range.upperBound...]
        let value = rest.prefix { $0 != "&" && $0 != "'" && $0 != "\""
            && $0 != " " && $0 != ")" && $0 != ";" }
        return value.isEmpty ? nil : String(value)
    }
}

// MARK: - 扫码登录界面(顶部切换微信/QQ,默认微信)

struct QQLoginView: View {
    /// 登录结果回调:设置页据此弹成功/失败/过期提示条
    var onResult: ((String, LoginToastKind) -> Void)? = nil
    @EnvironmentObject var qq: QQMusicStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = QQQRLoginModel()
    /// Picker 只绑本地状态,切换动作在 onChange 里做,
    /// 避免 Picker set 同步改 model 的 @Published 导致视图更新重入。
    @State private var selectedMethod: QQLoginMethod = .wechat
    /// 成功页开关:刚登录成功、或打开时已是登录态,都明确显示成功页
    @State private var showSuccessPage = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                // 微信扫码 / QQ扫码 切换,切了就换二维码、停另一条轮询
                Picker("扫码方式", selection: $selectedMethod) {
                    ForEach(QQLoginMethod.allCases) { method in
                        Text(method.label).tag(method)
                    }
                }
                .pickerStyle(.segmented)

                Spacer()
                if showSuccessPage {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 80))
                        .foregroundStyle(Theme.accent)
                    Text("QQ 音乐登录成功")
                        .font(.title2.bold())
                        .foregroundStyle(Color(.label))
                    Text("已登录 \(qq.displayName)")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("\(qq.loginMethodText) · QQ 音乐 VIP 歌现在可以播了,音质优先 FLAC。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                } else {
                    qrCard
                    Text(model.status.text(method: model.method))
                        .font(.subheadline)
                        .foregroundStyle(statusColor)
                        .multilineTextAlignment(.center)
                    if case .failed = model.status {
                        Button("重新生成二维码") { model.start() }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                    }
                }
                Spacer()
                Text("机型固定为 iPhone 16 Pro · 登录态只存本机钥匙串")
                    .font(.caption)
                    .foregroundStyle(Color(.secondaryLabel))
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background)
            .navigationTitle("QQ 音乐扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                selectedMethod = model.method
                if qq.isLoggedIn, !qq.needsRelogin {
                    showSuccessPage = true
                } else {
                    model.start()
                }
            }
            .onChange(of: selectedMethod) { _, newValue in
                model.switchMethod(newValue)
            }
            .onDisappear { model.stop() }
            .onChange(of: model.status) { _, newValue in
                switch newValue {
                case .success:
                    // 弹窗内先显示成功页停留 1.5 秒,再关弹窗;
                    // toast 由设置页在弹窗关闭后弹出,不会被弹窗盖住计时
                    showSuccessPage = true
                    onResult?("QQ 音乐登录成功(\(model.method.label))· VIP 歌可播",
                              .success)
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        dismiss()
                    }
                case .failed(let message):
                    onResult?("QQ 音乐登录失败:\(message)", .failure)
                case .expired:
                    onResult?("QQ 音乐二维码已过期,正在自动刷新…", .warning)
                default:
                    break
                }
            }
        }
    }

    /// 状态文案颜色:失败标红、过期标橙,其余次级色,不静默
    private var statusColor: Color {
        switch model.status {
        case .failed: return Color.red
        case .expired: return Theme.accent
        default: return Color(.secondaryLabel)
        }
    }

    private var qrCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white)
                .shadow(color: Color.black.opacity(0.12), radius: 12, y: 4)
            if let image = model.qrImage {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .opacity(model.status == .expired ? 0.35 : 1)
            } else {
                ProgressView()
            }
            if model.status == .scanned || model.status == .exchanging {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.black.opacity(0.45))
                VStack(spacing: 8) {
                    Image(systemName: "iphone.gen3")
                        .font(.largeTitle)
                        .foregroundStyle(Color.white)
                    Text(model.status == .scanned ? "已扫码" : "登录中")
                        .font(.headline)
                        .foregroundStyle(Color.white)
                }
            }
        }
        .frame(width: 260, height: 260)
    }
}
