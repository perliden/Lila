import XCTest
@testable import LilaCompiler

final class LilaPhase4ArchitectureTests: LilaTestCase {

    // MARK: - TypeLookupProvider (CommittedScopeLookup & RawDeclLookup)

    func testCommittedScopeAndRawDeclLookupUnifiedResolution() throws {
        // CommittedScopeLookup via LilaTypeEnv
        var env = LilaTypeEnv()
        env.scopes[0].typeAliases["MyInt"] = .int32
        env.scopes[0].genericAliases["Box"] = CheckedGenericAlias(
            name: "Box",
            typeParams: [LilaTypeParam(name: "T")],
            target: .pointer(.single(isMutable: false), .custom("T"))
        )
        env.scopes[0].structs["LocalBuf"] = CheckedStructDef(
            isLocal: true,
            name: "LocalBuf",
            typeParams: [],
            conformances: [],
            fields: [LilaStructField(name: "len", type: .int64)],
            deinitBody: nil
        )
        env.scopes[0].structs["PlainStruct"] = CheckedStructDef(
            isLocal: false,
            name: "PlainStruct",
            typeParams: [],
            conformances: [],
            fields: [LilaStructField(name: "x", type: .int64)],
            deinitBody: nil
        )
        env.scopes[0].functions["cmpFn"] = CheckedFunctionSig(
            annotations: .empty,
            isComptime: false,
            canonicalName: "cmpFn",
            callGraphID: "cmpFn",
            typeParams: [],
            params: [LilaParam(name: "a", type: .int64), LilaParam(name: "b", type: .int64)],
            returnType: .bool
        )

        var committed = CommittedScopeLookup(env: env)
        let resolvedAlias = try LilaTypeResolver.resolve(
            .custom("MyInt"),
            options: TypeResolutionOptions(),
            lookup: &committed
        )
        XCTAssertEqual(resolvedAlias, .int32)

        let resolvedGenericAlias = try LilaTypeResolver.resolve(
            .generic(name: "Box", args: [.custom("MyInt")]),
            options: TypeResolutionOptions(),
            lookup: &committed
        )
        XCTAssertEqual(resolvedGenericAlias, .pointer(.single(isMutable: false), .int32))

        let resolvedLocal = try LilaTypeResolver.resolve(
            .localComposite(.custom("LocalBuf")),
            options: TypeResolutionOptions(),
            lookup: &committed
        )
        XCTAssertEqual(resolvedLocal, .custom("LocalBuf"))

        XCTAssertThrowsError(
            try LilaTypeResolver.resolve(
                .localComposite(.custom("PlainStruct")),
                options: TypeResolutionOptions(),
                lookup: &committed
            )
        ) { err in
            XCTAssertEqual(err as? LilaCompileError, DiagnosticBuilder.localModifierRequiresLocalType(found: .custom("PlainStruct")))
        }

        XCTAssertThrowsError(
            try LilaTypeResolver.resolve(
                .generic(name: "__Buffer", args: [.int64]),
                options: TypeResolutionOptions(allowInternalBuffer: false),
                lookup: &committed
            )
        ) { err in
            XCTAssertEqual(err as? LilaCompileError, .intrinsicRestrictedToStdlib("__Buffer"))
        }

        let allowedBuffer = try LilaTypeResolver.resolve(
            .generic(name: "__Buffer", args: [.int64]),
            options: TypeResolutionOptions(allowInternalBuffer: true),
            lookup: &committed
        )
        XCTAssertEqual(allowedBuffer, .buffer(.int64))

        let fnConst = try LilaTypeResolver.resolveGenericArg(
            .custom("cmpFn"),
            options: TypeResolutionOptions(),
            lookup: &committed
        )
        XCTAssertEqual(fnConst, .constant(.function("cmpFn")))

        // RawDeclLookup parity
        var raw = LilaTypeChecker.RawScopeDecls()
        raw.aliasTypes["RawInt"] = .int32
        raw.aliasTypeOrder = ["RawInt"]
        raw.genericAliases["RawBox"] = (typeParams: [LilaTypeParam(name: "T")], target: .pointer(.single(isMutable: false), .custom("T")))
        raw.genericAliasOrder = ["RawBox"]
        raw.structs["RawLocal"] = LilaTypeChecker.RawStructDecl(
            isLocal: true, typeParams: [], conformances: [], fields: [], deinitBody: nil
        )
        raw.structOrder = ["RawLocal"]
        raw.funcs["rawCmp"] = LilaTypeChecker.RawFuncDecl(
            annotations: .empty, isComptime: false, typeParams: [], params: [], returnType: .bool, isSingleExprBody: false, body: [], whereDecls: []
        )
        raw.funcOrder = ["rawCmp"]

        let rawLookup = LilaTypeChecker.RawDeclLookup(raw: raw)
        let ctx = LilaTypeChecker.CheckContext(env: env)
        XCTAssertEqual(try rawLookup.resolveType(.custom("RawInt"), ctx: ctx), .int32)
        XCTAssertEqual(
            try rawLookup.resolveType(.generic(name: "RawBox", args: [.custom("RawInt")]), ctx: ctx),
            .pointer(.single(isMutable: false), .int32)
        )
        XCTAssertEqual(try rawLookup.resolveType(.localComposite(.custom("RawLocal")), ctx: ctx), .custom("RawLocal"))
        XCTAssertEqual(
            try rawLookup.resolveGenericArg(.custom("rawCmp"), typeParamNames: [], assocNames: [], allowSelf: false, ctx: ctx),
            .constant(.function("rawCmp"))
        )
    }

