import Foundation
import SwiftUI

// MARK: - 网易云音乐会员扫码登录
//
// 和网易云网页版同一条链路(现有音源走的也是 music.163.com/api 明文接口):
// 1. POST /api/login/qrcode/unikey(type=1)拿 unikey,
//    二维码内容是 https://music.163.com/login?codekey=<unikey>,
//    本地 CoreImage 生成二维码图
// 2. 轮询 POST /api/login/qrcode/client/login(type=1,key=unikey):
//    800 二维码过期 / 801 等待扫码 / 802 已扫码待确认(带昵称) /
//    803 登录成功(返回 cookie,含 MUSIC_U)
// 3. GET /api/nuser/account/get 带 cookie 拿昵称/userId
//
// 登录态(cookie 全集)存钥匙串,重启自动恢复;
// 搜索/播放地址/歌词请求带 cookie,VIP 歌拿会员音质
// (hires/lossless/exhigh 降档,见 MultiSource.neteaseStreamURL)。
// 过期(接口报 301)时提示重新扫码。
//
// 机型写死 iPhone 16 Pro:UA 统一取 QQDevice.userAgent
// (全工程只定义一处),网易云请求也走它。

// MARK: - 钥匙串

enum NetEaseKeychain {
    static let service = "com.losslessplayer.app.netease"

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
final class NetEaseStore: ObservableObject {
    static let shared = NetEaseStore()

    @Published private(set) var userId: String = ""
    @Published private(set) var nickname: String = ""
    /// 接口明确报登录失效(301)时置 true,设置页提示重新扫码
    @Published var needsRelogin = false

    /// 全部 cookie(name -> value),含 MUSIC_U/__csrf 等
    private(set) var cookies: [String: String] = [:]

    var isLoggedIn: Bool {
        !(cookies["MUSIC_U"] ?? "").isEmpty
    }

    var displayName: String {
        nickname.isEmpty ? "网易云音乐" : nickname
    }

    /// 给请求头用的 Cookie 串;未登录返回 nil
    var cookieHeader: String? {
        guard isLoggedIn else { return nil }
        return cookies
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    private init() {
        if let json = NetEaseKeychain.load("cookies"),
           let data = json.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data)
               as? [String: String] {
            cookies = dict
        }
        userId = NetEaseKeychain.load("userId") ?? ""
        nickname = NetEaseKeychain.load("nickname") ?? ""
    }

    func saveLogin(cookies newCookies: [String: String],
                   userId newUserId: String, nickname newNickname: String) {
        cookies = newCookies
        userId = newUserId
        nickname = newNickname
        needsRelogin = false
        if let data = try? JSONSerialization.data(withJSONObject: newCookies),
           let json = String(data: data, encoding: .utf8) {
            NetEaseKeychain.save(json, for: "cookies")
        }
        if userId.isEmpty {
            NetEaseKeychain.delete("userId")
        } else {
            NetEaseKeychain.save(userId, for: "userId")
        }
        if nickname.isEmpty {
            NetEaseKeychain.delete("nickname")
        } else {
            NetEaseKeychain.save(nickname, for: "nickname")
        }
    }

    func logout() {
        cookies = [:]
        userId = ""
        nickname = ""
        needsRelogin = false
        NetEaseKeychain.delete("cookies")
        NetEaseKeychain.delete("userId")
        NetEaseKeychain.delete("nickname")
    }

    /// 接口报登录失效时由服务层调用(可在任意线程调)
    nonisolated func markNeedsRelogin() {
        Task { @MainActor in
            if self.isLoggedIn { self.needsRelogin = true }
        }
    }

    /// 实际调 account 接口校验 MUSIC_U 是否还有效(设置页打开时调)。
    /// 校验通过顺手刷新昵称/userId;失效标 needsRelogin;
    /// 网络失败不误判,保持原状态。
    func validateLogin() async {
        guard isLoggedIn, let cookie = cookieHeader,
              let url = URL(string:
                "https://music.163.com/api/nuser/account/get")
        else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(QQDevice.userAgent,
                         forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com",
                         forHTTPHeaderField: "Referer")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return }
        let code = (dict["code"] as? NSNumber)?.intValue ?? 0
        if let profile = dict["profile"] as? [String: Any],
           let nick = profile["nickname"] as? String, !nick.isEmpty {
            nickname = nick
            NetEaseKeychain.save(nick, for: "nickname")
            if let id = profile["userId"] as? NSNumber {
                userId = id.stringValue
                NetEaseKeychain.save(userId, for: "userId")
            }
            needsRelogin = false
        } else if code == 301 || dict["profile"] is NSNull {
            needsRelogin = true
        }
    }
}

