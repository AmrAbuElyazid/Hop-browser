import AppKit
import PDFKit
import SwiftUI

/// Hop's persistent PDF toolbar and collapsible Thumbnails / Contents sidebar,
/// drawn in SwiftUI over the insets reserved by `PDFViewerContainer`.
struct PDFChrome: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let pdf: PDFViewerModel

    var body: some View {
        VStack(spacing: 0) {
            PDFToolbar(tab: tab, pdf: pdf)
                .frame(height: PDFViewerModel.barHeight)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(alignment: .bottom) { Divider() }
            HStack(spacing: 0) {
                if pdf.sidebar != .hidden {
                    PDFSidebarView(pdf: pdf, tint: browser.currentSpace.tint.color)
                        .frame(width: PDFViewerModel.sidebarWidth)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .overlay(alignment: .trailing) { Divider() }
                }
                Color.clear.allowsHitTesting(false)
            }
        }
        .testLabel("pdf-chrome")
    }
}

private struct PDFToolbar: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let pdf: PDFViewerModel
    @State private var pageDraft = ""

    private static let zoomPresets: [CGFloat] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 4.0]

    var body: some View {
        HStack(spacing: 6) {
            sidebarAndPages
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    zoomControls
                    Divider().frame(height: 16).padding(.horizontal, 2)
                    actionButtons
                }
                HStack(spacing: 4) {
                    compactZoomControls
                    overflowMenu(includeZoom: false)
                }
                overflowMenu(includeZoom: true)
            }
        }
        .padding(.horizontal, 10)
        .font(.system(size: 12))
    }

    private var sidebarAndPages: some View {
        HStack(spacing: 4) {
            ViewerBarButton(symbol: "sidebar.leading", help: "Toggle Sidebar", active: pdf.sidebar != .hidden) {
                pdf.toggleSidebar()
            }
            .testLabel("pdf-sidebar-toggle")

            Divider().frame(height: 16).padding(.horizontal, 2)

            ViewerBarButton(symbol: "chevron.up", help: "Previous Page", disabled: pdf.pageIndex <= 0) {
                pdf.previousPage()
            }
            .testLabel("pdf-prev")

            ViewerBarButton(symbol: "chevron.down", help: "Next Page", disabled: pdf.pageIndex >= pdf.pageCount - 1) {
                pdf.nextPage()
            }
            .testLabel("pdf-next")

            FocusField(name: "pdfpage",
                       text: "\(pdf.pageIndex + 1)",
                       placeholder: "",
                       fontSize: 12,
                       endsOnClickElsewhere: true,
                       autoFocus: false,
                       onChange: { typed, _ in pageDraft = typed },
                       onCommand: { selector in
                           switch selector {
                           case #selector(NSResponder.insertNewline(_:)):
                               commitPage()
                           case #selector(NSResponder.cancelOperation(_:)):
                               revertPageAndFocusPDF()
                           case #selector(NSResponder.moveUp(_:)):
                               pdf.previousPage()
                           case #selector(NSResponder.moveDown(_:)):
                               pdf.nextPage()
                           default:
                               return false
                           }
                           return true
                       },
                       onEnd: { commitPage() })
                .frame(width: 34, height: 22)
                .padding(.horizontal, 4)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.06)))
                .testLabel("pdf-page-field")
                .onAppear { pageDraft = "\(pdf.pageIndex + 1)" }
                .onChange(of: pdf.pageIndex) { pageDraft = "\(pdf.pageIndex + 1)" }

            Text("of \(pdf.pageCount)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 4) {
            ViewerBarButton(symbol: "minus", help: "Zoom Out (⌘−)") { pdf.zoom(byFactor: 0.8) }
                .testLabel("pdf-zoom-out")
            zoomMenu
            ViewerBarButton(symbol: "plus", help: "Zoom In (⌘+)") { pdf.zoom(byFactor: 1.25) }
                .testLabel("pdf-zoom-in")
            ViewerBarButton(symbol: "arrow.left.and.right", help: "Fit Width", active: pdf.autoScales) {
                pdf.fitWidth()
            }
            .testLabel("pdf-fit-width")
            ViewerBarButton(symbol: "rotate.right", help: "Rotate Clockwise") { pdf.rotateAll() }
                .testLabel("pdf-rotate")
        }
    }

    private var compactZoomControls: some View {
        HStack(spacing: 2) {
            ViewerBarButton(symbol: "minus", help: "Zoom Out (⌘−)") { pdf.zoom(byFactor: 0.8) }
                .testLabel("pdf-zoom-out")
            zoomMenu
            ViewerBarButton(symbol: "plus", help: "Zoom In (⌘+)") { pdf.zoom(byFactor: 1.25) }
                .testLabel("pdf-zoom-in")
        }
    }

    private var zoomMenu: some View {
        Menu {
            ForEach(Self.zoomPresets, id: \.self) { level in
                Button("\(Int((level * 100).rounded()))%") { pdf.zoom(to: level) }
            }
            Divider()
            Button("Fit Width") { pdf.fitWidth() }
            Button("Actual Size") { pdf.zoom(to: 1) }
        } label: {
            Text("\(Int((pdf.scale * 100).rounded()))%")
                .monospacedDigit()
                .frame(minWidth: 42)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Zoom Level")
        .testLabel("pdf-zoom-menu")
    }

    private var actionButtons: some View {
        HStack(spacing: 4) {
            ViewerBarButton(symbol: "arrow.down.circle", help: "Download PDF") { browser.downloadPDF(tab) }
                .testLabel("pdf-download")
            ViewerBarButton(symbol: "arrow.up.forward.app", help: "Open in Preview") { browser.openPDFInPreview(tab) }
                .testLabel("pdf-preview")
            ViewerBarButton(symbol: "printer", help: Shortcuts.shared.help("Print", .print), disabled: !pdf.canPrint) { browser.printPage(tab.webView) }
                .testLabel("pdf-print")
        }
    }

    private func overflowMenu(includeZoom: Bool) -> some View {
        Menu {
            if includeZoom {
                Button("Zoom In") { pdf.zoom(byFactor: 1.25) }
                Button("Zoom Out") { pdf.zoom(byFactor: 0.8) }
                Button("Actual Size") { pdf.zoom(to: 1) }
            }
            Button("Fit Width") { pdf.fitWidth() }
            Button("Rotate Clockwise") { pdf.rotateAll() }
            Divider()
            Button("Download PDF") { browser.downloadPDF(tab) }
            Button("Open in Preview") { browser.openPDFInPreview(tab) }
            Button("Print…") { browser.printPage(tab.webView) }
                .disabled(!pdf.canPrint)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More PDF Actions")
    }

    private func commitPage() {
        let digits = pageDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Int(digits), n >= 1 {
            pdf.go(toPage: n - 1)
        }
        pageDraft = "\(pdf.pageIndex + 1)"
        focusPDF()
    }

    private func revertPageAndFocusPDF() {
        let current = "\(pdf.pageIndex + 1)"
        pageDraft = current
        if let editor = pdf.pdfView?.window?.firstResponder as? NSTextView, editor.isFieldEditor {
            editor.string = current
        }
        focusPDF()
    }

    private func focusPDF() {
        if let view = pdf.pdfView, let window = view.window {
            window.makeFirstResponder(view)
        }
    }
}

struct ViewerBarButton: View {
    let symbol: String
    var help: String = ""
    var active = false
    var disabled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? AnyShapeStyle(.tertiary) : active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(active ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hovering && !disabled ? 0.08 : 0)))
        .onHover { hovering = $0 }
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct PDFSidebarView: View {
    let pdf: PDFViewerModel
    let tint: Color

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                sidebarTab("Pages", mode: .pages, disabled: false, label: "pdf-tab-pages")
                sidebarTab("Contents", mode: .contents, disabled: !pdf.hasOutline, label: "pdf-tab-contents")
            }
            .padding(8)
            Divider()
            if pdf.sidebar == .contents, pdf.hasOutline {
                PDFOutlineSidebar(pdf: pdf, tint: tint)
            } else {
                PDFThumbnailsSidebar(pdf: pdf, tint: tint)
            }
        }
    }

    private func sidebarTab(_ title: String, mode: PDFSidebarMode, disabled: Bool, label: String) -> some View {
        let selected = pdf.sidebar == mode
        return Button { pdf.setSidebar(mode) } label: {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.primary.opacity(0.1) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? .tertiary : selected ? .primary : .secondary)
        .disabled(disabled)
        .testLabel(label)
    }
}

