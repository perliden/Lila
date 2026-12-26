import XCTest
@testable import LilaCompiler

final class LilaIRResidualDebtTests: LilaTestCase {
    private final class LockedOutput: @unchecked Sendable {
        // Lock-protected shared buffer; safe for runtime host callbacks.
        private let lock = NSLock()
        private var chunks: [String] = []

        func append(_ text: String) {
            lock.lock()
            chunks.append(text)
            lock.unlock()
        }

        func read() -> String {
            lock.lock()
            defer { lock.unlock() }
            return chunks.joined()
        }
    }

    private func lowerSource(_ source: String) throws -> IRModule {
        let ast = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(ast)
        let ir = try LilaIRLowerer.lowerProgram(statements: checked.statements, mainName: checked.mainName)
        try IRVerifier.verify(ir)
        return ir
    }

    private func objectField(
        _ name: String,
        type: IRTypeDescriptor = .int64,
        irType: IRType = .int64
    ) -> IRObjectFieldLayout {
        IRObjectFieldLayout(
            name: name,
            type: type,
            irType: irType,
            isMutable: true,
            visibility: .private
        )
    }

    // MARK: - IR-owned special layout classification

    func testLoweringPopulatesSpecialLayoutAndVariantRoleMetadata() throws {
        let source = """
        open std.collections
        open std.string
        open std.fs

        fn main() {
            let _ := readText("missing")
            var nums: Array<Int> := [1, 2, 3]
            var total := 0
            {
                let sl := nums.slice(1, 3)
                total := total + sl.count()
            }
            {
                let ms := nums.mutSlice(1, 3)
                total := total + ms.count()
            }
            let text := "hello"
            let ss := asSlice(text)
            total := total + ss.byteCount()
            for i in 0..<3 {
                for j in 0..2 {
                    let _ := i + j
                }
            }
            println(total)
        }
        """
        let ir = try lowerSource(source)

        let arrayID = try XCTUnwrap(ir.objectIDByName["std.collections.Array__mono<Int64>"])
        let array = ir.objects[arrayID]
        XCTAssertEqual(array.specialKind, .array)
        XCTAssertEqual(array.fieldRoles.storage, array.fieldIndex(named: "storage"))
        XCTAssertEqual(array.fieldRoles.length, array.fieldIndex(named: "len"))
        XCTAssertEqual(array.fieldRoles.capacity, array.fieldIndex(named: "cap"))

        let sliceID = try XCTUnwrap(ir.objectIDByName["std.collections.Slice__mono<Int64>"])
        let slice = ir.objects[sliceID]
        XCTAssertEqual(slice.specialKind, .slice)
        XCTAssertEqual(slice.fieldRoles.buffer, slice.fieldIndex(named: "buf"))
        XCTAssertEqual(slice.fieldRoles.offset, slice.fieldIndex(named: "offset"))
        XCTAssertEqual(slice.fieldRoles.length, slice.fieldIndex(named: "len"))

        let mutSliceID = try XCTUnwrap(ir.objectIDByName["std.collections.MutSlice__mono<Int64>"])
        let mutSlice = ir.objects[mutSliceID]
        XCTAssertEqual(mutSlice.specialKind, .mutSlice)
        XCTAssertEqual(mutSlice.fieldRoles.buffer, mutSlice.fieldIndex(named: "buf"))

        let stringSliceID = try XCTUnwrap(ir.objectIDByName[LilaStdlibNames.stringSlice])
        let stringSlice = ir.objects[stringSliceID]
        XCTAssertEqual(stringSlice.specialKind, .stringSlice)
        XCTAssertEqual(stringSlice.fieldRoles.base, stringSlice.fieldIndex(named: "base"))
        XCTAssertEqual(stringSlice.fieldRoles.byteOffset, stringSlice.fieldIndex(named: "byteOffset"))
        XCTAssertEqual(stringSlice.fieldRoles.byteLength, stringSlice.fieldIndex(named: "byteLength"))

        let rangeID = try XCTUnwrap(ir.structs.first { $0.name.hasPrefix("\(LilaStdlibNames.range)__mono<") }?.id)
        let range = ir.structs[rangeID]
        XCTAssertEqual(range.specialKind, .range)
        XCTAssertEqual(range.fieldRoles.start, range.fieldIndex(named: "start"))
        XCTAssertEqual(range.fieldRoles.end, range.fieldIndex(named: "end"))

        let closedRangeID = try XCTUnwrap(ir.structs.first { $0.name.hasPrefix("\(LilaStdlibNames.closedRange)__mono<") }?.id)
        let closedRange = ir.structs[closedRangeID]
        XCTAssertEqual(closedRange.specialKind, .closedRange)
        XCTAssertEqual(closedRange.fieldRoles.start, closedRange.fieldIndex(named: "start"))
        XCTAssertEqual(closedRange.fieldRoles.end, closedRange.fieldIndex(named: "end"))

        let sideEffectID = try XCTUnwrap(ir.unionIDByName[BuiltinReflectUnionKind.sideEffect.name])
        let sideEffect = ir.unions[sideEffectID]
        XCTAssertEqual(sideEffect.specialKind, .reflectSideEffect)
        XCTAssertEqual(sideEffect.variantRoles.reflectSideEffectRoles.count, sideEffect.variants.count)
        XCTAssertNotNil(sideEffect.variantRoles.pure)
        XCTAssertNotNil(sideEffect.variantRoles.contained)

        let pointerAccessID = try XCTUnwrap(ir.unionIDByName[BuiltinReflectUnionKind.pointerAccess.name])
        let pointerAccess = ir.unions[pointerAccessID]
        XCTAssertEqual(pointerAccess.specialKind, .reflectPointerAccess)
        XCTAssertEqual(pointerAccess.variantRoles.single, pointerAccess.variantIndex(named: "Single"))
        XCTAssertEqual(pointerAccess.variantRoles.notAPointer, pointerAccess.variantIndex(named: "NotAPointer"))

        let fsErrorID = try XCTUnwrap(ir.unionIDByName[LilaStdlibNames.fsError])
        let fsError = ir.unions[fsErrorID]
        XCTAssertEqual(fsError.specialKind, .fsError)
        XCTAssertEqual(
            fsError.variantRoles.fsErrorRoles.compactMap { $0 },
            IRFsErrorVariantRole.allCases
        )
        XCTAssertEqual(fsError.variantRoles.fsErrorRoles.count, fsError.variants.count)

        let dumped = ir.dump()
        XCTAssertTrue(dumped.contains("special=array"), dumped)
        XCTAssertTrue(dumped.contains("special=slice"), dumped)
        XCTAssertTrue(dumped.contains("special=range"), dumped)
        XCTAssertTrue(dumped.contains("special=reflectSideEffect"), dumped)
        XCTAssertTrue(dumped.contains("-- Buffer Storage Drop Layouts --"), dumped)
        XCTAssertTrue(dumped.contains("buffer<i64>"), dumped)
    }

