import XCTest
@testable import LilaCompiler

final class LilaIRVerifierAndLayoutTests: LilaTestCase {

    // MARK: - IRLayoutTable Sharing & Parity

    func testIRLayoutTableSharingAndTypeNeedsDropParity() throws {
        var ir = IRModule()
        ir.structs.append(IRStructLayout(
            id: 0,
            name: "OwnedStruct",
            fields: [IRStructFieldLayout(name: "p", type: .pointer(.single(isMutable: false), .int64), irType: .pointer(.single(isMutable: false), .int64))],
            needsDrop: true
        ))
        ir.structIDByName["OwnedStruct"] = 0

        ir.objects.append(IRObjectLayout(
            id: 0,
            name: "PlainObj",
            isSynchronized: false,
            fields: [],
            needsDrop: false
        ))
        ir.objectIDByName["PlainObj"] = 0

        ir.objects.append(IRObjectLayout(
            id: 1,
            name: "SyncObj",
            isSynchronized: true,
            fields: [],
            needsDrop: false
        ))
        ir.objectIDByName["SyncObj"] = 1

        ir.unions.append(IRUnionLayout(
            id: 0,
            name: "OwnedUnion",
            variants: [IRUnionVariantLayout(name: "Some", fields: [IRStructFieldLayout(name: "v", type: .custom("OwnedStruct"), irType: .structType(0))])],
            needsDrop: true
        ))
        ir.unionIDByName["OwnedUnion"] = 0

        let bc = LilaBytecodeCompiler.compile(ir)
        XCTAssertEqual(bc.layouts, ir.layouts)

        let probeTypes: [LilaType] = [
            .int64,
            .string,
            .pointer(.single(isMutable: false), .int64),
            .pointer(.multiple(isMutable: true), .int64),
            .buffer(.int64),
            .buffer(.custom("OwnedStruct")),
            .localComposite(.custom("OwnedStruct")),
            .custom("OwnedStruct"),
            .custom("PlainObj"),
            .custom("SyncObj"),
            .custom("OwnedUnion"),
            .invocation(returnType: .void, effects: .pure),
            .threadHandle(returnType: .void),
        ]

        for ty in probeTypes {
            XCTAssertEqual(bc.typeNeedsDrop(ty), ir.typeNeedsDrop(ty), "typeNeedsDrop parity mismatch for \(ty)")
        }
        XCTAssertTrue(bc.typeNeedsDrop(LilaType.buffer(.custom("OwnedStruct"))))
        XCTAssertFalse(bc.typeNeedsDrop(LilaType.buffer(.int64)))
        XCTAssertTrue(bc.typeNeedsDrop(LilaType.custom("OwnedUnion")))
        XCTAssertFalse(bc.typeNeedsDrop(LilaType.custom("PlainObj")))
    }

    // MARK: - Bytecode Constant Interning

    func testBytecodeConstantInterningPreservesSignedZeroAndDeduplicatesNaN() {
        var module = BytecodeModule()
        let zero = module.internConstant(.float64(0.0))
        let negZero = module.internConstant(.float64(-0.0))
        XCTAssertNotEqual(zero, negZero)
        XCTAssertEqual(module.internConstant(.float64(0.0)), zero)
        XCTAssertEqual(module.internConstant(.float64(-0.0)), negZero)

        let nan = module.internConstant(.float64(Double.nan))
        let payloadNaN = module.internConstant(.float64(Double(bitPattern: 0x7ff8000000000001)))
        XCTAssertEqual(nan, payloadNaN)

        let float32Zero = module.internConstant(.float32(0.0))
        let float32NegZero = module.internConstant(.float32(-0.0))
        XCTAssertNotEqual(float32Zero, float32NegZero)
        let float32NaN = module.internConstant(.float32(Float.nan))
        let float32PayloadNaN = module.internConstant(.float32(Float(bitPattern: 0x7fc00001)))
        XCTAssertEqual(float32NaN, float32PayloadNaN)

        let string1 = module.internConstant(.string("shared"))
        let string2 = module.internConstant(.string("shared"))
        XCTAssertEqual(string1, string2)

        XCTAssertEqual(module.constants.count, 7)
        guard case .float64(let storedNegZero) = module.constants[negZero] else {
            return XCTFail("Expected float64 constant")
        }
        XCTAssertEqual(storedNegZero.bitPattern, Double(-0.0).bitPattern)
        guard case .float32(let storedFloat32NegZero) = module.constants[float32NegZero] else {
            return XCTFail("Expected float32 constant")
        }
        XCTAssertEqual(storedFloat32NegZero.bitPattern, Float(-0.0).bitPattern)
        guard case .float64(let storedNaN) = module.constants[nan] else {
            return XCTFail("Expected float64 NaN constant")
        }
        XCTAssertTrue(storedNaN.isNaN)
    }

