import AppKit
import SwiftUI
import HopJSON

/// The bar over a page in Hop's own viewer, PDF or JSON, and how much of the
/// page's top it covers.
struct ViewerChrome: View {
    let tab: BrowserTab

    var body: some View {
        if let pdf = tab.pdfViewer {
            PDFChrome(tab: tab, pdf: pdf)
        } else if let json = tab.jsonViewer {
            JSONChrome(tab: tab, json: json)
        } else if let load = tab.jsonLoad {
            JSONLoadCard(tab: tab, load: load)
        }
    }
}

extension BrowserTab {
    /// How much of the top of the page the viewer's bar covers.
    var viewerBarHeight: CGFloat {
        if pdfViewer != nil { return PDFViewerModel.barHeight }
        return jsonViewer?.chromeHeight ?? 0
    }
}

/// Hop's JSON bar: Tree or Raw, where you are in the file, and what to do
/// with it; drawn in SwiftUI over the space `JSONViewerContainer` leaves.
struct JSONChrome: View {
    let tab: BrowserTab
    let json: JSONViewerModel

    var body: some View {
        VStack(spacing: 0) {
            JSONToolbar(tab: tab, json: json)
                .frame(height: JSONViewerModel.barHeight)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(alignment: .bottom) { Divider() }
            if let error = json.error {
                JSONErrorStrip(error: error)
                    .frame(height: JSONViewerModel.errorHeight)
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(alignment: .bottom) { Divider() }
            }
            Color.clear.allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if let notice = json.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .noticeSurface(cornerRadius: 12)
                    .frame(maxWidth: 440)
                    .padding(.bottom, 18)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: json.notice)
        .testLabel("json-chrome")
    }
}

private struct JSONToolbar: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let json: JSONViewerModel

    var body: some View {
        HStack(spacing: 8) {
            if json.error == nil, json.canShowRaw {
                modePicker
                crumbs
                    .opacity(json.mode == .tree ? 1 : 0)
                    .allowsHitTesting(json.mode == .tree)
            } else if json.error == nil {
                crumbs
            } else if json.canShowRaw {
                Label("Raw", systemImage: "doc.plaintext")
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            }
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    size
                    Divider().frame(height: 16).padding(.horizontal, 4)
                    actions
                }
                HStack(spacing: 4) { actions }
                overflowMenu
            }
            .testLabel("json-actions")
        }
        .padding(.horizontal, 10)
        .font(.system(size: 12))
    }

    private var modePicker: some View {
        Picker("View", selection: Binding(get: { json.mode }, set: { json.mode = $0 })) {
            Text("Tree").tag(JSONViewerModel.Mode.tree)
            Text("Raw").tag(JSONViewerModel.Mode.raw)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
        .help("Tree or the text as it arrived")
        .testLabel("json-mode")
    }

    /// The root, then each key or index down to the value picked (or the
    /// first row in view). Long paths keep their start and their last four,
    /// or fewer to fit; with room for neither, the last one is cut short.
    private var crumbs: some View {
        let all = json.crumbs
        return ViewThatFits(in: .horizontal) {
            ForEach((1...(all.count > 6 ? 4 : max(1, all.count - 1))).reversed(), id: \.self) { kept in
                crumbRow(all.count > kept + 1 ? [all[0], nil] + all.suffix(kept) : all)
            }
            crumbRow(all.count > 1 ? [nil, all.last] : all, squeezed: true)
        }
        .layoutPriority(-1)
        .testLabel("json-crumbs")
    }

    private func crumbRow(_ shown: [JSONCrumb?], squeezed: Bool = false) -> some View {
        HStack(spacing: 1) {
            ForEach(Array(shown.enumerated()), id: \.offset) { index, crumb in
                if index > 0 {
                    Image(systemName: "chevron.compact.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 1)
                }
                if let crumb {
                    let last = index == shown.count - 1
                    Button {
                        json.select(crumb.id, center: true)
                        if let tree = json.tree { tree.window?.makeFirstResponder(tree) }
                    } label: {
                        Text(crumb.title)
                            .font(.system(size: 12, weight: last ? .medium : .regular, design: index == 0 ? .monospaced : .default))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 160)
                            .fixedSize(horizontal: !squeezed, vertical: false)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(last ? .primary : .secondary)
                    .background(CrumbHover())
                    .help(crumb.title)
                    .testLabel(last ? "json-crumb-last" : "json-crumb:\(index)")
                } else {
                    Text("…").foregroundStyle(.tertiary)
                }
            }
        }
        .lineLimit(1)
    }

    private var size: some View {
        Text(ByteCountFormatter.string(fromByteCount: Int64(json.originalData.count), countStyle: .file))
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
            .help(json.document.map { "\($0.nodes.count.formatted()) values" } ?? "")
    }

    private var actions: some View {
        HStack(spacing: 4) {
            if json.error == nil {
                ViewerBarButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Collapse All", disabled: json.mode != .tree) {
                    json.collapseAll()
                }
                .testLabel("json-collapse-all")
                ViewerBarButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Expand All", disabled: json.mode != .tree) {
                    json.expandAll()
                }
                .testLabel("json-expand-all")
                copyMenu
            }
            ViewerBarButton(symbol: "arrow.down.circle", help: "Download JSON") { browser.downloadJSON(tab) }
                .testLabel("json-download")
        }
    }

    private var copyMenu: some View {
        Menu {
            copyItems
        } label: {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Copy")
        .testLabel("json-copy")
    }

    @ViewBuilder private var copyItems: some View {
        Button("Copy Formatted JSON") { json.copyJSON(0, minified: false) }
        Button("Copy Minified JSON") { json.copyJSON(0, minified: true) }
        if let node = json.selected {
            Divider()
            Button("Copy Value") { json.copyValue(node) }
            Button("Copy Path") { json.copyPath(node, jq: false) }
            Button("Copy Path for jq") { json.copyPath(node, jq: true) }
        }
    }

    private var overflowMenu: some View {
        Menu {
            if json.error == nil {
                Button("Collapse All") { json.collapseAll() }.disabled(json.mode != .tree)
                Button("Expand All") { json.expandAll() }.disabled(json.mode != .tree)
                Divider()
                copyItems
                Divider()
            }
            Button("Download JSON") { browser.downloadJSON(tab) }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
    }
}

/// A crumb lights up under the pointer.
private struct CrumbHover: View {
    @State private var hovering = false

    var body: some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.primary.opacity(hovering ? 0.07 : 0))
            .onHover { hovering = $0 }
    }
}

