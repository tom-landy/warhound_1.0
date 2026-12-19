import ImageIO
import UIKit

/// Artwork loader for lists. Podcast covers are often 3000×3000 JPEGs of several MB; decoding
/// those at full size while scrolling makes lists stutter, and the system URL cache is too small
/// to keep them, so they re-download. This downsizes each cover once to the size it's shown at,
/// keeps it in memory, and stores the small copy on disk.
final class ArtworkCache: @unchecked Sendable {
    static let shared = ArtworkCache()
    private static let diskLimitBytes = 100 * 1024 * 1024

    private actor InFlight {
        private var tasks: [String: Task<UIImage?, Never>] = [:]

        func run(_ key: String, operation: @escaping @Sendable () async -> UIImage?) async -> UIImage? {
            if let existing = tasks[key] {
                return await existing.value
            }
            let task = Task.detached(priority: .userInitiated) { await operation() }
            tasks[key] = task
            defer { tasks[key] = nil }
            return await task.value
        }
    }

    private actor DiskPruner {
        private let folder: URL
        private let maxBytes: Int
        private let targetBytes: Int
        private var writesSincePrune = 0
        private var isPruning = false

        init(folder: URL, maxBytes: Int) {
            self.folder = folder
            self.maxBytes = maxBytes
            self.targetBytes = Int(Double(maxBytes) * 0.8)
        }

        func noteWrite() {
            writesSincePrune += 1
            guard writesSincePrune >= 25 else { return }
            writesSincePrune = 0
            schedulePrune()
        }

        func schedulePrune() {
            guard !isPruning else { return }
            isPruning = true
            let folder = self.folder
            let maxBytes = self.maxBytes
            let targetBytes = self.targetBytes
            Task.detached(priority: .background) {
                Self.prune(folder: folder, maxBytes: maxBytes, targetBytes: targetBytes)
                await self.finishPrune()
            }
        }

        private func finishPrune() {
            isPruning = false
        }

        private nonisolated static func prune(folder: URL, maxBytes: Int, targetBytes: Int) {
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) else { return }

            var entries: [(url: URL, size: Int, date: Date)] = []
            var total = 0
            for url in urls {
                guard let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true else { continue }
                let size = values.fileSize ?? 0
                let date = values.contentModificationDate ?? .distantPast
                entries.append((url, size, date))
                total += size
            }
            guard total > maxBytes else { return }
            entries.sort { $0.date < $1.date }
            for entry in entries {
                try? FileManager.default.removeItem(at: entry.url)
                total -= entry.size
                if total <= targetBytes { break }
            }
        }
    }

    private let memory = NSCache<NSString, UIImage>()
    private let folder: URL
    private let session: URLSession
    private let inFlight = InFlight()
    private let pruner: DiskPruner

    private init() {
        memory.totalCostLimit = 80 * 1024 * 1024
        folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
        let pruner = DiskPruner(folder: folder, maxBytes: Self.diskLimitBytes)
        self.pruner = pruner
        Task.detached(priority: .background) {
            await pruner.schedulePrune()
        }
    }

    /// Pixel sizes are rounded up to a few steps so one show doesn't get a copy per view size.
    static func bucket(_ pixels: CGFloat) -> Int {
        for step in [96, 192, 384, 768] where pixels <= CGFloat(step) { return step }
        return 1200
    }

    private func key(_ url: URL, _ size: Int) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in url.absoluteString.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        return "\(String(hash, radix: 36))-\(size)"
    }

    /// Instant memory lookup, so rows scrolled back into view show their art with no flash.
    func cached(_ url: URL, size: Int) -> UIImage? {
        memory.object(forKey: key(url, size) as NSString)
    }

    func image(_ url: URL, size: Int) async -> UIImage? {
        let name = key(url, size)
        if let hit = memory.object(forKey: name as NSString) { return hit }
        return await inFlight.run(name) { [self] in
            if let hit = memory.object(forKey: name as NSString) { return hit }
            let file = folder.appendingPathComponent(name).appendingPathExtension("jpg")
            if let image = Self.decode(file: file, size: size) {
                store(image, name)
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                return image
            }
            let data: Data
            if url.isFileURL {
                guard let local = try? Data(contentsOf: url) else { return nil }
                data = local
            } else {
                guard let (remote, response) = try? await session.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode ?? 200 < 400 else { return nil }
                data = remote
            }
            guard let image = Self.decode(data: data, size: size) else { return nil }
            store(image, name)
            if let jpeg = image.jpegData(compressionQuality: 0.85),
               (try? jpeg.write(to: file, options: .atomic)) != nil {
                await pruner.noteWrite()
            }
            return image
        }
    }

    private func store(_ image: UIImage, _ name: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        memory.setObject(image, forKey: name as NSString, cost: cost)
    }

    private static func decode(file: URL, size: Int) -> UIImage? {
        guard FileManager.default.fileExists(atPath: file.path),
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return thumbnail(source, size)
    }

    private static func decode(data: Data, size: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source, size)
    }

    /// Downsizes and fully decodes off the main thread, so drawing it costs nothing.
    private static func thumbnail(_ source: CGImageSource, _ size: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: size,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
