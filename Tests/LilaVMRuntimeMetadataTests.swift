import XCTest
@testable import LilaCompiler

final class LilaVMRuntimeMetadataTests: LilaTestCase {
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

    private func appendObject(
        _ layout: IRObjectLayout,
        to module: inout BytecodeModule
    ) {
        module.layouts.objects.append(layout)
        module.layouts.objectIDByName[layout.name] = layout.id
    }

    private func appendStruct(
        _ layout: IRStructLayout,
        to module: inout BytecodeModule
    ) {
        module.layouts.structs.append(layout)
        module.layouts.structIDByName[layout.name] = layout.id
    }

    private func appendUnion(
        _ layout: IRUnionLayout,
        to module: inout BytecodeModule
    ) {
        module.layouts.unions.append(layout)
        module.layouts.unionIDByName[layout.name] = layout.id
    }

    private func sliceModule() -> BytecodeModule {
        var module = BytecodeModule()
        appendObject(IRObjectLayout(
            id: 0,
            name: "std.collections.Array__mono<Int64>",
            isSynchronized: false,
            fields: [
                objectField("len"),
                objectField("storage", type: .buffer(.int64), irType: .buffer(.int64)),
                objectField("cap"),
            ],
            specialKind: .array,
            fieldRoles: IRObjectFieldRoles(storage: 1, length: 0, capacity: 2)
        ), to: &module)
        appendObject(IRObjectLayout(
            id: 1,
            name: "std.collections.FixedArray__mono<Int64>",
            isSynchronized: false,
            fields: [
                objectField("storage", type: .buffer(.int64), irType: .buffer(.int64)),
            ],
            specialKind: .fixedArray,
            fieldRoles: IRObjectFieldRoles(storage: 0)
        ), to: &module)
        appendObject(IRObjectLayout(
            id: 2,
            name: "std.collections.Slice__mono<Int64>",
            isSynchronized: false,
            fields: [
                objectField("len"),
                objectField("buf", type: .pointer(.local(isMutable: false), .buffer(.int64)), irType: .pointer(.local(isMutable: false), .buffer(.int64))),
                objectField("offset"),
            ],
            specialKind: .slice,
            fieldRoles: IRObjectFieldRoles(length: 0, buffer: 1, offset: 2)
        ), to: &module)
        appendObject(IRObjectLayout(
            id: 3,
            name: "std.collections.MutSlice__mono<Int64>",
            isSynchronized: false,
            fields: [
                objectField("offset"),
                objectField("len"),
                objectField("buf", type: .pointer(.local(isMutable: true), .buffer(.int64)), irType: .pointer(.local(isMutable: true), .buffer(.int64))),
            ],
            specialKind: .mutSlice,
            fieldRoles: IRObjectFieldRoles(length: 1, buffer: 2, offset: 0)
        ), to: &module)
        appendObject(IRObjectLayout(
            id: 4,
            name: LilaStdlibNames.stringSlice,
            isSynchronized: false,
            fields: [
                objectField("byteLength"),
                objectField("base", type: .pointer(.local(isMutable: false), .string), irType: .pointer(.local(isMutable: false), .string)),
                objectField("byteOffset"),
            ],
            specialKind: .stringSlice,
            fieldRoles: IRObjectFieldRoles(base: 1, byteOffset: 2, byteLength: 0)
        ), to: &module)

        appendStruct(IRStructLayout(
            id: 0,
            name: "std.ranges.Range__mono<Int64>",
            fields: [
                IRStructFieldLayout(name: "end", type: .int64, irType: .int64),
                IRStructFieldLayout(name: "start", type: .int64, irType: .int64),
            ],
            specialKind: .range,
            fieldRoles: IRStructFieldRoles(start: 1, end: 0)
        ), to: &module)
        appendStruct(IRStructLayout(
            id: 1,
            name: "std.ranges.ClosedRange__mono<Int64>",
            fields: [
                IRStructFieldLayout(name: "end", type: .int64, irType: .int64),
                IRStructFieldLayout(name: "start", type: .int64, irType: .int64),
            ],
            specialKind: .closedRange,
            fieldRoles: IRStructFieldRoles(start: 1, end: 0)
        ), to: &module)
        let tupleName = LilaType.tuple([.int64, .string]).mangledName
        appendStruct(IRStructLayout(
            id: 2,
            name: tupleName,
            fields: [
                IRStructFieldLayout(name: "1", type: .string, irType: .string),
                IRStructFieldLayout(name: "0", type: .int64, irType: .int64),
            ],
            isTuple: true
        ), to: &module)
        return module
    }

