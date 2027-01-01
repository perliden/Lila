import XCTest
import Foundation
@testable import LilaCompiler

final class LilaCacheDTOTests: LilaTestCase {
    private func roundTrip<DTO: Codable & Equatable>(_ dto: DTO) throws -> DTO {
        let data = try PropertyListEncoder().encode(dto)
        return try PropertyListDecoder().decode(DTO.self, from: data)
    }

    private func sampleSpan() -> SourceSpan {
        SourceSpan(
            file: "main.lila",
            line: 2,
            column: 3,
            length: 5,
            endLine: 2,
            endColumn: 8,
            utf8Offset: 10
        )
    }

    private func sampleModuleTree(span: SourceSpan, stmt: LilaStmt) -> LilaModuleTree {
        var tree = LilaModuleTree()
        let decl = ModuleDeclEntry(
            name: "value",
            canonicalName: "std.value",
            kind: .letDecl,
            visibility: .public,
            ownerModule: 0,
            fileID: 1,
            unionVariantNames: ["Ok", "Err"],
            hasDocComment: true
        )
        tree.nodes[0].isStdlib = true
        tree.nodes[0].hasInlineDeclaration = true
        tree.nodes[0].hasFileLevelContribution = true
        tree.nodes[0].hasDocComment = true
        tree.nodes[0].strictness = .moderate
        tree.nodes[0].childModules["child"] = 0
        tree.nodes[0].fileprivateChildModules[1] = ["privateChild": 0]
        tree.nodes[0].declarations["value"] = decl
        tree.nodes[0].fileprivateDeclarations[1] = ["secret": decl]
        tree.nodes[0].reexportedDecls["reexported"] = decl
        tree.nodes[0].reexportedModules["alias"] = 0
        tree.nodes[0].childDeclOrder = [
            .statement(stmt, openScopeID: 0),
            .submodule(0),
        ]
        tree.entryModuleID = 0
        tree.preludeModuleID = 0
        tree.nextFileID = 2
        let scopeID = tree.createOpenScope(moduleID: 0, parent: nil, fileID: 1, strictness: .moderate)
        tree.entryOpenScopeID = scopeID
        var scope = tree.openScopes[scopeID]
        let tag = OpenOriginTag(scopeID: scopeID, directiveIndex: 0, itemIndex: 1)
        scope.strictness = .laborious
        scope.rawOpens = [
            RawOpenDirective(
                isPublic: true,
                path: ["std", "collections"],
                kind: .selective([LilaOpenItem(name: "sort", alias: "sorted")])
            )
        ]
        scope.bindings.openedAll = [0]
        scope.bindings.openedItems["value"] = [.declaration(decl), .module(0)]
        scope.bindings.openedUnionVariants["Result"] = ["Ok", "Err"]
        scope.bindings.moduleAliases["std"] = [0]
        scope.bindings.openedAllTags[0] = [tag]
        scope.bindings.openedItemTags["value"] = [tag]
        scope.bindings.openedUnionVariantTags["Result"] = [tag]
        scope.bindings.moduleAliasTags["std"] = [tag]
        scope.declaredNames = ["value", "sort"]
        scope.inlineChildModules["child"] = 0
        tree.openScopes[scopeID] = scope
        tree.declVisibilityMap["std.value"] = DeclVisibilityInfo(
            ownerModule: 0,
            visibility: .public,
            sourceName: "value",
            fileID: 1
        )
        tree.declSpans["std.value"] = span
        tree.fileSources["main.lila"] = "public let value := 1"
        tree.fileTokens["main.lila"] = [
            LilaToken(kind: .keyword("public"), lexeme: "public", span: span, hadLeadingSpace: true),
            LilaToken(kind: .identifier("value"), lexeme: "value", span: span),
        ]
        tree.syntaxNodesByStatementSpan[span] = [
            SyntaxSpanNode(
                span: span,
                signature: "value",
                isStatement: true,
                kind: .declarationHeader,
                children: [
                    SyntaxSpanNode(span: span, signature: "value", isStatement: false, kind: .declarationName)
                ]
            )
        ]
        tree.buildWarnings = [LilaCompileWarning(message: "tree warning", span: span)]
        return tree
    }

