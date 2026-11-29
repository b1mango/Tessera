import CTesseraCore
import Testing

@testable import Tessera

@Suite("Rust core bridge")
struct CoreBridgeTests {
    @Test func abiVersionMatchesHeader() {
        #expect(ts_abi_version() == 1)
        #expect(ts_abi_version() == UInt32(TS_ABI_VERSION))
    }

    @Test func tsRectLayoutIsPacked() {
        #expect(MemoryLayout<TsRect>.size == 24)
        #expect(MemoryLayout<TsRect>.stride == 24)
        #expect(MemoryLayout<TsRect>.alignment == 4)
    }

    @Test func demoTreeHasExpectedNodeCount() throws {
        let tree = try #require(CoreTree.demo())
        #expect(tree.nodeCount == 35)
    }

    @Test func invalidInputsReturnNil() throws {
        let tree = try #require(CoreTree.demo())
        #expect(tree.computeLayout(width: 0, height: 100) == nil)
        #expect(tree.computeLayout(root: 10_000, width: 100, height: 100) == nil)
    }

    @Test func layoutOutlivesTreeAndBorrowsRectsInPlace() throws {
        let width: Float = 1100
        let height: Float = 690
        var tree: CoreTree? = CoreTree.demo()
        #expect(tree != nil)
        let layout = try #require(tree?.computeLayout(width: width, height: height))
        tree = nil
        #expect(tree == nil)

        let firstAddress = layout.withRectsBuffer { $0.baseAddress }
        let secondAddress = layout.withRectsBuffer { $0.baseAddress }
        #expect(firstAddress != nil)
        #expect(firstAddress == secondAddress, "Rust buffer must be lent, not copied")

        layout.withRectsBuffer { rects in
            #expect(rects.count == layout.count)
            #expect(rects.count == 35)
            #expect(rects[0].x == 0 && rects[0].y == 0)
            #expect(rects[0].w == width && rects[0].h == height)
            for rect in rects {
                #expect(rect.w > 0 && rect.h > 0)
                #expect(rect.x >= 0 && rect.y >= 0)
                #expect(Double(rect.x) + Double(rect.w) <= Double(width))
                #expect(Double(rect.y) + Double(rect.h) <= Double(height))
            }
            #expect(rects.contains { $0.flags & UInt8(TS_RECT_FLAG_CLEANABLE) != 0 })
            #expect(rects.contains { $0.isCleanable })
            #expect(rects.contains { $0.isDirectory })
        }
    }
}
