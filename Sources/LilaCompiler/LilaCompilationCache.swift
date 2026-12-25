// LilaCompilationCache.swift
//
// In-process caching substrate for incremental compilation. Cache entries are
// immutable, self-contained value snapshots of the compiler state produced by a
// cacheable unit (stdlib front-end declarations, concrete declarations, or
// monomorphized specializations). No live compiler object (LilaTypeEnv
// scratch state, ComptimeVMHost, IRLayoutTable, LilaModuleTree mutations) is
// stored in an entry; entries are replayed into a fresh CheckContext.

import Foundation

// MARK: - Cache Configuration & Stable Hashing

enum LilaCacheConfig {
    /// Bump whenever cached artifact semantics or the delta format change.
    static let schemaVersion = 3
    /// Bump whenever the on-disk envelope/encoding layout changes.
    static let diskFormatVersion = 2

    static let platformName: String = {
        #if os(Linux)
        return "linux"
        #elseif os(macOS)
        return "macos"
        #elseif os(Windows)
        return "windows"
        #else
        return "unknown"
        #endif
    }()

    static func buildKey(for mode: LilaBuildMode) -> String {
        "\(mode.rawValue)|\(platformName)|v\(schemaVersion)"
    }
}

/// Deterministic 64-bit FNV-1a hash used for content-addressed stdlib identity.
enum LilaStableHash {
    static func fnv1a64(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    static func fnv1a64(_ string: String) -> UInt64 {
        fnv1a64(string.utf8)
    }

    static func hex(_ value: UInt64) -> String {
        String(value, radix: 16)
    }
}

// MARK: - Cache Control & Stats

private struct LilaCacheLRUStore<Value> {
    struct Entry {
        var value: Value
        var stamp: UInt64
    }

    var capacity: Int
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { entries.count }

    mutating func get(_ key: String) -> Value? {
        guard var entry = entries[key] else { return nil }
        clock &+= 1
        entry.stamp = clock
        entries[key] = entry
        return entry.value
    }

    mutating func set(_ key: String, _ value: Value) -> Int {
        clock &+= 1
        entries[key] = Entry(value: value, stamp: clock)
        return evictIfNeeded()
    }

    mutating func setCapacity(_ newCapacity: Int) -> Int {
        capacity = max(1, newCapacity)
        return evictIfNeeded()
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
        clock = 0
    }

    private mutating func evictIfNeeded() -> Int {
        var evicted = 0
        while entries.count > capacity {
            guard let candidate = entries.min(by: { $0.value.stamp < $1.value.stamp }) else { break }
            entries.removeValue(forKey: candidate.key)
            evicted += 1
        }
        return evicted
    }
}

private func lilaCacheDumpStatsAtExit() {
    let cache = LilaCompilationCache.shared
    guard cache.statsDumpOnExit else { return }
    FileHandle.standardError.write(Data((cache.formatStats() + "\n").utf8))
}

/// Process-wide in-process compilation cache.
///
/// Safe as `@unchecked Sendable`: all mutable storage and counters are guarded
/// by `lock`; entries are immutable value snapshots and are never mutated after
/// publication. Compilation work is always performed outside the lock.
public final class LilaCompilationCache: @unchecked Sendable {
    public struct Stats: Equatable, Sendable {
        public var stdlibResolutionHits = 0
        public var stdlibResolutionMisses = 0
        public var stdlibHeaderHits = 0
        public var stdlibHeaderMisses = 0
        public var stdlibDeclHits = 0
        public var stdlibDeclMisses = 0
        public var typeSpecializationHits = 0
        public var typeSpecializationMisses = 0
        public var functionSpecializationHits = 0
        public var functionSpecializationMisses = 0
        public var skippedSpecializations = 0
        public var evictions = 0
        public var diskHits = 0
        public var diskMisses = 0
        public var diskCorrupt = 0
        public var diskWriteFailures = 0
        public var stdlibResolutionEntries = 0
        public var irModuleEntries = 0
        public var irModuleHits = 0
        public var irModuleMisses = 0
        public var cArtifactEntries = 0
        public var cArtifactHits = 0
        public var cArtifactMisses = 0
        public var stdlibHeaderEntries = 0
        public var stdlibDeclEntries = 0
        public var typeSpecializationEntries = 0
        public var functionSpecializationEntries = 0

        public init() {}
    }

    public static let shared: LilaCompilationCache = {
        let cache = LilaCompilationCache()
        if cache.statsDumpOnExit {
            atexit(lilaCacheDumpStatsAtExit)
        }
        return cache
    }()

    private static func configuredCapacity() -> Int {
        if let raw = ProcessInfo.processInfo.environment["LILA_CACHE_MAX_ENTRIES"],
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return 2048
    }

    private let lock = NSLock()
    private var enabledOverride: Bool? = nil
    private var stats = Stats()
    private var stdlibResolutionEntries: LilaCacheLRUStore<LilaStdlibResolutionSnapshot>
    private var irModuleEntries: LilaCacheLRUStore<IRModule>
    private var cArtifactEntries: LilaCacheLRUStore<String>
    private var stdlibHeaderEntries: LilaCacheLRUStore<LilaCachedCheckDelta>
    private var stdlibDeclEntries: LilaCacheLRUStore<LilaCachedDeclEntry>
    private var typeSpecializationEntries: LilaCacheLRUStore<LilaCachedCheckDelta>
    private var functionSpecializationEntries: LilaCacheLRUStore<LilaCachedCheckDelta>
    private var diskStore: LilaDiskCacheStore?
    fileprivate let statsDumpOnExit: Bool

    public init() {
        let capacity = Self.configuredCapacity()
        self.stdlibResolutionEntries = LilaCacheLRUStore(capacity: capacity)
        self.irModuleEntries = LilaCacheLRUStore(capacity: capacity)
        self.cArtifactEntries = LilaCacheLRUStore(capacity: capacity)
        self.stdlibHeaderEntries = LilaCacheLRUStore(capacity: capacity)
        self.stdlibDeclEntries = LilaCacheLRUStore(capacity: capacity)
        self.typeSpecializationEntries = LilaCacheLRUStore(capacity: capacity)
        self.functionSpecializationEntries = LilaCacheLRUStore(capacity: capacity)
        let env = ProcessInfo.processInfo.environment
        let statsDump = env["LILA_CACHE_STATS"]
        self.statsDumpOnExit = statsDump == "1" || statsDump == "true"
        let memoryDisabled = env["LILA_DISABLE_CACHE"] == "1" || env["LILA_DISABLE_CACHE"] == "true"
        let diskDisabled = env["LILA_DISABLE_DISK_CACHE"] == "1" || env["LILA_DISABLE_DISK_CACHE"] == "true"
        if !memoryDisabled && !diskDisabled, let root = LilaDiskCacheStore.defaultRootDirectory() {
            self.diskStore = LilaDiskCacheStore(
                rootDirectory: root,
                maxEntries: Self.configuredDiskCapacity(env: "LILA_DISK_CACHE_MAX_ENTRIES", fallback: 4096),
                maxBytes: Self.configuredDiskCapacity(env: "LILA_DISK_CACHE_MAX_BYTES", fallback: 512 * 1024 * 1024)
            )
        } else {
            self.diskStore = nil
        }
    }

    private static func configuredDiskCapacity(env name: String, fallback: Int) -> Int {
        guard let raw = ProcessInfo.processInfo.environment[name], let parsed = Int(raw), parsed > 0 else {
            return fallback
        }
        return parsed
    }