    func testMetadataPrecomputesNumericStructAndObjectFieldIndices() {
        var module = sliceModule()
        appendObject(IRObjectLayout(
            id: 5,
            name: "std.collections.Array__mono<String>",
            isSynchronized: false,
            fields: [
                objectField("cap"),
                objectField("storage", type: .buffer(.string), irType: .buffer(.string)),
                objectField("len"),
            ],
            specialKind: .array,
            fieldRoles: IRObjectFieldRoles(storage: 1, length: 2, capacity: 0)
        ), to: &module)
        let metadata = VMTypeMetadata(module: module)

        XCTAssertEqual(
            metadata.objectInfo(for: 0)?.displayKind,
            .array(storageField: 1, lengthField: 0, capacityField: 2)
        )
        XCTAssertEqual(
            metadata.objectInfo(for: 1)?.displayKind,
            .fixedArray(storageField: 0)
        )
        XCTAssertEqual(
            metadata.objectInfo(for: 2)?.displayKind,
            .slice(bufferField: 1, offsetField: 2, lengthField: 0)
        )
        XCTAssertEqual(
            metadata.objectInfo(for: 3)?.displayKind,
            .mutSlice(bufferField: 2, offsetField: 0, lengthField: 1)
        )
        XCTAssertEqual(
            metadata.objectInfo(for: 4)?.displayKind,
            .stringSlice(baseField: 1, byteOffsetField: 2, byteLengthField: 0)
        )
        XCTAssertEqual(metadata.structInfo(for: 0)?.displayKind, .range(startField: 1, endField: 0))
        XCTAssertEqual(metadata.structInfo(for: 1)?.displayKind, .closedRange(startField: 1, endField: 0))
        XCTAssertEqual(metadata.structInfo(for: 2)?.displayKind, .tuple)

        XCTAssertEqual(metadata.arrayObjectByElementType[.int64]?.objectID, 0)
        XCTAssertEqual(metadata.arrayObjectByElementType[.string]?.objectID, 5)
        XCTAssertEqual(metadata.arrayStringObject?.storageField, 1)
        XCTAssertEqual(metadata.arrayStringObject?.lengthField, 2)
        XCTAssertEqual(metadata.arrayStringObject?.capacityField, 0)
        XCTAssertEqual(metadata.arrayElementTypeByLayoutName["std.collections.Slice__mono<Int64>"], nil)
        XCTAssertEqual(metadata.arrayElementTypeByLayoutName["std.collections.FixedArray__mono<Int64>"], .int64)
    }