    // MARK: - LoweredASTBuilder Surface Rejection & Comptime Gating

    func testLoweredASTBuilderRejectsAllSurfaceExpressionsAndStatements() throws {
        let surfaceExprs: [LilaExpr] = [
            .closureExpr(annotations: .empty, captures: [], params: [], returnType: .void, isSingleExprBody: false, body: []),
            .arrayLiteral([.int64(1)]),
            .unopenedArrayLiteral([.int64(1)]),
            .subscriptAccess(target: .variable("arr"), index: .int64(0)),
            .rangeExpr(start: .int64(0), end: .int64(5), isInclusive: false),
            .rangeSlice(target: .variable("arr"), start: .int64(0), end: .int64(2), isInclusive: false),
            .genericCall(name: "id", typeArgs: [.int64], args: []),
            .qualifiedVariant(typeName: "Optional", typeArgs: [.int64], variant: "None", args: nil),
            .variantCandidates(unionNames: ["Optional"], variant: "None", args: nil),
            .invocation(.call(name: "f", args: [])),
        ]

        for expr in surfaceExprs {
            XCTAssertThrowsError(try LoweredASTBuilder.lowerExpr(expr, allowComptimeNodes: false)) { err in
                guard case LilaIRLowererError.unsupportedConstruct = err else {
                    XCTFail("Expected unsupportedConstruct for \(expr), got \(err)")
                    return
                }
            }
        }

        let surfaceStmts: [LilaStmt] = [
            .forEachLoop(varName: "x", mode: .value, collection: .variable("arr"), body: []),
            .subscriptAssignment(target: .variable("arr"), index: .int64(0), value: .int64(1)),
            .documented(doc: "doc", stmt: .breakStmt),
            .moduleHeader(visibility: .public, path: ["Foo"]),
            .moduleDecl(visibility: .public, path: ["Foo"], body: []),
            .openDecl(isPublic: false, path: ["Foo"], kind: .all),
            .strictnessDirective(.laborious),
            .newtypeDecl(visibility: .private, name: "Meter", underlyingType: .int64, conformances: []),
            .aliasDecl(visibility: .private, name: "A", target: "Int"),
            .aliasTypeDecl(visibility: .private, name: "B", targetType: .int64),
            .genericAliasDecl(visibility: .private, name: "G", typeParams: [LilaTypeParam(name: "T")], targetType: .custom("T")),
            .typespecDecl(visibility: .private, name: "S", isSealed: false, typeParams: [], permittedTypes: nil, body: nil),
            .closureDecl(annotations: .empty, name: "c", captures: [], params: [], returnType: .void, isSingleExprBody: false, body: [], whereDecls: []),
            .stmtWithWhere(stmt: .breakStmt, whereDecls: []),
        ]

        for stmt in surfaceStmts {
            XCTAssertThrowsError(try LoweredASTBuilder.lowerStatements([stmt], allowComptimeNodes: false)) { err in
                guard case LilaIRLowererError.unsupportedConstruct = err else {
                    XCTFail("Expected unsupportedConstruct for \(stmt), got \(err)")
                    return
                }
            }
        }
    }

