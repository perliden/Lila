import XCTest
@testable import LilaCompiler

final class LilaASTVisitorTests: XCTestCase {

    private struct VariableCollectorVisitor: LilaASTVisitor {
        var visitedVariables: [String] = []
        var skipBranches = false

        mutating func visitStmt(_ stmt: LilaStmt) throws -> Bool {
            if skipBranches, case .ifElse = stmt {
                return false
            }
            return true
        }

        mutating func visitExpr(_ expr: LilaExpr) throws -> Bool {
            if case .variable(let name) = expr {
                visitedVariables.append(name)
                return false
            }
            return true
        }
    }

    private struct TestRewriter: LilaASTRewriter {
        mutating func rewriteStmt(_ stmt: LilaStmt) throws -> LilaStmt? {
            if case .breakStmt = stmt {
                return nil
            }
            return try stmt.mapChildren(&self)
        }

        mutating func rewriteExpr(_ expr: LilaExpr) throws -> LilaExpr {
            if case .variable(let name) = expr {
                return .variable("renamed_\(name)")
            }
            return try expr.mapChildren(&self)
        }

        mutating func rewriteType(_ type: LilaType) throws -> LilaType {
            if case .custom("OldType") = type {
                return .custom("NewType")
            }
            return try type.mapChildren { try rewriteType($0) }
        }
    }

    func testVisitorWalksNestedStatementsAndRespectsSkip() throws {
        let stmts: [LilaStmt] = [
            .letDecl(name: "x", type: .int64, value: .variable("initVar")),
            .ifElse(
                cond: .variable("condVar"),
                thenBranch: [.expr(.rangeSlice(target: .variable("arrVar"), start: .variable("startVar"), end: .variable("endVar"), isInclusive: false))],
                elseBranch: [.expr(.optionalTake(target: .variable("optVar"), unionType: .generic(name: "Optional", args: [.int64])))]
            ),
            .matchStmt(
                subject: .variable("matchSubj"),
                arms: [
                    LilaMatchArm(
                        pattern: .binding("b"),
                        guardExpr: .variable("guardVar"),
                        body: [.returnStmt(.matchExpr(
                            subject: .variable("innerSubj"),
                            arms: [LilaMatchExprArm(pattern: .wildcard, statements: [], valueExpr: .variable("armVal"))]
                        ))]
                    ),
                ]
            ),
        ]

        var fullVisitor = VariableCollectorVisitor()
        try fullVisitor.walk(stmts)
        XCTAssertEqual(fullVisitor.visitedVariables, [
            "initVar", "condVar", "arrVar", "startVar", "endVar", "optVar", "matchSubj", "guardVar", "innerSubj", "armVal",
        ])

        var skippingVisitor = VariableCollectorVisitor(skipBranches: true)
        try skippingVisitor.walk(stmts)
        XCTAssertEqual(skippingVisitor.visitedVariables, [
            "initVar", "matchSubj", "guardVar", "innerSubj", "armVal",
        ])
    }

    func testRewriterTransformsExpressionsTypesDropsStatementsAndPreservesMetadata() throws {
        let input: [LilaStmt] = [
            .letDecl(name: "x", type: .pointer(.single(isMutable: false), .custom("OldType")), value: .variable("a")),
            .breakStmt,
            .expr(.numericConvert(target: .custom("OldType"), expr: .variable("b"))),
            .objectDecl(
                visibility: .public,
                annotations: .empty,
                isSynchronized: false,
                isIsolated: false,
                isLocal: false,
                name: "Box",
                typeParams: [],
                conformances: [LilaTypespecRef(name: "Show", typeArgs: [.custom("OldType")])],
                associatedTypes: [],
                fields: [
                    LilaObjectField(visibility: .public, isMutable: false, name: "value", type: .custom("OldType"), defaultValue: .variable("def"), docComment: "field doc"),
                ],
                initializer: nil,
                deinitDecl: nil,
                methods: [
                    LilaObjectMethod(
                        name: "get",
                        params: [LilaParam(name: "p", type: .custom("OldType"))],
                        returnType: .custom("OldType"),
                        body: [.returnStmt(.variable("res"))],
                        whereDecls: [.letDecl(name: "w", type: .custom("OldType"), value: .variable("wv"))],
                        docComment: "method doc"
                    ),
                ],
                operators: [],
                whereDecls: []
            ),
            .matchStmt(
                subject: .variable("s"),
                arms: [
                    LilaMatchArm(
                        pattern: .wildcard,
                        body: [.expr(.variable("m"))],
                        visibleModuleNames: ["modA"],
                        borrowedBindings: ["k": .int64]
                    ),
                ]
            ),
        ]

        var rewriter = TestRewriter()
        let output = try rewriter.rewriteStmts(input)

        XCTAssertEqual(output.count, 4)
        XCTAssertEqual(output[0], .letDecl(name: "x", type: .pointer(.single(isMutable: false), .custom("NewType")), value: .variable("renamed_a")))
        XCTAssertEqual(output[1], .expr(.numericConvert(target: .custom("NewType"), expr: .variable("renamed_b"))))

        guard case .objectDecl(_, _, _, _, _, _, _, let conf, _, let fields, _, _, let methods, _, _) = output[2] else {
            return XCTFail("Expected objectDecl")
        }
        XCTAssertEqual(conf, [LilaTypespecRef(name: "Show", typeArgs: [.custom("NewType")])])
        XCTAssertEqual(fields.first?.type, .custom("NewType"))
        XCTAssertEqual(fields.first?.defaultValue, .variable("renamed_def"))
        XCTAssertEqual(fields.first?.docComment, "field doc")
        XCTAssertEqual(methods.first?.params.first?.type, .custom("NewType"))
        XCTAssertEqual(methods.first?.returnType, .custom("NewType"))
        XCTAssertEqual(methods.first?.body, [.returnStmt(.variable("renamed_res"))])
        XCTAssertEqual(methods.first?.whereDecls, [.letDecl(name: "w", type: .custom("NewType"), value: .variable("renamed_wv"))])
        XCTAssertEqual(methods.first?.docComment, "method doc")

        guard case .matchStmt(let subject, let arms) = output[3] else {
            return XCTFail("Expected matchStmt")
        }
        XCTAssertEqual(subject, .variable("renamed_s"))
        XCTAssertEqual(arms.first?.body, [.expr(.variable("renamed_m"))])
        XCTAssertEqual(arms.first?.visibleModuleNames, ["modA"])
        XCTAssertEqual(arms.first?.borrowedBindings, ["k": .int64])
    }

    func testLilaTypeChildHelpers() {
        let fnType = LilaType.function(
            params: [.int64, .generic(name: "Box", args: [.custom("T")])],
            returnType: .pointer(.local(isMutable: false), .custom("U")),
            effects: .none,
            isPure: true
        )

        var directChildren: [LilaType] = []
        fnType.forEachChild { directChildren.append($0) }
        XCTAssertEqual(directChildren, [
            .int64,
            .generic(name: "Box", args: [.custom("T")]),
            .pointer(.local(isMutable: false), .custom("U")),
        ])

        XCTAssertTrue(fnType.anyChild { $0 == .int64 })
        XCTAssertFalse(fnType.anyChild { $0 == .string })

        let mapped = fnType.mapChildren { child in
            if case .int64 = child { return .bool }
            return child
        }
        XCTAssertEqual(
            mapped,
            .function(
                params: [.bool, .generic(name: "Box", args: [.custom("T")])],
                returnType: .pointer(.local(isMutable: false), .custom("U")),
                effects: .none,
                isPure: true
            )
        )
    }
}