    func testVMTypeMetadataConsumesStoredRolesAfterLayoutAndFieldRenames() throws {
        var module = BytecodeModule()
        module.layouts.objects.append(IRObjectLayout(
            id: 0,
            name: "RenamedArray",
            isSynchronized: false,
            fields: [
                objectField("renamedLength"),
                objectField("renamedStorage", type: .buffer(.int64), irType: .buffer(.int64)),
                objectField("renamedCapacity"),
            ],
            specialKind: .array,
            fieldRoles: IRObjectFieldRoles(storage: 1, length: 0, capacity: 2)
        ))
        module.layouts.objectIDByName["RenamedArray"] = 0
        module.layouts.bufferLayouts = [
            IRBufferLayout(
                elementType: .int64,
                elementSize: 8,
                elementAlignment: 8,
                elementNeedsDrop: false,
                elementDestructor: .none,
                skipsUninitializedSlots: true,
                dropStrategy: .none
            )
        ]

        let metadata = VMTypeMetadata(module: module)
        XCTAssertEqual(
            metadata.objectInfo(for: 0)?.displayKind,
            .array(storageField: 1, lengthField: 0, capacityField: 2)
        )
        XCTAssertEqual(metadata.arrayElementTypeByLayoutName["RenamedArray"], .int64)

        let array = VMValue.objectVal(typeID: 0, fields: [
            .int64(2),
            .buffer(elements: [.int64(5), .int64(6)], capacity: 2),
            .int64(2),
        ])
        XCTAssertEqual(try array.format(in: module, metadata: metadata), "[5, 6]")
    }

