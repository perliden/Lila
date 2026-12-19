import XCTest
@testable import LilaCompiler

final class LilaIRLoweringRegressionTests: XCTestCase {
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
        let fnType = LilaType.function(params: [], returnType: .int64, effects: .none, isPure: true)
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
        let fnType = LilaType.function(params: [], returnType: .int64, effects: .none, isPure: true)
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
            let leakedStruct := Hidden(v: 1)
            let leakedShadowField := Shadow(b: true).b
            let leakedFn := hiddenFn()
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
        XCTAssertEqual(types["leakedStruct"], .void)
        XCTAssertEqual(types["leakedShadowField"], .void)
        XCTAssertEqual(types["leakedFn"], .void)
        XCTAssertEqual(types["visibleTop"], .custom("Top"))
        XCTAssertEqual(types["visibleTopFn"], .int64)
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
            args: [.variable("b"), .int64(0)]
        )
        let loweredGet = try LoweredASTBuilder.lowerExpr(getExpr)
        XCTAssertEqual(loweredGet.exprTypes[loweredGet.expr.id], .int64)

        let dupExpr = LilaExpr.intrinsicCall(
            name: "__bufMutDup",
            typeArgs: [.int64],
            args: [.variable("b")]
        )
        let loweredDup = try LoweredASTBuilder.lowerExpr(dupExpr)
        XCTAssertEqual(
            loweredDup.exprTypes[loweredDup.expr.id],
            .pointer(.local(isMutable: true), .buffer(.int64))
        )

        let setValueExpr = LilaExpr.intrinsicCall(
            name: "__bufSet",
            typeArgs: [.int64],
            args: [.variable("b"), .int64(0), .int64(1)]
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
                if case .intrinsic(let dst, let op, _) = inst {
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
        XCTAssertNotNil(layout.methods["ping"])
        let holderID = try XCTUnwrap(lowerer.module.structIDByName["Holder"])
        XCTAssertEqual(lowerer.module.structs[holderID].fields.first?.irType, .objectType(arrayID))
    }
}
