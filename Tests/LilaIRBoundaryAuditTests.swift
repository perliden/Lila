import XCTest
@testable import LilaCompiler

final class LilaIRBoundaryAuditTests: LilaTestCase {
    // MARK: - Typed Intrinsic Result Contracts

    func testTypedIntrinsicResultContractsUseNumericFsErrorTags() {
        XCTAssertEqual(LilaReadLineResult.line("hi").optionalValue, "hi")
        XCTAssertNil(LilaReadLineResult.endOfFile.optionalValue)
        XCTAssertEqual(LilaEnvironmentGetResult.value("v").optionalValue, "v")
        XCTAssertNil(LilaEnvironmentGetResult.missing.optionalValue)
        XCTAssertEqual(LilaCurrentDirectoryResult.path("/tmp"), .path("/tmp"))
        XCTAssertEqual(LilaOperationResult.success, .success)
        XCTAssertEqual(LilaOperationResult.failure("nope"), .failure("nope"))

        XCTAssertEqual(LilaFsResult.success, .success)
        XCTAssertEqual(LilaFsResult.text("data"), .text("data"))
        XCTAssertEqual(LilaFsResult.entries(["a", "b"]), .entries(["a", "b"]))
        XCTAssertEqual(
            LilaFsResult.failure(LilaFsError(code: .notFound, detail: "/missing")),
            .failure(LilaFsError(code: .notFound, detail: "/missing"))
        )

        XCTAssertEqual(LilaFsErrorCode.allCases.map(\.rawValue), Array(0..<7))
        XCTAssertEqual(LilaFsErrorCode.allCases.map(\.variantName), [
            "NotFound", "PermissionDenied", "AlreadyExists",
            "IsDirectory", "NotDirectory", "InvalidUtf8", "IoFailure",
        ])
    }