    func testVMTypeMetadataUsesStoredFsErrorVariantRoles() throws {
        var module = BytecodeModule()
        let roles: [IRFsErrorVariantRole?] = [
            .ioFailure, .notFound, .permissionDenied, .alreadyExists,
            .isDirectory, .notDirectory, .invalidUtf8,
        ]
        module.layouts.unions.append(IRUnionLayout(
            id: 0,
            name: "RenamedFsError",
            variants: roles.enumerated().map { idx, _ in
                IRUnionVariantLayout(
                    name: "Renamed\(idx)",
                    fields: [IRStructFieldLayout(name: "detail", type: .string, irType: .string)]
                )
            },
            specialKind: .fsError,
            variantRoles: IRUnionVariantRoles(fsErrorRoles: roles)
        ))
        module.layouts.unionIDByName["RenamedFsError"] = 0
        let metadata = VMTypeMetadata(module: module)
        XCTAssertEqual(metadata.fsErrorUnionID, 0)
        XCTAssertEqual(metadata.fsErrorVariantIndexByCode[.ioFailure], 0)
        XCTAssertEqual(metadata.fsErrorVariantIndexByCode[.notFound], 1)
        XCTAssertEqual(metadata.fsErrorVariantIndexByCode[.invalidUtf8], 6)
    }

    func testIRVerifierRejectsMalformedSpecialLayoutMetadata() {
        var mod = IRModule()
        mod.layouts.objects = [
            IRObjectLayout(
                id: 0,
                name: "BrokenArray",
                isSynchronized: false,
                fields: [objectField("storage", type: .buffer(.int64), irType: .buffer(.int64))],
                specialKind: .array,
                fieldRoles: IRObjectFieldRoles(storage: 0)
            )
        ]
        XCTAssertThrowsError(try IRVerifier.verify(mod)) { error in
            guard case .invalidABIMetadata(let detail) = error as? IRVerificationError else {
                return XCTFail("Expected invalidABIMetadata, got \(error)")
            }
            XCTAssertTrue(detail.contains("missing required 'length' role"), detail)
        }
    }

    // MARK: - Buffer storage drop contract

    private func makeBufferLayoutTable() throws -> IRLayoutTable {
        var layouts = IRLayoutTable()
        layouts.structs.append(IRStructLayout(
            id: 0,
            name: "Res",
            fields: [IRStructFieldLayout(name: "id", type: .int64, irType: .int64)],
            needsDrop: true
        ))
        layouts.structIDByName["Res"] = 0
        layouts.objects.append(IRObjectLayout(
            id: 0,
            name: "Holder",
            isSynchronized: false,
            fields: [
                objectField("scalars", type: .buffer(.int64), irType: .buffer(.int64)),
                objectField("res", type: .buffer(.custom("Res")), irType: .buffer(.structType(0))),
                objectField(
                    "nested",
                    type: .buffer(.buffer(.custom("Res"))),
                    irType: .buffer(.buffer(.structType(0)))
                ),
            ]
        ))
        layouts.objectIDByName["Holder"] = 0
        try layouts.finalizeABI()
        return layouts
    }