    func testMetadataPrecomputesChannelResultUnionsAndVariantIDs() {
        var module = BytecodeModule()
        appendUnion(IRUnionLayout(
            id: 0,
            name: "std.channels.SendResult__mono<Int64>",
            variants: [
                IRUnionVariantLayout(name: "Disconnected", fields: [IRStructFieldLayout(name: "value", type: .int64, irType: .int64)]),
                IRUnionVariantLayout(name: "Sent", fields: []),
            ],
            specialKind: .channelSendResult,
            variantRoles: IRUnionVariantRoles(sent: 1, disconnected: 0, channelElementType: .int64)
        ), to: &module)
        appendUnion(IRUnionLayout(
            id: 1,
            name: "std.channels.TrySendResult__mono<Int64>",
            variants: [
                IRUnionVariantLayout(name: "Disconnected", fields: [IRStructFieldLayout(name: "value", type: .int64, irType: .int64)]),
                IRUnionVariantLayout(name: "Sent", fields: []),
                IRUnionVariantLayout(name: "Full", fields: [IRStructFieldLayout(name: "value", type: .int64, irType: .int64)]),
            ],
            specialKind: .channelTrySendResult,
            variantRoles: IRUnionVariantRoles(
                sent: 1, full: 2, disconnected: 0, channelElementType: .int64
            )
        ), to: &module)
        appendUnion(IRUnionLayout(
            id: 2,
            name: "std.channels.RecvResult__mono<Int64>",
            variants: [
                IRUnionVariantLayout(name: "Closed", fields: []),
                IRUnionVariantLayout(name: "Value", fields: [IRStructFieldLayout(name: "value", type: .int64, irType: .int64)]),
            ],
            specialKind: .channelRecvResult,
            variantRoles: IRUnionVariantRoles(value: 1, closed: 0, channelElementType: .int64)
        ), to: &module)
        appendUnion(IRUnionLayout(
            id: 3,
            name: "std.channels.TryRecvResult__mono<Int64>",
            variants: [
                IRUnionVariantLayout(name: "Closed", fields: []),
                IRUnionVariantLayout(name: "Empty", fields: []),
                IRUnionVariantLayout(name: "Value", fields: [IRStructFieldLayout(name: "value", type: .int64, irType: .int64)]),
            ],
            specialKind: .channelTryRecvResult,
            variantRoles: IRUnionVariantRoles(
                value: 2, empty: 1, closed: 0, channelElementType: .int64
            )
        ), to: &module)
        let tupleType = LilaType.tuple([.channelHandle(.int64), .channelHandle(.int64)])
        appendStruct(IRStructLayout(
            id: 0,
            name: tupleType.mangledName,
            fields: [
                IRStructFieldLayout(name: "0", type: .channelHandle(.int64), irType: .channelHandle(.int64)),
                IRStructFieldLayout(name: "1", type: .channelHandle(.int64), irType: .channelHandle(.int64)),
            ],
            isTuple: true
        ), to: &module)
        module.functions = [BytecodeFunction(
            id: 0,
            name: "probe",
            displayName: "probe",
            paramCount: 0,
            params: [],
            paramTypes: [],
            captureCount: 0,
            registerCount: 1,
            paramRegisters: [],
            returnType: .void,
            returnIRType: .void,
            effects: .contained,
            annotations: .empty,
            isSynchronizedMethod: false,
            isComptimeOnly: false,
            instructions: [
                .intrinsic(dst: 0, op: .channelSend, typeArgs: [.int64], args: []),
            ]
        )]

        let metadata = VMTypeMetadata(module: module)
        guard let channel = metadata.channelResultsByElementType[.int64] else {
            return XCTFail("Expected precomputed channel metadata for Int64")
        }
        XCTAssertEqual(channel.send, VMChannelSendMetadata(unionID: 0, sentVariant: 1, disconnectedVariant: 0))
        XCTAssertEqual(channel.trySend, VMChannelTrySendMetadata(unionID: 1, sentVariant: 1, fullVariant: 2, disconnectedVariant: 0))
        XCTAssertEqual(channel.recv, VMChannelRecvMetadata(unionID: 2, valueVariant: 1, closedVariant: 0))
        XCTAssertEqual(channel.tryRecv, VMChannelTryRecvMetadata(unionID: 3, valueVariant: 2, emptyVariant: 1, closedVariant: 0))
        XCTAssertEqual(channel.handleTupleStructID, 0)

        var layoutOnly = module
        layoutOnly.functions = []
        let layoutOnlyMetadata = VMTypeMetadata(module: layoutOnly)
        XCTAssertEqual(layoutOnlyMetadata.channelResultsByElementType[.int64]?.send?.unionID, 0)
        XCTAssertEqual(layoutOnlyMetadata.channelResultsByElementType[.int64]?.recv?.valueVariant, 1)
    }