    func testFsErrorCodeParityWithStdFsUnionOrder() throws {
        guard let root = LilaModuleLoader.locateStandardLibrary() else {
            return XCTFail("Expected LilaStandardLibrary directory to exist")
        }
        let fsURL = root.appendingPathComponent("std/fs/fs.lila")
        let source = try String(contentsOf: fsURL, encoding: .utf8)

        var variants: [String] = []
        var collecting = false
        for rawLine in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("public union FsError") {
                collecting = true
                continue
            }
            guard collecting else { continue }
            if trimmed.hasPrefix("|") {
                let payload = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                let name = payload.split(separator: "(", maxSplits: 1).first.map(String.init) ?? payload
                variants.append(name.trimmingCharacters(in: .whitespaces))
            } else if !trimmed.isEmpty {
                break
            }
        }
        XCTAssertFalse(variants.isEmpty, "Failed to parse std.fs.FsError variants")
        XCTAssertEqual(
            LilaFsErrorCode.allCases.map(\.variantName),
            variants,
            "LilaFsErrorCode numeric tags must match std.fs.FsError variant order"
        )
        XCTAssertEqual(LilaFsErrorCode.allCases.map(\.rawValue), Array(0..<variants.count))
    }

    func testStdIoFsEnvUseTypedResultsWithoutPositionalBufferDecoding() throws {
        guard let root = LilaModuleLoader.locateStandardLibrary() else {
            return XCTFail("Expected LilaStandardLibrary directory to exist")
        }
        for relativePath in ["std/io/io.lila", "std/fs/fs.lila", "std/env/env.lila"] {
            let url = root.appendingPathComponent(relativePath)
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(source.contains("__bufGet"), "\(relativePath) still decodes buffer elements by index")
            XCTAssertFalse(source.contains("__bufLen"), "\(relativePath) still inspects buffer length envelopes")
            XCTAssertFalse(source.contains("not_found"), "\(relativePath) still maps filesystem error strings")
        }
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
            .optionalString("line")
        )
        let missingEnvKey = "LILA_DEFINITELY_MISSING_ENV_VAR_XYZ"
        XCTAssertEqual(
            try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(.envGet, args: [.string(missingEnvKey)], host: host),
            .optionalString(nil)
        )
        XCTAssertEqual(
            try LilaStdlibIntrinsics.executeEffectfulScalarIntrinsic(.envArgs, args: [], host: host),
            .stringArray(["one", "two"])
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
        XCTAssertEqual(table["__ioReadLine"]?.returnType, .generic(name: "Optional", args: [.string]))
        XCTAssertEqual(table["__envArgs"]?.returnType, .generic(name: LilaStdlibNames.array, args: [.string]))
        XCTAssertEqual(
            table["__fsReadText"]?.returnType,
            .generic(name: "Result", args: [.string, .custom(LilaStdlibNames.fsError)])
        )
        XCTAssertEqual(
            table["__fsWriteText"]?.returnType,
            .generic(name: "Result", args: [.void, .custom(LilaStdlibNames.fsError)])
        )
        XCTAssertEqual(
            table["__fsListDir"]?.returnType,
            .generic(
                name: "Result",
                args: [
                    .generic(name: LilaStdlibNames.array, args: [.string]),
                    .custom(LilaStdlibNames.fsError),
                ]
            )
        )
        XCTAssertEqual(table["__fsListDir"]?.effects, LilaEffectSet.normalizedAmbient([.ioFileSystem, .blocking]))
        XCTAssertNil(IRIntrinsic.debugPrintln.scalarSignature)
        XCTAssertNil(IRIntrinsic.channelSend.scalarSignature)

        XCTAssertEqual(IRIntrinsic.ioReadLine.typedResultContract, .optionalString)
        XCTAssertEqual(IRIntrinsic.envGet.typedResultContract, .optionalString)
        XCTAssertEqual(IRIntrinsic.fsListDir.typedResultContract, .resultArrayStringFsError)
        XCTAssertEqual(IRIntrinsic.fsReadText.typedResultContract, .resultStringFsError)
        XCTAssertEqual(IRIntrinsic.fsWriteText.typedResultContract, .resultVoidFsError)
        XCTAssertEqual(IRIntrinsic.envCwd.typedResultContract, .resultStringFsError)
        XCTAssertEqual(IRIntrinsic.envSetCwd.typedResultContract, .resultVoidFsError)
        XCTAssertEqual(IRIntrinsic.envArgs.typedResultContract, .stringArray)
        XCTAssertNil(IRIntrinsic.strLen.typedResultContract)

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
        XCTAssertFalse(layouts.typeNeedsDrop(.syncObjectType(0)))
        XCTAssertFalse(layouts.typeNeedsDrop(.buffer(IRType.int64)))
        let scalarBuffer = layouts.dropRecord(for: .buffer(.int64))
        XCTAssertEqual(scalarBuffer.bufferLayout?.dropStrategy, IRBufferDropStrategy.none)
        let droppableBuffer = layouts.dropRecord(for: .buffer(.structType(0)))
        XCTAssertEqual(droppableBuffer.bufferLayout?.dropStrategy, .traverseElements)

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

        layouts.objects[0].addMethod(IRMethodEntry(
            name: "b",
            funcID: 5,
            isMutating: false,
            visibility: .public,
            params: [],
            returnType: .void
        ))
        layouts.objects[0].addMethod(IRMethodEntry(
            name: "a",
            funcID: 3,
            isMutating: false,
            visibility: .public,
            params: [],
            returnType: .void
        ))
        XCTAssertEqual(layouts.objects[0].orderedMethods.map(\.name), ["a", "b"])
        XCTAssertEqual(layouts.objects[0].methodIndex(named: "a"), 0)
        XCTAssertEqual(layouts.objects[0].methodEntry(named: "b")?.methodID, 1)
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
              let bumpEntry = ir.objects[graphOID].methodEntry(named: "bump") else {
            return XCTFail("Expected Graph.bump method")
        }
        XCTAssertEqual(ir.functions[bumpEntry.funcID].params.first?.requiresReference, true)
    }
}
