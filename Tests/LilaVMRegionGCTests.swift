import XCTest
@testable import LilaCompiler

final class LilaVMRegionGCTests: XCTestCase {
    private func makeRegionWithRootSlot(value: VMValue = .int64(7)) -> (VMRegionHeap, VMValue) {
        let region = VMRegionHeap()
        let slotID = region.allocate(value)
        let slotPointer = VMValue.pointer(
            kind: .multiple(isMutable: true),
            target: .regionSlot(VMRegionSlotRef(region: region, slotID: slotID))
        )
        return (region, slotPointer)
    }

    private func collectReachableSlots(
        targetRegion: VMRegionHeap,
        globalValues: [VMValue]
    ) -> Set<Int> {
        var marker = RegionGCMarker(targetRegion: targetRegion)
        marker.seedRoots(callStack: [], globalValues: globalValues, dropActions: [])
        marker.markReachable()
        return marker.reachableSlots
    }

    func testRegionGCReachesSlotsThroughSynchronizedBoxFieldsAndRefs() {
        let (region, slotPointer) = makeRegionWithRootSlot()
        let box = VMSynchronizedBox(fields: [slotPointer])
        let root = VMValue.syncObject(typeID: 0, box: box)

        XCTAssertEqual(
            collectReachableSlots(targetRegion: region, globalValues: [root]),
            [0],
            "A region slot reachable through a synchronized-object field must stay live"
        )

        let fieldRef = VMValue.ref(.syncBoxField(box: box, fieldIndex: 0))
        XCTAssertEqual(
            collectReachableSlots(targetRegion: region, globalValues: [fieldRef]),
            [0],
            "A synchronized-object field ref must keep its target slot live"
        )
    }

    func testRegionGCReachesSlotsThroughInvocationArgsAndCaptures() {
        let (region, argPointer) = makeRegionWithRootSlot(value: .int64(11))
        let captureSlotID = region.allocate(.int64(22))
        let capturePointer = VMValue.pointer(
            kind: .multiple(isMutable: true),
            target: .regionSlot(VMRegionSlotRef(region: region, slotID: captureSlotID))
        )
        let captureCell = VMCaptureCell(capturePointer)
        let invocationBox = VMInvocationBox(
            funcID: 0,
            captures: [captureCell],
            args: [argPointer],
            returnType: .void,
            effects: .none,
            isPure: true
        )

        XCTAssertEqual(
            collectReachableSlots(targetRegion: region, globalValues: [.invocation(invocationBox)]),
            [0, 1],
            "A region slot reachable through invocation args or captures must stay live"
        )
    }

    func testRegionGCReachesSlotsThroughCompletedThreadHandlePayload() {
        let (region, resultPointer) = makeRegionWithRootSlot(value: .int64(33))
        let handleBox = VMThreadHandleBox(returnType: .void, threadName: "GCWorker")
        XCTAssertFalse(handleBox.finish(with: resultPointer))

        XCTAssertEqual(
            collectReachableSlots(targetRegion: region, globalValues: [.threadHandle(handleBox)]),
            [0],
            "A region slot in a completed thread-handle result must stay live until joined or detached"
        )
    }
}
