// LilaTypeQueryMemo.swift
//
// Compilation-confined memo table for recursive type predicates and canonical
// name construction. Entries are keyed by the complete active type-parameter
// context and environment revision/counts, so speculative or monomorphization
// mutations cannot serve stale answers.

import Foundation

final class LilaTypeQueryMemo {
    private struct Key: Hashable {
        let kind: UInt8
        let type: LilaType
        let typeParamContextFingerprint: UInt64
        let environmentGeneration: Int
        let scopeCount: Int
        let structCount: Int
        let unionCount: Int
        let objectCount: Int
        let functionCount: Int
        let newtypeCount: Int
    }

    private enum SyncAnswer {
        case none
        case hit(String)
    }

    private var boolEntries: [Key: Bool] = [:]
    private var syncEntries: [Key: SyncAnswer] = [:]
    private var abstractStructEntries: [Key: CheckedStructDef] = [:]
    private var abstractObjectEntries: [Key: CheckedObjectDef] = [:]
    private var abstractUnionEntries: [Key: CheckedUnionInfoCacheEntry] = [:]

    struct CheckedUnionInfoCacheEntry {
        let def: CheckedUnionDef
        let baseName: String
        let runtimeName: String
    }

    private func key(
        kind: UInt8,
        type: LilaType,
        ctx: LilaTypeChecker.CheckContext
    ) -> Key {
        let env = ctx.program.env
        return Key(
            kind: kind,
            type: type,
            typeParamContextFingerprint: ctx.callable.typeParamContextFingerprint,
            environmentGeneration: ctx.program.typeQueryGeneration,
            scopeCount: env.scopes.count,
            structCount: env.instantiatedStructs.count,
            unionCount: env.instantiatedUnions.count,
            objectCount: env.instantiatedObjects.count,
            functionCount: env.instantiatedFunctions.count,
            newtypeCount: env.persistedNewtypes.count
        )
    }

    func abstractStruct(_ type: LilaType, ctx: LilaTypeChecker.CheckContext) -> CheckedStructDef? {
        abstractStructEntries[key(kind: 10, type: type, ctx: ctx)]
    }

    func storeAbstractStruct(_ def: CheckedStructDef, type: LilaType, ctx: LilaTypeChecker.CheckContext) {
        abstractStructEntries[key(kind: 10, type: type, ctx: ctx)] = def
    }

    func abstractObject(_ type: LilaType, ctx: LilaTypeChecker.CheckContext) -> CheckedObjectDef? {
        abstractObjectEntries[key(kind: 11, type: type, ctx: ctx)]
    }

    func storeAbstractObject(_ def: CheckedObjectDef, type: LilaType, ctx: LilaTypeChecker.CheckContext) {
        abstractObjectEntries[key(kind: 11, type: type, ctx: ctx)] = def
    }

    func abstractUnion(_ type: LilaType, ctx: LilaTypeChecker.CheckContext) -> CheckedUnionInfoCacheEntry? {
        abstractUnionEntries[key(kind: 12, type: type, ctx: ctx)]
    }

    func storeAbstractUnion(_ entry: CheckedUnionInfoCacheEntry, type: LilaType, ctx: LilaTypeChecker.CheckContext) {
        abstractUnionEntries[key(kind: 12, type: type, ctx: ctx)] = entry
    }

    func bool(
        kind: UInt8,
        type: LilaType,
        ctx: LilaTypeChecker.CheckContext,
        compute: () -> Bool
    ) -> Bool {
        if ctx.program.deferFunctionConstants {
            return compute()
        }
        let cacheKey = key(kind: kind, type: type, ctx: ctx)
        if let cached = boolEntries[cacheKey] { return cached }
        let result = compute()
        boolEntries[cacheKey] = result
        return result
    }

    func syncPtr(
        type: LilaType,
        ctx: LilaTypeChecker.CheckContext,
        compute: () -> String?
    ) -> String? {
        if ctx.program.deferFunctionConstants {
            return compute()
        }
        let cacheKey = key(kind: 200, type: type, ctx: ctx)
        if let cached = syncEntries[cacheKey] {
            switch cached {
            case .none: return nil
            case .hit(let hit): return hit
            }
        }
        let result = compute()
        if let result {
            syncEntries[cacheKey] = .hit(result)
        } else {
            syncEntries[cacheKey] = SyncAnswer.none
        }
        return result
    }

    func clear() {
        boolEntries.removeAll(keepingCapacity: true)
        syncEntries.removeAll(keepingCapacity: true)
        abstractStructEntries.removeAll(keepingCapacity: true)
        abstractObjectEntries.removeAll(keepingCapacity: true)
        abstractUnionEntries.removeAll(keepingCapacity: true)
    }
}