    /// Overrides the disk cache directory (nil disables disk persistence).
    public func setDiskCacheDirectory(_ url: URL?) {
        lock.lock()
        if let url {
            diskStore = LilaDiskCacheStore(
                rootDirectory: url,
                maxEntries: Self.configuredDiskCapacity(env: "LILA_DISK_CACHE_MAX_ENTRIES", fallback: 4096),
                maxBytes: Self.configuredDiskCapacity(env: "LILA_DISK_CACHE_MAX_BYTES", fallback: 512 * 1024 * 1024)
            )
        } else {
            diskStore = nil
        }
        lock.unlock()
    }

    public func clearDiskCache() {
        lock.lock()
        let store = diskStore
        lock.unlock()
        store?.clear()
    }

    public func currentDiskCacheDirectory() -> URL? {
        lock.lock()
        let directory = diskStore?.rootDirectory
        lock.unlock()
        return directory
    }

    public func diskCacheSummary() -> (entries: Int, bytes: Int)? {
        let store: LilaDiskCacheStore?
        lock.lock()
        store = diskStore
        lock.unlock()
        return store?.summary()
    }

    public var isEnabled: Bool {
        lock.lock()
        let override = enabledOverride
        lock.unlock()
        if let override { return override }
        let env = ProcessInfo.processInfo.environment["LILA_DISABLE_CACHE"]
        return env != "1" && env != "true"
    }

    public func setEnabled(_ enabled: Bool) {
        lock.lock()
        enabledOverride = enabled
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        stdlibResolutionEntries.removeAll()
        irModuleEntries.removeAll()
        cArtifactEntries.removeAll()
        stdlibHeaderEntries.removeAll()
        stdlibDeclEntries.removeAll()
        typeSpecializationEntries.removeAll()
        functionSpecializationEntries.removeAll()
        stats = Stats()
        lock.unlock()
    }

    /// Adjusts the per-bucket entry capacity (also useful for eviction tests).
    public func setMaxEntries(_ maxEntries: Int) {
        lock.lock()
        stats.evictions += stdlibResolutionEntries.setCapacity(maxEntries)
        stats.evictions += irModuleEntries.setCapacity(maxEntries)
        stats.evictions += cArtifactEntries.setCapacity(maxEntries)
        stats.evictions += stdlibHeaderEntries.setCapacity(maxEntries)
        stats.evictions += stdlibDeclEntries.setCapacity(maxEntries)
        stats.evictions += typeSpecializationEntries.setCapacity(maxEntries)
        stats.evictions += functionSpecializationEntries.setCapacity(maxEntries)
        lock.unlock()
    }

    public func snapshotStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        var result = stats
        result.stdlibResolutionEntries = stdlibResolutionEntries.count
        result.irModuleEntries = irModuleEntries.count
        result.cArtifactEntries = cArtifactEntries.count
        result.stdlibHeaderEntries = stdlibHeaderEntries.count
        result.stdlibDeclEntries = stdlibDeclEntries.count
        result.typeSpecializationEntries = typeSpecializationEntries.count
        result.functionSpecializationEntries = functionSpecializationEntries.count
        return result
    }

    public func formatStats() -> String {
        let s = snapshotStats()
        return """
        cache_stats stdlib_resolution_hits=\(s.stdlibResolutionHits) stdlib_resolution_misses=\(s.stdlibResolutionMisses) ir_hits=\(s.irModuleHits) ir_misses=\(s.irModuleMisses) c_hits=\(s.cArtifactHits) c_misses=\(s.cArtifactMisses) stdlib_header_hits=\(s.stdlibHeaderHits) stdlib_header_misses=\(s.stdlibHeaderMisses) stdlib_decl_hits=\(s.stdlibDeclHits) stdlib_decl_misses=\(s.stdlibDeclMisses) type_hits=\(s.typeSpecializationHits) type_misses=\(s.typeSpecializationMisses) func_hits=\(s.functionSpecializationHits) func_misses=\(s.functionSpecializationMisses) skipped=\(s.skippedSpecializations) evictions=\(s.evictions) disk_hits=\(s.diskHits) disk_misses=\(s.diskMisses) disk_corrupt=\(s.diskCorrupt) disk_write_failures=\(s.diskWriteFailures) entries=(resolution:\(s.stdlibResolutionEntries),ir:\(s.irModuleEntries),c:\(s.cArtifactEntries),header:\(s.stdlibHeaderEntries),decl:\(s.stdlibDeclEntries),type:\(s.typeSpecializationEntries),func:\(s.functionSpecializationEntries))
        """
    }

    // MARK: Record Access

