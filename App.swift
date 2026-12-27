import SwiftUI
import DownloaderKit

@main
struct LosslessPlayerApp: App {
    @StateObject private var library = LibraryManager()
    @StateObject private var player = PlayerEngine()
    @StateObject private var qobuz = QobuzDownloader()
    @StateObject private var multi = MultiSourceStore()
    // 私人服务器配置单例:静态服务层也要读同一份
    @StateObject private var subsonic = SubsonicStore.shared
    // QQ 音乐登录态单例:静态服务层也要读 cookie
    @StateObject private var qq = QQMusicStore.shared
    // 网易云登录态单例:静态服务层也要读 cookie
    @StateObject private var netease = NetEaseStore.shared
    @StateObject private var downloadList = DownloadListStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(library)
                .environmentObject(player)
                .environmentObject(qobuz)
                .environmentObject(multi)
                .environmentObject(subsonic)
                .environmentObject(qq)
                .environmentObject(netease)
                .environmentObject(downloadList)
            // 不强制深色:跟随系统黑夜/白天模式
        }
    }
}