    func testBufferStorageDropMetadataStrategiesAndNestedBuffers() throws {
        let layouts = try makeBufferLayoutTable()
        let scalar = try XCTUnwrap(layouts.bufferLayouts.first { $0.elementType == .int64 })
        XCTAssertEqual(scalar.elementSize, 8)
        XCTAssertEqual(scalar.elementAlignment, 8)
        XCTAssertFalse(scalar.elementNeedsDrop)
        XCTAssertEqual(scalar.elementDestructor, .none)
        XCTAssertEqual(scalar.dropStrategy, .none)
        XCTAssertTrue(scalar.skipsUninitializedSlots)

        let res = try XCTUnwrap(layouts.bufferLayouts.first { $0.elementType == .structType(0) })
        XCTAssertEqual(res.elementSize, 8)
        XCTAssertEqual(res.elementAlignment, 8)
        XCTAssertTrue(res.elementNeedsDrop)
        XCTAssertEqual(res.elementDestructor.abi, .valueRecord)
        XCTAssertEqual(res.dropStrategy, .traverseElements)
        XCTAssertTrue(res.skipsUninitializedSlots)

        let nested = try XCTUnwrap(layouts.bufferLayouts.first { $0.elementType == .buffer(.structType(0)) })
        XCTAssertEqual(nested.elementSize, 8)
        XCTAssertEqual(nested.elementAlignment, 8)
        XCTAssertTrue(nested.elementNeedsDrop)
        XCTAssertEqual(nested.elementDestructor.abi, .bufferElements)
        XCTAssertEqual(nested.dropStrategy, .traverseElements)

        XCTAssertEqual(layouts.dropRecord(for: .buffer(.int64)).bufferLayout, scalar)
        XCTAssertEqual(layouts.dropRecord(for: .buffer(.structType(0))).bufferLayout, res)
        XCTAssertEqual(
            layouts.dropRecord(for: .buffer(.buffer(.structType(0)))).bufferLayout,
            nested
        )

        var mod = IRModule()
        mod.layouts = layouts
        let dumped = mod.dump()
        XCTAssertTrue(dumped.contains("-- Buffer Storage Drop Layouts --"), dumped)
        XCTAssertTrue(dumped.contains("buffer<i64>: elemSize=8, elemAlign=8, elemNeedsDrop=false, strategy=none"), dumped)
        XCTAssertTrue(dumped.contains("buffer<Res>: elemSize=8, elemAlign=8, elemNeedsDrop=true, strategy=traverseElements"), dumped)
        XCTAssertTrue(dumped.contains("buffer<__Buffer<Res>>: elemSize=8, elemAlign=8, elemNeedsDrop=true, strategy=traverseElements"), dumped)
        XCTAssertNoThrow(try IRVerifier.verify(mod))
    }

    func testIRVerifierRejectsTamperedBufferLayoutAndDropMetadata() throws {
        var mod = IRModule()
        var layouts = try makeBufferLayoutTable()
        let nestedIndex = try XCTUnwrap(layouts.bufferLayouts.firstIndex {
            $0.elementType == .buffer(.structType(0))
        })
        let original = layouts.bufferLayouts[nestedIndex]
        layouts.bufferLayouts[nestedIndex] = IRBufferLayout(
            elementType: original.elementType,
            elementSize: original.elementSize,
            elementAlignment: original.elementAlignment,
            elementNeedsDrop: original.elementNeedsDrop,
            elementDestructor: original.elementDestructor,
            skipsUninitializedSlots: original.skipsUninitializedSlots,
            dropStrategy: .none
        )
        mod.layouts = layouts
        XCTAssertThrowsError(try IRVerifier.verify(mod)) { error in
            guard case .invalidABIMetadata(let detail) = error as? IRVerificationError else {
                return XCTFail("Expected invalidABIMetadata, got \(error)")
            }
            XCTAssertTrue(detail.contains("buffer layout"), detail)
        }

        // Drop record must carry the same buffer-storage contract as the layout table.
        let params = [IRParam(name: "buf", type: .buffer(.int64), irType: .buffer(.int64))]
        let badDrop = IRDropRecord(
            type: .buffer(.int64),
            needsDrop: false,
            destructor: .none,
            representation: .bufferStorage,
            bufferLayout: nil
        )
        var dropMod = IRModule()
        dropMod.layouts = try makeBufferLayoutTable()
        dropMod.functions = [IRFunction(
            id: 0,
            name: "dropIt",
            params: params,
            returnType: .void,
            returnIRType: .void,
            paramRegs: [0],
            locals: [IRLocal(reg: 0, name: "buf", type: .buffer(.int64))],
            blocks: [IRBasicBlock(
                id: 0,
                label: "entry",
                instructions: [.dropValue(src: 0, drop: badDrop)],
                terminator: .returnValue(nil)
            )]
        )]
        XCTAssertThrowsError(try IRVerifier.verify(dropMod)) { error in
            guard case .invalidInstructionType(_, _, _, let detail) = error as? IRVerificationError else {
                return XCTFail("Expected invalidInstructionType, got \(error)")
            }
            XCTAssertTrue(detail.contains("destructor/buffer metadata disagrees"), detail)
        }
    }

