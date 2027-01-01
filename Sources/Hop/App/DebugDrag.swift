#if DEBUG
import AppKit

/// Something carried over a window from outside it, for tests: links or files
/// on a pasteboard of its own, handed to whatever AppKit would hand a real
/// drag to there. The person's own pointer and drag pasteboard aren't touched.
final class DebugDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingDestinationWindow: NSWindow?
    let draggingSource: Any?
    let draggingSourceOperationMask: NSDragOperation
    private(set) var draggingLocation = NSPoint.zero
    private var over: NSView?
    /// What letting go here would do.
    private(set) var operation: NSDragOperation = []

    init(_ urls: [URL], in window: NSWindow?, from source: Any? = nil, allowing mask: NSDragOperation = [.copy, .link, .generic]) {
        draggingDestinationWindow = window
        draggingSource = source
        draggingSourceOperationMask = mask
        super.init()
        draggingPasteboard.writeObjects(urls as [NSURL])
    }

    /// The pointer moves here (window coordinates).
    func move(to point: NSPoint) {
        draggingLocation = point
        let next = destination(at: point)
        if next !== over {
            over?.draggingExited(self)
            over = next
            operation = next?.draggingEntered(self) ?? []
        } else {
            operation = next?.draggingUpdated(self) ?? []
        }
    }

    /// Lets go. True if something took it.
    func drop() -> Bool {
        defer { end() }
        guard let over, !operation.isEmpty, over.prepareForDragOperation(self) else { return false }
        return over.performDragOperation(self)
    }

    /// The drag is over, whether or not anything took it.
    func end() {
        over?.draggingEnded(self)
        over = nil
        draggingPasteboard.releaseGlobally()
    }

    /// The view AppKit would ask, by its own lookup (outside its public
    /// interface, so asked for before use).
    private func destination(at point: NSPoint) -> NSView? {
        let lookup = NSSelectorFromString("_hitTest:dragTypes:")
        guard let root = draggingDestinationWindow?.contentView?.superview, root.responds(to: lookup),
              let types = draggingPasteboard.types else { return nil }
        typealias Lookup = @convention(c) (NSView, Selector, UnsafePointer<NSPoint>, NSSet) -> Unmanaged<NSView>?
        var point = point
        let find = unsafeBitCast(root.method(for: lookup), to: Lookup.self)
        return find(root, lookup, &point, NSSet(array: types.map(\.rawValue)))?.takeUnretainedValue()
    }

    // What a drag also carries, none of it used here.
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
#endif