// MARK: - 扫码登录服务

enum NetEaseLoginStatus: Equatable {
    case loading
    case waitingScan
    case scanned(String) // 已扫码,带昵称(可能为空)
    case expired
    case exchanging
    case success
    case failed(String)

    var text: String {
        switch self {
        case .loading: return "正在生成二维码…"
        case .waitingScan: return "用网易云音乐 App「扫一扫」扫码登录"
        case .scanned(let nick):
            return nick.isEmpty
                ? "已扫码,请在手机上确认登录"
                : "已扫码(\(nick)),请在手机上确认登录"
        case .expired: return "二维码已过期,正在刷新…"
        case .exchanging: return "登录成功,正在换取会员登录态…"
        case .success: return "登录成功"
        case .failed(let message): return message
        }
    }
}

@MainActor
final class NetEaseQRLoginModel: ObservableObject {
    @Published var qrImage: UIImage?
    @Published var status: NetEaseLoginStatus = .loading

    private var pollTask: Task<Void, Never>?
    /// 代数防护:旧轮询不许回写界面/登录态
    private var generation = 0
    /// 登录全程手工维护 cookie(URLSession 不自动存,免得串号)
    private var jar: [String: String] = [:]

    func start() {
        pollTask?.cancel()
        generation += 1
        let gen = generation
        pollTask = Task { await run(generation: gen) }
    }

    func stop() {
        generation += 1
        pollTask?.cancel()
        pollTask = nil
    }

