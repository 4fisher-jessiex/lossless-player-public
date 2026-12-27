import SwiftUI
import UIKit
import ImageIO

// MARK: - 封面图缓存 + 降采样
//
// 首页卡顿的主因之一:AsyncImage 不降采样、本地封面每次 body 求值
// 都 UIImage(data:) 全尺寸解码(600x600 甚至更大),滚动时反复解码
// 掉帧。这里统一:
// - 解码时用 ImageIO 直接降采样到显示尺寸(点数 x 屏幕倍率)
// - 解好的图进 NSCache(按 URL/曲目 id + 尺寸分键),滚动回来直接命中
// - 远程图异步下载,下载/解码都在后台,不阻塞主线程滚动

enum CoverImageCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 64 * 1024 * 1024 // 约 64MB,够几百张小封面
        c.countLimit = 600
        return c
    }()

    /// 本地封面数据 -> 降采样图(带缓存)。key 用曲目 id,尺寸不同分开存。
    static func image(data: Data, key: String, maxPixel: CGFloat) -> UIImage? {
        let cacheKey = "\(key)@\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        guard let image = downsample(data: data, maxPixel: maxPixel) else {
            return nil
        }
        store(image, forKey: cacheKey)
        return image
    }

    /// 远程封面:先查缓存,没有就下载+降采样+存缓存。
    /// 失败返回 nil,界面显示占位图。
    static func remoteImage(url: URL, maxPixel: CGFloat) async -> UIImage? {
        let cacheKey = "\(url.absoluteString)@\(Int(maxPixel))" as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // 走系统 URLCache:同一张图重启 App 后也不用重新下载
        request.cachePolicy = .returnCacheDataElseLoad
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let image = downsample(data: data, maxPixel: maxPixel) else {
            return nil
        }
        store(image, forKey: cacheKey)
        return image
    }

    /// 同步查缓存(视图首帧能直接显示,不闪占位图)
    static func peek(url: URL, maxPixel: CGFloat) -> UIImage? {
        cache.object(forKey: "\(url.absoluteString)@\(Int(maxPixel))" as NSString)
    }

    private static func store(_ image: UIImage, forKey key: NSString) {
        let cost = Int(image.size.width * image.size.height
            * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key, cost: max(cost, 1))
    }

    /// ImageIO 降采样:不先全尺寸解码,内存和 CPU 都省一大截
    private static func downsample(data: Data, maxPixel: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options)
        else { return UIImage(data: data) }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 1),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }
}

/// 远程封面视图:缓存命中直接显示,没命中异步加载。
/// 替代 AsyncImage(不降采样、滚动回收后反复解码,是掉帧元凶)。
struct CachedRemoteCover: View {
    let url: URL
    let size: CGFloat
    @State private var image: UIImage?

    private var maxPixel: CGFloat { size * 3 } // 按 3x 屏准备,够清晰

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                CoverPlaceholder()
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: min(12, size * 0.14)))
        .task(id: url) {
            if let hit = CoverImageCache.peek(url: url, maxPixel: maxPixel) {
                image = hit
                return
            }
            image = nil
            let loaded = await CoverImageCache.remoteImage(
                url: url, maxPixel: maxPixel)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

/// 无封面占位:渐变底 + 音符(深浅色都顺眼)
struct CoverPlaceholder: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.15)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .foregroundStyle(Color(.secondaryLabel))
        }
    }
}