    func testSliceAndMutSliceFormattingAndEqualityUseNumericFieldIndices() throws {
        let module = sliceModule()
        let metadata = VMTypeMetadata(module: module)
        let baseBuffer = VMValue.pointer(
            kind: .local(isMutable: false),
            target: .heapBox(VMHeapBox(.buffer(
                elements: [.int64(10), .int64(20), .int64(30), .int64(40)],
                capacity: 4
            )))
        )
        // Slice field order: len, buf, offset
        let slice = VMValue.objectVal(typeID: 2, fields: [
            .int64(2),
            baseBuffer,
            .int64(1),
        ])
        XCTAssertEqual(try slice.format(in: module, metadata: metadata), "[20, 30]")

        // MutSlice field order: offset, len, buf
        let mutSlice = VMValue.objectVal(typeID: 3, fields: [
            .int64(1),
            .int64(3),
            baseBuffer,
        ])
        XCTAssertEqual(try mutSlice.format(in: module, metadata: metadata), "[20, 30, 40]")

        // Uninitialized elements use Array-style <uninit>.
        let sparseBuffer = VMValue.pointer(
            kind: .local(isMutable: false),
            target: .heapBox(VMHeapBox(.buffer(
                elements: [.int64(10), nil, .int64(30)],
                capacity: 3
            )))
        )
        let sparseSlice = VMValue.objectVal(typeID: 2, fields: [
            .int64(3),
            sparseBuffer,
            .int64(0),
        ])
        XCTAssertEqual(try sparseSlice.format(in: module, metadata: metadata), "[10, <uninit>, 30]")

        let otherBuffer = VMValue.pointer(
            kind: .local(isMutable: false),
            target: .heapBox(VMHeapBox(.buffer(
                elements: [.int64(20), .int64(30), .int64(99)],
                capacity: 3
            )))
        )
        let otherSlice = VMValue.objectVal(typeID: 2, fields: [
            .int64(2),
            otherBuffer,
            .int64(0),
        ])
        XCTAssertTrue(try VMValue.equals(slice, otherSlice, module: module, metadata: metadata))
        let otherMutBuffer = VMValue.pointer(
            kind: .local(isMutable: false),
            target: .heapBox(VMHeapBox(.buffer(
                elements: [.int64(20), .int64(30), .int64(40), .int64(99)],
                capacity: 4
            )))
        )
        XCTAssertTrue(try VMValue.equals(mutSlice, .objectVal(typeID: 3, fields: [
            .int64(0),
            .int64(3),
            otherMutBuffer,
        ]), module: module, metadata: metadata))

        let thirdBuffer = VMValue.pointer(
            kind: .local(isMutable: false),
            target: .heapBox(VMHeapBox(.buffer(
                elements: [.int64(20), .int64(31), .int64(99)],
                capacity: 3
            )))
        )
        let differentSlice = VMValue.objectVal(typeID: 2, fields: [
            .int64(2),
            thirdBuffer,
            .int64(0),
        ])
        XCTAssertFalse(try VMValue.equals(slice, differentSlice, module: module, metadata: metadata))
    }