    private func run(generation gen: Int) async {
        while !Task.isCancelled, gen == generation {
            status = .loading
            jar = [:]
            guard let unikey = await fetchUnikey() else {
                guard !Task.isCancelled, gen == generation else { return }
                status = .failed("二维码获取失败,检查网络后重试")
                return
            }
            guard !Task.isCancelled, gen == generation else { return }
            // 二维码内容和网页版一致:login?codekey=<unikey>
            if let image = QQQRLoginModel.makeQRCode(
                "https://music.163.com/login?codekey=\(unikey)") {
                qrImage = image
            } else {
                status = .failed("二维码生成失败,请重试")
                return
            }
            status = .waitingScan
            let outcome = await poll(unikey: unikey)
            guard !Task.isCancelled, gen == generation else { return }
            switch outcome {
            case .expired:
                status = .expired
                qrImage = nil
                try? await Task.sleep(nanoseconds: 800_000_000)
                continue // 自动刷新二维码
            case .confirmed:
                status = .exchanging
                let ok = await finishLogin()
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

    private enum PollOutcome {
        case expired
        case confirmed
        case cancelled
        case failed(String)
    }

    // MARK: 第一步:拿 unikey

    private func fetchUnikey() async -> String? {
        guard let dict = await postForm(
            "https://music.163.com/api/login/qrcode/unikey",
            form: ["type": "1"]),
              let unikey = dict["unikey"] as? String, !unikey.isEmpty
        else { return nil }
        return unikey
    }

    // MARK: 第二步:轮询扫码状态

    private func poll(unikey: String) async -> PollOutcome {
        while !Task.isCancelled {
            if let dict = await postForm(
                "https://music.163.com/api/login/qrcode/client/login",
                form: ["type": "1", "key": unikey]) {
                let code = (dict["code"] as? NSNumber)?.intValue ?? 0
                switch code {
                case 800:
                    return .expired
                case 801:
                    status = .waitingScan
                case 802:
                    status = .scanned(dict["nickname"] as? String ?? "")
                case 803:
                    // cookie 在返回体里(分号分隔),Set-Cookie 头里也有,
                    // postForm 已吸收头,这里再把返回体的并进来
                    if let cookieText = dict["cookie"] as? String {
                        absorbCookieText(cookieText)
                    }
                    return .confirmed
                default:
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return .cancelled
    }

    // MARK: 第三步:确认登录态 + 拿昵称

    private func finishLogin() async -> Bool {
        guard !(jar["MUSIC_U"] ?? "").isEmpty else { return false }
        var nickname = ""
        var userId = ""
        if let dict = await getJSON(
            "https://music.163.com/api/nuser/account/get"),
           let profile = dict["profile"] as? [String: Any] {
            nickname = profile["nickname"] as? String ?? ""
            if let id = profile["userId"] as? NSNumber {
                userId = id.stringValue
            }
        }
        NetEaseStore.shared.saveLogin(cookies: jar, userId: userId,
                                      nickname: nickname)
        return true
    }

    // MARK: 请求工具(手工 cookie 罐)

    private func cookieString() -> String {
        jar.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }

    private func absorbCookieText(_ text: String) {
        for part in text.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let name = kv[0].trimmingCharacters(in: .whitespaces)
            let value = kv[1].trimmingCharacters(in: .whitespaces)
            // 跳过 Max-Age/Expires/Path 等属性段
            let lower = name.lowercased()
            if ["max-age", "expires", "path", "domain", "httponly",
                "secure", "samesite"].contains(lower) { continue }
            if !name.isEmpty, !value.isEmpty {
                jar[name] = value
            }
        }
    }

    private func absorbCookies(from response: HTTPURLResponse,
                               url: URL) {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                fields[k] = v
            }
        }
        for cookie in HTTPCookie.cookies(
            withResponseHeaderFields: fields, for: url) {
            if !cookie.value.isEmpty {
                jar[cookie.name] = cookie.value
            }
        }
    }

    private func postForm(_ urlString: String,
                          form: [String: String]) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
        let body = form
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.value)" }
            .joined(separator: "&")
        request.httpBody = body.data(using: .utf8)
        return await send(request)
    }

    private func getJSON(_ urlString: String) async -> [String: Any]? {
        guard let url = URL(string: urlString) else { return nil }
        return await send(URLRequest(url: url))
    }

    private func send(_ request: URLRequest) async -> [String: Any]? {
        var request = request
        request.timeoutInterval = 15
        // 机型写死 iPhone 16 Pro:网易云请求也统一走 QQDevice UA
        request.setValue(QQDevice.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://music.163.com", forHTTPHeaderField: "Referer")
        if !jar.isEmpty {
            request.setValue(cookieString(), forHTTPHeaderField: "Cookie")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let dict = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return nil }
        if let url = request.url {
            absorbCookies(from: http, url: url)
        }
        return dict
    }
}

// MARK: - 扫码登录界面

struct NetEaseLoginView: View {
    /// 登录结果回调:设置页据此弹成功/失败/过期提示条
    var onResult: ((String, LoginToastKind) -> Void)? = nil
    @EnvironmentObject var netease: NetEaseStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = NetEaseQRLoginModel()
    /// 成功页开关:刚登录成功、或打开时已是登录态,都明确显示成功页
    @State private var showSuccessPage = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Spacer()
                if showSuccessPage {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 80))
                        .foregroundStyle(Theme.accent)
                    Text("网易云登录成功")
                        .font(.title2.bold())
                        .foregroundStyle(Color(.label))
                    Text("已登录 \(netease.displayName)")
                        .font(.headline)
                        .foregroundStyle(Color(.label))
                    Text("网易云 VIP 歌现在可以播了,音质优先无损/Hi-Res。")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .multilineTextAlignment(.center)
                } else {
                    qrCard
                    Text(model.status.text)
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
            .navigationTitle("网易云扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if netease.isLoggedIn, !netease.needsRelogin {
                    // 已是登录态:直接显示成功页,别转圈装没登录
                    showSuccessPage = true
                } else {
                    model.start()
                }
            }
            .onDisappear { model.stop() }
            .onChange(of: model.status) { _, newValue in
                switch newValue {
                case .success:
                    // 弹窗内先显示成功页停留 1.5 秒,再关弹窗;
                    // toast 由设置页在弹窗关闭后弹出,不会被弹窗盖住计时
                    showSuccessPage = true
                    let name = netease.nickname.isEmpty
                        ? "" : " · \(netease.nickname)"
                    onResult?("网易云登录成功\(name)· VIP 歌可播", .success)
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        dismiss()
                    }
                case .failed(let message):
                    onResult?("网易云登录失败:\(message)", .failure)
                case .expired:
                    onResult?("网易云二维码已过期,正在自动刷新…", .warning)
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
            if case .scanned = model.status {
                overlay(icon: "iphone.gen3", text: "已扫码")
            } else if model.status == .exchanging {
                overlay(icon: "iphone.gen3", text: "登录中")
            }
        }
        .frame(width: 260, height: 260)
    }

    private func overlay(icon: String, text: String) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.black.opacity(0.45))
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.largeTitle)
                    .foregroundStyle(Color.white)
                Text(text)
                    .font(.headline)
                    .foregroundStyle(Color.white)
            }
        }
    }
}
