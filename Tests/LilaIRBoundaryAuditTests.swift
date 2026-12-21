import XCTest
@testable import LilaCompiler

final class LilaIRBoundaryAuditTests: XCTestCase {
    // MARK: - Typed Intrinsic Buffer Contracts

    func testTypedIntrinsicBufferContractsEncodeCanonicalElements() {
        XCTAssertEqual(LilaReadLineResult.line("hi").bufferElements, ["ok", "hi"])
        XCTAssertEqual(LilaReadLineResult.endOfFile.bufferElements, ["eof", ""])

        XCTAssertEqual(LilaFsResult.success.bufferElements, ["ok", ""])
        XCTAssertEqual(LilaFsResult.text("data").bufferElements, ["ok", "data"])
        XCTAssertEqual(LilaFsResult.entries(["a", "b"]).bufferElements, ["ok", "a", "b"])
        XCTAssertEqual(
            LilaFsResult.failure(LilaFsError(code: .notFound, detail: "/missing")).bufferElements,
            ["not_found", "/missing"]
        )
        XCTAssertEqual(LilaFsErrorCode.allCases.map(\.rawValue), [
            "not_found", "permission_denied", "already_exists",
            "is_dir", "not_dir", "invalid_utf8", "io_failure",
        ])

        XCTAssertEqual(LilaEnvironmentGetResult.value("v").bufferElements, ["ok", "v"])
        XCTAssertEqual(LilaEnvironmentGetResult.missing.bufferElements, ["missing", ""])
        XCTAssertEqual(LilaCurrentDirectoryResult.path("/tmp").bufferElements, ["ok", "/tmp"])
        XCTAssertEqual(LilaOperationResult.success.bufferElements, ["ok", ""])
        XCTAssertEqual(LilaOperationResult.failure("nope").bufferElements, ["err", "nope"])

        XCTAssertEqual(LilaStringBuffer.fileSystem(.text("x")).elements, ["ok", "x"])
        XCTAssertEqual(LilaStringBuffer.arguments(["a", "b"]).elements, ["a", "b"])
    }

    func testIntrinsicDispatchUsesTypedResultsAndRejectsNonScalarCases() throws {
        XCTAssertEqual(
            try LilaStdlibIntrinsics.executePureScalarIntrinsic(
                .strLen,
                args: [.string("héllo")]
            ),
            .int64(5)
        )
        XCTAssertEqual(
            try LilaStdlibIntrinsics.executePureScalarIntrinsic(
                .strCodePointAt,
                args: [.string("A"), .int64(0)]
            ),
            .int64(65)
        )
        XCTAssertNil(
            try LilaStdlibIntrinsics.executePureScalarIntrinsic(
                .bufLen,
                args: [.void]
            )
        )

        let host = LilaRuntimeHost(
            output: { _ in },
            errorOutput: { _ in },
            readLineHandler: { "line" },
            flushHandler: {},
            programArgs: ["one", "two"]
        )
        XCTAssertEqual(
            try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(.ioReadLine, args: [], host: host),
            .stringBuffer(.readLine(.line("line")))
        )
        XCTAssertEqual(
            try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(.envArgs, args: [], host: host),
            .stringBuffer(.arguments(["one", "two"]))
        )
        XCTAssertNil(
            try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(.strLen, args: [.string("x")], host: host)
        )
    }

    func testIntrinsicMetadataIsSingleSourceOfTruth() {
        let table = IRIntrinsic.scalarIntrinsicTable
        XCTAssertEqual(table.count, IRIntrinsic.allCases.filter { $0.scalarSignature != nil }.count)
        XCTAssertEqual(table["__strLen"]?.params, [.string])
        XCTAssertEqual(table["__strLen"]?.returnType, .int64)
        XCTAssertEqual(table["__fsListDir"]?.effects, LilaEffectSet.normalizedAmbient([.ioFileSystem, .blocking]))
        XCTAssertNil(IRIntrinsic.debugPrintln.scalarSignature)
        XCTAssertNil(IRIntrinsic.channelSend.scalarSignature)

        XCTAssertEqual(IRIntrinsic.ioReadLine.stringBufferContract, .readLine)
        XCTAssertEqual(IRIntrinsic.fsListDir.stringBufferContract, .fileSystemStatusList)
        XCTAssertEqual(IRIntrinsic.envArgs.stringBufferContract, .stringList)
        XCTAssertNil(IRIntrinsic.strLen.stringBufferContract)

        XCTAssertTrue(IRIntrinsic.isSourceCallableStdlibIntrinsicName("__strLen"))
        XCTAssertTrue(IRIntrinsic.isSourceCallableStdlibIntrinsicName("__bufGet"))
        XCTAssertTrue(IRIntrinsic.isSourceCallableStdlibIntrinsicName("__channelSend"))
        XCTAssertFalse(IRIntrinsic.isSourceCallableStdlibIntrinsicName("__spawnUnchecked"))
        XCTAssertFalse(IRIntrinsic.isSourceCallableStdlibIntrinsicName("__builtinCompare"))
        XCTAssertFalse(IRIntrinsic.isSourceCallableStdlibIntrinsicName("__debugPrintln"))
    }

    // MARK: - IR Self-Containment Metadata

