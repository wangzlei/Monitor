import Foundation

final class VideoLibrary: ObservableObject {
    @Published var videos: [URL] = []
    @Published var photos: [URL] = []

    static var folder: URL {
        #if os(iOS)
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Videos", isDirectory: true)
        #else
        let base = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Monitor", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var photosFolder: URL {
        let dir = folder.appendingPathComponent("Photos", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func newPhotoURL(fileExtension: String) -> URL {
        let name = nameFormatter.string(from: Date())
        var url = photosFolder.appendingPathComponent(name).appendingPathExtension(fileExtension)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = photosFolder.appendingPathComponent("\(name) (\(n))").appendingPathExtension(fileExtension)
            n += 1
        }
        return url
    }

    private static let nameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    static func newVideoURL(suffix: String? = nil) -> URL {
        let name = nameFormatter.string(from: Date()) + (suffix.map { " \($0)" } ?? "")
        var url = folder.appendingPathComponent(name).appendingPathExtension("mov")
        var n = 2

        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) (\(n))").appendingPathExtension("mov")
            n += 1
        }
        return url
    }

    static func deleteOldest(excluding: Set<URL>, until enough: () -> Bool) -> Int {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let videos = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        let photos = (try? fm.contentsOfDirectory(at: photosFolder, includingPropertiesForKeys: keys)) ?? []
        let excluded = Set(excluding.map(\.standardizedFileURL))
        let candidates = (videos + photos)
            .filter { ["mov", "heic", "jpg"].contains($0.pathExtension.lowercased()) }
            .filter { !excluded.contains($0.standardizedFileURL) }
            .map { url in
                (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.1 < $1.1 }
        var count = 0
        for (url, _) in candidates {
            if enough() { break }
            if (try? fm.removeItem(at: url)) != nil { count += 1 }
        }
        return count
    }

    func reload() {
        videos = Self.files(in: Self.folder, extensions: ["mov"])
        photos = Self.files(in: Self.photosFolder, extensions: ["heic", "jpg"])
    }

    func delete(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        reload()
    }

    private static func files(in dir: URL, extensions: Set<String>) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}
