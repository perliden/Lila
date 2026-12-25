// LilaCachePersistence.swift
//
// Disk-persistence boundary helpers for cache deltas. The model representation
// stays in memory; disk entries are dedicated DTOs from LilaCacheDTOs.swift.
// Entries carrying strictness errors are not persisted (LilaCompileError is
// intentionally not part of the cache DTO wire format); successful
// compilations have no errors to replay.

import Foundation

extension LilaCachedCheckDelta {
    /// Returns the persistable DTO representation, or `nil` when this delta
    /// carries compile errors that must not be replayed from disk.
    func makePersistableCacheDTO() -> LilaCacheLilaCachedCheckDeltaDTO? {
        guard errorsAppended.isEmpty else { return nil }
        return toCacheDTO()
    }
}

extension LilaCachedDeclEntry {
    /// Returns the persistable DTO representation, or `nil` when the wrapped
    /// delta carries compile errors.
    func makePersistableCacheDTO() -> LilaCacheLilaCachedDeclEntryDTO? {
        guard delta.errorsAppended.isEmpty else { return nil }
        return toCacheDTO()
    }
}
