import AppKit
import Foundation
import PDFKit
import Testing
@testable import Hop

extension AllTests {
    @MainActor @Suite(.serialized) struct PDFViewerTests {
        private func samplePDF(pages: Int = 3, withOutline: Bool = false, withFormField: Bool = false) throws -> Data {
            let doc = PDFDocument()
            for index in 0..<pages {
                let image = NSImage(size: NSSize(width: 400, height: 500), flipped: true) { rect in
                    NSColor.white.setFill()
                    rect.fill()
                    ("Hop PDF sample page \(index + 1)" as NSString).draw(at: NSPoint(x: 36, y: 40),
                                                                           withAttributes: [.font: NSFont.systemFont(ofSize: 18)])
                    return true
                }
                let page = try #require(PDFPage(image: image))
                if withFormField, index == 0 {
                    let field = PDFAnnotation(bounds: CGRect(x: 40, y: 120, width: 200, height: 28), forType: .widget, withProperties: nil)
                    field.widgetFieldType = .text
                    field.fieldName = "signer"
                    field.widgetStringValue = ""
                    page.addAnnotation(field)
                }
                doc.insert(page, at: index)
            }
            if withOutline {
                let root = PDFOutline()
                for (idx, title) in ["Part One", "Part Two", "Part Three"].enumerated() where idx < doc.pageCount {
                    let child = PDFOutline()
                    child.label = title
                    if let page = doc.page(at: idx) {
                        child.destination = PDFDestination(page: page, at: NSPoint(x: 0, y: 500))
                    }
                    root.insertChild(child, at: idx)
                }
                doc.outlineRoot = root
            }
            return try #require(doc.dataRepresentation())
        }

        /// Builds a real PDF containing selectable text via CoreGraphics PDF context.
        private func textPDF(pages: [String]) throws -> Data {
            let mutable = NSMutableData()
            var mediaBox = CGRect(x: 0, y: 0, width: 400, height: 500)
            guard let consumer = CGDataConsumer(data: mutable as CFMutableData),
                  let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
                throw CancellationError()
            }
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            for text in pages {
                ctx.beginPDFPage(nil)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx
                (text as NSString).draw(at: NSPoint(x: 40, y: 420),
                                        withAttributes: [.font: NSFont.systemFont(ofSize: 18),
                                                         .foregroundColor: NSColor.black])
                NSGraphicsContext.restoreGraphicsState()
                ctx.endPDFPage()
            }
            ctx.closePDF()
            return mutable as Data
        }

        @Test func untouchedSaveKeepsExactOriginalBytesAndEditsSerialize() throws {
            let raw = try samplePDF(pages: 2, withFormField: true)
            let doc = try #require(PDFDocument(data: raw))
            let model = PDFViewerModel(document: doc, originalData: raw, fileName: "form.pdf", sourceURL: nil)

            #expect(!model.isEdited)
            #expect(model.currentData() == raw)

            // Rotate 4 times returns to 0 (unedited); 1 rotation marks edited.
            model.rotateAll()
            #expect(model.rotationDelta == 90)
            #expect(model.isEdited)
            #expect(model.currentData() != raw)
            for _ in 0..<3 { model.rotateAll() }
            #expect(model.rotationDelta == 0)
            #expect(!model.isEdited)
            #expect(model.currentData() == raw)

            // Filling a form widget marks edited and serializes the entered value.
            #expect(model.fillField("signer", value: "Ada Lovelace"))
            #expect(model.isEdited)
            let savedDoc = try #require(PDFDocument(data: model.currentData()))
            let widget = savedDoc.page(at: 0)?.annotations.first { $0.fieldName == "signer" }
            #expect(widget?.widgetStringValue == "Ada Lovelace")
        }

