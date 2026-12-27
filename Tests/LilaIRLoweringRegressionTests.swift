import XCTest
@testable import LilaCompiler

final class LilaIRLoweringRegressionTests: LilaTestCase {
    // Lock-protected so the detached runtime VM output callback can append safely.
    private final class OutputBox: @unchecked Sendable {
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

    private final class ExprFactory {
        private var nextID = 0

        func expr(_ kind: LoweredExprKind) -> LoweredExpr {
            let id = LoweredExprID(nextID)
            nextID += 1
            return LoweredExpr(id: id, kind: kind)
        }
    }

    private func lower(_ program: LoweredProgram) throws -> (ir: IRModule, mainFuncID: IRFuncID) {
        let ir = try LilaIRLowerer.lowerProgram(program)
        try IRVerifier.verify(ir)
        guard let fid = ir.mainFuncID ?? ir.funcIDByName["main"] else {
            throw LilaIRLowererError.unsupportedConstruct("missing main function")
        }
        return (ir, fid)
    }

    private func runLoweredCapture(_ program: LoweredProgram) async throws -> (output: String, value: VMValue) {
        let (ir, mainFuncID) = try lower(program)
        let bc = LilaBytecodeCompiler.compile(ir)
        let box = OutputBox()
        let host = LilaRuntimeHost(output: { text in box.append(text) })
        let vm = LilaVM(module: bc, mode: .runtime(output: { _ in }), runtimeHost: host)
        let value = try await vm.runAsync(funcID: mainFuncID)
        return (box.read(), value)
    }

    // MARK: - 1. lowerTryExpr malformed Result variants

    private func makeUnionModule(unionName: String, variants: [IRUnionVariantLayout]) -> IRModule {
        var module = IRModule()
        module.unions.append(IRUnionLayout(id: 0, name: unionName, variants: variants))
        module.unionIDByName[unionName] = 0
        return module
    }

    private func loweredProbeFunction(
        name: String,
        paramType: LilaType,
        returnType: LilaType,
        body: [LoweredStmt]
    ) -> LoweredStmt {
        .funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: name,
            params: [LilaParam(name: "r", type: paramType)],
            returnType: returnType,
            body: body
        )
    }

    func testLowerTryExprRejectsMissingNamedResultVariants() {
        let module = makeUnionModule(
            unionName: "BadResult",
            variants: [
                IRUnionVariantLayout(name: "Good", fields: [
                    IRStructFieldLayout(name: "v", type: .int64, irType: .int64)
                ]),
                IRUnionVariantLayout(name: "Bad", fields: []),
            ]
        )
        let inner = LoweredExpr(id: LoweredExprID(0), kind: .variable("r"))
        let tryExpr = LoweredExpr(id: LoweredExprID(1), kind: .tryExpr(inner, targetResultType: nil))
        let fn = loweredProbeFunction(
            name: "probe",
            paramType: .custom("BadResult"),
            returnType: .custom("BadResult"),
            body: [.returnStmt(tryExpr)]
        )
        let lowerer = LilaIRLowerer(existingModule: module)
        XCTAssertThrowsError(try lowerer.lowerInteractiveTurn(
            statements: [fn],
            exprTypes: CheckedExprTypeTable()
        )) { error in
            XCTAssertEqual(
                error as? LilaIRLowererError,
                .unsupportedConstruct("'try' operand union 'BadResult' is missing 'Ok' variant")
            )
        }

        let missingErrModule = makeUnionModule(
            unionName: "OnlyOkResult",
            variants: [
                IRUnionVariantLayout(name: "Ok", fields: [
                    IRStructFieldLayout(name: "v", type: .int64, irType: .int64)
                ]),
            ]
        )
        let missingErrFn = loweredProbeFunction(
            name: "probe",
            paramType: .custom("OnlyOkResult"),
            returnType: .custom("OnlyOkResult"),
            body: [.returnStmt(LoweredExpr(id: LoweredExprID(2), kind: .tryExpr(
                LoweredExpr(id: LoweredExprID(3), kind: .variable("r")),
                targetResultType: nil
            )))]
        )
        let missingErrLowerer = LilaIRLowerer(existingModule: missingErrModule)
        XCTAssertThrowsError(try missingErrLowerer.lowerInteractiveTurn(
            statements: [missingErrFn],
            exprTypes: CheckedExprTypeTable()
        )) { error in
            XCTAssertEqual(
                error as? LilaIRLowererError,
                .unsupportedConstruct("'try' operand union 'OnlyOkResult' is missing 'Err' variant")
            )
        }
    }

    func testLowerTryExprRejectsUnknownTargetResultUnion() {
        let validVariants = [
            IRUnionVariantLayout(name: "Ok", fields: [
                IRStructFieldLayout(name: "v", type: .int64, irType: .int64)
            ]),
            IRUnionVariantLayout(name: "Err", fields: [
                IRStructFieldLayout(name: "e", type: .string, irType: .string)
            ]),
        ]
        let module = makeUnionModule(unionName: "NameResult", variants: validVariants)
        let inner = LoweredExpr(id: LoweredExprID(0), kind: .variable("r"))
        let tryExpr = LoweredExpr(id: LoweredExprID(1), kind: .tryExpr(inner, targetResultType: "MissingResult"))
        let fn = loweredProbeFunction(
            name: "probe",
            paramType: .custom("NameResult"),
            returnType: .custom("NameResult"),
            body: [.returnStmt(tryExpr)]
        )
        let lowerer = LilaIRLowerer(existingModule: module)
        XCTAssertThrowsError(try lowerer.lowerInteractiveTurn(
            statements: [fn],
            exprTypes: CheckedExprTypeTable()
        )) { error in
            XCTAssertEqual(
                error as? LilaIRLowererError,
                .unsupportedConstruct("unknown target Result union 'MissingResult' in 'try'")
            )
        }
    }

