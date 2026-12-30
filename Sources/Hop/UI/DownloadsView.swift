import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DownloadsButton: View {
    @Environment(Browser.self) private var browser
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            DownloadsGlyph(downloads: browser.downloads)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .modifier(IconButtonChrome())
        .help("Downloads")
        .accessibilityLabel("Downloads")
        .testLabel("downloads-button")
        .popover(isPresented: $showing, arrowEdge: .top) {
            DownloadsList(downloads: browser.downloads)
        }
    }
}

struct DownloadsList: View {
    let downloads: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if downloads.items.isEmpty {
                Text("No downloads yet")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(24)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(downloads.items) { DownloadRow(downloads: downloads, item: $0) }
                    }
                }
                .frame(maxHeight: 360)
                Divider()
                HStack {
                    Button("Clear") { downloads.clearFinished() }
                    Spacer()
                    Button("Show Downloads Folder") {
                        NSWorkspace.shared.open(downloads.folder)
                    }
                }
                .buttonStyle(.borderless)
                .padding(10)
            }
        }
        .frame(width: 330)
    }
}

/// One download in the list: click a finished one to open it, or stop one
/// that's running, or try again.
struct DownloadRow: View {
    let downloads: DownloadManager
    let item: DownloadItem

    var body: some View {
        let done = item.state == .finished
        HStack(spacing: 10) {
            Image(nsImage: item.icon)
                .resizable()
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch item.state {
                case .running:
                    ProgressView(value: item.fraction).controlSize(.small)
                case .finished:
                    Text("Done").font(.caption).foregroundStyle(.secondary)
                case .failed:
                    Text("Failed").font(.caption).foregroundStyle(.red)
                case .canceled:
                    Text("Canceled").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if item.isArriving {
                RowButton(symbol: "xmark", help: "Cancel") { downloads.cancel(item) }
                    .testLabel("download-cancel:\(item.filename)")
            }
            if item.canRetry {
                RowButton(symbol: "arrow.clockwise", help: "Try Again") { downloads.retry(item) }
                    .testLabel("download-retry:\(item.filename)")
            }
            if done, let destination = item.destination {
                RowButton(symbol: "magnifyingglass", help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { downloads.open(item) }
        .accessibilityElement(children: .contain)
        .accessibilityActions { if done { Button("Open") { downloads.open(item) } } }
        .help(done ? "Open \(item.filename)" : "")
        .testLabel("download:\(item.filename)")
    }
}

/// A card in the window's corner as a download starts: its progress, then
/// that it's done (click to open it) or failed. It goes a few seconds after,
/// unless the pointer is on it. The Downloads button keeps the full list.
struct DownloadAnnouncement: View {
    let downloads: DownloadManager
    let width: CGFloat

    var body: some View {
        ZStack {
            if let item = downloads.announced {
                DownloadCard(downloads: downloads, item: item)
                    .frame(width: width)
                    .transition(Motion.reduced ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.slide(0.25) ?? Motion.fade, value: downloads.announced?.id)
    }
}

private struct DownloadCard: View {
    let downloads: DownloadManager
    let item: DownloadItem

    var body: some View {
        let done = item.state == .finished
        HStack(spacing: 10) {
            Image(nsImage: item.icon)
                .resizable()
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch item.state {
                case .running:
                    ProgressView(value: item.fraction).controlSize(.small)
                case .finished:
                    Text("Downloaded").font(.system(size: 11)).foregroundStyle(.secondary)
                case .failed:
                    Text("Download failed").font(.system(size: 11)).foregroundStyle(.red)
                case .canceled:
                    Text("Download canceled").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if done, let destination = item.destination {
                RowButton(symbol: "magnifyingglass", help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
            }
            RowButton(symbol: "xmark", help: "Close") { downloads.dismissAnnouncement() }
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .noticeSurface(cornerRadius: 14)
        .contentShape(Rectangle())
        .onTapGesture { downloads.open(item) }
        .accessibilityElement(children: .contain)
        .accessibilityActions { if done { Button("Open") { downloads.open(item) } } }
        .onHover { downloads.hold($0) }
        .help(done ? "Open \(item.filename)" : "")
        .testLabel("download-card")
    }
}

private extension DownloadItem {
    /// The file's own icon once it's there; until then, its kind's.
    var icon: NSImage {
        if state == .finished, let destination { return NSWorkspace.shared.icon(forFile: destination.path) }
        let ext = (filename as NSString).pathExtension
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
    }
}