    internal func lookupIRModule(key: String) -> IRModule? {
        lock.lock()
        if let module = irModuleEntries.get(key) {
            stats.irModuleHits += 1
            lock.unlock()
            return module
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(IRModule.self, tier: .irModule, key: key) {
            case .hit(let module):
                lock.lock()
                stats.irModuleHits += 1
                stats.diskHits += 1
                stats.evictions += irModuleEntries.set(key, module)
                lock.unlock()
                return module
            case .corrupt:
                recordDiskCorrupt(counter: \.irModuleMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.irModuleMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeIRModule(key: String, module: IRModule) {
        lock.lock()
        stats.evictions += irModuleEntries.set(key, module)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(module, tier: .irModule, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupCArtifact(key: String) -> String? {
        lock.lock()
        if let artifact = cArtifactEntries.get(key) {
            stats.cArtifactHits += 1
            lock.unlock()
            return artifact
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(String.self, tier: .cArtifact, key: key) {
            case .hit(let artifact):
                lock.lock()
                stats.cArtifactHits += 1
                stats.diskHits += 1
                stats.evictions += cArtifactEntries.set(key, artifact)
                lock.unlock()
                return artifact
            case .corrupt:
                recordDiskCorrupt(counter: \.cArtifactMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.cArtifactMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeCArtifact(key: String, artifact: String) {
        lock.lock()
        stats.evictions += cArtifactEntries.set(key, artifact)
        lock.unlock()
        guard isEnabled, let currentDisk = currentDiskStore() else { return }
        if !currentDisk.store(artifact, tier: .cArtifact, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupStdlibResolution(snapshotID: String) -> LilaStdlibResolutionSnapshot? {
        lock.lock()
        if let snapshot = stdlibResolutionEntries.get(snapshotID) {
            stats.stdlibResolutionHits += 1
            lock.unlock()
            return snapshot
        }
        lock.unlock()
        let diskKey = "resolution|\(LilaCacheConfig.platformName)|\(snapshotID)"
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaStdlibResolutionSnapshot.self, tier: .stdlibResolution, key: diskKey) {
            case .hit(let snapshot):
                lock.lock()
                stats.stdlibResolutionHits += 1
                stats.diskHits += 1
                stats.evictions += stdlibResolutionEntries.set(snapshotID, snapshot)
                lock.unlock()
                return snapshot
            case .corrupt:
                recordDiskCorrupt(counter: \.stdlibResolutionMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.stdlibResolutionMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeStdlibResolution(snapshotID: String, snapshot: LilaStdlibResolutionSnapshot) {
        lock.lock()
        stats.evictions += stdlibResolutionEntries.set(snapshotID, snapshot)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        let diskKey = "resolution|\(LilaCacheConfig.platformName)|\(snapshotID)"
        if !disk.store(snapshot, tier: .stdlibResolution, key: diskKey) {
            recordDiskWriteFailure()
        }
    }

    private func currentDiskStore() -> LilaDiskCacheStore? {
        lock.lock()
        let store = diskStore
        lock.unlock()
        return store
    }

    private func recordDiskWriteFailure() {
        lock.lock()
        stats.diskWriteFailures += 1
        lock.unlock()
    }

    private func recordDiskCorrupt(counter: WritableKeyPath<Stats, Int>) {
        lock.lock()
        stats[keyPath: counter] += 1
        stats.diskCorrupt += 1
        stats.diskMisses += 1
        lock.unlock()
    }

    internal func lookupStdlibHeader(snapshotID: String) -> LilaCachedCheckDelta? {
        lock.lock()
        if let entry = stdlibHeaderEntries.get(snapshotID) {
            stats.stdlibHeaderHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        let diskKey = "\(LilaCacheConfig.platformName)|\(snapshotID)"
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCachedCheckDelta.self, tier: .stdlibHeader, key: diskKey) {
            case .hit(let entry):
                lock.lock()
                stats.stdlibHeaderHits += 1
                stats.diskHits += 1
                stats.evictions += stdlibHeaderEntries.set(snapshotID, entry)
                lock.unlock()
                return entry
            case .corrupt:
                recordDiskCorrupt(counter: \.stdlibHeaderMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.stdlibHeaderMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeStdlibHeader(snapshotID: String, delta: LilaCachedCheckDelta) {
        lock.lock()
        stats.evictions += stdlibHeaderEntries.set(snapshotID, delta)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        let diskKey = "\(LilaCacheConfig.platformName)|\(snapshotID)"
        if !disk.store(delta, tier: .stdlibHeader, key: diskKey) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupStdlibDecl(key: String) -> LilaCachedDeclEntry? {
        lock.lock()
        if let entry = stdlibDeclEntries.get(key) {
            stats.stdlibDeclHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCachedDeclEntry.self, tier: .stdlibDecl, key: key) {
            case .hit(let entry):
                lock.lock()
                stats.stdlibDeclHits += 1
                stats.diskHits += 1
                stats.evictions += stdlibDeclEntries.set(key, entry)
                lock.unlock()
                return entry
            case .corrupt:
                recordDiskCorrupt(counter: \.stdlibDeclMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.stdlibDeclMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeStdlibDecl(key: String, entry: LilaCachedDeclEntry) {
        lock.lock()
        stats.evictions += stdlibDeclEntries.set(key, entry)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(entry, tier: .stdlibDecl, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func recordSkippedSpecialization() {
        lock.lock()
        stats.skippedSpecializations += 1
        lock.unlock()
    }

    internal func lookupTypeSpecialization(key: String) -> LilaCachedCheckDelta? {
        lock.lock()
        if let entry = typeSpecializationEntries.get(key) {
            stats.typeSpecializationHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCachedCheckDelta.self, tier: .typeSpecialization, key: key) {
            case .hit(let entry):
                lock.lock()
                stats.typeSpecializationHits += 1
                stats.diskHits += 1
                stats.evictions += typeSpecializationEntries.set(key, entry)
                lock.unlock()
                return entry
            case .corrupt:
                recordDiskCorrupt(counter: \.typeSpecializationMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.typeSpecializationMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeTypeSpecialization(key: String, delta: LilaCachedCheckDelta) {
        lock.lock()
        stats.evictions += typeSpecializationEntries.set(key, delta)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(delta, tier: .typeSpecialization, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupFunctionSpecialization(key: String) -> LilaCachedCheckDelta? {
        lock.lock()
        if let entry = functionSpecializationEntries.get(key) {
            stats.functionSpecializationHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCachedCheckDelta.self, tier: .functionSpecialization, key: key) {
            case .hit(let entry):
                lock.lock()
                stats.functionSpecializationHits += 1
                stats.diskHits += 1
                stats.evictions += functionSpecializationEntries.set(key, entry)
                lock.unlock()
                return entry
            case .corrupt:
                recordDiskCorrupt(counter: \.functionSpecializationMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.functionSpecializationMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeFunctionSpecialization(key: String, delta: LilaCachedCheckDelta) {
        lock.lock()
        stats.evictions += functionSpecializationEntries.set(key, delta)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(delta, tier: .functionSpecialization, key: key) {
            recordDiskWriteFailure()
        }
    }
}

struct LilaCachedDeclEntry: Sendable, Codable {
    let loweredStmt: LilaStmt?
    let delta: LilaCachedCheckDelta
}

// MARK: - Cacheable Check State Snapshot & Delta

/// Full snapshot of the checker state that a cacheable check unit may mutate.
/// Copied by value; dictionaries use Swift copy-on-write, and the snapshot is
/// only retained transiently while computing a delta.
struct LilaCheckStateSnapshot {
    var rootScope: LilaTypeScope
    var nextUniqueID: Int
    var instantiatedStructs: [String: CheckedStructDef]
    var instantiatedUnions: [String: CheckedUnionDef]
    var instantiatedObjects: [String: CheckedObjectDef]
    var cachedMonoDecls: [String: LilaStmt]
    var persistedNewtypes: [String: CheckedNewtypeDef]
    var instantiatedFunctions: [String: CheckedFunctionSig]
    var comptimeFunctions: [String: CheckedFunctionSig]
    var specializedInvocationParams: [String: [String: InvocationDescriptor]]
    var specializedCallerEffects: [String: LilaEffectSet]
    var comptimeInvocationLiterals: [String: InvocationDescriptor]
    var cachedComptimeDecls: [LilaStmt]
    var monomorphizedCallSpans: [String: SourceSpan]
    var monomorphizedTypeSpans: [String: SourceSpan]
    var objectWhereScopes: [String: LilaTypeScope]

    var closureCounter: Int
    var capturedNestedFunctionCanonicals: Set<String>
    var unannotatedWhereHelperUsage: [String: LilaTypeChecker.UnannotatedWhereHelperUsage]
    var loweredFuncDeclsByCanonical: [String: LilaStmt]
    var loweredTypeDeclsByCanonical: [String: LilaStmt]
    var topLevelLetComptimeInfo: [String: LilaTypeChecker.TopLevelLetComptimeInfo]
    var whereLetComptimeDecls: [String: LilaStmt]
    var templateStrictnessAggregates: [String: LilaTypeChecker.TemplateStrictnessAggregate]
    var templateStrictnessOrder: [String]
    var emittedMonoDeclsByDepth: [Int: [LilaStmt]]
    var warnings: [LilaCompileWarning]
    var errors: [LilaCompileError]

    static func capture(_ ctx: LilaTypeChecker.CheckContext) -> LilaCheckStateSnapshot {
        let env = ctx.program.env
        var emitted = ctx.program.emittedMonoDeclsByDepth
        // Copy arrays so later appends do not alias through shared storage.
        for key in emitted.keys {
            emitted[key] = emitted[key].map { Array($0) }
        }
        return LilaCheckStateSnapshot(
            rootScope: env.scopes.first ?? LilaTypeScope(),
            nextUniqueID: env.nextUniqueID,
            instantiatedStructs: env.instantiatedStructs,
            instantiatedUnions: env.instantiatedUnions,
            instantiatedObjects: env.instantiatedObjects,
            cachedMonoDecls: env.cachedMonoDecls,
            persistedNewtypes: env.persistedNewtypes,
            instantiatedFunctions: env.instantiatedFunctions,
            comptimeFunctions: env.comptimeFunctions,
            specializedInvocationParams: env.specializedInvocationParams,
            specializedCallerEffects: env.specializedCallerEffects,
            comptimeInvocationLiterals: env.comptimeInvocationLiterals,
            cachedComptimeDecls: Array(env.cachedComptimeDecls),
            monomorphizedCallSpans: env.monomorphizedCallSpans,
            monomorphizedTypeSpans: env.monomorphizedTypeSpans,
            objectWhereScopes: env.objectWhereScopes,
            closureCounter: ctx.program.closureCounter,
            capturedNestedFunctionCanonicals: ctx.program.capturedNestedFunctionCanonicals,
            unannotatedWhereHelperUsage: ctx.program.unannotatedWhereHelperUsage,
            loweredFuncDeclsByCanonical: ctx.program.loweredFuncDeclsByCanonical,
            loweredTypeDeclsByCanonical: ctx.program.loweredTypeDeclsByCanonical,
            topLevelLetComptimeInfo: ctx.program.topLevelLetComptimeInfo,
            whereLetComptimeDecls: ctx.program.whereLetComptimeDecls,
            templateStrictnessAggregates: ctx.program.templateStrictnessAggregates,
            templateStrictnessOrder: Array(ctx.program.templateStrictnessOrder),
            emittedMonoDeclsByDepth: emitted,
            warnings: ctx.program.strictness.warnings,
            errors: ctx.program.strictness.errors
        )
    }
}

/// Additive per-template strictness delta so replaying a cached specialization
/// combines with specializations recorded by the current compilation.
struct LilaCachedTemplateStrictnessDelta: Equatable, Sendable, Codable {
    let displayName: String
    let annotations: LilaAnnotations
    let level: LilaStrictnessLevel
    let isSingleExprBody: Bool
    let isExempt: Bool
    let paramNames: [String]
    let isMutatingMethod: Bool
    let objectName: String?
    let requiresMutatingViaTypespec: Bool
    let specializationCountDelta: Int
    let readParamsAdded: Set<String>
    let mutatedParamsAdded: Set<String>
    let didMutateSelfAdded: Bool
    let usedEffectsAdded: LilaEffectSet
    let violatesPurityAdded: Bool
    let invokedEffectAgnosticRequirementAdded: Bool
}

/// Immutable, replayable delta between two `LilaCheckStateSnapshot`s.
struct LilaCachedCheckDelta: Sendable {
    var rootScopeChanges: LilaTypeScope?
    var nextUniqueIDMinimum: Int
    var instantiatedStructsChanges: [String: CheckedStructDef] = [:]
    var instantiatedUnionsChanges: [String: CheckedUnionDef] = [:]
    var instantiatedObjectsChanges: [String: CheckedObjectDef] = [:]
    var cachedMonoDeclsChanges: [String: LilaStmt] = [:]
    var persistedNewtypesChanges: [String: CheckedNewtypeDef] = [:]
    var instantiatedFunctionsChanges: [String: CheckedFunctionSig] = [:]
    var comptimeFunctionsChanges: [String: CheckedFunctionSig] = [:]
    var specializedInvocationParamsChanges: [String: [String: InvocationDescriptor]] = [:]
    var specializedCallerEffectsChanges: [String: LilaEffectSet] = [:]
    var comptimeInvocationLiteralsChanges: [String: InvocationDescriptor] = [:]
    var cachedComptimeDeclsAppended: [LilaStmt] = []
    var monomorphizedCallSpansChanges: [String: SourceSpan] = [:]
    var monomorphizedTypeSpansChanges: [String: SourceSpan] = [:]
    var objectWhereScopesChanges: [String: LilaTypeScope] = [:]

    var closureCounterMinimum: Int
    var capturedNestedFunctionCanonicalsAppended: [String] = []
    var unannotatedWhereHelperUsageChanges: [String: LilaTypeChecker.UnannotatedWhereHelperUsage] = [:]
    var loweredFuncDeclsByCanonicalChanges: [String: LilaStmt] = [:]
    var loweredTypeDeclsByCanonicalChanges: [String: LilaStmt] = [:]
    var topLevelLetComptimeInfoChanges: [String: LilaTypeChecker.TopLevelLetComptimeInfo] = [:]
    var whereLetComptimeDeclsChanges: [String: LilaStmt] = [:]
    var templateStrictnessAggregatesChanges: [String: LilaCachedTemplateStrictnessDelta] = [:]
    var templateStrictnessOrderAppended: [String] = []
    var emittedMonoDeclsByDepthAppended: [Int: [LilaStmt]] = [:]
    /// Monomorphized instantiations that were in progress (no emitted declaration
    /// available yet) when this unit was built. A hit is only valid when those
    /// instantiations are already present in the target compilation.
    var requiredInstantiationNames: [String] = []
    var warningsAppended: [LilaCompileWarning] = []
    var errorsAppended: [LilaCompileError] = []

    func canApply(to ctx: LilaTypeChecker.CheckContext) -> Bool {
        for name in requiredInstantiationNames {
            let env = ctx.program.env
            if env.instantiatedObjects[name] == nil
                && env.instantiatedStructs[name] == nil
                && env.instantiatedUnions[name] == nil
                && env.instantiatedFunctions[name] == nil {
                return false
            }
        }
        return true
    }

    /// Builds a delta from `before` to `after`. Returns `nil` when state changed
    /// in a non-monotonic way that cannot be replayed additively.
    static func make(before: LilaCheckStateSnapshot, after: LilaCheckStateSnapshot) -> LilaCachedCheckDelta? {
        guard let rootChanges = scopeChanges(from: before.rootScope, to: after.rootScope) else { return nil }
        guard let structChanges = mapChanges(before.instantiatedStructs, after.instantiatedStructs),
              let unionChanges = mapChanges(before.instantiatedUnions, after.instantiatedUnions),
              let objectChanges = mapChanges(before.instantiatedObjects, after.instantiatedObjects),
              let cachedMonoChanges = mapChanges(before.cachedMonoDecls, after.cachedMonoDecls),
              let newtypeChanges = mapChanges(before.persistedNewtypes, after.persistedNewtypes),
              let instantiatedFuncChanges = mapChanges(before.instantiatedFunctions, after.instantiatedFunctions),
              let comptimeFuncChanges = mapChanges(before.comptimeFunctions, after.comptimeFunctions),
              let invParamChanges = mapChanges(before.specializedInvocationParams, after.specializedInvocationParams),
              let callerEffectsChanges = mapChanges(before.specializedCallerEffects, after.specializedCallerEffects),
              let invocationLiteralChanges = mapChanges(before.comptimeInvocationLiterals, after.comptimeInvocationLiterals),
              let callSpanChanges = mapChanges(before.monomorphizedCallSpans, after.monomorphizedCallSpans),
              let typeSpanChanges = mapChanges(before.monomorphizedTypeSpans, after.monomorphizedTypeSpans),
              let whereScopeChanges = mapChanges(before.objectWhereScopes, after.objectWhereScopes),
              let whereHelperChanges = mapChanges(before.unannotatedWhereHelperUsage, after.unannotatedWhereHelperUsage),
              let loweredFuncChanges = mapChanges(before.loweredFuncDeclsByCanonical, after.loweredFuncDeclsByCanonical),
              let loweredTypeChanges = mapChanges(before.loweredTypeDeclsByCanonical, after.loweredTypeDeclsByCanonical),
              let topLetChanges = mapChanges(before.topLevelLetComptimeInfo, after.topLevelLetComptimeInfo),
              let whereLetChanges = mapChanges(before.whereLetComptimeDecls, after.whereLetComptimeDecls)
        else {
            return nil
        }
        let templateChanges = templateStrictnessDeltaChanges(
            before: before.templateStrictnessAggregates,
            after: after.templateStrictnessAggregates
        )
        guard let cachedComptimeAppended = arraySuffix(before.cachedComptimeDecls, after.cachedComptimeDecls),
              let templateOrderAppended = arraySuffix(before.templateStrictnessOrder, after.templateStrictnessOrder),
              let warningsAppended = arraySuffix(before.warnings, after.warnings),
              let errorsAppended = arraySuffix(before.errors, after.errors)
        else {
            return nil
        }
        let capturedAppended = after.capturedNestedFunctionCanonicals
            .subtracting(before.capturedNestedFunctionCanonicals)
            .sorted()
        guard let emittedAppended = emittedMonoSuffix(before.emittedMonoDeclsByDepth, after.emittedMonoDeclsByDepth) else {
            return nil
        }
        var delta = LilaCachedCheckDelta(
            rootScopeChanges: rootChanges,
            nextUniqueIDMinimum: after.nextUniqueID,
            instantiatedStructsChanges: structChanges,
            instantiatedUnionsChanges: unionChanges,
            instantiatedObjectsChanges: objectChanges,
            cachedMonoDeclsChanges: cachedMonoChanges,
            persistedNewtypesChanges: newtypeChanges,
            instantiatedFunctionsChanges: instantiatedFuncChanges,
            comptimeFunctionsChanges: comptimeFuncChanges,
            specializedInvocationParamsChanges: invParamChanges,
            specializedCallerEffectsChanges: callerEffectsChanges,
            comptimeInvocationLiteralsChanges: invocationLiteralChanges,
            cachedComptimeDeclsAppended: cachedComptimeAppended,
            monomorphizedCallSpansChanges: callSpanChanges,
            monomorphizedTypeSpansChanges: typeSpanChanges,
            objectWhereScopesChanges: whereScopeChanges,
            closureCounterMinimum: after.closureCounter,
            capturedNestedFunctionCanonicalsAppended: capturedAppended,
            unannotatedWhereHelperUsageChanges: whereHelperChanges,
            loweredFuncDeclsByCanonicalChanges: loweredFuncChanges,
            loweredTypeDeclsByCanonicalChanges: loweredTypeChanges,
            topLevelLetComptimeInfoChanges: topLetChanges,
            whereLetComptimeDeclsChanges: whereLetChanges,
            templateStrictnessAggregatesChanges: templateChanges,
            templateStrictnessOrderAppended: templateOrderAppended,
            emittedMonoDeclsByDepthAppended: emittedAppended,
            warningsAppended: warningsAppended,
            errorsAppended: errorsAppended
        )
        bundlePreExistingDependencies(into: &delta, after: after)
        return delta
    }

    func apply(to ctx: inout LilaTypeChecker.CheckContext) {
        if let scopeChanges = rootScopeChanges {
            applyScopeChanges(scopeChanges, to: &ctx.program.env.scopes[0])
        }
        if !instantiatedStructsChanges.isEmpty {
            ctx.program.env.instantiatedStructs.merge(instantiatedStructsChanges) { _, new in new }
        }
        if !instantiatedUnionsChanges.isEmpty {
            ctx.program.env.instantiatedUnions.merge(instantiatedUnionsChanges) { _, new in new }
        }
        if !instantiatedObjectsChanges.isEmpty {
            ctx.program.env.instantiatedObjects.merge(instantiatedObjectsChanges) { _, new in new }
        }
        if !cachedMonoDeclsChanges.isEmpty {
            ctx.program.env.cachedMonoDecls.merge(cachedMonoDeclsChanges) { _, new in new }
        }
        if !persistedNewtypesChanges.isEmpty {
            ctx.program.env.persistedNewtypes.merge(persistedNewtypesChanges) { _, new in new }
        }
        if !instantiatedFunctionsChanges.isEmpty {
            ctx.program.env.instantiatedFunctions.merge(instantiatedFunctionsChanges) { _, new in new }
        }
        if !comptimeFunctionsChanges.isEmpty {
            ctx.program.env.comptimeFunctions.merge(comptimeFunctionsChanges) { _, new in new }
        }
        if !specializedInvocationParamsChanges.isEmpty {
            ctx.program.env.specializedInvocationParams.merge(specializedInvocationParamsChanges) { _, new in new }
        }
        if !specializedCallerEffectsChanges.isEmpty {
            ctx.program.env.specializedCallerEffects.merge(specializedCallerEffectsChanges) { _, new in new }
        }
        if !comptimeInvocationLiteralsChanges.isEmpty {
            ctx.program.env.comptimeInvocationLiterals.merge(comptimeInvocationLiteralsChanges) { _, new in new }
        }
        if !cachedComptimeDeclsAppended.isEmpty {
            ctx.program.env.cachedComptimeDecls.append(contentsOf: cachedComptimeDeclsAppended)
        }
        if !monomorphizedCallSpansChanges.isEmpty {
            ctx.program.env.monomorphizedCallSpans.merge(monomorphizedCallSpansChanges) { _, new in new }
        }
        if !monomorphizedTypeSpansChanges.isEmpty {
            ctx.program.env.monomorphizedTypeSpans.merge(monomorphizedTypeSpansChanges) { _, new in new }
        }
        if !objectWhereScopesChanges.isEmpty {
            ctx.program.env.objectWhereScopes.merge(objectWhereScopesChanges) { _, new in new }
        }
        ctx.program.env.nextUniqueID = max(ctx.program.env.nextUniqueID, nextUniqueIDMinimum)
        ctx.program.closureCounter = max(ctx.program.closureCounter, closureCounterMinimum)
        if !capturedNestedFunctionCanonicalsAppended.isEmpty {
            ctx.program.capturedNestedFunctionCanonicals.formUnion(capturedNestedFunctionCanonicalsAppended)
        }
        if !unannotatedWhereHelperUsageChanges.isEmpty {
            ctx.program.unannotatedWhereHelperUsage.merge(unannotatedWhereHelperUsageChanges) { _, new in new }
        }
        if !loweredFuncDeclsByCanonicalChanges.isEmpty {
            ctx.program.loweredFuncDeclsByCanonical.merge(loweredFuncDeclsByCanonicalChanges) { _, new in new }
        }
        if !loweredTypeDeclsByCanonicalChanges.isEmpty {
            ctx.program.loweredTypeDeclsByCanonical.merge(loweredTypeDeclsByCanonicalChanges) { _, new in new }
        }
        if !topLevelLetComptimeInfoChanges.isEmpty {
            ctx.program.topLevelLetComptimeInfo.merge(topLevelLetComptimeInfoChanges) { _, new in new }
        }
        if !whereLetComptimeDeclsChanges.isEmpty {
            ctx.program.whereLetComptimeDecls.merge(whereLetComptimeDeclsChanges) { _, new in new }
        }
        for (key, delta) in templateStrictnessAggregatesChanges.sorted(by: { $0.key < $1.key }) {
            var aggregate: LilaTypeChecker.TemplateStrictnessAggregate
            if let existing = ctx.program.templateStrictnessAggregates[key] {
                aggregate = existing
            } else {
                aggregate = LilaTypeChecker.TemplateStrictnessAggregate(
                    displayName: delta.displayName,
                    annotations: delta.annotations,
                    level: delta.level,
                    isSingleExprBody: delta.isSingleExprBody,
                    isExempt: delta.isExempt,
                    paramNames: delta.paramNames,
                    isMutatingMethod: delta.isMutatingMethod,
                    objectName: delta.objectName,
                    requiresMutatingViaTypespec: delta.requiresMutatingViaTypespec
                )
                if !ctx.program.templateStrictnessOrder.contains(key) {
                    ctx.program.templateStrictnessOrder.append(key)
                }
            }
            aggregate.specializationCount += delta.specializationCountDelta
            aggregate.readParams.formUnion(delta.readParamsAdded)
            aggregate.mutatedParams.formUnion(delta.mutatedParamsAdded)
            aggregate.didMutateSelf = aggregate.didMutateSelf || delta.didMutateSelfAdded
            aggregate.usedEffects.formUnion(delta.usedEffectsAdded)
            aggregate.violatesPurity = aggregate.violatesPurity || delta.violatesPurityAdded
            aggregate.invokedEffectAgnosticRequirement = aggregate.invokedEffectAgnosticRequirement
                || delta.invokedEffectAgnosticRequirementAdded
            ctx.program.templateStrictnessAggregates[key] = aggregate
        }
        if !templateStrictnessOrderAppended.isEmpty {
            let existingKeys = Set(ctx.program.templateStrictnessOrder)
            for key in templateStrictnessOrderAppended where !existingKeys.contains(key) {
                ctx.program.templateStrictnessOrder.append(key)
            }
        }
        if !emittedMonoDeclsByDepthAppended.isEmpty {
            var existingNames = Set<String>()
            for decls in ctx.program.emittedMonoDeclsByDepth.values {
                for stmt in decls {
                    if let name = emittedDeclarationName(stmt) {
                        existingNames.insert(name)
                    }
                }
            }
            for (depth, decls) in emittedMonoDeclsByDepthAppended.sorted(by: { $0.key < $1.key }) {
                for stmt in decls {
                    if let name = emittedDeclarationName(stmt) {
                        if existingNames.insert(name).inserted {
                            ctx.program.emittedMonoDeclsByDepth[depth, default: []].append(stmt)
                        }
                    } else {
                        ctx.program.emittedMonoDeclsByDepth[depth, default: []].append(stmt)
                    }
                }
            }
        }
        if !warningsAppended.isEmpty || !errorsAppended.isEmpty {
            ctx.program.strictness.appendCachedDiagnostics(warnings: warningsAppended, errors: errorsAppended)
        }
    }

    private func applyScopeChanges(_ changes: LilaTypeScope, to scope: inout LilaTypeScope) {
        scope.variables.merge(changes.variables) { _, new in new }
        scope.functions.merge(changes.functions) { _, new in new }
        scope.functionAliases.merge(changes.functionAliases) { _, new in new }
        scope.structs.merge(changes.structs) { _, new in new }
        scope.unions.merge(changes.unions) { _, new in new }
        scope.objects.merge(changes.objects) { _, new in new }
        scope.newtypes.merge(changes.newtypes) { _, new in new }
        scope.typeAliases.merge(changes.typeAliases) { _, new in new }
        scope.typespecs.merge(changes.typespecs) { _, new in new }
        scope.typespecAliases.merge(changes.typespecAliases) { _, new in new }
        scope.genericAliases.merge(changes.genericAliases) { _, new in new }
        scope.genericFunctionAliases.merge(changes.genericFunctionAliases) { _, new in new }
    }
}

// MARK: - Delta Diff Helpers

private func mapChanges<K: Hashable, V: Equatable>(_ before: [K: V], _ after: [K: V]) -> [K: V]? {
    var changes: [K: V] = [:]
    for (key, value) in after where before[key] != value {
        changes[key] = value
    }
    // Removals are not expected for cacheable checks; refuse to cache if they occur.
    for key in before.keys where after[key] == nil {
        return nil
    }
    return changes
}

private func arraySuffix<V: Equatable>(_ before: [V], _ after: [V]) -> [V]? {
    guard after.count >= before.count else { return nil }
    if before.isEmpty { return after }
    guard Array(after.prefix(before.count)) == before else { return nil }
    return Array(after.dropFirst(before.count))
}

private func emittedMonoSuffix(
    _ before: [Int: [LilaStmt]],
    _ after: [Int: [LilaStmt]]
) -> [Int: [LilaStmt]]? {
    var appended: [Int: [LilaStmt]] = [:]
    for (depth, afterDecls) in after {
        let beforeDecls = before[depth] ?? []
        guard let suffix = arraySuffix(beforeDecls, afterDecls) else { return nil }
        if !suffix.isEmpty {
            appended[depth] = suffix
        }
    }
    return appended
}

func emittedDeclarationName(_ stmt: LilaStmt) -> String? {
    switch stmt {
    case .funcDecl(_, _, _, let name, _, _, _, _, _, _):
        return name
    case .structDecl(_, _, let name, _, _, _, _):
        return name
    case .unionDecl(_, _, let name, _, _, _, _, _, _):
        return name
    case .objectDecl(_, _, _, _, _, let name, _, _, _, _, _, _, _, _, _):
        return name
    case .letDecl(_, let name, _, _):
        return name
    case .letDestructure(_, let pattern, _, _):
        switch pattern {
        case .identifier(let name), .binding(let name), .mutableBinding(let name):
            return name
        default:
            return nil
        }
    case .varDecl(let name, _, _):
        return name
    case .newtypeDecl(_, let name, _, _):
        return name
    case .aliasDecl(_, let name, _):
        return name
    case .aliasTypeDecl(_, let name, _):
        return name
    case .genericAliasDecl(_, let name, _, _):
        return name
    case .typespecDecl(_, let name, _, _, _, _):
        return name
    case .strictnessDirective, .documented, .moduleHeader, .moduleDecl, .openDecl,
         .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
         .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
         .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
         .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
        return nil
    }
}

private func templateStrictnessDeltaChanges(
    before: [String: LilaTypeChecker.TemplateStrictnessAggregate],
    after: [String: LilaTypeChecker.TemplateStrictnessAggregate]
) -> [String: LilaCachedTemplateStrictnessDelta] {
    var result: [String: LilaCachedTemplateStrictnessDelta] = [:]
    for (key, agg) in after {
        let prev = before[key]
        guard prev == nil || prev != agg else { continue }
        let countDelta = agg.specializationCount - (prev?.specializationCount ?? 0)
        let readAdded = agg.readParams.subtracting(prev?.readParams ?? [])
        let mutatedAdded = agg.mutatedParams.subtracting(prev?.mutatedParams ?? [])
        let effectsAdded = agg.usedEffects.subtracting(prev?.usedEffects ?? [])
        let didMutateAdded = agg.didMutateSelf && !(prev?.didMutateSelf ?? false)
        let purityAdded = agg.violatesPurity && !(prev?.violatesPurity ?? false)
        let invokedAdded = agg.invokedEffectAgnosticRequirement
            && !(prev?.invokedEffectAgnosticRequirement ?? false)
        if prev != nil, countDelta == 0, readAdded.isEmpty, mutatedAdded.isEmpty,
           effectsAdded.isEmpty, !didMutateAdded, !purityAdded, !invokedAdded {
            continue
        }
        result[key] = LilaCachedTemplateStrictnessDelta(
            displayName: agg.displayName,
            annotations: agg.annotations,
            level: agg.level,
            isSingleExprBody: agg.isSingleExprBody,
            isExempt: agg.isExempt,
            paramNames: agg.paramNames,
            isMutatingMethod: agg.isMutatingMethod,
            objectName: agg.objectName,
            requiresMutatingViaTypespec: agg.requiresMutatingViaTypespec,
            specializationCountDelta: countDelta,
            readParamsAdded: readAdded,
            mutatedParamsAdded: mutatedAdded,
            didMutateSelfAdded: didMutateAdded,
            usedEffectsAdded: effectsAdded,
            violatesPurityAdded: purityAdded,
            invokedEffectAgnosticRequirementAdded: invokedAdded
        )
    }
    return result
}

/// Pulls pre-existing monomorphized dependencies of a cached unit into its delta
/// so the entry is self-contained even when the dependency was first created by
/// unrelated code earlier in another compilation.
private func bundlePreExistingDependencies(
    into delta: inout LilaCachedCheckDelta,
    after: LilaCheckStateSnapshot
) {
    var referenced = Set<String>()
    var pendingQueue: [String] = []
    func addRefs(_ stmt: LilaStmt) {
        var refs = Set<String>()
        LilaModuleSystem.collectCanonicalRefs(in: stmt, into: &refs)
        for name in refs.sorted() where referenced.insert(name).inserted {
            pendingQueue.append(name)
        }
    }
    for stmts in delta.emittedMonoDeclsByDepthAppended.values {
        for stmt in stmts { addRefs(stmt) }
    }
    for stmt in delta.cachedMonoDeclsChanges.values {
        addRefs(stmt)
    }
    for stmt in delta.loweredFuncDeclsByCanonicalChanges.values {
        addRefs(stmt)
    }
    for stmt in delta.loweredTypeDeclsByCanonicalChanges.values {
        addRefs(stmt)
    }

    var declByName: [String: (depth: Int, stmt: LilaStmt)] = [:]
    for depth in after.emittedMonoDeclsByDepth.keys.sorted() {
        for stmt in after.emittedMonoDeclsByDepth[depth] ?? [] {
            if let name = emittedDeclarationName(stmt), declByName[name] == nil {
                declByName[name] = (depth, stmt)
            }
        }
    }

    var bundledNames = Set<String>()
    var queueIndex = 0
    while queueIndex < pendingQueue.count {
        let name = pendingQueue[queueIndex]
        queueIndex += 1

        func requireIfInProgress(_ name: String) {
            if !delta.requiredInstantiationNames.contains(name) {
                delta.requiredInstantiationNames.append(name)
            }
        }
        if delta.instantiatedObjectsChanges[name] == nil, let def = after.instantiatedObjects[name] {
            if let found = declByName[name] {
                delta.instantiatedObjectsChanges[name] = def
                if delta.cachedMonoDeclsChanges[name] == nil, let mono = after.cachedMonoDecls[name] {
                    delta.cachedMonoDeclsChanges[name] = mono
                    addRefs(mono)
                }
                if bundledNames.insert(name).inserted {
                    addRefs(found.stmt)
                }
            } else {
                requireIfInProgress(name)
            }
        }
        if delta.instantiatedStructsChanges[name] == nil, let def = after.instantiatedStructs[name] {
            if let found = declByName[name] {
                delta.instantiatedStructsChanges[name] = def
                if delta.cachedMonoDeclsChanges[name] == nil, let mono = after.cachedMonoDecls[name] {
                    delta.cachedMonoDeclsChanges[name] = mono
                    addRefs(mono)
                }
                if bundledNames.insert(name).inserted {
                    addRefs(found.stmt)
                }
            } else {
                requireIfInProgress(name)
            }
        }
        if delta.instantiatedUnionsChanges[name] == nil, let def = after.instantiatedUnions[name] {
            if let found = declByName[name] {
                delta.instantiatedUnionsChanges[name] = def
                if delta.cachedMonoDeclsChanges[name] == nil, let mono = after.cachedMonoDecls[name] {
                    delta.cachedMonoDeclsChanges[name] = mono
                    addRefs(mono)
                }
                if bundledNames.insert(name).inserted {
                    addRefs(found.stmt)
                }
            } else {
                requireIfInProgress(name)
            }
        }
        if delta.instantiatedFunctionsChanges[name] == nil, let sig = after.instantiatedFunctions[name] {
            let found = declByName[name]
            if sig.isComptime || found != nil {
                delta.instantiatedFunctionsChanges[name] = sig
                if delta.specializedInvocationParamsChanges[name] == nil,
                   let params = after.specializedInvocationParams[name] {
                    delta.specializedInvocationParamsChanges[name] = params
                }
                if delta.specializedCallerEffectsChanges[name] == nil,
                   let effects = after.specializedCallerEffects[name] {
                    delta.specializedCallerEffectsChanges[name] = effects
                }
                if delta.comptimeFunctionsChanges[name] == nil,
                   let comptimeFn = after.comptimeFunctions[name] {
                    delta.comptimeFunctionsChanges[name] = comptimeFn
                    if let body = comptimeFn.comptimeBody {
                        for stmt in body { addRefs(stmt) }
                    }
                }
                if let found, bundledNames.insert(name).inserted {
                    addRefs(found.stmt)
                }
            } else {
                requireIfInProgress(name)
            }
        }
    }

    guard !bundledNames.isEmpty else { return }
    var merged: [Int: [LilaStmt]] = [:]
    let depths = Set(delta.emittedMonoDeclsByDepthAppended.keys)
        .union(after.emittedMonoDeclsByDepth.keys)
    for depth in depths.sorted() {
        let existing = delta.emittedMonoDeclsByDepthAppended[depth] ?? []
        var names = Set<String>()
        var combined: [LilaStmt] = []
        for stmt in after.emittedMonoDeclsByDepth[depth] ?? [] {
            if let name = emittedDeclarationName(stmt),
               bundledNames.contains(name),
               names.insert(name).inserted {
                combined.append(stmt)
            }
        }
        for stmt in existing {
            if let name = emittedDeclarationName(stmt) {
                if names.insert(name).inserted {
                    combined.append(stmt)
                }
            } else {
                combined.append(stmt)
            }
        }
        if !combined.isEmpty {
            merged[depth] = combined
        }
    }
    delta.emittedMonoDeclsByDepthAppended = merged
}

private func scopeChanges(from before: LilaTypeScope, to after: LilaTypeScope) -> LilaTypeScope? {
    guard let variables = mapChanges(before.variables, after.variables),
          let functions = mapChanges(before.functions, after.functions),
          let functionAliases = mapChanges(before.functionAliases, after.functionAliases),
          let structs = mapChanges(before.structs, after.structs),
          let unions = mapChanges(before.unions, after.unions),
          let objects = mapChanges(before.objects, after.objects),
          let newtypes = mapChanges(before.newtypes, after.newtypes),
          let typeAliases = mapChanges(before.typeAliases, after.typeAliases),
          let typespecs = mapChanges(before.typespecs, after.typespecs),
          let typespecAliases = mapChanges(before.typespecAliases, after.typespecAliases),
          let genericAliases = mapChanges(before.genericAliases, after.genericAliases),
          let genericFunctionAliases = mapChanges(before.genericFunctionAliases, after.genericFunctionAliases)
    else {
        return nil
    }
    var scope = LilaTypeScope()
    scope.variables = variables
    scope.functions = functions
    scope.functionAliases = functionAliases
    scope.structs = structs
    scope.unions = unions
    scope.objects = objects
    scope.newtypes = newtypes
    scope.typeAliases = typeAliases
    scope.typespecs = typespecs
    scope.typespecAliases = typespecAliases
    scope.genericAliases = genericAliases
    scope.genericFunctionAliases = genericFunctionAliases
    return scope
}

// MARK: - Key Helpers

enum LilaCacheKeys {
    static func stdlibSnapshotDependentKey(_ parts: [String]) -> String {
        parts.joined(separator: "|")
    }

    static func fullInvocationDescriptorKey(_ desc: InvocationDescriptor) -> String {
        let args = desc.args.map {
            "\($0.name):\($0.type.mangledName):\($0.access):\($0.isMutable):\($0.isTransferred)"
        }.joined(separator: ",")
        let ann = desc.annotations
        let effects = desc.effectiveEffects
        let effStr: String
        if effects.isPure {
            effStr = "Pure"
        } else if effects.isContained {
            effStr = "Contained"
        } else {
            effStr = effects.names.joined(separator: "+")
        }
        let sideEffectsKey: String
        if let sideEffects = ann.sideEffects {
            sideEffectsKey = "\(sideEffects.rawValue)"
        } else {
            sideEffectsKey = "nil"
        }
        let rawTokensKey: String
        if let tokens = ann.rawSideEffectTokens {
            rawTokensKey = tokens.map(\.rawValue).joined(separator: "+")
        } else {
            rawTokensKey = "nil"
        }
        let forbiddenTokensKey: String
        if let tokens = ann.forbiddenSideEffectTokens {
            forbiddenTokensKey = tokens.map(\.rawValue).joined(separator: "+")
        } else {
            forbiddenTokensKey = "nil"
        }
        let annKey = [
            sideEffectsKey,
            rawTokensKey,
            forbiddenTokensKey,
            LilaStableFingerprint.hash(ann),
        ].joined(separator: "~")
        return [
            desc.targetCanonicalName,
            desc.targetDisplayName,
            args,
            desc.returnType.mangledName,
            effStr,
            desc.containsLocalAccess ? "local" : "nlocal",
            annKey,
        ].joined(separator: ";")
    }

    static func loweredProgramCacheKey(
        files: [LilaParsedFile],
        stdlibSnapshotID: String,
        strictness: LilaStrictnessLevel,
        buildMode: LilaBuildMode,
        mainName: String?,
        mainReturnType: LilaType
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled else { return nil }
        var input = "files=\(files.count)\n"
        for file in files {
            let source = file.source ?? ""
            let name = file.filePath ?? file.name
            input += "\(name.utf8.count):\(name)|\(source.utf8.count):\(source)\n"
        }
        let sourceHash = LilaStableHash.sha256Hex(input)
        return [
            "lowered",
            stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: buildMode),
            strictness.rawValue,
            mainName ?? "<none>",
            mainReturnType.mangledName,
            sourceHash,
        ].joined(separator: "|")
    }

    static func stdlibDeclKey(name: String, ctx: LilaTypeChecker.CheckContext) -> String? {
        guard LilaCompilationCache.shared.isEnabled,
              !ctx.program.stdlibSnapshotID.isEmpty,
              !ctx.program.deferFunctionConstants
        else {
            return nil
        }
        return [
            "decl",
            ctx.program.stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: ctx.program.buildMode),
            ctx.program.entryStrictness.rawValue,
            ctx.callable.strictness.rawValue,
            name,
        ].joined(separator: "|")
    }

    static func typeSpecializationKey(
        baseName: String,
        mangled: String,
        args: [LilaType],
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled,
              !ctx.program.stdlibSnapshotID.isEmpty,
              !ctx.program.deferFunctionConstants
        else {
            return nil
        }
        guard let baseKey = structuralNominalDefKey(baseName, ctx: ctx) else {
            LilaCompilationCache.shared.recordSkippedSpecialization()
            return nil
        }
        var argKeys: [String] = []
        for arg in args {
            guard let argKey = structuralTypeKey(arg, ctx: ctx) else {
                LilaCompilationCache.shared.recordSkippedSpecialization()
                return nil
            }
            argKeys.append(argKey)
        }
        return [
            "type",
            ctx.program.stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: ctx.program.buildMode),
            ctx.callable.strictness.rawValue,
            mangled,
            baseKey,
        ].joined(separator: "|") + "|" + argKeys.joined(separator: "|")
    }

    static func functionSpecializationKey(
        sig: CheckedFunctionSig,
        typeArgs: [LilaType],
        subParams: [LilaParam],
        subRet: LilaType,
        comptimeParamDescriptors: [String: InvocationDescriptor],
        monoName: String,
        ctx: LilaTypeChecker.CheckContext
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled,
              !ctx.program.stdlibSnapshotID.isEmpty,
              !ctx.program.deferFunctionConstants
        else {
            return nil
        }
        guard let baseKey = structuralFunctionDefKey(sig, ctx: ctx) else {
            LilaCompilationCache.shared.recordSkippedSpecialization()
            return nil
        }
        var typeKeys: [String] = []
        for typeArg in typeArgs {
            guard let key = structuralTypeKey(typeArg, ctx: ctx) else {
                LilaCompilationCache.shared.recordSkippedSpecialization()
                return nil
            }
            typeKeys.append("ta:\(key)")
        }
        guard let retKey = structuralTypeKey(subRet, ctx: ctx) else {
            LilaCompilationCache.shared.recordSkippedSpecialization()
            return nil
        }
        typeKeys.append("ret:\(retKey)")
        for param in subParams {
            guard let key = structuralTypeKey(param.type, ctx: ctx) else {
                LilaCompilationCache.shared.recordSkippedSpecialization()
                return nil
            }
            typeKeys.append("p:\(key)")
        }
        var descriptorKeys: [String] = []
        for name in comptimeParamDescriptors.keys.sorted() {
            guard let desc = comptimeParamDescriptors[name] else { return nil }
            guard let targetKey = structuralFunctionDependencyKey(desc.targetCanonicalName, ctx: ctx),
                  let descRetKey = structuralTypeKey(desc.returnType, ctx: ctx)
            else {
                LilaCompilationCache.shared.recordSkippedSpecialization()
                return nil
            }
            var descArgKeys: [String] = []
            for arg in desc.args {
                guard let key = structuralTypeKey(arg.type, ctx: ctx) else {
                    LilaCompilationCache.shared.recordSkippedSpecialization()
                    return nil
                }
                descArgKeys.append(key)
            }
            descriptorKeys.append([
                name,
                fullInvocationDescriptorKey(desc),
                targetKey,
                descRetKey,
                descArgKeys.joined(separator: ","),
            ].joined(separator: "="))
        }
        return [
            "func",
            ctx.program.stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: ctx.program.buildMode),
            ctx.callable.strictness.rawValue,
            monoName,
            baseKey,
            typeKeys.joined(separator: "|"),
            descriptorKeys.joined(separator: "&"),
        ].joined(separator: "|")
    }
}