    func testLowerTryExprResolvesOkAndErrVariantsByName() throws {
        let swappedVariants = [
            IRUnionVariantLayout(name: "Err", fields: [
                IRStructFieldLayout(name: "e", type: .string, irType: .string)
            ]),
            IRUnionVariantLayout(name: "Ok", fields: [
                IRStructFieldLayout(name: "v", type: .int64, irType: .int64)
            ]),
        ]
        let module = makeUnionModule(unionName: "SwappedResult", variants: swappedVariants)
        let inner = LoweredExpr(id: LoweredExprID(0), kind: .variable("r"))
        let tryExpr = LoweredExpr(id: LoweredExprID(1), kind: .tryExpr(inner, targetResultType: nil))
        let fn = loweredProbeFunction(
            name: "probe",
            paramType: .custom("SwappedResult"),
            returnType: .custom("SwappedResult"),
            body: [.returnStmt(tryExpr)]
        )
        let lowerer = LilaIRLowerer(existingModule: module)
        _ = try lowerer.lowerInteractiveTurn(
            statements: [fn],
            exprTypes: CheckedExprTypeTable()
        )
        let probe = try XCTUnwrap(lowerer.module.functions.first { $0.name == "probe" })
        var switchedIndices: [Int] = []
        var constructedErrIndices: [Int] = []
        for block in probe.blocks {
            if case .switchTag(_, let cases, _) = block.terminator {
                switchedIndices.append(contentsOf: cases.map(\.variantIndex))
            }
            for inst in block.instructions {
                if case .constructUnion(_, _, let variantIndex, _) = inst {
                    constructedErrIndices.append(variantIndex)
                }
            }
        }
        XCTAssertEqual(switchedIndices, [1], "Ok variant must be selected by name, not default index 0")
        XCTAssertEqual(constructedErrIndices, [0], "Err variant must be constructed by name, not default index 1")
    }

    // MARK: - 2. Unified lexical lookup across variables and nested functions

