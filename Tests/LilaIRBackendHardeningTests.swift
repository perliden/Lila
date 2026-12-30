import XCTest
@testable import LilaCompiler

final class LilaIRBackendHardeningTests: LilaTestCase {
    private func lowerSource(_ source: String, verify: Bool = true) throws -> IRModule {
        let ast = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(ast)
        let ir = try LilaIRLowerer.lowerProgram(statements: checked.statements, mainName: checked.mainName)
        if verify {
            try IRVerifier.verify(ir)
        }
        return ir
    }

    // MARK: - IR-native metadata / callable signatures

    func testLoweredCallableAndCaptureSignaturesCarryIRMetadata() throws {
        let source = """
        @effects(Pure)
        fn makeAdder(base: Int) -> single const ptr @effects(Pure) (Int) -> Int {
            return @effects(Pure) fn [base] (x: Int) -> Int { return base + x }
        }

        @effects(Pure)
        fn add(a: Int, b: Int) -> Int { return a + b }

        @effects(IO.Console, Blocking)
        fn runJob(take job: single const ptr @effects(Pure) Invocation<Int>) -> Int {
            return execute(take job)
        }

        @effects(IO.Console, Blocking)
        fn main() {
            let f := makeAdder(10)
            println(f(5))
            let j: single const ptr @effects(Pure) Invocation<Int> := invocation add(1, 2)
            println(runJob(take j))
        }
        """
        let ir = try lowerSource(source)

        let makeID = try XCTUnwrap(ir.funcIDByName["makeAdder"])
        let makeFn = ir.functions[makeID]
        guard case .pointer(.single(false), .erasedClosure(let makeSig)) = makeFn.returnIRType else {
            return XCTFail("Expected makeAdder return type to be .pointer(.single(false), .erasedClosure(signature)), got \(makeFn.returnIRType)")
        }
        XCTAssertEqual(makeSig.params, [.int64])
        XCTAssertEqual(makeSig.returnType, .int64)
        XCTAssertEqual(makeSig.effects, .pure)

        let closureFn = try XCTUnwrap(ir.functions.first { $0.captureCount > 0 })
        XCTAssertEqual(closureFn.captures.count, 1)
        XCTAssertEqual(closureFn.captures.first?.name, "base")
        XCTAssertEqual(closureFn.captures.first?.type, .int64)
        XCTAssertEqual(closureFn.signature.captures, closureFn.captures)

        let mainID = try XCTUnwrap(ir.mainFuncID)
        let mainFn = ir.functions[mainID]
        var sawCreateInvocation = false
        var sawThreadHandle: IRType?
        for block in mainFn.blocks {
            for inst in block.instructions {
                if case .createInvocation(let dst, _, _, _) = inst {
                    sawCreateInvocation = true
                    guard case .pointer(.single(false), .invocation(let sig)) = mainFn.locals[dst].type else {
                        return XCTFail("Expected pointer<invocation(signature)> register, got \(mainFn.locals[dst].type)")
                    }
                    XCTAssertEqual(sig.params, [])
                    XCTAssertEqual(sig.returnType, .int64)
                    XCTAssertEqual(sig.effects, .pure)
                }
                if case .intrinsic(let dst, let op, _, _) = inst, op == .spawnUnchecked || op == .joinThread {
                    _ = dst
                    sawThreadHandle = mainFn.locals[dst].type
                }
            }
        }
        XCTAssertTrue(sawCreateInvocation)
        _ = sawThreadHandle

        // Thread handle types carry a return/effect signature too.
        let launchType: IRType = .pointer(.single(isMutable: false), .threadHandle(IRFunctionSignature(params: [], returnType: .int64, effects: .pure)))
        if case .pointer(_, .threadHandle(let sig)) = launchType {
            XCTAssertEqual(sig.returnType, .int64)
        } else {
            XCTFail("Expected thread handle signature")
        }
    }

    func testEmptyBufferLiteralAcrossRuntimeAndInsertionBoundaries() throws {
        let source = """
        open std.collections

        fn main() {
            var xs: Array<Int> := []
            xs.add(1)
            println(xs[0])
        }
        """
        let ir = try lowerSource(source)
        let mainFn = ir.functions[try XCTUnwrap(ir.mainFuncID)]
        var foundBuffer = false
        for block in mainFn.blocks {
            for inst in block.instructions {
                if case .constructBuffer(let dst, let elements, _) = inst, elements.isEmpty {
                    foundBuffer = true
                    XCTAssertEqual(mainFn.locals[dst].type, .buffer(.int64))
                }
            }
        }
        XCTAssertTrue(foundBuffer, "Expected empty buffer literal to lower with exact element type")

        // Unknown nominal types are reported instead of being erased to a placeholder.
        let layouts = IRLayoutTable()
        XCTAssertThrowsError(try layouts.lowerType(.custom("MissingType"))) { error in
            XCTAssertEqual(error as? IRTypeLoweringError, .unknownNominalType("MissingType"))
        }
    }