    private func sampleResolutionSnapshot() -> LilaStdlibResolutionSnapshot {
        let span = sampleSpan()
        let constStmt = LilaStmt.letDecl(visibility: .public, name: "value", type: .int64, value: .intLiteral("1"))
        let otherStmt = LilaStmt.funcDecl(
            visibility: .public,
            annotations: LilaAnnotations(sideEffects: .pure, rawNames: ["pure"]),
            isComptime: false,
            name: "identity",
            typeParams: [LilaTypeParam(name: "T", constraint: .named(name: "Equatable", typeArgs: []))],
            params: [LilaParam(name: "x", type: .custom("T"))],
            returnType: .custom("T"),
            isSingleExprBody: true,
            body: [.expr(.variable("x"))],
            whereDecls: []
        )
        let tree = sampleModuleTree(span: span, stmt: constStmt)
        var localBindings = OpenBindings<Int>()
        localBindings.openedAll = [0]
        localBindings.openedItems["value"] = [.module(0)]
        localBindings.openedUnionVariants["Result"] = ["Ok"]
        localBindings.moduleAliases["std"] = [0]
        localBindings.openedAllTags[0] = [1]
        localBindings.openedItemTags["value"] = [1]
        localBindings.openedUnionVariantTags["Result"] = [1]
        localBindings.moduleAliasTags["std"] = [1]
        let localScope = LilaModuleSystem.LocalScope(
            valueLocals: ["x"],
            typeLocals: ["T"],
            bindings: localBindings,
            whereDecls: ["value": tree.nodes[0].declarations["value"]!],
            patternCandidateLocals: ["Ok": ["std.Result"]]
        )
        let deferred = DeferredResolutionContext(
            moduleID: 0,
            openScopeID: 0,
            activeTypeParams: ["T"],
            activeAssocNames: ["Item"],
            strictness: .moderate,
            allowedWarnings: .empty,
            lookupScopes: [localScope],
            inTopLevelComptimeBlock: true
        )
        return LilaStdlibResolutionSnapshot(
            stdlibTree: tree,
            stdlibNodePrefixes: [0: "std"],
            stdlibTopModuleIDs: [0],
            moduleConstStmts: [
                LilaStdlibResolvedConstEntry(canonicalName: "std.value", stmt: constStmt)
            ],
            otherDeclStmts: [
                LilaStdlibResolvedOtherEntry(
                    canonicalName: "std.identity",
                    moduleID: 0,
                    strictness: .moderate,
                    stmt: otherStmt
                )
            ],
            canonicalAliasTargets: ["Alias": "std.Int"],
            stdlibCanonicalNames: ["std.value", "std.identity"],
            funcReferencesByCanonical: [
                "std.identity": LilaCachedReferenceSets(vars: ["value"], calls: ["identity"])
            ],
            nominalReferencesByCanonical: [
                "std.Result": LilaCachedReferenceSets(vars: ["Ok"], calls: [])
            ],
            resolutionWarnings: [LilaCompileWarning(message: "resolution warning", span: span)],
            usedWherePrefixes: ["std."],
            declStrictness: ["std.identity": .laborious],
            declAllowedWarnings: ["std.identity": LilaAllowedWarnings([.trappingNumericConversion])],
            deferredResolutionContexts: [0: deferred],
            nextDeferredContextID: 4,
            deferredComptimeModules: [0]
        )
    }