    func testLoweredASTBuilderComptimeGatingAndForLoopNormalization() throws {
        let ctBlock: LilaStmt = .comptimeBlock([.expr(.int64(42))])
        let ctExpr: LilaExpr = .comptimeExpr(.int64(42))

        XCTAssertThrowsError(try LoweredASTBuilder.lowerStatements([ctBlock], allowComptimeNodes: false)) { err in
            guard case LilaIRLowererError.unsupportedConstruct = err else {
                XCTFail("Expected unsupportedConstruct, got \(err)")
                return
            }
        }
        XCTAssertThrowsError(try LoweredASTBuilder.lowerExpr(ctExpr, allowComptimeNodes: false)) { err in
            guard case LilaIRLowererError.unsupportedConstruct = err else {
                XCTFail("Expected unsupportedConstruct, got \(err)")
                return
            }
        }

        let allowedBlock = try LoweredASTBuilder.lowerStatements([ctBlock], allowComptimeNodes: true)
        XCTAssertEqual(allowedBlock.statements.count, 1)
        guard case .comptimeBlock(let inner) = allowedBlock.statements[0], case .expr(let e) = inner[0] else {
            return XCTFail("Expected lowered comptimeBlock")
        }
        XCTAssertEqual(allowedBlock.exprTypes[e.id], .int64)

        let allowedExpr = try LoweredASTBuilder.lowerExpr(ctExpr, allowComptimeNodes: true)
        XCTAssertEqual(allowedExpr.exprTypes[allowedExpr.expr.id], .int64)

        let forLoop: LilaStmt = .forLoop(varName: "i", start: .int64(1), end: .int64(5), body: [.breakStmt])
        let norm = try LoweredASTBuilder.lowerStatements([forLoop], allowComptimeNodes: false)
        guard case .forRangeLoop(let v, _, _, let isInclusive, _) = norm.statements[0] else {
            return XCTFail("Expected .forLoop to normalize to .forRangeLoop")
        }
        XCTAssertEqual(v, "i")
        XCTAssertTrue(isInclusive)
    }

    // MARK: - CheckedExprTypeTable & Indirect Call Execution