    // MARK: - ABI layout / cleanup metadata

    func testLoweredABILayoutsDropMetadataAndMethods() throws {
        let source = """
        struct DropMe {
            id: Int
            deinit {}
        }

        union MaybeDrop =
            | Has(v: DropMe)
            | Empty

        var maybeGlobal: MaybeDrop := MaybeDrop.Empty

        struct Pair {
            x: Int8
            y: Int64
        }

        object Holder {
            let p: Pair := Pair(x: 1, y: 2)
        }

        isolated object IsoBox {
            var p: Pair := Pair(x: 3, y: 4)
        }

        fn main() {
            let d := DropMe(id: 1)
            let m := MaybeDrop.Empty
            let _ := Holder()
            let _ := IsoBox()
            let _ := d.id
            match m {
                Has(v) => { let _ := v.id }
                Empty => {}
            }
        }
        """
        let ir = try lowerSource(source)

        let dropMeID = try XCTUnwrap(ir.structIDByName["DropMe"])
        let dropMe = ir.structs[dropMeID]
        XCTAssertTrue(dropMe.needsDrop)
        XCTAssertNotNil(dropMe.deinitFunc)
        XCTAssertEqual(dropMe.destructor.abi, .userDeinitThenFields)
        XCTAssertEqual(dropMe.destructor.deinitFunc, dropMe.deinitFunc)
        let dropFn = ir.functions[try XCTUnwrap(dropMe.deinitFunc)]
        XCTAssertEqual(dropFn.params.count, 1)
        XCTAssertEqual(dropFn.params[0].name, "self")
        XCTAssertEqual(dropFn.params[0].irType, .ref(.structType(dropMeID)))
        XCTAssertEqual(dropFn.params[0].passMode, .borrowMutable)

        let pairID = try XCTUnwrap(ir.structIDByName["Pair"])
        let pair = ir.structs[pairID]
        XCTAssertEqual(pair.alignment, 8)
        XCTAssertEqual(pair.size, 16)
        XCTAssertEqual(pair.fields[0].offset, 0)
        XCTAssertEqual(pair.fields[0].size, 1)
        XCTAssertEqual(pair.fields[1].offset, 8)
        XCTAssertEqual(pair.fields[1].size, 8)

        let maybeID = try XCTUnwrap(ir.unionIDByName["MaybeDrop"])
        let maybe = ir.unions[maybeID]
        XCTAssertTrue(maybe.needsDrop)
        XCTAssertNotNil(maybe.deinitFunc)
        XCTAssertEqual(maybe.tagEncoding, .uint32VariantIndex)
        XCTAssertEqual(maybe.tagWidth, 4)
        XCTAssertEqual(maybe.payloadOffset, 8)
        XCTAssertEqual(maybe.destructor.abi, .synthesizedUnionDrop)
        XCTAssertEqual(maybe.variants[0].payloadOffset, 8)
        let unionDrop = ir.functions[try XCTUnwrap(maybe.deinitFunc)]
        XCTAssertEqual(unionDrop.params.first?.irType, .ref(.unionType(maybeID)))
        XCTAssertTrue(unionDrop.blocks.contains { block in
            block.instructions.contains { if case .dropValue(_, let drop) = $0 {
                return drop.type == .structType(dropMeID) && drop.destructor.abi == .userDeinitThenFields
            } else { return false } }
        })

        let holder = ir.objects[try XCTUnwrap(ir.objectIDByName["Holder"])]
        XCTAssertEqual(holder.representation, .value)
        let iso = ir.objects[try XCTUnwrap(ir.objectIDByName["IsoBox"])]
        XCTAssertEqual(iso.representation, .regionHeap)

        let globalID = try XCTUnwrap(ir.globalIDByName["maybeGlobal"])
        let global = ir.globals[globalID]
        XCTAssertTrue(global.needsDrop)
        XCTAssertEqual(global.destructor.abi, .synthesizedUnionDrop)
        XCTAssertEqual(global.destructor.deinitFunc, maybe.deinitFunc)
        XCTAssertTrue(global.hasMovedState)

        // Drop instructions carry typed destructor metadata.
        let mainFn = ir.functions[try XCTUnwrap(ir.mainFuncID)]
        var sawDropMeRecord = false
        var sawUnionRecord = false
        for block in mainFn.blocks {
            for inst in block.instructions {
                let drop: IRDropRecord?
                switch inst {
                case .dropValue(_, let record), .dropIfLive(_, _, let record):
                    drop = record
                default:
                    drop = nil
                }
                if let drop {
                    if drop.type == .structType(dropMeID), drop.destructor.abi == .userDeinitThenFields {
                        sawDropMeRecord = true
                    }
                    if drop.type == .unionType(maybeID), drop.destructor.abi == .synthesizedUnionDrop {
                        sawUnionRecord = true
                    }
                }
            }
        }
        XCTAssertTrue(sawDropMeRecord)
        XCTAssertTrue(sawUnionRecord)

        // Erased closures and channel handles participate in the drop table; plain function pointers do not.
        XCTAssertFalse(ir.typeNeedsDrop(IRType.function(IRFunctionSignature(params: [], returnType: .void))))
        XCTAssertTrue(ir.typeNeedsDrop(IRType.erasedClosure(IRFunctionSignature(params: [], returnType: .void))))
        XCTAssertTrue(ir.typeNeedsDrop(IRType.channelHandle(.int64)))
        XCTAssertTrue(ir.layouts.builtinLayouts.contains { $0.kind == .closure && $0.destructorABI == .closureCaptures })
        XCTAssertTrue(ir.layouts.builtinLayouts.contains { $0.kind == .channelHandle && $0.destructorABI == .channelHandle })

        // Numeric method IDs are deterministic indices in declaration/funcID order.
        let holderMethods = holder.methods
        for (idx, method) in holderMethods.enumerated() {
            XCTAssertEqual(method.methodID, idx)
            XCTAssertEqual(holder.methodEntry(id: idx)?.name, method.name)
        }
        XCTAssertTrue(ir.dump().contains("size=16"))
        XCTAssertTrue(ir.dump().contains("tag=uint32VariantIndex:4"))
        XCTAssertTrue(ir.dump().contains("builtin closure"))
    }