private struct PDFThumbnailsSidebar: View {
    let pdf: PDFViewerModel
    let tint: Color

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView(.vertical) {
                LazyVStack(spacing: 12) {
                    ForEach(0..<pdf.pageCount, id: \.self) { index in
                        PDFThumbnailRow(document: pdf.document, pageIndex: index, rotation: pdf.rotationDelta,
                                        selected: pdf.pageIndex == index, tint: tint) {
                            pdf.go(toPage: index)
                        }
                        .id(index)
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
            }
            .onChange(of: pdf.pageIndex) { _, next in
                withAnimation(.easeOut(duration: 0.18)) { scroller.scrollTo(next, anchor: .center) }
            }
        }
    }
}

private struct PDFThumbnailRow: View {
    let document: PDFDocument
    let pageIndex: Int
    let rotation: Int
    let selected: Bool
    let tint: Color
    let onSelect: () -> Void
    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .frame(maxWidth: 120, minHeight: 96, maxHeight: 150)
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(selected ? tint : .clear, lineWidth: 2)
                .padding(-2))
            Text("\(pageIndex + 1)")
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(selected ? .primary : .secondary)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .accessibilityElement()
        .accessibilityLabel("Page \(pageIndex + 1)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, onSelect)
        .task(id: "\(pageIndex)-\(rotation)") {
            guard let page = document.page(at: pageIndex) else { return }
            thumbnail = page.thumbnail(of: CGSize(width: 240, height: 300), for: .cropBox)
        }
        .testLabel("pdf-thumb:\(pageIndex + 1)")
    }
}

private struct PDFOutlineSidebar: View {
    let pdf: PDFViewerModel
    let tint: Color

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(pdf.outline) { item in
                    PDFOutlineRow(item: item, depth: 0, pdf: pdf, tint: tint)
                }
            }
            .padding(8)
        }
    }
}

private struct PDFOutlineRow: View {
    let item: PDFOutlineItem
    let depth: Int
    let pdf: PDFViewerModel
    let tint: Color
    @State private var open = true

    var body: some View {
        let selected = item.pageIndex != nil && item.pageIndex == pdf.pageIndex
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if item.children != nil {
                    Button { open.toggle() } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .frame(width: 14, height: 14)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(open ? "Hide Sections" : "Show Sections")
                } else {
                    Color.clear.frame(width: 14, height: 14)
                }
                Text(item.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { pdf.go(to: item) }
                Spacer(minLength: 4)
                if let label = item.pageLabel {
                    Text(label)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, CGFloat(depth) * 12)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? tint.opacity(0.16) : .clear))
            .contentShape(Rectangle())
            .onTapGesture { pdf.go(to: item) }
            .testLabel("pdf-outline:" + item.title)

            if open, let children = item.children {
                ForEach(children) { child in
                    PDFOutlineRow(item: child, depth: depth + 1, pdf: pdf, tint: tint)
                }
            }
        }
    }
}