/// What's wrong with a file that isn't JSON, and where, over its text.
private struct JSONErrorStrip: View {
    let error: JSONErrorInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("\(Text("Not valid JSON:").fontWeight(.semibold)) \(error.message)")
                Spacer(minLength: 8)
                Text("Line \(error.line.formatted()), column \(error.column.formatted())")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .lineLimit(1)
            Text(excerpt)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
        .testLabel("json-error")
    }

    /// The text around the mistake, with the character it stopped at marked.
    private var excerpt: AttributedString {
        let characters = Array(error.excerpt)
        let at = min(error.caret, characters.count)
        var before = AttributedString(String(characters[..<at]))
        before.foregroundColor = .secondary
        var mark = AttributedString(at < characters.count ? String(characters[at]) : " ")
        mark.backgroundColor = Color.red.opacity(0.35)
        mark.foregroundColor = .primary
        var after = AttributedString(at < characters.count ? String(characters[(at + 1)...]) : "")
        after.foregroundColor = .secondary
        return before + mark + after
    }
}

/// A large JSON file on its way: how much has arrived, then how far
/// indexing has got, over the blank page standing in for it.
private struct JSONLoadCard: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let load: JSONLoad

    var body: some View {
        ZStack {
            Color(nsColor: .textBackgroundColor)
            VStack(spacing: 14) {
                Image(systemName: "curlybraces")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.secondary)
                Text(load.fileName)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                switch load.phase {
                case .arriving:
                    if load.total > 0 {
                        ProgressView(value: Double(min(load.received, load.total)), total: Double(load.total))
                            .frame(width: 260)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(arrived)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                case .indexing(let fraction):
                    ProgressView(value: fraction)
                        .frame(width: 260)
                    Text("Indexing \(size(load.total > 0 ? load.total : load.received))…")
                        .foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                if case .failed = load.phase {} else {
                    Button("Stop") { browser.cancelLargeJSON(in: tab) }
                        .controlSize(.small)
                        .testLabel("json-load-stop")
                }
            }
            .font(.system(size: 12))
            .padding(24)
        }
        .testLabel("json-load")
    }

    private var arrived: String {
        load.total > 0 ? "\(size(load.received)) of \(size(load.total))" : size(load.received)
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
