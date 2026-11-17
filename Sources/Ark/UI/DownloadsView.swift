import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DownloadsButton: View {
    @Environment(Browser.self) private var browser
    @State private var showing = false

    var body: some View {
        SidebarIconButton(symbol: browser.downloads.isBusy ? "arrow.down.circle.dotted" : "arrow.down.circle",
                          help: "Downloads") { showing.toggle() }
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
                        ForEach(downloads.items) { DownloadRow(item: $0) }
                    }
                }
                .frame(maxHeight: 360)
                Divider()
                HStack {
                    Button("Clear") { downloads.clearFinished() }
                    Spacer()
                    Button("Show Downloads Folder") {
                        NSWorkspace.shared.open(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
                    }
                }
                .buttonStyle(.borderless)
                .padding(10)
            }
        }
        .frame(width: 330)
    }
}

struct DownloadRow: View {
    let item: DownloadItem

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: item.destination.map { NSWorkspace.shared.icon(forFile: $0.path) }
                  ?? NSWorkspace.shared.icon(for: .data))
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
                }
            }
            Spacer(minLength: 0)
            if item.state == .finished, let destination = item.destination {
                Button { NSWorkspace.shared.activateFileViewerSelecting([destination]) } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
