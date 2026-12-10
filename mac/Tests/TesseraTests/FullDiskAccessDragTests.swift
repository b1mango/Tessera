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