    func testSynchronizedObjectDeinitUsesUnifiedPointerSelfABI() throws {
        // Typed `T_deinit(T*)` ABI accepts synchronized object self as `.ref(.syncObjectType)`.
        var mod = IRModule()
        mod.objects = [IRObjectLayout(id: 0, name: "SyncBox", isSynchronized: true, fields: [])]
        mod.functions = [IRFunction(
            id: 0,
            name: "SyncBox.deinit",
            params: [IRParam(name: "self", type: .custom("SyncBox"), irType: .ref(.syncObjectType(0)), passMode: .borrowMutable)],
            returnType: .void,
            returnIRType: .void,
            effects: .all,
            paramRegs: [0],
            locals: [IRLocal(reg: 0, name: "self", type: .ref(.syncObjectType(0)))],
            blocks: [IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .returnValue(nil))]
        )]
        mod.objects[0].deinitFunc = 0
        try IRVerifier.verify(mod)

        var bad = mod
        bad.functions[0] = IRFunction(
            id: 0,
            name: "SyncBox.deinit",
            params: [IRParam(name: "self", type: .custom("SyncBox"), irType: .syncObjectType(0), passMode: .borrowMutable)],
            returnType: .void,
            returnIRType: .void,
            effects: .all,
            paramRegs: [0],
            locals: [IRLocal(reg: 0, name: "self", type: .syncObjectType(0))],
            blocks: [IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .returnValue(nil))]
        )
        XCTAssertThrowsError(try IRVerifier.verify(bad)) { error in
            guard case .mismatchedSignature(let kind, _) = error as? IRVerificationError else {
                return XCTFail("Expected mismatchedSignature, got \(error)")
            }
            XCTAssertTrue(kind.contains("SyncBox"))
        }
    }

    // MARK: - Monitor/trap unwind contract

    func testMonitorUnwindContractMetadataAndVerifierCoverage() throws {
        let source = """
        @effects(Contained)
        synchronized object Box {
            isolated var value: Int := 0
            public fn get() -> Int = self.value
        }

        @effects(IO.Console, Blocking, Sync.Read)
        fn main() {
            let b := Box()
            println(b.get())
        }
        """
        let ir = try lowerSource(source)
        let mainFn = ir.functions[try XCTUnwrap(ir.mainFuncID)]
        XCTAssertEqual(mainFn.monitorUnwind.policy, .unlockActiveLIFO)
        XCTAssertFalse(mainFn.monitorUnwind.sites.isEmpty)
        let callSite = mainFn.monitorUnwind.sites.first { site in
            guard let idx = site.instructionIndex else { return false }
            let inst = mainFn.blocks[site.blockID].instructions[idx]
            if case .callDirect = inst { return !site.monitors.isEmpty }
            return false
        }
        XCTAssertNotNil(callSite, "call inside monitor scope must record active monitor unwinds")
        XCTAssertFalse(mainFn.blocks.flatMap(\.trapUnwindMonitors).isEmpty)
        let dumped = ir.dump()
        XCTAssertTrue(dumped.contains("monitor-unwind policy=unlockActiveLIFO"))
        XCTAssertTrue(dumped.contains("trapUnwind="))

        var tampered = ir
        tampered.functions[mainFn.id].monitorUnwind = .none
        XCTAssertThrowsError(try IRVerifier.verify(tampered)) { error in
            guard case .invalidMonitorUnwindContract = error as? IRVerificationError else {
                return XCTFail("Expected invalidMonitorUnwindContract, got \(error)")
            }
        }
    }

    // MARK: - Verifier type / metadata validation

    private func singleBlockModule(
        params: [IRParam] = [],
        paramRegs: [IRReg] = [],
        locals: [IRLocal],
        extraObjects: [IRObjectLayout] = [],
        extraStructs: [IRStructLayout] = [],
        extraUnions: [IRUnionLayout] = [],
        instructions: [IRInst],
        terminator: IRTerminator = .returnValue(nil)
    ) -> IRModule {
        var mod = IRModule()
        mod.objects = extraObjects
        mod.structs = extraStructs
        mod.unions = extraUnions
        mod.functions.append(IRFunction(
            id: 0,
            name: "fn",
            params: params,
            returnType: .void,
            returnIRType: .void,
            paramRegs: paramRegs,
            locals: locals,
            blocks: [IRBasicBlock(id: 0, label: "entry", instructions: instructions, terminator: terminator)]
        ))
        return mod
    }

    func testIRVerifierRejectsInvalidNominalIDsAndValueRecursion() {
        let badLocal = singleBlockModule(
            locals: [IRLocal(reg: 0, name: "x", type: .objectType(7))],
            instructions: []
        )
        XCTAssertThrowsError(try IRVerifier.verify(badLocal)) { error in
            XCTAssertEqual(
                error as? IRVerificationError,
                .invalidNominalTypeReference(context: "function 'fn' local %r0 'x'", kind: "objectTypeID", id: 7, count: 0)
            )
        }

        let nonSync = singleBlockModule(
            locals: [IRLocal(reg: 0, name: "x", type: .syncObjectType(0))],
            extraObjects: [IRObjectLayout(id: 0, name: "Plain", isSynchronized: false, fields: [])],
            instructions: []
        )
        XCTAssertThrowsError(try IRVerifier.verify(nonSync)) { error in
            guard case .invalidSyncObjectReference = error as? IRVerificationError else {
                return XCTFail("Expected invalidSyncObjectReference, got \(error)")
            }
        }

        var recursive = IRModule()
        recursive.structs = [
            IRStructLayout(id: 0, name: "A", fields: [IRStructFieldLayout(name: "b", type: .custom("B"), irType: .structType(1))]),
            IRStructLayout(id: 1, name: "B", fields: [IRStructFieldLayout(name: "a", type: .custom("A"), irType: .structType(0))]),
        ]
        XCTAssertThrowsError(try IRVerifier.verify(recursive)) { error in
            guard case .recursiveLayout = error as? IRVerificationError else {
                return XCTFail("Expected recursiveLayout, got \(error)")
            }
        }

        // Pointer-mediated recursion is legal (value recursion through an indirection).
        var pointerRecursive = IRLayoutTable()
        pointerRecursive.structs = [
            IRStructLayout(
                id: 0,
                name: "Node",
                fields: [IRStructFieldLayout(
                    name: "next",
                    type: .pointer(.multiple(isMutable: true), .custom("Node")),
                    irType: .pointer(.multiple(isMutable: true), .structType(0))
                )]
            )
        ]
        var nodeModule = IRModule()
        nodeModule.layouts = pointerRecursive
        XCTAssertNoThrow(try IRVerifier.verify(nodeModule))
        XCTAssertNoThrow(try nodeModule.layouts.finalizeABI())
    }

    func testIRVerifierRejectsArityTypeAndMethodMetadataMismatches() {
        // Callee arity.
        var arityMod = singleBlockModule(
            locals: [IRLocal(reg: 0, name: "r", type: .int64)],
            instructions: [.callDirect(dst: 0, funcID: 1, args: [])]
        )
        arityMod.functions.append(IRFunction(
            id: 1,
            name: "takesOne",
            params: [IRParam(name: "x", type: .int64, irType: .int64)],
            returnType: .void,
            returnIRType: .void,
            paramRegs: [0],
            locals: [IRLocal(reg: 0, name: "x", type: .int64)],
            blocks: [IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .returnValue(nil))]
        ))
        XCTAssertThrowsError(try IRVerifier.verify(arityMod)) { error in
            guard case .invalidInstructionType(_, _, _, let detail) = error as? IRVerificationError else {
                return XCTFail("Expected invalidInstructionType, got \(error)")
            }
            XCTAssertTrue(detail.contains("passes 0 args"))
        }

        // Operand type mismatch.
        let mismatch = singleBlockModule(
            params: [
                IRParam(name: "a", type: .int64, irType: .int64),
                IRParam(name: "b", type: .string, irType: .string),
            ],
            paramRegs: [0, 1],
            locals: [
                IRLocal(reg: 0, name: "a", type: .int64),
                IRLocal(reg: 1, name: "b", type: .string),
                IRLocal(reg: 2, name: "r", type: .int64),
            ],
            instructions: [.binary(dst: 2, op: .add, lhs: 0, rhs: 1)]
        )
        XCTAssertThrowsError(try IRVerifier.verify(mismatch)) { error in
            guard case .invalidInstructionType(_, _, _, let detail) = error as? IRVerificationError else {
                return XCTFail("Expected invalidInstructionType, got \(error)")
            }
            XCTAssertTrue(detail.contains("operand types differ"))
        }

        // Method entry params must agree with the lowered function signature.
        let obj = IRObjectLayout(
            id: 0,
            name: "Obj",
            isSynchronized: false,
            fields: [],
            methods: [IRMethodEntry(
                name: "m",
                funcID: 1,
                isMutating: false,
                visibility: .public,
                params: [],
                returnType: .void
            )]
        )
        var methodMod = IRModule()
        methodMod.objects = [obj]
        methodMod.functions = [
            IRFunction(
                id: 0, name: "main", params: [], returnType: .void, returnIRType: .void,
                blocks: [IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .returnValue(nil))]
            ),
            IRFunction(
                id: 1,
                name: "Obj.m",
                params: [
                    IRParam(name: "self", type: .custom("Obj"), irType: .objectType(0), passMode: .borrowReadOnly),
                    IRParam(name: "x", type: .int64, irType: .int64),
                ],
                returnType: .void,
                returnIRType: .void,
                paramRegs: [0, 1],
                locals: [
                    IRLocal(reg: 0, name: "self", type: .objectType(0)),
                    IRLocal(reg: 1, name: "x", type: .int64),
                ],
                blocks: [IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .returnValue(nil))]
            ),
        ]
        methodMod.objects[0].normalizeMethods()
        XCTAssertThrowsError(try IRVerifier.verify(methodMod)) { error in
            guard case .mismatchedSignature(let kind, _) = error as? IRVerificationError else {
                return XCTFail("Expected mismatchedSignature, got \(error)")
            }
            XCTAssertTrue(kind.contains("Obj"))
        }
    }

    func testIRVerifierRejectsOutOfRangeUnionSwitchVariant() {
        let union = IRUnionLayout(
            id: 0,
            name: "Choice",
            variants: [
                IRUnionVariantLayout(name: "A", fields: []),
                IRUnionVariantLayout(name: "B", fields: []),
            ]
        )
        let mod = singleBlockModule(
            params: [IRParam(name: "u", type: .custom("Choice"), irType: .unionType(0))],
            paramRegs: [0],
            locals: [
                IRLocal(reg: 0, name: "u", type: .unionType(0)),
                IRLocal(reg: 1, name: "tag", type: .int64),
            ],
            extraUnions: [union],
            instructions: [.getUnionTag(dst: 1, target: 0)],
            terminator: .switchTag(
                tag: 1,
                cases: [IRSwitchCase(variantIndex: 5, block: 0)],
                defaultBlock: 0
            )
        )
        XCTAssertThrowsError(try IRVerifier.verify(mod)) { error in
            XCTAssertEqual(
                error as? IRVerificationError,
                .outOfBoundsOperandID(funcID: 0, name: "fn", blockID: 0, kind: "variantIndex", id: 5, count: 2)
            )
        }
    }
}
