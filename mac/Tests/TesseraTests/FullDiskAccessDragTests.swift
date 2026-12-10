import AppKit
import Testing

@testable import Tessera

@MainActor
@Test func fullDiskAccessDragReferencesOriginalBundle() throws {
    let url = URL(fileURLWithPath: "/Users/tester/Desktop/方寸 测试.app", isDirectory: true)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    #expect(pasteboard.writeObjects([AppDragChip.pasteboardItem(for: url)]))
    #expect(pasteboard.pasteboardItems?.first?.types == [.fileURL])
    let urls = try #require(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
    #expect(urls == [url])
}

@MainActor
@Test func fullDiskAccessDragKeepsSystemSettingsInFront() throws {
    let view = BundleDragSource.DragView()
    let event = try #require(
        NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )
    )
    #expect(view.acceptsFirstMouse(for: event))
    #expect(view.shouldDelayWindowOrdering(for: event))
}