    private func makeRuntimeDropVM() throws -> (vm: LilaVM, module: BytecodeModule, resID: IRTypeID, output: LockedOutput) {
        let source = """
        struct Res {
            id: Int
            deinit { println(id) }
        }

        fn main() {}
        """
        let ir = try lowerSource(source)
        let resID = try XCTUnwrap(ir.structIDByName["Res"])
        let bc = LilaBytecodeCompiler.compile(ir)
        let output = LockedOutput()
        let host = LilaRuntimeHost(output: { output.append($0) })
        let vm = LilaVM(module: bc, mode: .runtime(output: { _ in }), runtimeHost: host)
        return (vm, bc, resID, output)
    }

    func testVMUsesSingleBufferDropActionAndSkipsUninitializedSlots() async throws {
        let (vm, _, resID, output) = try makeRuntimeDropVM()
        let resType = IRType.structType(resID)
        let bufferValue = VMValue.buffer(
            elements: [
                .structVal(typeID: resID, fields: [.int64(1)]),
                nil,
                .structVal(typeID: resID, fields: [.int64(2)]),
            ],
            capacity: 3
        )
        vm.enqueueDrop(bufferValue, type: .buffer(resType))
        XCTAssertEqual(vm.dropStack.count, 1)
        guard case .dropBuffer(let elements, let layout, let remaining)? = vm.dropStack.last else {
            return XCTFail("Expected a single dedicated dropBuffer action")
        }
        XCTAssertEqual(elements.count, 3)
        XCTAssertEqual(remaining, 3)
        XCTAssertEqual(layout.elementType, resType)
        XCTAssertEqual(layout.dropStrategy, .traverseElements)
        XCTAssertTrue(layout.skipsUninitializedSlots)
        XCTAssertTrue(layout.elementNeedsDrop)
        XCTAssertEqual(layout.elementDestructor.abi, .userDeinitThenFields)

        try await vm.drainDropsAsync()
        XCTAssertEqual(output.read(), "2\n1\n")
    }

    func testVMScalarBufferDropUsesNoOpStrategy() async throws {
        let (vm, _, _, output) = try makeRuntimeDropVM()
        let bufferValue = VMValue.buffer(
            elements: [.int64(10), nil, .int64(20)],
            capacity: 3
        )
        vm.enqueueDrop(bufferValue, type: .buffer(.int64))
        XCTAssertEqual(vm.dropStack.count, 1)
        guard case .dropBuffer(_, let layout, _)? = vm.dropStack.last else {
            return XCTFail("Expected a single dedicated dropBuffer action")
        }
        XCTAssertEqual(layout.dropStrategy, .none)
        XCTAssertFalse(layout.elementNeedsDrop)
        try await vm.drainDropsAsync()
        XCTAssertEqual(output.read(), "")
    }

    func testVMNestedBufferDropTraversesInnerStorageInReverseOrder() async throws {
        let (vm, _, resID, output) = try makeRuntimeDropVM()
        let resType = IRType.structType(resID)
        let innerA = VMValue.buffer(
            elements: [.structVal(typeID: resID, fields: [.int64(1)]), nil],
            capacity: 2
        )
        let innerB = VMValue.buffer(
            elements: [
                .structVal(typeID: resID, fields: [.int64(2)]),
                .structVal(typeID: resID, fields: [.int64(3)]),
            ],
            capacity: 2
        )
        let outer = VMValue.buffer(elements: [Optional(innerA), Optional(innerB)], capacity: 2)
        vm.enqueueDrop(outer, type: .buffer(.buffer(resType)))
        XCTAssertEqual(vm.dropStack.count, 1)
        guard case .dropBuffer(_, let layout, _)? = vm.dropStack.last else {
            return XCTFail("Expected a single dedicated dropBuffer action")
        }
        XCTAssertEqual(layout.elementType, .buffer(resType))
        XCTAssertEqual(layout.dropStrategy, .traverseElements)
        XCTAssertEqual(layout.elementDestructor.abi, .bufferElements)

        try await vm.drainDropsAsync()
        XCTAssertEqual(output.read(), "3\n2\n1\n")
    }

    func testArrayOfDeinitStructDropsElementsInReverseOrderAcrossUninitializedCapacity() async throws {
        let source = """
        open std.collections

        struct Res {
            id: Int
            deinit { println(id) }
        }

        fn main() {
            var xs: Array<Res> := []
            xs.add(Res(id: 1))
            xs.add(Res(id: 2))
            xs.add(Res(id: 3))
            println("body")
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(output, "body\n3\n2\n1\n")
    }
}