    // MARK: - IRVerifier Acceptance & Rejection

    private func makeSingleBlockModule(
        locals: [IRLocal],
        paramRegs: [IRReg] = [],
        captureCount: Int = 0,
        captures: [IRCaptureSignature] = [],
        objects: [IRObjectLayout] = [],
        instructions: [IRInst],
        terminator: IRTerminator = .returnValue(nil)
    ) -> IRModule {
        var mod = IRModule()
        mod.objects = objects
        let params = paramRegs.map { reg -> IRParam in
            let ty = locals[reg].type
            return IRParam(name: locals[reg].name, type: IRTypeDescriptor(.int64), irType: ty)
        }
        mod.functions.append(IRFunction(
            id: 0,
            name: "testFn",
            params: params,
            returnType: .void,
            returnIRType: .void,
            captureCount: max(captureCount, captures.count),
            captures: captures,
            paramRegs: paramRegs,
            locals: locals,
            blocks: [
                IRBasicBlock(id: 0, label: "entry", instructions: instructions, terminator: terminator)
            ]
        ))
        return mod
    }

    private func makeSyncObject(id: IRTypeID, name: String) -> IRObjectLayout {
        IRObjectLayout(id: id, name: name, isSynchronized: true, fields: [])
    }

    func testIRVerifierAcceptsValidLoweredProgramWithTryAndSyncAndIsolated() throws {
        let source = """
        isolated object IsoBox {
            isolated var count: Int := 1
            public mutating fn bump() { self.count := self.count + 1 }
            public fn get() -> Int = self.count
        }

        @sideEffects(Contained)
        synchronized object SyncBox {
            isolated var total: Int := 10
            public mutating fn add(x: Int) -> Int {
                self.total := self.total + x
                return self.total
            }
        }

        struct Resource {
            val: Int
            deinit {}
        }

        fn makeResource(fail: Bool) -> Result<Resource, String> {
            if fail {
                return Err("boom")
            }
            return Ok(Resource(val: 42))
        }

        fn combine(failFirst: Bool, failSecond: Bool) -> Result<Int, String> {
            let a := try makeResource(fail: failFirst)
            let b := try makeResource(fail: failSecond)
            return Ok(a.val + b.val)
        }

        fn main() -> Int {
            var iso := IsoBox()
            iso.bump()
            let sync := SyncBox()
            let s := sync.add(x: 5)
            let r := combine(failFirst: false, failSecond: true)
            match r {
                Ok(v) => { return iso.get() + s + v }
                Err(_) => { return iso.get() + s }
            }
        }
        """

        let ast = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkProgramWithWarnings(ast)
        let ir = try LilaIRLowerer.lowerProgram(statements: checked.statements, mainName: checked.mainName)
        try IRVerifier.verify(ir)
    }