        @Test func findWrapsAndOutlineNavigationWorks() throws {
            let raw = try textPDF(pages: ["Alpha first page", "Beta second page", "Gamma third page"])
            let doc = try #require(PDFDocument(data: raw))
            let root = PDFOutline()
            for (i, label) in ["Part One", "Part Two", "Part Three"].enumerated() {
                let item = PDFOutline()
                item.label = label
                item.destination = PDFDestination(page: try #require(doc.page(at: i)), at: NSPoint(x: 0, y: 500))
                root.insertChild(item, at: i)
            }
            doc.outlineRoot = root

            let model = PDFViewerModel(document: doc, originalData: raw, fileName: "book.pdf", sourceURL: nil)
            #expect(model.hasOutline)
            #expect(model.outline.map(\.title) == ["Part One", "Part Two", "Part Three"])

            #expect(model.find("second", backwards: false))
            #expect(model.pageIndex == 1)
            #expect(!model.find("nonexistent", backwards: false))
            #expect(model.find("first", backwards: true))
            #expect(model.pageIndex == 0)

            model.go(to: model.outline[2])
            #expect(model.pageIndex == 2)
        }

        @Test func fragmentParsingZoomBoundsAndSettingsDefault() throws {
            #expect(PDFViewerModel.fragmentPage(in: URL(string: "https://example.com/a.pdf#page=4")) == 3)
            #expect(PDFViewerModel.fragmentPage(in: URL(string: "https://example.com/a.pdf#zoom=100&page=2")) == 1)
            #expect(PDFViewerModel.fragmentPage(in: URL(string: "https://example.com/a.pdf#page=0")) == nil)
            #expect(PDFViewerModel.urlWithoutFragment(URL(string: "https://example.com/a.pdf#page=3")!) == URL(string: "https://example.com/a.pdf")!)

            let raw = try textPDF(pages: ["One"])
            let model = PDFViewerModel(document: try #require(PDFDocument(data: raw)), originalData: raw, fileName: "a.pdf", sourceURL: nil)
            model.zoom(to: 99)
            #expect(model.scale == 6.0)
            #expect(!model.autoScales)
            model.zoom(to: 0.01)
            #expect(model.scale == 0.25)
            model.fitWidth()
            #expect(model.autoScales)

            // Older state.json without pdfViewer defaults to true.
            let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
            #expect(decoded.pdfViewer)
        }

        @Test func fixturesOnDiskHaveRealOutlineFormAndLockAndDeferredPositionSuppressesEarlySave() throws {
            let fixtures = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Fixtures", isDirectory: true)

            let outlineData = try Data(contentsOf: fixtures.appendingPathComponent("outline.pdf"))
            let preparedOutline = try #require(PDFViewerModel.prepare(data: outlineData))
            #expect(preparedOutline.document.pageCount == 3)
            #expect(preparedOutline.outline.map(\.title) == ["Part One", "Part Two", "Part Three"])
            #expect(preparedOutline.outline.compactMap(\.pageIndex) == [0, 1, 2])
            #expect(preparedOutline.widgetPages.isEmpty)

            let formData = try Data(contentsOf: fixtures.appendingPathComponent("form.pdf"))
            let preparedForm = try #require(PDFViewerModel.prepare(data: formData))
            #expect(preparedForm.widgetPages == [0])

            let lockedData = try Data(contentsOf: fixtures.appendingPathComponent("locked.pdf"))
            // Locked PDFs return nil from prepare so Hop falls back to WebKit's password UI.
            #expect(PDFViewerModel.prepare(data: lockedData) == nil)
            let rawLocked = try #require(PDFDocument(data: lockedData))
            #expect(rawLocked.isLocked)

            // Deferred initial position does not overwrite saved position until layout applies it.
            let model = PDFViewerModel(prepared: preparedOutline, originalData: outlineData, fileName: "outline.pdf", sourceURL: nil)
            var savedPositions: [PDFViewerPosition] = []
            model.onPositionChanged = { savedPositions.append($0) }
            model.deferInitialPosition(PDFViewerPosition(pageIndex: 2, scale: 1.5, autoScales: false, sidebar: .contents))
            #expect(model.hasPendingInitialNavigation)
            #expect(model.pageIndex == 2)
            #expect(model.sidebar == .contents)
            #expect(savedPositions.isEmpty)
            model.syncFromView()
            #expect(savedPositions.isEmpty)
            model.applyPendingInitialNavigationIfReady()
            #expect(!model.hasPendingInitialNavigation)
            model.go(toPage: 1)
            #expect(savedPositions.last?.pageIndex == 1)
        }
    }
}