    private func sampleDelta() -> LilaCachedCheckDelta {
        let span = sampleSpan()
        var rootScope = LilaTypeScope()
        rootScope.variables["x"] = CheckedVarBinding(
            type: .pointer(.local(isMutable: true), .int64),
            isMutable: true,
            localOrigin: LilaTypeChecker.AccessPath(rootScopeDepth: 0, rootName: "x", fields: ["field"]),
            localProvenance: LilaTypeChecker.TwoComponentProvenance(
                inherited: [
                    LilaTypeChecker.ProvenanceRoot(
                        path: LilaTypeChecker.AccessPath(rootScopeDepth: 0, rootName: "x"),
                        mode: .exclusive,
                        originatesFromOwnedOrDirectSource: true
                    )
                ],
                cursorLocks: []
            ),
            isolationOrigin: IsolationOrigin(objectName: "Obj", fieldName: "f", pathDescription: "Obj.f"),
            invocationOrigin: .unique(
                InvocationDescriptor(
                    targetCanonicalName: "std.f",
                    targetDisplayName: "f",
                    args: [
                        InvocationArgDescriptor(
                            name: "value",
                            type: .pointer(.local(isMutable: false), .int64),
                            access: "read",
                            isMutable: false,
                            isTransferred: false
                        )
                    ],
                    returnType: .int64,
                    annotations: LilaAnnotations(sideEffects: [.ioConsole], rawNames: ["IO.Console"]),
                    effectiveEffects: [.ioConsole],
                    containsLocalAccess: true
                )
            ),
            containsLocalAccess: true,
            derivedThroughLink: true,
            isAbstractComptimeInvocation: true,
            isTakeParam: true,
            isWhereComptimeConst: true,
            comptimeMatchConstExpr: .intLiteral("3"),
            comptimeMatchReflectType: .reflectDescriptor(.typeInfo),
            comptimeMatchVMValueID: 12
        )
        rootScope.typeAliases["Alias"] = .pointer(.single(isMutable: false), .custom("T"))
        rootScope.typespecs["HasArea"] = CheckedTypespecDef(
            name: "HasArea",
            isBuiltIn: false,
            isSealed: true,
            typeParams: [LilaTypeParam(name: "T")],
            permittedTypes: ["Point"],
            body: .behavioral(members: [
                .field(isMutable: false, name: "x", type: .int64),
                .method(
                    annotations: .empty,
                    isMutating: false,
                    isConsuming: false,
                    name: "area",
                    params: [],
                    returnType: .int64,
                    defaultImpl: nil
                ),
            ])
        )
        rootScope.genericAliases["PairOf"] = CheckedGenericAlias(
            name: "PairOf",
            typeParams: [LilaTypeParam(name: "T")],
            target: .generic(name: "Pair", args: [.custom("T"), .custom("T")])
        )
        rootScope.structs["Point"] = CheckedStructDef(
            name: "Point",
            typeParams: [LilaTypeParam(name: "T")],
            conformances: [LilaTypespecRef(name: "Equatable")],
            fields: [LilaStructField(name: "x", type: .int64), LilaStructField(name: "y", type: .int64)],
            deinitBody: [.expr(.variable("x"))],
            deinitEffects: [.localMutation],
            definingScopeDepth: 2
        )
        rootScope.functions["std.identity"] = CheckedFunctionSig(
            annotations: LilaAnnotations(sideEffects: .pure),
            isComptime: true,
            canonicalName: "std.identity",
            typeParams: [LilaTypeParam(name: "T")],
            params: [LilaParam(name: "value", type: .custom("T"), isTake: true)],
            returnType: .custom("T"),
            isSingleExprBody: true,
            rawBody: [.expr(.variable("value"))],
            rawWhereDecls: [],
            comptimeBody: [.expr(.variable("value"))],
            definingScopeDepth: 1
        )

        var delta = LilaCachedCheckDelta(
            rootScopeChanges: rootScope,
            nextUniqueIDMinimum: 17,
            closureCounterMinimum: 5
        )
        delta.cachedMonoDeclsChanges["std.identity"] = .funcDecl(
            visibility: .public,
            annotations: .empty,
            isComptime: false,
            name: "identity",
            typeParams: [],
            params: [LilaParam(name: "x", type: .int64)],
            returnType: .int64,
            isSingleExprBody: true,
            body: [.expr(.variable("x"))],
            whereDecls: []
        )
        delta.specializedCallerEffectsChanges["std.identity"] = [.ioConsole, .syncRead]
        delta.comptimeInvocationLiteralsChanges["std.literal"] = InvocationDescriptor(
            targetCanonicalName: "std.f",
            targetDisplayName: "f",
            args: [],
            returnType: .string,
            annotations: .empty,
            effectiveEffects: .pure,
            containsLocalAccess: false
        )
        delta.cachedComptimeDeclsAppended = [
            .letDecl(visibility: .private, name: "folded", type: .string, value: .string("value"))
        ]
        delta.monomorphizedCallSpansChanges["std.identity"] = span
        delta.monomorphizedTypeSpansChanges["std.Pair"] = span
        delta.objectWhereScopesChanges["std.Obj"] = rootScope
        delta.capturedNestedFunctionCanonicalsAppended = ["std.outer.nested"]
        delta.unannotatedWhereHelperUsageChanges["std.helper"] = LilaTypeChecker.UnannotatedWhereHelperUsage(
            usedEffects: [.ioConsole],
            violatesPurity: true,
            invokedEffectAgnosticRequirement: true
        )
        delta.loweredFuncDeclsByCanonicalChanges["std.identity"] = .expr(.string("lowered"))
        delta.loweredTypeDeclsByCanonicalChanges["std.Point"] = .expr(.string("lowered type"))
        delta.topLevelLetComptimeInfoChanges["std.value"] = LilaTypeChecker.TopLevelLetComptimeInfo(
            isComptimeEvaluable: true,
            disallowedEffects: [.ioConsole],
            loweredDecl: .letDecl(visibility: .public, name: "value", type: .int64, value: .intLiteral("4"))
        )
        delta.whereLetComptimeDeclsChanges["std.where.value"] = .expr(.boolean(true))
        delta.templateStrictnessAggregatesChanges["std.identity"] = LilaCachedTemplateStrictnessDelta(
            displayName: "identity",
            annotations: LilaAnnotations(sideEffects: .pure),
            level: .laborious,
            isSingleExprBody: true,
            isExempt: false,
            paramNames: ["value"],
            isMutatingMethod: false,
            objectName: "Obj",
            requiresMutatingViaTypespec: true,
            specializationCountDelta: 2,
            readParamsAdded: ["value"],
            mutatedParamsAdded: ["other"],
            didMutateSelfAdded: true,
            usedEffectsAdded: [.ioConsole],
            violatesPurityAdded: true,
            invokedEffectAgnosticRequirementAdded: true,
            sawAdaptingOperationAdded: false
        )
        delta.templateStrictnessOrderAppended = ["std.identity"]
        delta.emittedMonoDeclsByDepthAppended[2] = [
            .expr(.arrayLiteral([.intLiteral("1"), .intLiteral("2")]))
        ]
        delta.requiredInstantiationNames = ["std.identity"]
        delta.warningsAppended = [LilaCompileWarning(message: "delta warning", span: span)]
        return delta
    }

