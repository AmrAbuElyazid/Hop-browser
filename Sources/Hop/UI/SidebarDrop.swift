import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What the sidebar opens of the links and files dropped on it.
enum SidebarDrop {
    /// The files Hop shows. Any other would open as an empty tab and a copy in Downloads:
    /// Photoshop and camera files, say, so images, audio and video are listed one by one.
    private static let fileTypes: [UTType] = [.html, .pdf, .plainText, .json, .xml] + [
        "public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp", "public.svg-image", "public.tiff",
        "com.microsoft.bmp", "com.microsoft.ico", "public.heic", "public.heif", "public.heics", "public.avif", "public.jpeg-xl",
        "public.mpeg-4", "com.apple.m4v-video", "com.apple.quicktime-movie", "org.webmproject.webm", "public.avi",
        "public.mpeg", "public.3gpp", "public.mp3", "com.apple.m4a-audio", "public.aac-audio", "com.microsoft.waveform-audio",
        "public.aiff-audio", "org.xiph.flac", "org.xiph.ogg-audio",
    ].compactMap { UTType($0) }

    /// `fromHop`: carried out of a page (or anything else in Hop), which may
    /// put any address in a drag, so never a file on this Mac.
    static func urls(on pasteboard: NSPasteboard, fromHop: Bool) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []).filter { opens($0, fromHop: fromHop) }
    }

    /// Web addresses and files only: no scripts, no inline data, and no links
    /// to other apps, which open only once a page has asked.
    static func opens(_ url: URL, fromHop: Bool) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https":
            return url.host()?.isEmpty == false
        case "file":
            guard !fromHop, let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType else { return false }
            return fileTypes.contains { type.conforms(to: $0) }
        default:
            return false
        }
    }
}

extension Browser {
    /// Opens what was dropped on the sidebar as tabs where it landed, in
    /// order, the first in front.
    func openDropped(_ urls: [URL], at target: DropTarget) {
        var target = target, behind: [UUID] = []
        for (index, url) in urls.enumerated() {
            let tab = newTab(url, select: index == 0)
            if index > 0 { behind.append(tab.id) }
            move(tab.id, to: target)
            // Onto a folder, each goes in at its end, which leaves it closed.
            if case .into = target { continue }
            target = .after(tab.id)
        }
        // Opened, though not looked at yet: next in line as the one in front closes.
        for id in behind.reversed() { currentSpace.openedBehind(id) }
    }
}

/// Behind the sidebar's list: hands it what's carried over it but wasn't
/// picked up from it, a favorite (see FavoritesGrid) or, as macOS's own
/// drags, links and files.
struct SidebarDropArea: NSViewRepresentable {
    let session: TabDragSession
    /// The favorite carried (nil for links and files) and the pointer, in
    /// window coordinates. True if it would land there.
    let visit: (UUID?, CGPoint) -> Bool
    let leave: () -> Void
    /// Let go: where it lands, if anywhere.
    let land: () -> DropTarget?
    let open: ([URL], DropTarget) -> Void

    func makeNSView(context: Context) -> DropView {
        let view = DropView(area: self)
        session.list = view
        return view
    }

    func updateNSView(_ view: DropView, context: Context) { view.area = self }

    final class DropView: NSView {
        fileprivate(set) var area: SidebarDropArea
        /// What the drag over the list carries that Hop opens.
        private var urls: [URL] = []

        fileprivate init(area: SidebarDropArea) {
            self.area = area
            super.init(frame: .zero)
            registerForDraggedTypes([.URL, .fileURL])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) isn't used") }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            urls = SidebarDrop.urls(on: sender.draggingPasteboard, fromHop: sender.draggingSource != nil)
            return draggingUpdated(sender)
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            let allowed = sender.draggingSourceOperationMask
            guard !urls.isEmpty, let operation = [.copy, .link, .generic].first(where: allowed.contains),
                  let content = window?.contentView else { return [] }
            let point = sender.draggingLocation
            return area.visit(nil, CGPoint(x: point.x, y: content.bounds.height - point.y)) ? operation : []
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) { area.leave() }

        override func draggingEnded(_ sender: any NSDraggingInfo) { area.leave() }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let target = area.land() else { return false }
            area.open(urls, target)
            return true
        }
    }
}