    func testIRVerifierRejectsUndefinedRegisterStraightLineAndAcrossMerge() {
        let straightLine = makeSingleBlockModule(
            locals: [
                IRLocal(reg: 0, name: "a", type: .int64),
                IRLocal(reg: 1, name: "b", type: .int64),
            ],
            instructions: [.copy(dst: 0, src: 1)],
            terminator: .returnValue(0)
        )
        XCTAssertThrowsError(try IRVerifier.verify(straightLine)) { err in
            XCTAssertEqual(err as? IRVerificationError, .undefinedRegisterUse(funcID: 0, name: "testFn", blockID: 0, reg: 1))
        }

        var mergeMod = IRModule()
        mergeMod.functions.append(IRFunction(
            id: 0,
            name: "mergeFn",
            params: [IRParam(name: "cond", type: .bool, irType: .bool)],
            returnType: .int64,
            returnIRType: .int64,
            paramRegs: [0],
            locals: [
                IRLocal(reg: 0, name: "cond", type: .bool),
                IRLocal(reg: 1, name: "x", type: .int64),
            ],
            blocks: [
                IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .branch(cond: 0, thenBlock: 1, elseBlock: 2)),
                IRBasicBlock(id: 1, label: "then", instructions: [.loadConst(dst: 1, value: .int64(1))], terminator: .jump(3)),
                IRBasicBlock(id: 2, label: "else", instructions: [], terminator: .jump(3)),
                IRBasicBlock(id: 3, label: "merge", instructions: [], terminator: .returnValue(1)),
            ]
        ))
        XCTAssertThrowsError(try IRVerifier.verify(mergeMod)) { err in
            XCTAssertEqual(err as? IRVerificationError, .undefinedRegisterUse(funcID: 0, name: "mergeFn", blockID: 3, reg: 1))
        }
    }

    func testIRVerifierRejectsOutOfBoundsOperands() {
        let badReg = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "x", type: .int64)],
            instructions: [.loadConst(dst: 3, value: .int64(1))],
            terminator: .returnValue(0)
        )
        XCTAssertThrowsError(try IRVerifier.verify(badReg)) { err in
            XCTAssertEqual(err as? IRVerificationError, .outOfBoundsRegister(funcID: 0, name: "testFn", blockID: 0, reg: 3, count: 1))
        }

        let badBlock = makeSingleBlockModule(
            locals: [],
            instructions: [],
            terminator: .jump(99)
        )
        XCTAssertThrowsError(try IRVerifier.verify(badBlock)) { err in
            XCTAssertEqual(err as? IRVerificationError, .outOfBoundsBlock(funcID: 0, name: "testFn", fromBlock: 0, targetBlock: 99, count: 1))
        }

        let badFunc = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "r", type: .void)],
            instructions: [.callDirect(dst: 0, funcID: 5, args: [])],
            terminator: .returnValue(0)
        )
        XCTAssertThrowsError(try IRVerifier.verify(badFunc)) { err in
            XCTAssertEqual(err as? IRVerificationError, .outOfBoundsOperandID(funcID: 0, name: "testFn", blockID: 0, kind: "funcID", id: 5, count: 1))
        }

        let badType = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "r", type: .int64)],
            instructions: [.constructStruct(dst: 0, typeID: 2, fields: [])],
            terminator: .returnValue(0)
        )
        XCTAssertThrowsError(try IRVerifier.verify(badType)) { err in
            XCTAssertEqual(err as? IRVerificationError, .outOfBoundsOperandID(funcID: 0, name: "testFn", blockID: 0, kind: "structTypeID", id: 2, count: 0))
        }

        let badGlobal = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "r", type: .int64)],
            instructions: [.loadGlobal(dst: 0, globalID: 4)],
            terminator: .returnValue(0)
        )
        XCTAssertThrowsError(try IRVerifier.verify(badGlobal)) { err in
            XCTAssertEqual(err as? IRVerificationError, .outOfBoundsOperandID(funcID: 0, name: "testFn", blockID: 0, kind: "globalID", id: 4, count: 0))
        }

        let badCapture = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "r", type: .captureCell(.int64))],
            captureCount: 1,
            captures: [IRCaptureSignature(index: 0, name: "c", type: .int64)],
            instructions: [.loadCapture(dst: 0, index: 1)],
            terminator: .returnValue(0)
        )
        XCTAssertThrowsError(try IRVerifier.verify(badCapture)) { err in
            XCTAssertEqual(err as? IRVerificationError, .outOfBoundsOperandID(funcID: 0, name: "testFn", blockID: 0, kind: "captureIndex", id: 1, count: 1))
        }
    }

    func testIRVerifierRejectsUnbalancedDropGuardsMonitorsAndRegions() {
        let dropGuardUnderflow = makeSingleBlockModule(
            locals: [],
            instructions: [.popDropGuard(count: 1)],
            terminator: .returnValue(nil)
        )
        XCTAssertThrowsError(try IRVerifier.verify(dropGuardUnderflow)) { err in
            guard case .unbalancedDropGuard = err as? IRVerificationError else {
                return XCTFail("Expected unbalancedDropGuard, got \(err)")
            }
        }

        let dropGuardLeak = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "x", type: .int64)],
            instructions: [
                .loadConst(dst: 0, value: .int64(1)),
                .pushDropGuard(reg: 0),
            ],
            terminator: .returnValue(nil)
        )
        XCTAssertThrowsError(try IRVerifier.verify(dropGuardLeak)) { err in
            guard case .unbalancedDropGuard = err as? IRVerificationError else {
                return XCTFail("Expected unbalancedDropGuard, got \(err)")
            }
        }

        let monitorMismatch = makeSingleBlockModule(
            locals: [
                IRLocal(reg: 0, name: "m0", type: .syncObjectType(0)),
                IRLocal(reg: 1, name: "m1", type: .syncObjectType(1)),
            ],
            paramRegs: [0, 1],
            objects: [makeSyncObject(id: 0, name: "Sync0"), makeSyncObject(id: 1, name: "Sync1")],
            instructions: [
                .lockMonitor(syncObj: 0),
                .unlockMonitor(syncObj: 1),
            ],
            terminator: .returnValue(nil)
        )
        XCTAssertThrowsError(try IRVerifier.verify(monitorMismatch)) { err in
            guard case .unbalancedMonitor = err as? IRVerificationError else {
                return XCTFail("Expected unbalancedMonitor, got \(err)")
            }
        }

        let monitorLeak = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "m0", type: .syncObjectType(0))],
            paramRegs: [0],
            objects: [makeSyncObject(id: 0, name: "Sync0")],
            instructions: [.lockMonitor(syncObj: 0)],
            terminator: .returnValue(nil)
        )
        XCTAssertThrowsError(try IRVerifier.verify(monitorLeak)) { err in
            guard case .unbalancedMonitor = err as? IRVerificationError else {
                return XCTFail("Expected unbalancedMonitor, got \(err)")
            }
        }

        let regionUnderflow = makeSingleBlockModule(
            locals: [],
            instructions: [.popRegion],
            terminator: .returnValue(nil)
        )
        XCTAssertThrowsError(try IRVerifier.verify(regionUnderflow)) { err in
            XCTAssertEqual(
                err as? IRVerificationError,
                .unbalancedRegion(
                    funcID: 0,
                    name: "testFn",
                    blockID: 0,
                    detail: "popRegion with active region depth 0"
                )
            )
        }

        let regionLeak = makeSingleBlockModule(
            locals: [IRLocal(reg: 0, name: "obj", type: .int64)],
            instructions: [
                .loadConst(dst: 0, value: .int64(1)),
                .pushRegion(obj: 0),
            ],
            terminator: .returnValue(nil)
        )
        XCTAssertThrowsError(try IRVerifier.verify(regionLeak)) { err in
            XCTAssertEqual(
                err as? IRVerificationError,
                .unbalancedRegion(
                    funcID: 0,
                    name: "testFn",
                    blockID: 0,
                    detail: "return with regionDepth 1 (expected 0)"
                )
            )
        }

        var regionMergeMod = IRModule()
        regionMergeMod.functions.append(IRFunction(
            id: 0,
            name: "mergeRegionFn",
            params: [IRParam(name: "cond", type: .bool, irType: .bool)],
            returnType: .void,
            returnIRType: .void,
            paramRegs: [0],
            locals: [
                IRLocal(reg: 0, name: "cond", type: .bool),
                IRLocal(reg: 1, name: "obj", type: .int64),
            ],
            blocks: [
                IRBasicBlock(id: 0, label: "entry", instructions: [], terminator: .branch(cond: 0, thenBlock: 1, elseBlock: 2)),
                IRBasicBlock(id: 1, label: "push", instructions: [
                    .loadConst(dst: 1, value: .int64(1)),
                    .pushRegion(obj: 1),
                ], terminator: .jump(3)),
                IRBasicBlock(id: 2, label: "skip", instructions: [], terminator: .jump(3)),
                IRBasicBlock(id: 3, label: "merge", instructions: [], terminator: .returnValue(nil)),
            ]
        ))
        XCTAssertThrowsError(try IRVerifier.verify(regionMergeMod)) { err in
            XCTAssertEqual(
                err as? IRVerificationError,
                .unbalancedRegion(
                    funcID: 0,
                    name: "mergeRegionFn",
                    blockID: 3,
                    detail: "predecessor bb2 has region depth 0, expected 1"
                )
            )
        }
    }

    // MARK: - ReflectMetadataTable & Pre-Registered Reflection Array Layouts

    func testReflectMetadataSnapshotAndComptimeHostWithoutTypeEnv() throws {
        var env = LilaTypeEnv()
        var root = LilaTypeScope()
        root.structs["Point"] = CheckedStructDef(
            name: "Point",
            fields: [
                LilaStructField(name: "x", type: .int64),
                LilaStructField(name: "y", type: .int64),
            ]
        )
        root.objects["SecretBox"] = CheckedObjectDef(
            annotations: LilaAnnotations(sideEffects: LilaEffectSet(effects: [.io])),
            isLocal: true,
            name: "SecretBox",
            fields: [LilaObjectField(visibility: .private, isMutable: true, name: "secret", type: .string)],
            initializer: nil,
            deinitDecl: LilaObjectDeinit(body: []),
            methods: [:]
        )
        root.unions["Choice"] = CheckedUnionDef(
            name: "Choice",
            variants: [
                LilaUnionVariant(name: "A", fields: [LilaStructField(name: "v", type: .int64)]),
                LilaUnionVariant(name: "B", fields: []),
            ]
        )
        root.newtypes["UserID"] = CheckedNewtypeDef(
            name: "UserID",
            immediateUnderlying: .int64,
            baseRuntimeType: .int64
        )
        env.scopes = [root]

        let snapshot = env.exportReflectMetadata()
        XCTAssertNotNil(snapshot.lookupStruct("Point"))
        XCTAssertNotNil(snapshot.lookupObject("SecretBox"))
        XCTAssertNotNil(snapshot.lookupUnion("Choice"))
        XCTAssertEqual(snapshot.lookupNewtype("UserID")?.immediateUnderlying, .int64)
        XCTAssertTrue(snapshot.containsLocalType(.custom("SecretBox")))
        XCTAssertFalse(snapshot.satisfiesEscapable(.custom("SecretBox")))
        XCTAssertTrue(snapshot.satisfiesEscapable(.custom("Point")))
        XCTAssertTrue(snapshot.satisfiesCopyable(.custom("Point")))
        XCTAssertFalse(snapshot.satisfiesCopyable(.custom("SecretBox")))
        XCTAssertFalse(snapshot.satisfiesNoDeinit(.custom("SecretBox")))
        XCTAssertTrue(snapshot.isFrozenType(.custom("Point")))
        XCTAssertFalse(snapshot.isFrozenType(.custom("SecretBox")))

        // Pre-register reflection arrays without any Array<Reflect*> in the program AST
        let lowerer = LilaIRLowerer()
        try lowerer.registerComptimeEnvironment(declarations: [], comptimeFunctions: [:])
        let bcModule = LilaBytecodeCompiler.compile(lowerer.module)

        for elem in [
            LilaType.string,
            .reflectDescriptor(.fieldInfo),
            .reflectDescriptor(.variantInfo),
            .reflectDescriptor(.paramInfo),
        ] {
            let mangled = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [elem]))
            XCTAssertNotNil(bcModule.objectIDByName[mangled], "Missing pre-registered layout for \(mangled)")
        }

        // ComptimeVMHost evaluates reflection queries solely from ReflectMetadataTable + immutable BytecodeModule
        let host = ComptimeVMHost(reflectMetadata: snapshot)
        let fieldsVal = try host.evaluateReflect(method: "fields", targetType: .custom("Point"), args: [], module: bcModule)
        guard case .objectVal(let fieldsOID, let fieldsObjFields, _) = fieldsVal else {
            return XCTFail("Expected Array<ReflectFieldInfo> objectVal, got \(fieldsVal)")
        }
        let expectedFieldsName = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.fieldInfo)]))
        XCTAssertEqual(bcModule.objects[fieldsOID].name, expectedFieldsName)
        let lenIdx = try XCTUnwrap(bcModule.objects[fieldsOID].fieldIndex(named: "len"))
        XCTAssertEqual(fieldsObjFields[lenIdx], .int64(2))

        let variantsVal = try host.evaluateReflect(method: "variants", targetType: .custom("Choice"), args: [], module: bcModule)
        guard case .objectVal(let varOID, _, _) = variantsVal else {
            return XCTFail("Expected Array<ReflectVariantInfo> objectVal, got \(variantsVal)")
        }
        let expectedVariantsName = LilaTypeChecker.mangleType(.generic(name: LilaStdlibNames.array, args: [.reflectDescriptor(.variantInfo)]))
        XCTAssertEqual(bcModule.objects[varOID].name, expectedVariantsName)

        let isLocalVal = try host.evaluateReflect(method: "isLocal", targetType: .custom("SecretBox"), args: [], module: bcModule)
        XCTAssertEqual(isLocalVal, .bool(true))

        let hasDeinitVal = try host.evaluateReflect(method: "hasDeinit", targetType: .custom("SecretBox"), args: [], module: bcModule)
        XCTAssertEqual(hasDeinitVal, .bool(true))

        let underlyingVal = try host.evaluateReflect(method: "underlyingType", targetType: .custom("UserID"), args: [], module: bcModule)
        XCTAssertEqual(underlyingVal, .reflectType(.int64))
    }
}
