import AppKit
import Testing

@testable import Tessera

@MainActor
@Test func flightIsAboveTheSheetAndCoversTheCapacityBar() async throws {
    _ = NSApplication.shared
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    let main = NSWindow(contentRect: NSRect(x: 160, y: 240, width: 800, height: 520),
                        styleMask: [.titled], backing: .buffered, defer: false)
    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260),
                         styleMask: [.titled], backing: .buffered, defer: false)
    let bar = NSView(frame: NSRect(x: 12, y: 30, width: 180, height: 7))
    main.contentView?.addSubview(bar)
    let flight = SpaceReclaimFlightCoordinator()
    flight.capacityBarView = bar
    main.orderFront(nil)
    main.beginSheet(sheet, completionHandler: nil)
    defer {
        flight.cancelAll()
        main.endSheet(sheet)
        sheet.orderOut(nil)
        main.orderOut(nil)
    }
    var landedBytes: UInt64?
    flight.onImpact = { [weak flight] in
        if flight?.showsImpactBadge == true { landedBytes = flight?.activeImpact?.freedBytes }
    }
    flight.trigger(freedBytes: 1_532_000_000, permanent: false)
    let overlay = try #require(sheet.childWindows?.first)
    #expect(overlay.ignoresMouseEvents)
    #expect(overlay.frame.contains(sheet.frame))
    #expect(overlay.frame.contains(main.convertToScreen(bar.convert(bar.bounds, to: nil))))
    #expect(overlay.contentView?.bounds.size == overlay.frame.size)
    let numbers = try #require(NSWindow.windowNumbers(options: []))
    let overlayIndex = try #require(numbers.firstIndex(of: NSNumber(value: overlay.windowNumber)))
    let sheetIndex = try #require(numbers.firstIndex(of: NSNumber(value: sheet.windowNumber)))
    #expect(overlayIndex < sheetIndex)
    let deadline = ContinuousClock.now + .seconds(8)
    while landedBytes == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(landedBytes == 1_532_000_000)
}