    func testCrossKindShadowingResolvesInnerNestedFunctionBeforeOuterVariable() async throws {
        let gen = ExprFactory()
        let fnType = LilaType.function(paramTypes: [], returnType: .int64, effects: .pure)
        let nestedFoo = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "foo",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.int64(2)))]
        )
        let fBinding = gen.expr(.variable("foo"))
        let callF = gen.expr(.callValue(
            callee: gen.expr(.variable("f")),
            args: []
        ))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [
                .letDecl(visibility: .private, name: "foo", type: .int64, value: gen.expr(.int64(10))),
                .block([
                    nestedFoo,
                    .letDecl(visibility: .private, name: "f", type: fnType, value: fBinding),
                    .returnStmt(callF),
                ]),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(2))
    }

    func testCrossKindShadowingResolvesInnerVariableBeforeOuterNestedFunction() async throws {
        let gen = ExprFactory()
        let fnType = LilaType.function(paramTypes: [], returnType: .int64, effects: .pure)
        let nestedFoo = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "foo",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.int64(7)))]
        )
        let nestedBar = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "bar",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.int64(9)))]
        )
        let directCall = gen.expr(.call(name: "foo", args: []))
        let indirectCall = gen.expr(.callValue(
            callee: gen.expr(.variable("foo")),
            args: []
        ))
        let sum = gen.expr(.binary(op: .add, lhs: directCall, rhs: indirectCall))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [
                nestedFoo,
                nestedBar,
                .block([
                    .letDecl(visibility: .private, name: "foo", type: fnType, value: gen.expr(.variable("bar"))),
                    .returnStmt(sum),
                ]),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(18))
    }

    // MARK: - 3. Shared deterministic comptime function declaration builder

    private func makeComptimeSig(name: String) -> CheckedFunctionSig {
        CheckedFunctionSig(
            annotations: .empty,
            isComptime: true,
            canonicalName: name,
            params: [],
            returnType: .int64,
            comptimeBody: [.returnStmt(.int64(1))]
        )
    }

    private func functionDeclNames(_ decls: [LilaStmt]) -> [String] {
        var names: [String] = []
        for decl in decls {
            if case .funcDecl(_, _, _, let name, _, _, _, _, _, _) = decl {
                names.append(name)
            }
        }
        return names
    }

    func testComptimeFunctionDeclBuilderIsSortedAndDeterministic() throws {
        let names = ["zeta", "alpha", "mid"]
        var dictA: [String: CheckedFunctionSig] = [:]
        for name in names {
            dictA[name] = makeComptimeSig(name: name)
        }
        var dictB: [String: CheckedFunctionSig] = [:]
        for name in names.reversed() {
            dictB[name] = makeComptimeSig(name: name)
        }

        let declsA = LilaIRLowerer.comptimeFunctionDecls(from: dictA)
        let declsB = LilaIRLowerer.comptimeFunctionDecls(from: dictB)
        XCTAssertEqual(functionDeclNames(declsA), ["alpha", "mid", "zeta"])
        XCTAssertEqual(functionDeclNames(declsB), ["alpha", "mid", "zeta"])

        let lowererA = LilaIRLowerer()
        try lowererA.registerComptimeEnvironment(declarations: [], comptimeFunctions: dictA)
        let lowererB = LilaIRLowerer()
        try lowererB.registerComptimeEnvironment(declarations: [], comptimeFunctions: dictB)
        let expectedNames = ["alpha", "mid", "zeta"]
        XCTAssertEqual(lowererA.module.functions.map(\.name), expectedNames)
        XCTAssertEqual(lowererB.module.functions.map(\.name), expectedNames)
        XCTAssertEqual(lowererA.module, lowererB.module)
    }

    // MARK: - 4. CaptureKey lexical scope identity across sibling scopes

    func testCapturedBindingInOneBlockDoesNotBoxSameNameSiblingLocal() async throws {
        let gen = ExprFactory()
        let resourceDeinit: [LoweredStmt] = [
            .expr(gen.expr(.intrinsicCall(
                name: "__ioWriteLine",
                typeArgs: [],
                args: [gen.expr(.string("deinit"))]
            ))),
        ]
        let resourceDecl = LoweredStmt.structDecl(
            visibility: .private,
            isLocal: false,
            name: "Res",
            fields: [LilaStructField(name: "id", type: .int64)],
            deinitBody: resourceDeinit
        )
        let nestedCapture = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "capture",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.variable("r")))]
        )
        let siblingConstruction = gen.expr(.call(
            name: "Res",
            args: [LoweredCallArg(label: "id", expr: gen.expr(.int64(2)))]
        ))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .void,
            body: [
                .block([
                    .letDecl(visibility: .private, name: "r", type: .int64, value: gen.expr(.int64(1))),
                    nestedCapture,
                ]),
                .block([
                    .letDecl(visibility: .private, name: "r", type: .custom("Res"), value: siblingConstruction),
                ]),
            ]
        )
        let program = LoweredProgram(
            statements: [resourceDecl, main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .void
        )
        let (output, _) = try await runLoweredCapture(program)
        XCTAssertEqual(output, "deinit\n")
    }

    func testNestedFunctionResolvesLocalCaptureBeforeIncomingSameNameCapture() async throws {
        let gen = ExprFactory()
        let inner = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "inner",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.variable("x")))]
        )
        let beforeBinding = gen.expr(.variable("x"))
        let sum = gen.expr(.binary(
            op: .add,
            lhs: gen.expr(.variable("before")),
            rhs: gen.expr(.call(name: "inner", args: []))
        ))
        let outer = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "outer",
            params: [],
            returnType: .int64,
            body: [
                .letDecl(visibility: .private, name: "before", type: .int64, value: beforeBinding),
                .letDecl(visibility: .private, name: "x", type: .int64, value: gen.expr(.int64(20))),
                inner,
                .returnStmt(sum),
            ]
        )
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [
                .letDecl(visibility: .private, name: "x", type: .int64, value: gen.expr(.int64(10))),
                outer,
                .returnStmt(gen.expr(.call(name: "outer", args: []))),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(30))
    }

    // MARK: - 5. Scoped nominal/function tables in LoweredASTBuilder

    private func loweredLetValueTypes(_ statements: [LoweredStmt], exprTypes: CheckedExprTypeTable) -> [String: LilaType] {
        struct Collector: LoweredASTVisitor {
            let exprTypes: CheckedExprTypeTable
            var types: [String: LilaType] = [:]

            mutating func visitStmt(_ stmt: LoweredStmt) throws -> Bool {
                if case .letDecl(_, let name, _, let value) = stmt, let ty = exprTypes[value.id] {
                    types[name] = ty
                }
                return true
            }
        }
        var collector = Collector(exprTypes: exprTypes)
        try? collector.walk(statements)
        return collector.types
    }

    func testLoweredASTBuilderScopesNominalAndFunctionTables() throws {
        let source = """
        struct Shadow { a: Int }
        fn main() {
            {
                let insideStruct := Hidden(v: 1)
                let insideShadow := Shadow(b: true)
                let insideFn := hiddenFn()
                struct Hidden { v: Int }
                struct Shadow { b: Bool }
                fn hiddenFn() -> Int = 9
            }
            let visibleTop := Top(t: 1)
            let visibleTopFn := topFn()
        }
        struct Top { t: Int }
        fn topFn() -> Int = 3
        """
        let parsed = try parseLila(source: source)
        let lowered = try LoweredASTBuilder.lowerStatements(parsed)
        let types = loweredLetValueTypes(lowered.statements, exprTypes: lowered.exprTypes)
        XCTAssertEqual(types["insideStruct"], .custom("Hidden"))
        XCTAssertEqual(types["insideShadow"], .custom("Shadow"))
        XCTAssertEqual(types["insideFn"], .int64)
        XCTAssertEqual(types["visibleTop"], .custom("Top"))
        XCTAssertEqual(types["visibleTopFn"], .int64)

        // Local declarations do not leak out of their block; lowering rejects unresolved names.
        let leakedSource = """
        fn main() {
            {
                struct Hidden { v: Int }
                fn hiddenFn() -> Int = 9
            }
            let leakedStruct := Hidden(v: 1)
            let leakedFn := hiddenFn()
        }
        """
        let leakedParsed = try parseLila(source: leakedSource)
        XCTAssertThrowsError(try LoweredASTBuilder.lowerStatements(leakedParsed)) { err in
            guard case LilaIRLowererError.invalidState = err else {
                return XCTFail("Expected invalidState for out-of-scope local declaration, got \(err)")
            }
        }
    }

    // MARK: - 6. Buffer intrinsic rvalue materialization and shared result metadata

    func testBufferIntrinsicsAcceptNonAddressableBufferRvaluesAndCleanTemps() async throws {
        let gen = ExprFactory()
        let deinitBody: [LoweredStmt] = [
            .expr(gen.expr(.intrinsicCall(
                name: "__ioWriteLine",
                typeArgs: [],
                args: [gen.expr(.string("drop"))]
            ))),
        ]
        let droppableDecl = LoweredStmt.structDecl(
            visibility: .private,
            isLocal: false,
            name: "Droppable",
            fields: [LilaStructField(name: "id", type: .int64)],
            deinitBody: deinitBody
        )
        let allocInt1 = gen.expr(.intrinsicCall(
            name: "__bufAlloc",
            typeArgs: [.int64],
            args: [gen.expr(.int64(1))]
        ))
        let filledInt1 = gen.expr(.intrinsicCall(
            name: "__bufSet",
            typeArgs: [.int64],
            args: [allocInt1, gen.expr(.int64(0)), gen.expr(.int64(5))]
        ))
        let bufAt = gen.expr(.intrinsicCall(
            name: "__bufAt",
            typeArgs: [.int64],
            args: [filledInt1, gen.expr(.int64(0))]
        ))
        let allocIntForMut = gen.expr(.intrinsicCall(
            name: "__bufAlloc",
            typeArgs: [.int64],
            args: [gen.expr(.int64(1))]
        ))
        let filledIntForMut = gen.expr(.intrinsicCall(
            name: "__bufSet",
            typeArgs: [.int64],
            args: [allocIntForMut, gen.expr(.int64(0)), gen.expr(.int64(6))]
        ))
        let bufAtMut = gen.expr(.intrinsicCall(
            name: "__bufAtMut",
            typeArgs: [.int64],
            args: [filledIntForMut, gen.expr(.int64(0))]
        ))
        let allocIntForDup = gen.expr(.intrinsicCall(
            name: "__bufAlloc",
            typeArgs: [.int64],
            args: [gen.expr(.int64(1))]
        ))
        let bufMutDup = gen.expr(.intrinsicCall(
            name: "__bufMutDup",
            typeArgs: [.int64],
            args: [allocIntForDup]
        ))
        let allocDroppable = gen.expr(.intrinsicCall(
            name: "__bufAlloc",
            typeArgs: [.custom("Droppable")],
            args: [gen.expr(.int64(1))]
        ))
        let makeSeven = gen.expr(.call(
            name: "Droppable",
            args: [LoweredCallArg(label: "id", expr: gen.expr(.int64(7)))]
        ))
        let innerSet = gen.expr(.intrinsicCall(
            name: "__bufSet",
            typeArgs: [.custom("Droppable")],
            args: [allocDroppable, gen.expr(.int64(0)), makeSeven]
        ))
        let makeEight = gen.expr(.call(
            name: "Droppable",
            args: [LoweredCallArg(label: "id", expr: gen.expr(.int64(8)))]
        ))
        let outerSetMut = gen.expr(.intrinsicCall(
            name: "__bufSetMut",
            typeArgs: [.custom("Droppable")],
            args: [innerSet, gen.expr(.int64(0)), makeEight]
        ))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .void,
            body: [
                .expr(bufAt),
                .expr(bufAtMut),
                .expr(bufMutDup),
                .expr(outerSetMut),
            ]
        )
        let program = LoweredProgram(
            statements: [droppableDecl, main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .void
        )
        let (output, _) = try await runLoweredCapture(program)
        XCTAssertEqual(output, "drop\ndrop\n")
    }

    func testIntrinsicResultMetadataMatchesBetweenBuilderAndLowerer() throws {
        let getExpr = LilaExpr.intrinsicCall(
            name: "__bufGet",
            typeArgs: [.int64],
            args: [.int64(0), .int64(0)]
        )
        let loweredGet = try LoweredASTBuilder.lowerExpr(getExpr)
        XCTAssertEqual(loweredGet.exprTypes[loweredGet.expr.id], .int64)

        let dupExpr = LilaExpr.intrinsicCall(
            name: "__bufMutDup",
            typeArgs: [.int64],
            args: [.int64(0)]
        )
        let loweredDup = try LoweredASTBuilder.lowerExpr(dupExpr)
        XCTAssertEqual(
            loweredDup.exprTypes[loweredDup.expr.id],
            .pointer(.local(isMutable: true), .buffer(.int64))
        )

        let setValueExpr = LilaExpr.intrinsicCall(
            name: "__bufSet",
            typeArgs: [.int64],
            args: [.int64(0), .int64(0), .int64(1)]
        )
        let loweredSetValue = try LoweredASTBuilder.lowerExpr(setValueExpr)
        XCTAssertEqual(loweredSetValue.exprTypes[loweredSetValue.expr.id], .buffer(.int64))

        let bufferValueType: LilaType = .buffer(.int64)
        let getCall = LoweredExpr(id: LoweredExprID(0), kind: .intrinsicCall(
            name: "__bufGet",
            typeArgs: [.int64],
            args: [LoweredExpr(id: LoweredExprID(1), kind: .variable("b")), LoweredExpr(id: LoweredExprID(2), kind: .int64(0))]
        ))
        let dupCall = LoweredExpr(id: LoweredExprID(3), kind: .intrinsicCall(
            name: "__bufMutDup",
            typeArgs: [.int64],
            args: [LoweredExpr(id: LoweredExprID(4), kind: .variable("b"))]
        ))
        let probe = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "probe",
            params: [LilaParam(name: "b", type: bufferValueType)],
            returnType: .void,
            body: [.expr(getCall), .expr(dupCall)]
        )
        let ir = try LilaIRLowerer.lowerProgram(LoweredProgram(
            statements: [probe],
            exprTypes: CheckedExprTypeTable(),
            mainName: nil,
            mainReturnType: .void
        ))
        try IRVerifier.verify(ir)
        let foundProbe = ir.functions.first(where: { $0.name == "probe" })
        let fn = try XCTUnwrap(foundProbe)
        var getDst: IRReg?
        var dupDst: IRReg?
        for block in fn.blocks {
            for inst in block.instructions {
                if case .intrinsic(let dst, let op, _, _) = inst {
                    if op == .bufGet { getDst = dst }
                    if op == .bufMutDup { dupDst = dst }
                }
            }
        }
        let getReg = try XCTUnwrap(getDst)
        let dupReg = try XCTUnwrap(dupDst)
        let getType: IRType = fn.locals[getReg].type
        XCTAssertEqual(getType, IRType.int64)
        let dupType: IRType = fn.locals[dupReg].type
        XCTAssertEqual(dupType, IRType.pointer(.local(isMutable: true), .buffer(.int64)))
    }

    // MARK: - 7. Reflect-array layout pre-registration ordering

    private func makeReflectArrayType(_ elem: LilaType) -> LilaType {
        .generic(name: LilaStdlibNames.array, args: [elem])
    }

    func testReflectArrayLayoutsPreRegisteredBeforeSkeletonPopulation() throws {
        let arrayType = makeReflectArrayType(.reflectDescriptor(.fieldInfo))
        let holder = LoweredStmt.structDecl(
            visibility: .private,
            isLocal: false,
            name: "Holder",
            fields: [LilaStructField(name: "fields", type: arrayType)],
            deinitBody: nil
        )
        let probe = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "probe",
            params: [LilaParam(name: "xs", type: arrayType)],
            returnType: arrayType,
            body: [.returnStmt(LoweredExpr(id: LoweredExprID(0), kind: .variable("xs")))]
        )
        let lowerer = LilaIRLowerer()
        try lowerer.registerComptimeEnvironment(
            declarations: [holder, probe],
            exprTypes: CheckedExprTypeTable()
        )
        let arrayName = LilaTypeChecker.mangleType(arrayType)
        let arrayID = try XCTUnwrap(lowerer.module.objectIDByName[arrayName])
        let holderID = try XCTUnwrap(lowerer.module.structIDByName["Holder"])
        XCTAssertEqual(lowerer.module.structs[holderID].fields.first?.irType, .objectType(arrayID))
        let foundProbe = lowerer.module.functions.first(where: { $0.name == "probe" })
        let probeFn = try XCTUnwrap(foundProbe)
        XCTAssertEqual(probeFn.params.first?.irType, .objectType(arrayID))
        XCTAssertEqual(probeFn.returnIRType, .objectType(arrayID))
    }

    func testReflectArrayPreRegistrationDoesNotShadowRealArrayDeclaration() throws {
        let arrayType = makeReflectArrayType(.reflectDescriptor(.fieldInfo))
        let arrayName = LilaTypeChecker.mangleType(arrayType)
        let realArray = LoweredStmt.objectDecl(
            visibility: .private,
            annotations: .empty,
            isSynchronized: false,
            isIsolated: false,
            isLocal: false,
            name: arrayName,
            fields: [
                LoweredObjectField(
                    visibility: .private,
                    isMutable: false,
                    name: "custom",
                    type: .int64,
                    defaultValue: nil
                ),
            ],
            initializer: nil,
            deinitDecl: nil,
            methods: [
                LoweredObjectMethod(
                    visibility: .private,
                    isMutating: false,
                    name: "ping",
                    params: [],
                    returnType: .int64,
                    body: [.returnStmt(LoweredExpr(id: LoweredExprID(0), kind: .int64(1)))]
                ),
            ]
        )
        let holder = LoweredStmt.structDecl(
            visibility: .private,
            isLocal: false,
            name: "Holder",
            fields: [LilaStructField(name: "fields", type: arrayType)],
            deinitBody: nil
        )
        let lowerer = LilaIRLowerer()
        try lowerer.registerComptimeEnvironment(
            declarations: [realArray, holder],
            exprTypes: CheckedExprTypeTable()
        )
        let matchingIDs = lowerer.module.objects.indices.filter { lowerer.module.objects[$0].name == arrayName }
        XCTAssertEqual(matchingIDs.count, 1, "synthetic layout must not duplicate the real declaration")
        let arrayID = try XCTUnwrap(lowerer.module.objectIDByName[arrayName])
        let layout = lowerer.module.objects[arrayID]
        XCTAssertEqual(layout.fields.map(\.name), ["custom"])
        XCTAssertNotNil(layout.methodEntry(named: "ping"))
        let holderID = try XCTUnwrap(lowerer.module.structIDByName["Holder"])
        XCTAssertEqual(lowerer.module.structs[holderID].fields.first?.irType, .objectType(arrayID))
    }

    // MARK: - 8. Terminated merge blocks and capture termination mirroring (#9)

    private func runSource(_ source: String) async throws -> String {
        try await LilaRunner.runAndCaptureOutput(source: source)
    }

    private func runSourceExpectingError(
        _ source: String,
        check: (Error) -> Void
    ) async -> String {
        let box = OutputBox()
        let interpreter = LilaRunner { text in box.append(text) }
        await assertThrowsAsync(try await interpreter.run(source: source)) { error in
            check(error)
        }
        return box.read()
    }

    func testAllTerminatingIfLeavesMergeUnreachableAndSkipsDeadStatements() async throws {
        let gen = ExprFactory()
        let cond = gen.expr(.boolean(true))
        let ifStmt = LoweredStmt.ifElse(
            cond: cond,
            thenBranch: [.returnStmt(gen.expr(.int64(1)))],
            elseBranch: [.returnStmt(gen.expr(.int64(2)))]
        )
        let deadReturn = LoweredStmt.returnStmt(gen.expr(.int64(3)))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [ifStmt, deadReturn]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (ir, mainID) = try lower(program)
        let fn = ir.functions[mainID]
        let merge = try XCTUnwrap(fn.blocks.first(where: { $0.label == "if_end" }))
        XCTAssertEqual(merge.terminator, .unreachable)
        XCTAssertTrue(merge.instructions.isEmpty, "dead statements must not be lowered into a terminated merge block")

        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(1))
    }

    func testAllTerminatingMatchLeavesMergeUnreachableAndSkipsDeadStatements() async throws {
        let gen = ExprFactory()
        let unionDecl = LoweredStmt.unionDecl(
            visibility: .private,
            annotations: .empty,
            name: "Choice",
            variants: [
                LilaUnionVariant(name: "A", fields: [LilaStructField(name: "x", type: .int64)]),
                LilaUnionVariant(name: "B", fields: []),
            ],
            methods: []
        )
        let subject = gen.expr(.constructUnion(
            typeName: "Choice",
            variant: "A",
            args: [LoweredCallArg(expr: gen.expr(.int64(7)))]
        ))
        let armA = LoweredMatchArm(
            pattern: .variant(typeName: "Choice", name: "A", subpatterns: [.binding("v")]),
            body: [.returnStmt(gen.expr(.variable("v")))]
        )
        let armB = LoweredMatchArm(
            pattern: .variant(typeName: "Choice", name: "B", subpatterns: []),
            body: [.returnStmt(gen.expr(.int64(0)))]
        )
        let matchStmt = LoweredStmt.matchStmt(subject: subject, arms: [armA, armB])
        let deadReturn = LoweredStmt.returnStmt(gen.expr(.int64(99)))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [matchStmt, deadReturn]
        )
        let program = LoweredProgram(
            statements: [unionDecl, main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (ir, mainID) = try lower(program)
        let fn = ir.functions[mainID]
        let merge = try XCTUnwrap(fn.blocks.first(where: { $0.label == "match_end" }))
        XCTAssertEqual(merge.terminator, .unreachable)
        XCTAssertTrue(merge.instructions.isEmpty, "dead statements must not be lowered into a terminated match merge block")

        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(7))
    }

    func testCaptureAnalysisMirrorsTerminationInsideLoopBody() async throws {
        let gen = ExprFactory()
        let xDecl = LoweredStmt.letDecl(visibility: .private, name: "x", type: .int64, value: gen.expr(.int64(5)))
        let yDecl = LoweredStmt.letDecl(visibility: .private, name: "y", type: .int64, value: gen.expr(.int64(42)))
        let keepDecl = LoweredStmt.varDecl(name: "keepGoing", type: .bool, value: gen.expr(.boolean(false)))
        let deadNested = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "deadInsideLoop",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.variable("x")))]
        )
        let terminatingIf = LoweredStmt.ifElse(
            cond: gen.expr(.boolean(true)),
            thenBranch: [.returnStmt(gen.expr(.variable("x")))],
            elseBranch: [.returnStmt(gen.expr(.int64(0)))]
        )
        let loop = LoweredStmt.whileLoop(
            cond: gen.expr(.variable("keepGoing")),
            body: [terminatingIf, deadNested]
        )
        let liveNested = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "liveAfterLoop",
            params: [],
            returnType: .int64,
            body: [.returnStmt(gen.expr(.variable("y")))]
        )
        let callLive = gen.expr(.call(name: "liveAfterLoop", args: []))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [xDecl, yDecl, keepDecl, loop, liveNested, .returnStmt(callLive)]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (ir, _) = try lower(program)
        XCTAssertFalse(
            ir.functions.contains(where: { $0.name.contains("deadInsideLoop") }),
            "dead nested function after terminating `if` must not be lowered"
        )
        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(42))
    }

    // MARK: - 9. Temp frames, partial-temp guards, and intrinsic result temps (#10)

    func testMemberAssignmentFlushesTargetTempsAfterStore() async throws {
        let source = """
        struct Data { v: Int }
        struct Res {
            id: Int
            deinit { println("arg") }
        }
        @lifetime(mut slot)
        fn select(slot: mut (single mut ptr Data), tag: Res) -> mut (single mut ptr Data) {
            return slot
        }
        fn main() {
            var p: single mut ptr Data := Data(v: 1)
            select(mut p, Res(id: 1)).v := 41
            println(p.v)
        }
        """
        try await assertEqualAsync(try await runSource(source), "arg\n41\n")
    }

    func testMemberAssignmentValueGuardedAcrossTargetTryUnwind() async throws {
        let source = """
        struct Res {
            id: Int
            deinit { println("val") }
        }
        struct Holder {
            r: Res
        }
        @lifetime(mut slot)
        fn select(slot: mut Holder, n: Int) -> mut Holder {
            return slot
        }
        fn makeRes(id: Int) -> Res = Res(id: id)
        fn makeInt(fail: Bool) -> Result<Int, String> {
            if fail { return Err("boom") }
            return Ok(1)
        }
        fn use(fail: Bool) -> Result<Int, String> {
            var h := Holder(r: makeRes(id: 1))
            select(mut h, try makeInt(fail: fail)).r := makeRes(id: 2)
            return Ok(h.r.id)
        }
        fn main() {
            let _ := use(fail: true)
            println("done")
        }
        """
        try await assertEqualAsync(try await runSource(source), "val\nval\ndone\n")
    }

    func testObjectInitDefaultFieldGuardsAcrossTryUnwindAndRuntimeErrors() async throws {
        let nonIsolatedTry = """
        struct Res {
            id: Int
            deinit { println("res") }
        }
        object Holder {
            let r: Res := Res(id: 1)
            let n: Int
            fn init(n: Int) { self.n := n }
            public fn get() -> Int = self.n
        }
        fn makeInt(fail: Bool) -> Result<Int, String> {
            if fail { return Err("boom") }
            return Ok(1)
        }
        fn use(fail: Bool) -> Result<Int, String> {
            let h := Holder(n: try makeInt(fail: fail))
            return Ok(h.get())
        }
        fn main() {
            let _ := use(fail: true)
            println("done")
        }
        """
        try await assertEqualAsync(try await runSource(nonIsolatedTry), "res\ndone\n")

        let isolatedTry = """
        struct Res {
            id: Int
            deinit { println("res") }
        }
        isolated object Holder {
            var r: Res := Res(id: 1)
            var n: Int
            fn init(n: Int) { self.n := n }
            public fn get() -> Int = self.n
        }
        fn makeInt(fail: Bool) -> Result<Int, String> {
            if fail { return Err("boom") }
            return Ok(1)
        }
        fn use(fail: Bool) -> Result<Int, String> {
            let h := Holder(n: try makeInt(fail: fail))
            return Ok(h.get())
        }
        fn main() {
            let _ := use(fail: true)
            println("done")
        }
        """
        try await assertEqualAsync(try await runSource(isolatedTry), "res\ndone\n")

        let runtimeError = """
        struct Res {
            id: Int
            deinit { println("res") }
        }
        object Holder {
            let r: Res := Res(id: 1)
            let n: Int
            fn init(n: Int) { self.n := n }
        }
        fn failNow() -> Int {
            panic("boom")
            return 0
        }
        fn main() {
            let _ := Holder(n: failNow())
        }
        """
        let output = await runSourceExpectingError(runtimeError) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .trap("boom"))
        }
        XCTAssertEqual(output, "res\n")

        let memberwiseDefaults = """
        struct Res {
            id: Int
            deinit { println("res") }
        }
        @sideEffects(Pure) fn makeRes() -> Res = Res(id: 1)
        @sideEffects(Pure) fn boom() -> Res {
            panic("boom")
            return Res(id: 2)
        }
        object Auto {
            let a: Res := makeRes()
            let b: Res := boom()
        }
        fn main() {
            let _ := Auto()
        }
        """
        let memberwiseOutput = await runSourceExpectingError(memberwiseDefaults) { error in
            XCTAssertEqual(error as? LilaRuntimeError, .trap("boom"))
        }
        XCTAssertEqual(memberwiseOutput, "res\n")
    }

    func testConstructObjectDirectPartialTempGuardsAcrossTryUnwind() async throws {
        let gen = ExprFactory()
        let resDecl = LoweredStmt.structDecl(
            visibility: .private,
            isLocal: false,
            name: "Res",
            fields: [LilaStructField(name: "id", type: .int64)],
            deinitBody: [
                .expr(gen.expr(.intrinsicCall(
                    name: "__ioWriteLine",
                    typeArgs: [],
                    args: [gen.expr(.string("res"))]
                ))),
            ]
        )
        let resultDecl = LoweredStmt.unionDecl(
            visibility: .private,
            annotations: .empty,
            name: "MyResult",
            variants: [
                LilaUnionVariant(name: "Ok", fields: [LilaStructField(name: "v", type: .int64)]),
                LilaUnionVariant(name: "Err", fields: [LilaStructField(name: "e", type: .string)]),
            ],
            methods: []
        )
        let boxDecl = LoweredStmt.objectDecl(
            visibility: .private,
            annotations: .empty,
            isSynchronized: false,
            isIsolated: false,
            isLocal: false,
            name: "Box",
            fields: [
                LoweredObjectField(isMutable: false, name: "a", type: .custom("Res")),
                LoweredObjectField(isMutable: false, name: "b", type: .int64),
            ],
            initializer: nil,
            deinitDecl: nil,
            methods: []
        )
        let errValue = gen.expr(.constructUnion(
            typeName: "MyResult",
            variant: "Err",
            args: [LoweredCallArg(expr: gen.expr(.string("boom")))]
        ))
        let makeRes = gen.expr(.call(
            name: "Res",
            args: [LoweredCallArg(label: "id", expr: gen.expr(.int64(1)))]
        ))
        let tryValue = gen.expr(.tryExpr(gen.expr(.variable("r")), targetResultType: "MyResult"))
        let constructBox = gen.expr(.constructObjectDirect(
            typeName: "Box",
            fields: [
                LoweredFieldInit(name: "a", expr: makeRes),
                LoweredFieldInit(name: "b", expr: tryValue),
            ]
        ))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .custom("MyResult"),
            body: [
                .letDecl(visibility: .private, name: "r", type: .custom("MyResult"), value: errValue),
                .letDecl(visibility: .private, name: "box", type: .custom("Box"), value: constructBox),
                .returnStmt(gen.expr(.variable("r"))),
            ]
        )
        let program = LoweredProgram(
            statements: [resDecl, resultDecl, boxDecl, main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .custom("MyResult")
        )
        let (output, value) = try await runLoweredCapture(program)
        XCTAssertEqual(output, "res\n")
        guard case .unionVal(_, let variantIndex, _) = value else {
            return XCTFail("expected Err union value, got \(value)")
        }
        XCTAssertEqual(variantIndex, 1)
    }

    func testExecuteAndJoinIntrinsicResultTempsAreDropped() async throws {
        let executeSource = """
        struct Res {
            id: Int
            deinit { println("done") }
        }
        @sideEffects(IO.Console, Blocking)
        fn makeRes() -> Res {
            println("make")
            return Res(id: 1)
        }
        fn main() {
            execute(invocation makeRes())
            println("after")
        }
        """
        try await assertEqualAsync(try await runSource(executeSource), "make\ndone\nafter\n")

        let joinSource = """
        struct Res {
            id: Int
            deinit { println("joined") }
        }
        @sideEffects(IO.Console, Blocking)
        fn work() -> Res {
            println("work")
            return Res(id: 1)
        }
        fn main() {
            let h := std.threads.launch(invocation work())
            std.threads.join(take h)
            println("after")
        }
        """
        try await assertEqualAsync(try await runSource(joinSource), "work\njoined\nafter\n")
    }

    // MARK: - 10. Nested invocation captures and exact capture lookup (#11)

    func testCreateInvocationNestedFunctionThreadsCaptures() async throws {
        let gen = ExprFactory()
        let xDecl = LoweredStmt.letDecl(visibility: .private, name: "x", type: .int64, value: gen.expr(.int64(5)))
        let addBody = gen.expr(.binary(
            op: .add,
            lhs: gen.expr(.variable("x")),
            rhs: gen.expr(.variable("y"))
        ))
        let addDecl = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "addX",
            params: [LilaParam(name: "y", type: .int64)],
            returnType: .int64,
            body: [.returnStmt(addBody)]
        )
        let invType = LilaType.pointer(.single(isMutable: false), .invocation(returnType: .int64))
        let invExpr = gen.expr(.createInvocation(
            functionName: "addX",
            args: [gen.expr(.int64(37))],
            movedVars: [],
            defaultArgIndices: []
        ))
        let invokeExpr = gen.expr(.intrinsicCall(
            name: "__executeInvocation",
            typeArgs: [.int64],
            args: [gen.expr(.variable("inv"))]
        ))
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [
                xDecl,
                addDecl,
                .letDecl(visibility: .private, name: "inv", type: invType, value: invExpr),
                .returnStmt(invokeExpr),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(42))
    }

    func testNestedCaptureLookupDistinguishesIncomingAndLocalSameNameCells() async throws {
        let gen = ExprFactory()
        let xDecl = LoweredStmt.letDecl(visibility: .private, name: "x", type: .int64, value: gen.expr(.int64(10)))
        let getLocalBody = gen.expr(.variable("x"))
        let getLocalDecl = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "getLocal",
            params: [],
            returnType: .int64,
            body: [.returnStmt(getLocalBody)]
        )
        let callGetLocal = gen.expr(.call(name: "getLocal", args: []))
        let sum = gen.expr(.binary(
            op: .add,
            lhs: gen.expr(.variable("a")),
            rhs: callGetLocal
        ))
        let outer = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "outer",
            params: [],
            returnType: .int64,
            body: [
                .letDecl(visibility: .private, name: "a", type: .int64, value: gen.expr(.variable("x"))),
                .letDecl(visibility: .private, name: "x", type: .int64, value: gen.expr(.int64(20))),
                getLocalDecl,
                .returnStmt(sum),
            ]
        )
        let main = LoweredStmt.funcDecl(
            visibility: .private,
            annotations: .empty,
            isComptime: false,
            name: "main",
            params: [],
            returnType: .int64,
            body: [
                xDecl,
                outer,
                .returnStmt(gen.expr(.call(name: "outer", args: []))),
            ]
        )
        let program = LoweredProgram(
            statements: [main],
            exprTypes: CheckedExprTypeTable(),
            mainName: "main",
            mainReturnType: .int64
        )
        let (_, value) = try await runLoweredCapture(program)
        XCTAssertEqual(value, .int64(30))
    }

    // MARK: - 11. Match rvalue subject drops and multi-layer pointer deref (#12)

    func testMatchRvalueSubjectDropsUnboundVariantFieldsPerArm() async throws {
        let source = """
        struct Res {
            id: Int
            deinit { println("d") }
        }
        union PairBox = Two(a: Res, b: Res) | Empty
        fn mkPair() -> PairBox = Two(Res(id: 1), Res(id: 2))
        fn main() {
            match mkPair() {
                Two(a, _) => { println("body") }
                Empty => {}
            }
        }
        """
        try await assertEqualAsync(try await runSource(source), "d\nbody\nd\n")
    }

    func testMatchRvaluePointerSubjectDropsOwnedPointerAfterArm() async throws {
        let source = """
        struct Res {
            id: Int
            deinit { println("free") }
        }
        fn makeOpt() -> single mut ptr Optional<single const ptr Res> = Optional.Some(Res(id: 7))
        fn main() {
            match makeOpt() {
                Some(p) => { println(p.id) }
                None => {}
            }
        }
        """
        try await assertEqualAsync(try await runSource(source), "7\nfree\n")
    }

    func testMultiLayerPointerMutableRefUnwrapsAllLayers() async throws {
        let source = """
        struct Data { v: Int }
        @lifetime(mut slot)
        fn slotMut(slot: mut (single mut ptr Data)) -> mut (single mut ptr Data) {
            return slot
        }
        fn main() {
            var p: single mut ptr Data := Data(v: 1)
            {
                let m := slotMut(mut p)
                m.v := 40
            }
            slotMut(mut p).v := 42
            println(p.v)
        }
        """
        try await assertEqualAsync(try await runSource(source), "42\n")
    }

    func testMultiLayerGlobalPointerMutableRefUnwrapsAllLayers() throws {
        var module = IRModule()
        module.structs.append(IRStructLayout(
            id: 0,
            name: "Data",
            fields: [IRStructFieldLayout(name: "v", type: .int64, irType: .int64)]
        ))
        module.structIDByName["Data"] = 0
        let ptrPtrLilaType: LilaType = .pointer(
            .single(isMutable: true),
            .pointer(.single(isMutable: true), .custom("Data"))
        )
        let ptrPtrIRType: IRType = .pointer(
            .single(isMutable: true),
            .pointer(.single(isMutable: true), .structType(0))
        )
        module.globals.append(IRGlobal(
            id: 0,
            name: "g",
            type: IRTypeDescriptor(ptrPtrLilaType),
            irType: ptrPtrIRType,
            isMutable: true
        ))
        module.globalIDByName["g"] = 0

        let gen = ExprFactory()
        let assignment = LoweredStmt.memberAssignment(
            target: gen.expr(.variable("g")),
            member: "v",
            value: gen.expr(.int64(41))
        )
        let lowerer = LilaIRLowerer(existingModule: module)
        let turn = try lowerer.lowerInteractiveTurn(
            statements: [assignment],
            exprTypes: CheckedExprTypeTable()
        )
        let entryID = try XCTUnwrap(turn.entryFuncID)
        let fn = lowerer.module.functions[entryID]
        var derefCount = 0
        var refPointerCount = 0
        for block in fn.blocks {
            for inst in block.instructions {
                switch inst {
                case .derefPointer:
                    derefCount += 1
                case .refPointer:
                    refPointerCount += 1
                default:
                    break
                }
            }
        }
        XCTAssertEqual(derefCount, 1, "two-layer global pointer must deref one layer before refPointer")
        XCTAssertEqual(refPointerCount, 1)
        try IRVerifier.verify(lowerer.module)
    }
}