    private func sampleIRModule() -> IRModule {
        let span = sampleSpan()
        var layouts = IRLayoutTable()
        let field = IRStructFieldLayout(
            name: "value",
            type: .int64,
            irType: .int64,
            offset: 0,
            size: 8,
            alignment: 8
        )
        layouts.structs = [
            IRStructLayout(
                id: 0,
                name: "Point",
                fields: [field],
                deinitFunc: nil,
                needsDrop: true,
                isTuple: false,
                size: 8,
                alignment: 8,
                representation: .value,
                destructor: IRDestructorRecord(abi: .valueRecord),
                specialKind: .range,
                fieldRoles: IRStructFieldRoles(start: 0, end: nil)
            )
        ]
        layouts.bufferLayouts = [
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
        layouts.globalInitOrder = [0]
        layouts.builtinLayouts = [
            IRBuiltinLayout(
                kind: .string,
                size: 8,
                alignment: 8,
                representation: .stringValue,
                needsDrop: true,
                destructorABI: .valueRecord
            )
        ]
        layouts.structIDByName["Point"] = 0
        var module = IRModule()
        module.layouts = layouts
        module.mainFuncID = 0
        module.funcIDByName["main"] = 0
        let function = IRFunction(
            id: 0,
            name: "main",
            displayName: "main",
            params: [
                IRParam(
                    name: "arg",
                    type: .pointer(IRPointerKind.single(isMutable: true), .int64),
                    irType: .pointer(IRPointerKind.single(isMutable: true), .int64),
                    isTake: true,
                    passMode: .ownedTransfer,
                    requiresReference: true
                )
            ],
            returnType: .int64,
            returnIRType: .int64,
            effects: .contained,
            annotations: IRAnnotations(
                sideEffects: .pure,
                duplicateTierTokens: ["Pure"],
                lifetime: [IRLifetimeSource(isMutable: true, paramName: "arg")],
                rawNames: ["pure"]
            ),
            captureCount: 1,
            captures: [IRCaptureSignature(index: 0, name: "captured", type: .int64, isOwnedMove: true)],
            paramRegs: [0],
            locals: [IRLocal(reg: 0, name: "x", type: .int64, needsDrop: true, isMoveFlag: true)],
            blocks: [
                IRBasicBlock(
                    id: 0,
                    label: "entry",
                    instructions: [
                        .loadConst(dst: 0, value: .int64(42)),
                        .loadConst(dst: 1, value: .float64(1.5)),
                        .loadConst(dst: 2, value: .invocationInfo(IRInvocationDescriptor(
                            targetCanonicalName: "std.f",
                            targetDisplayName: "f",
                            args: [
                                IRInvocationArgDescriptor(
                                    name: "x",
                                    type: .pointer(IRPointerKind.local(isMutable: false), .int64),
                                    access: "read",
                                    isMutable: false,
                                    isTransferred: false
                                )
                            ],
                            returnType: .int64,
                            annotations: IRAnnotations(sideEffects: .pure),
                            effectiveEffects: .pure,
                            containsLocalAccess: true
                        ))),
                        .binary(dst: 3, op: .add, lhs: 0, rhs: 0),
                        .constructStruct(dst: 4, typeID: 0, fields: [3]),
                        .intrinsic(dst: 5, op: .bufAlloc, typeArgs: [.int64], args: [3]),
                        .reflect(dst: 6, method: "field", targetType: .int64, args: [3]),
                        .reflectMethod(dst: 7, target: 3, method: "method", methodID: 0, args: []),
                    ],
                    terminator: .branch(cond: 0, thenBlock: 0, elseBlock: 0),
                    trapUnwindMonitors: [0]
                )
            ],
            monitorUnwind: IRMonitorUnwindContract(
                policy: .unlockActiveLIFO,
                sites: [IRMonitorUnwindSite(blockID: 0, instructionIndex: 0, monitors: [0])]
            )
        )
        module.functions = [function]
        module.functionSourceSpans[0] = IRFunctionSourceSpans(
            instructionSpans: [[span, nil], [span]],
            terminatorSpans: [span]
        )
        return module
    }

    func testDTOPayloadRoundTripsRepresentativeModels() throws {
        let snapshot = sampleResolutionSnapshot()
        let snapshotDTO = snapshot.toCacheDTO()
        let decodedSnapshotDTO = try roundTrip(snapshotDTO)
        XCTAssertEqual(decodedSnapshotDTO, snapshotDTO)
        let restoredSnapshot = decodedSnapshotDTO.toModel()
        XCTAssertEqual(restoredSnapshot.toCacheDTO(), snapshotDTO)
        XCTAssertEqual(restoredSnapshot.stdlibTree, snapshot.stdlibTree)
        XCTAssertEqual(restoredSnapshot.resolutionWarnings, snapshot.resolutionWarnings)

        let delta = sampleDelta()
        let deltaDTO = delta.toCacheDTO()
        let decodedDeltaDTO = try roundTrip(deltaDTO)
        XCTAssertEqual(decodedDeltaDTO, deltaDTO)
        let restoredDelta = decodedDeltaDTO.toModel()
        XCTAssertEqual(restoredDelta.toCacheDTO(), deltaDTO)
        XCTAssertTrue(restoredDelta.errorsAppended.isEmpty)
        XCTAssertEqual(restoredDelta.warningsAppended, delta.warningsAppended)
        XCTAssertEqual(restoredDelta.rootScopeChanges, delta.rootScopeChanges)
        XCTAssertEqual(restoredDelta.emittedMonoDeclsByDepthAppended, delta.emittedMonoDeclsByDepthAppended)
        XCTAssertNotNil(delta.makePersistableCacheDTO())

        let declEntry = LilaCachedDeclEntry(
            loweredStmt: .letDecl(visibility: .public, name: "value", type: .int64, value: .intLiteral("9")),
            delta: delta
        )
        let declDTO = declEntry.toCacheDTO()
        let decodedDeclDTO = try roundTrip(declDTO)
        XCTAssertEqual(decodedDeclDTO, declDTO)
        let restoredDecl = decodedDeclDTO.toModel()
        XCTAssertEqual(restoredDecl.loweredStmt, declEntry.loweredStmt)
        XCTAssertEqual(restoredDecl.toCacheDTO(), declDTO)
        XCTAssertNotNil(declEntry.makePersistableCacheDTO())

        var unpersistable = delta
        unpersistable.errorsAppended = [LilaCompileError(kind: .invalidControlFlow("bad"))]
        XCTAssertNil(unpersistable.makePersistableCacheDTO())
        let unpersistableDecl = LilaCachedDeclEntry(loweredStmt: nil, delta: unpersistable)
        XCTAssertNil(unpersistableDecl.makePersistableCacheDTO())

        let irModule = sampleIRModule()
        let irDTO = irModule.toCacheDTO()
        let decodedIRDTO = try roundTrip(irDTO)
        XCTAssertEqual(decodedIRDTO, irDTO)
        let restoredIR = decodedIRDTO.toModel()
        XCTAssertEqual(restoredIR, irModule)
        XCTAssertEqual(restoredIR.functionSourceSpans, irModule.functionSourceSpans)
        XCTAssertEqual(restoredIR.toCacheDTO(), irDTO)

        let artifactDTO = LilaCacheCArtifactDTO(source: "int main(void) { return 0; }\n")
        XCTAssertEqual(try roundTrip(artifactDTO), artifactDTO)
    }

    private static let diskHeaderFixedLength = 68
    private static let diskHeaderDiskFormatOffset = 8
    private static let diskHeaderSchemaOffset = 12
    private static let diskHeaderDTOOffset = 16
    private static let diskHeaderTierLengthOffset = 20
    private static let diskHeaderKeyLengthOffset = 24
    private static let diskHeaderPayloadLengthOffset = 28
    private static let diskHeaderChecksumOffset = 36
    private static let diskHeaderTierStart = 68

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<4 {
            value |= UInt32(data[data.startIndex + offset + i]) << UInt32(i * 8)
        }
        return value
    }

