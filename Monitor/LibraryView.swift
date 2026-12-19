import AVFoundation
import AVKit
import ImageIO
import SwiftUI

enum MediaKind: String, CaseIterable, Identifiable {
    case videos, photos

    var id: Self { self }
    var title: String { self == .videos ? "Videos" : "Photos" }
}

struct LibraryView: View {
    @ObservedObject var library: VideoLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var kind: MediaKind = .videos
    @State private var selecting = false
    @State private var selection: Set<URL> = []
    @State private var pendingDelete: [URL] = []
    @State private var opened: URL?

    private let columns = [GridItem(.adaptive(minimum: 110), spacing: 2)]

    private var items: [URL] { kind == .videos ? library.videos : library.photos }
    private var allSelected: Bool { !items.isEmpty && selection.count == items.count }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Type", selection: $kind) {
                    ForEach(MediaKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal)
                .padding(.vertical, 8)

                if items.isEmpty {
                    ContentUnavailableView(kind == .videos ? "No Videos" : "No Photos",
                                           systemImage: kind == .videos ? "video.slash" : "photo",
                                           description: Text(kind == .videos
                                                             ? "Tap the red button to start recording"
                                                             : "Turn on interval photos in Settings"))
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 2) {
                            ForEach(items, id: \.self) { url in
                                cell(url)
                            }
                        }
                    }
                }
            }
            .navigationTitle(selecting ? "\(selection.count) Selected" : "\(items.count) \(kind.title)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if selecting {
                        Button(allSelected ? "Deselect All" : "Select All") {
                            selection = allSelected ? [] : Set(items)
                        }
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(selecting ? "Cancel" : "Select") {
                        selecting.toggle()
                        selection.removeAll()
                    }
                    .disabled(items.isEmpty && !selecting)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting { selectionBar }
            }
            .navigationDestination(item: $opened) { url in
                MediaDetailView(url: url, isVideo: kind == .videos) {
                    opened = nil
                    library.delete([url])
                }
            }
            .confirmationDialog(deleteTitle,
                                isPresented: Binding(get: { !pendingDelete.isEmpty },
                                                     set: { if !$0 { pendingDelete = [] } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    let urls = pendingDelete
                    pendingDelete = []
                    selection.subtract(urls)
                    library.delete(urls)
                    if items.isEmpty { selecting = false }
                }
            } message: {
                Text("This cannot be undone.")
            }
            .onChange(of: kind) { _, _ in selection.removeAll() }
            .onAppear { library.reload() }
        }
    }

    private var deleteTitle: String {
        pendingDelete.count == 1 ? "Delete 1 item?" : "Delete \(pendingDelete.count) items?"
    }

    private func cell(_ url: URL) -> some View {
        let selected = selection.contains(url)
        return Button {
            if selecting {
                if selected { selection.remove(url) } else { selection.insert(url) }
            } else {
                opened = url
            }
        } label: {
            MediaThumbnail(url: url, isVideo: kind == .videos)
                .overlay(alignment: .topTrailing) {
                    if selecting {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, selected ? Color.accentColor : Color.black.opacity(0.3))
                            .padding(6)
                    }
                }
                .overlay {
                    if selected { Color.white.opacity(0.25) }
                }
        }
        .buttonStyle(.plain)
        .contextMenu {
            ShareLink(item: url)
            Button("Delete", systemImage: "trash", role: .destructive) {
                pendingDelete = [url]
            }
        }
    }

    private var selectionBar: some View {
        HStack {
            ShareLink(items: items.filter { selection.contains($0) }) {
                Image(systemName: "square.and.arrow.up").font(.title3)
            }
            .disabled(selection.isEmpty)
            Spacer()
            Button(allSelected ? "Deselect All" : "Select All") {
                selection = allSelected ? [] : Set(items)
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            Spacer()
            Button(role: .destructive) {
                pendingDelete = items.filter { selection.contains($0) }
            } label: {
                Image(systemName: "trash").font(.title3)
            }
            .disabled(selection.isEmpty)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(.bar)
    }
}

struct MediaThumbnail: View {
    let url: URL
    let isVideo: Bool
    @State private var image: CGImage?
    @State private var duration = ""

    var body: some View {
        Color.gray.opacity(0.3)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if isVideo && !duration.isEmpty {
                    Text(duration)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .contentShape(Rectangle())
            .task(id: url) { await load() }
    }

    private func load() async {
        image = await Thumbnails.image(for: url, isVideo: isVideo)
        guard isVideo else { return }
        if let time = try? await AVURLAsset(url: url).load(.duration), time.seconds.isFinite {
            let s = Int(time.seconds.rounded())
            duration = String(format: "%d:%02d", s / 60, s % 60)
        }
    }
}

enum Thumbnails {
    private static let cache = NSCache<NSURL, CGImage>()

    static func image(for url: URL, isVideo: Bool) async -> CGImage? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let result: CGImage?
        if isVideo {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 300, height: 300)
            result = try? await generator.image(at: .zero).image
        } else {
            result = await Task.detached { load(url, maxPixelSize: 300) }.value
        }
        if let result { cache.setObject(result, forKey: url as NSURL) }
        return result
    }

    static func load(_ url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

struct MediaDetailView: View {
    let url: URL
    let isVideo: Bool
    let onDelete: () -> Void

    @State private var player: AVPlayer?
    @State private var image: CGImage?
    @State private var confirmDelete = false

    var body: some View {
        content
            .navigationTitle(url.deletingPathExtension().lastPathComponent)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    ShareLink(item: url)
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        confirmDelete = true
                    }
                }
            }
            .confirmationDialog("Delete this item?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    player?.pause()
                    onDelete()
                }
            } message: {
                Text("This cannot be undone.")
            }
    }

    @ViewBuilder
    private var content: some View {
        if isVideo {
            PlayerContainer(player: player)
                .ignoresSafeArea(edges: .bottom)
                .onAppear {
                    let p = AVPlayer(url: url)
                    player = p
                    p.play()
                }
                .onDisappear { player?.pause() }
        } else {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else {
                    ProgressView()
                }
            }
            .task(id: url) {
                image = await Task.detached { Thumbnails.load(url, maxPixelSize: 4096) }.value
            }
        }
    }
}

#if os(iOS)
private struct PlayerContainer: UIViewControllerRepresentable {
    let player: AVPlayer?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}
#else
private struct PlayerContainer: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}
#endif