    func testStringSliceFormattingAndLogicalUTF8Equality() throws {
        let module = sliceModule()
        let metadata = VMTypeMetadata(module: module)

        // StringSlice field order: byteLength, base, byteOffset
        let direct = VMValue.objectVal(typeID: 4, fields: [
            .int64(3),
            .string("xxabc"),
            .int64(2),
        ])
        let other = VMValue.objectVal(typeID: 4, fields: [
            .int64(3),
            .string("abcYY"),
            .int64(0),
        ])
        XCTAssertEqual(try direct.format(in: module, metadata: metadata), "abc")
        XCTAssertTrue(try VMValue.equals(direct, other, module: module, metadata: metadata))

        // Pointer-backed view base field.
        let pointerBacked = VMValue.objectVal(typeID: 4, fields: [
            .int64(3),
            .pointer(
                kind: .local(isMutable: false),
                target: .heapBox(VMHeapBox(.string("zzabcqq")))
            ),
            .int64(2),
        ])
        XCTAssertEqual(try pointerBacked.format(in: module, metadata: metadata), "abc")
        XCTAssertTrue(try VMValue.equals(pointerBacked, direct, module: module, metadata: metadata))

        // Logical UTF-8 equality across different base strings: "🚀" is four bytes.
        let utf8 = VMValue.objectVal(typeID: 4, fields: [
            .int64(4),
            .string("café🚀ok"),
            .int64(5),
        ])
        let sameRocket = VMValue.objectVal(typeID: 4, fields: [
            .int64(4),
            .string("xx🚀yy"),
            .int64(2),
        ])
        let differentTail = VMValue.objectVal(typeID: 4, fields: [
            .int64(3),
            .string("café🚀ok"),
            .int64(9),
        ])
        XCTAssertEqual(try utf8.format(in: module, metadata: metadata), "🚀")
        XCTAssertTrue(try VMValue.equals(utf8, sameRocket, module: module, metadata: metadata))
        XCTAssertFalse(try VMValue.equals(utf8, differentTail, module: module, metadata: metadata))
    }

    func testMalformedLayoutsThrowClearRuntimeErrors() throws {
        var module = BytecodeModule()
        appendObject(IRObjectLayout(
            id: 0,
            name: LilaStdlibNames.stringSlice,
            isSynchronized: false,
            fields: [],
            specialKind: .stringSlice
        ), to: &module)
        let metadata = VMTypeMetadata(module: module)

        let malformed = VMValue.objectVal(typeID: 0, fields: [])
        XCTAssertThrowsError(try malformed.format(in: module, metadata: metadata)) { error in
            guard let runtimeErr = error as? LilaRuntimeError,
                  case .invalidControlFlow(let message) = runtimeErr.kind else {
                return XCTFail("Expected invalidControlFlow, got \(error)")
            }
            XCTAssertTrue(message.contains("missing required field 'base'"), message)
        }
        let unknown = VMValue.objectVal(typeID: 99, fields: [])
        XCTAssertThrowsError(try unknown.format(in: module, metadata: metadata)) { error in
            guard let runtimeErr = error as? LilaRuntimeError,
                  case .invalidControlFlow(let message) = runtimeErr.kind else {
                return XCTFail("Expected invalidControlFlow, got \(error)")
            }
            XCTAssertTrue(message.contains("invalid object type id 99"), message)
        }
    }

    func testSliceAndStringSliceRuntimeFormattingAndEquality() async throws {
        let source = """
        open std.string

        fn main() {
            var nums: Array<Int> := [10, 20, 30, 40]
            {
                let s := nums.slice(1, 3)
                println(s)
            }
            {
                var ms := nums.mutSlice(1, 4)
                println(ms)
            }
            let text := "café🚀ok"
            let full := asSlice(text)
            println(full)
            let rocket := sliceBytes(text, 5, 9)
            println(rocket)
            let otherBaseRocket := sliceBytes("xx🚀yy", 2, 6)
            println(rocket == otherBaseRocket)
            let tail := sliceBytes(text, 9, 11)
            println(rocket == tail)
            println(sliceBytes(text, 0, 5) == sliceBytes("zzcafé", 2, 7))
        }
        """
        let output = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(
            output,
            "[20, 30]\n[20, 30, 40]\ncafé🚀ok\n🚀\ntrue\nfalse\ntrue\n"
        )
    }
}