    private func writeUInt32LE(_ data: inout Data, at offset: Int, value: UInt32) {
        for i in 0..<4 {
            data[data.startIndex + offset + i] = UInt8((value >> UInt32(i * 8)) & 0xFF)
        }
    }

    private func writeUInt64LE(_ data: inout Data, at offset: Int, value: UInt64) {
        for i in 0..<8 {
            data[data.startIndex + offset + i] = UInt8((value >> UInt64(i * 8)) & 0xFF)
        }
    }

    private func overwriteHeaderUInt32(at url: URL, offset: Int, value: UInt32) throws {
        var data = try Data(contentsOf: url)
        writeUInt32LE(&data, at: offset, value: value)
        try data.write(to: url, options: .atomic)
    }

    private func replacePayload(at url: URL, with payload: Data) throws {
        let data = try Data(contentsOf: url)
        let tierLength = Int(readUInt32LE(data, at: Self.diskHeaderTierLengthOffset))
        let keyLength = Int(readUInt32LE(data, at: Self.diskHeaderKeyLengthOffset))
        let prefixEnd = Self.diskHeaderTierStart + tierLength + keyLength
        let checksum = LilaDiskCacheChecksum.compute(payload)
        var rewritten = Data()
        rewritten.append(data[0..<Self.diskHeaderPayloadLengthOffset])
        var lengthBytes = Data(repeating: 0, count: 8)
        writeUInt64LE(&lengthBytes, at: 0, value: UInt64(payload.count))
        rewritten.append(lengthBytes)
        rewritten.append(contentsOf: checksum)
        rewritten.append(data[Self.diskHeaderChecksumOffset + 32..<prefixEnd])
        rewritten.append(payload)
        try rewritten.write(to: url, options: .atomic)
    }