    func testIRLayoutTableExactTypeQueriesAndDeterministicMethods() {
        var layouts = IRLayoutTable()
        layouts.structs.append(IRStructLayout(
            id: 0,
            name: "Payload",
            fields: [
                IRStructFieldLayout(
                    name: "ptr",
                    type: .pointer(.single(isMutable: false), .int64),
                    irType: .pointer(.single(isMutable: false), .int64)
                ),
            ],
            needsDrop: true
        ))
        layouts.structIDByName["Payload"] = 0

        layouts.objects.append(IRObjectLayout(
            id: 0,
            name: "SyncBox",
            isSynchronized: true,
            fields: [],
            needsDrop: false
        ))
        layouts.objectIDByName["SyncBox"] = 0

        layouts.unions.append(IRUnionLayout(
            id: 0,
            name: "Maybe",
            variants: [
                IRUnionVariantLayout(
                    name: "Some",
                    fields: [IRStructFieldLayout(name: "v", type: .custom("Payload"), irType: .structType(0))]
                ),
                IRUnionVariantLayout(name: "None", fields: []),
            ],
            needsDrop: true
        ))
        layouts.unionIDByName["Maybe"] = 0

        XCTAssertTrue(layouts.typeNeedsDrop(.structType(0)))
        XCTAssertTrue(layouts.typeNeedsDrop(.buffer(.structType(0))))
        XCTAssertTrue(layouts.typeNeedsDrop(.unionType(0)))
        XCTAssertTrue(layouts.typeNeedsDrop(.any))
        XCTAssertFalse(layouts.typeNeedsDrop(.syncObjectType(0)))
        XCTAssertFalse(layouts.typeNeedsDrop(.buffer(IRType.int64)))

        // Link pointer containment is transitive across layouts and survives exact IRType queries.
        layouts.structs.append(IRStructLayout(
            id: 1,
            name: "Node",
            fields: [
                IRStructFieldLayout(name: "v", type: .int64, irType: .int64),
                IRStructFieldLayout(
                    name: "next",
                    type: .pointer(.multiple(isMutable: true), .custom("Node")),
                    irType: .pointer(.multiple(isMutable: true), .structType(1))
                ),
            ]
        ))
        layouts.structIDByName["Node"] = 1
        layouts.structs.append(IRStructLayout(
            id: 2,
            name: "Pair",
            fields: [IRStructFieldLayout(name: "a", type: .int64, irType: .int64)]
        ))
        layouts.structIDByName["Pair"] = 2

        XCTAssertTrue(layouts.containsLinkPointer(.structType(1)))
        XCTAssertTrue(layouts.containsLinkPointer(.pointer(.local(isMutable: true), .structType(1))))
        XCTAssertTrue(layouts.containsLinkPointer(.pointer(.local(isMutable: true), .custom("Node"))))
        XCTAssertFalse(layouts.containsLinkPointer(.pointer(.local(isMutable: true), .structType(2))))
        XCTAssertTrue(layouts.requiresReferencePass(.pointer(.local(isMutable: true), .custom("Node"))))
        XCTAssertFalse(layouts.requiresReferencePass(.pointer(.local(isMutable: true), .custom("Pair"))))

        layouts.objects[0].methods["b"] = IRMethodEntry(
            name: "b",
            funcID: 5,
            isMutating: false,
            visibility: .public,
            params: [],
            returnType: .void
        )
        layouts.objects[0].methods["a"] = IRMethodEntry(
            name: "a",
            funcID: 3,
            isMutating: false,
            visibility: .public,
            params: [],
            returnType: .void
        )
        XCTAssertEqual(layouts.objects[0].orderedMethods.map(\.name), ["a", "b"])
    }

    func testLoweredIRFlagsCyclicMutableBorrowsForByReferencePassing() throws {
        let source = """
        isolated object Graph {
            var head: link Node
            public fn init() {
                self.head := Node(v: 1, next: None)
            }
            public mutating fn bump(delta: Int) {
                let n: link Node := self.head
                bumpNode(mut n, delta)
            }
        } where {
            struct Node {
                v: Int
                next: Optional<link Node>
            }
            fn bumpNode(n: mut Node, delta: Int) -> Void {
                n.v := n.v + delta
            }
        }

        struct Pair { a: Int }
        fn bumpPair(p: mut Pair, delta: Int) -> Void {
            p.a := p.a + delta
        }

        fn main() {}
        """
        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(
            files: [LilaParsedFile(name: "main.lila", statements: parsed)],
            requireEntryFile: false
        )
        let ir = try LilaIRLowerer.lowerProgram(statements: checked.statements, mainName: checked.mainName)

        func functionID(suffix: String) -> IRFuncID? {
            ir.funcIDByName.first(where: { $0.key == suffix || $0.key.hasSuffix(".\(suffix)") })?.value
        }
        guard let bumpNodeID = functionID(suffix: "bumpNode"),
              let bumpPairID = functionID(suffix: "bumpPair") else {
            return XCTFail("Expected bumpNode and bumpPair in IR module; got \(ir.functions.map(\.name))")
        }
        XCTAssertEqual(ir.functions[bumpNodeID].params.first?.passMode, .borrowMutable)
        XCTAssertEqual(ir.functions[bumpNodeID].params.first?.requiresReference, true)
        XCTAssertEqual(ir.functions[bumpPairID].params.first?.passMode, .borrowMutable)
        XCTAssertEqual(ir.functions[bumpPairID].params.first?.requiresReference, false)

        guard let graphOID = ir.objectIDByName["Graph"],
              let bumpEntry = ir.objects[graphOID].methods["bump"] else {
            return XCTFail("Expected Graph.bump method")
        }
        XCTAssertEqual(ir.functions[bumpEntry.funcID].params.first?.requiresReference, true)
    }
}