    func testCheckedExprTypeTableCoversProgramAndSupportsIndirectCallValue() async throws {
        let source = """
        @sideEffects(Pure) fn add(a: Int, b: Int) -> Int {
            return a + b
        }

        @sideEffects(Pure) fn getOp() -> @sideEffects(Pure) (Int, Int) -> Int {
            return add
        }

        object Handler {
            public let callback: @sideEffects(Pure) (Int) -> Int
        }

        @sideEffects(Pure) fn inc(x: Int) -> Int {
            return x + 1
        }

        fn main() {
            let r1 := getOp()(10, 32)
            let h := Handler(callback: inc)
            let r2 := h.callback(41)
            println(r1)
            println(r2)
        }
        """

        let parsed = try parseLila(source: source)
        let checked = try LilaTypeChecker.checkAndLowerProgram(parsed)

        struct ExprIDVisitor: LoweredASTVisitor {
            let table: CheckedExprTypeTable
            var missingIDs: [LoweredExprID] = []
            var callValueCalleeTypes: [LilaType] = []

            mutating func visitExpr(_ expr: LoweredExpr) throws -> Bool {
                if let ty = table[expr.id] {
                    if case .callValue(let callee, _) = expr.kind, let calleeType = table[callee.id] {
                        callValueCalleeTypes.append(calleeType)
                    }
                    _ = ty
                } else {
                    missingIDs.append(expr.id)
                }
                return true
            }
        }

        var visitor = ExprIDVisitor(table: checked.lowered.exprTypes)
        try visitor.walk(checked.lowered.statements)
        XCTAssertTrue(visitor.missingIDs.isEmpty, "Missing exprTypes entries: \(visitor.missingIDs)")
        XCTAssertEqual(visitor.callValueCalleeTypes.count, 2)
        XCTAssertTrue(visitor.callValueCalleeTypes.contains(.function(paramTypes: [.int64, .int64], returnType: .int64, effects: .pure)))
        XCTAssertTrue(visitor.callValueCalleeTypes.contains(.function(paramTypes: [.int64], returnType: .int64, effects: .pure)))

        let ir = try LilaIRLowerer.lowerProgram(checked.lowered)
        XCTAssertNoThrow(try IRVerifier.verify(ir))
        let bc = LilaBytecodeCompiler.compile(ir)
        XCTAssertEqual(bc.layouts, ir.layouts)

        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "42\n42\n")
    }

    // MARK: - DiagnosticBuilder Exact Formatting

    func testDiagnosticBuilderExactStrings() {
        XCTAssertEqual(
            DiagnosticBuilder.localModifierRequiresLocalType(found: .int64).description,
            "compile error: 'local' modifier requires a 'local object' or 'local struct' type, found 'Int64'"
        )
        let origin = IsolationOrigin(objectName: "Box", fieldName: "val", pathDescription: "b.val")
        XCTAssertEqual(
            DiagnosticBuilder.isolatedEscape(origin: origin, action: "cannot be returned").description,
            "compile error: 'b.val' (from 'isolated' field 'val' of 'Box') cannot be returned"
        )
        XCTAssertEqual(
            DiagnosticBuilder.borrowLockConflict(pathRootName: "arr", ownerVarName: "v", isWrite: true, isExclusive: false).description,
            "compile error: cannot mutate 'arr' while read-only borrow 'v' is in scope"
        )
        XCTAssertEqual(
            DiagnosticBuilder.cannotStoreSyncPtr(kind: "struct", typeName: "S", memberKind: "field", memberName: "f", syncHit: "sync mut ptr Int64").description,
            "compile error: user-defined struct 'S' cannot store 'sync mut ptr Int64' in field 'f'"
        )
        XCTAssertEqual(
            DiagnosticBuilder.closureCaptureConflictsWithParam(name: "x", isAlias: true).description,
            "compile error: closure capture alias 'x' conflicts with parameter name 'x'"
        )
        XCTAssertEqual(
            DiagnosticBuilder.duplicateClosureCapture(name: "x", isAlias: false).description,
            "compile error: duplicate capture 'x' in closure capture list"
        )
    }

    // MARK: - Extracted Builders & Policy Validators End-to-End

    func testOperatorRewriterRangeLoopDesugarerClosureLifterAndPolicyValidators() async throws {
        let source = """
        object Vec2 {
            public let x: Int
            public let y: Int

            public operator -(a: Vec2) -> Vec2 {
                return Vec2(x: -a.x, y: -a.y)
            }

            public operator +(a: Vec2, b: Vec2) -> Vec2 {
                return Vec2(x: a.x + b.x, y: a.y + b.y)
            }
        }

        union Num =
            | Val(v: Int) {
            public operator -(a: Num) -> Num {
                match a {
                    Val(v) => { return Val(-v) }
                }
            }

            public operator +(a: Num, b: Num) -> Num {
                match a {
                    Val(x) => {
                        match b {
                            Val(y) => { return Val(x + y) }
                        }
                    }
                }
            }
        }

        object Elem {
            public var val: Int
        }

        fn main() {
            let v := -Vec2(x: 1, y: 2) + Vec2(x: 4, y: 6)
            println(v.x)
            println(v.y)

            let n := -Num.Val(3) + Num.Val(10)
            match n {
                Val(k) => { println(k) }
            }

            var arr := [Elem(val: 1), Elem(val: 2), Elem(val: 3)]
            for mut elem in arr {
                elem.val := elem.val * 2
            }
            let slice := arr[1..<3]
            var sum := 0
            for view item in slice {
                sum := sum + item.val
            }
            for i in 1..3 {
                sum := sum + i
            }
            let offset := 5
            let adder := @sideEffects(Pure) fn [offset] (x: Int) -> Int = x + offset
            println(adder(sum))
        }
        """

        let out = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(out, "3\n4\n7\n21\n")

        let conflictingBorrow = """
        fn main() {
            var arr := [1, 2]
            let v: view Array<Int> := arr
            arr := [3, 4]
            println(v.count())
        }
        """
        do {
            _ = try await LilaRunner.runAndCaptureOutput(source: conflictingBorrow)
            XCTFail("Expected borrow lock conflict")
        } catch let err as LilaCompileError {
            XCTAssertEqual(
                err,
                DiagnosticBuilder.borrowLockConflict(
                    pathRootName: "arr",
                    ownerVarName: "v",
                    isWrite: true,
                    isExclusive: false
                )
            )
        }
    }
}