    private func onlyFile(in directory: URL) throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        return try XCTUnwrap(files.first)
    }

    func testDiskCacheRejectsWrongVersionsAndCorruptPayloads() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("lila-dto-disk-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let store = LilaDiskCacheStore(rootDirectory: root, maxEntries: 64, maxBytes: 1024 * 1024)
        let tierDir = root
            .appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)")
            .appendingPathComponent(LilaDiskCacheTier.cArtifact.rawValue)
        let artifact = LilaCacheCArtifactDTO(source: "artifact")

        func storeFresh() -> URL? {
            XCTAssertTrue(store.store(artifact, tier: .cArtifact, key: "artifact-key"))
            return try? onlyFile(in: tierDir)
        }

        guard let url = storeFresh() else {
            return XCTFail("expected persisted cache file")
        }
        guard case .hit(let loaded) = store.load(LilaCacheCArtifactDTO.self, tier: .cArtifact, key: "artifact-key") else {
            return XCTFail("expected cache hit")
        }
        XCTAssertEqual(loaded, artifact)

        // Wrong DTO schema version.
        try overwriteHeaderUInt32(
            at: url,
            offset: Self.diskHeaderDTOOffset,
            value: UInt32(LilaCacheDTOFormat.version + 1)
        )
        guard case .corrupt = store.load(LilaCacheCArtifactDTO.self, tier: .cArtifact, key: "artifact-key") else {
            return XCTFail("wrong dtoVersion must be rejected as corrupt")
        }
        XCTAssertFalse(fm.fileExists(atPath: url.path), "corrupt entry should be removed")

        // Wrong cache schema version.
        guard let schemaURL = storeFresh() else {
            return XCTFail("expected persisted cache file")
        }
        try overwriteHeaderUInt32(
            at: schemaURL,
            offset: Self.diskHeaderSchemaOffset,
            value: UInt32(LilaCacheConfig.schemaVersion - 1)
        )
        guard case .corrupt = store.load(LilaCacheCArtifactDTO.self, tier: .cArtifact, key: "artifact-key") else {
            return XCTFail("wrong schemaVersion must be rejected as corrupt")
        }
        XCTAssertFalse(fm.fileExists(atPath: schemaURL.path))

        // Wrong disk format version.
        guard let diskURL = storeFresh() else {
            return XCTFail("expected persisted cache file")
        }
        try overwriteHeaderUInt32(
            at: diskURL,
            offset: Self.diskHeaderDiskFormatOffset,
            value: UInt32(LilaCacheConfig.diskFormatVersion - 1)
        )
        guard case .corrupt = store.load(LilaCacheCArtifactDTO.self, tier: .cArtifact, key: "artifact-key") else {
            return XCTFail("wrong diskFormatVersion must be rejected as corrupt")
        }
        XCTAssertFalse(fm.fileExists(atPath: diskURL.path))

        // Valid header/checksum but payload is not a valid DTO.
        guard let payloadURL = storeFresh() else {
            return XCTFail("expected persisted cache file")
        }
        let bogusPayload = try PropertyListSerialization.data(
            fromPropertyList: ["unexpected": true],
            format: .binary,
            options: 0
        )
        try replacePayload(at: payloadURL, with: bogusPayload)
        guard case .corrupt = store.load(LilaCacheCArtifactDTO.self, tier: .cArtifact, key: "artifact-key") else {
            return XCTFail("undecodable payload must be rejected as corrupt")
        }
        XCTAssertFalse(fm.fileExists(atPath: payloadURL.path))
    }

    func testCompilationCacheRecoversAfterWrongDTOVersionEntry() async throws {
        let fm = FileManager.default
        let cache = LilaCompilationCache.shared
        let previousEnabled = cache.isEnabled
        let previousDisk = cache.currentDiskCacheDirectory()
        let previousChecked = cache.isCheckedProgramCacheEnabled
        // Keep the whole-program snapshot cache out of the way so this test
        // exercises recovery of the lower-level persisted artifacts.
        cache.setCheckedProgramCacheEnabled(false)
        let root = fm.temporaryDirectory.appendingPathComponent("lila-dto-cache-\(UUID().uuidString)")
        defer {
            cache.setCheckedProgramCacheEnabled(previousChecked)
            cache.resetUserCaches(clearStdlibHeader: true)
            cache.setEnabled(previousEnabled)
            cache.setDiskCacheDirectory(previousDisk)
            try? fm.removeItem(at: root)
        }
        cache.setDiskCacheDirectory(root)
        cache.setEnabled(true)
        cache.resetUserCaches(clearStdlibHeader: true)

        let source = """
        fn main() {
            var values: Array<Int> := [3, 1, 2]
            println(values.count())
        }
        """
        let first = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(first, "3\n")

        let headerDir = root
            .appendingPathComponent("v\(LilaCacheConfig.diskFormatVersion)")
            .appendingPathComponent(LilaDiskCacheTier.stdlibHeader.rawValue)
        let headerFile = try onlyFile(in: headerDir)
        try overwriteHeaderUInt32(
            at: headerFile,
            offset: Self.diskHeaderDTOOffset,
            value: UInt32(LilaCacheDTOFormat.version + 1)
        )

        cache.resetUserCaches(clearStdlibHeader: true)
        let second = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(second, first)
        XCTAssertGreaterThan(cache.snapshotStats().diskCorrupt, 0)

        cache.resetUserCaches(clearStdlibHeader: true)
        let third = try await LilaRunner.runAndCaptureOutput(source: source)
        XCTAssertEqual(third, first)
        XCTAssertGreaterThan(cache.snapshotStats().diskHits, 0)
    }
}
