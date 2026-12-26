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
        let activeTypeParams: [String: LilaTypespecExpr?]
        let localTypeParams: Set<String>
        let environmentGeneration: Int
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

    private func key(
        kind: UInt8,
        type: LilaType,
        environmentGeneration: Int,
        activeTypeParams: [String: LilaTypespecExpr?],
        localTypeParams: Set<String>,
        env: LilaTypeEnv
    ) -> Key {
        Key(
            kind: kind,
            type: type,
            activeTypeParams: activeTypeParams,
            localTypeParams: localTypeParams,
            environmentGeneration: environmentGeneration,
            structCount: env.instantiatedStructs.count,
            unionCount: env.instantiatedUnions.count,
            objectCount: env.instantiatedObjects.count,
            functionCount: env.instantiatedFunctions.count,
            newtypeCount: env.persistedNewtypes.count
        )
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
        let cacheKey = key(
            kind: kind,
            type: type,
            environmentGeneration: ctx.program.typeQueryGeneration,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams,
            env: ctx.program.env
        )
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
        let cacheKey = key(
            kind: 200,
            type: type,
            environmentGeneration: ctx.program.typeQueryGeneration,
            activeTypeParams: ctx.callable.activeTypeParams,
            localTypeParams: ctx.callable.localTypeParams,
            env: ctx.program.env
        )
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
    }
}
