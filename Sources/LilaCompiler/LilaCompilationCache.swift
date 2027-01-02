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
    static let schemaVersion = 24
    /// Bump whenever the on-disk envelope/encoding layout changes.
    static let diskFormatVersion = 8

    static let platformName: String = {
        #if os(Linux)
        let os = "linux"
        #elseif os(macOS)
        let os = "macos"
        #elseif os(Windows)
        let os = "windows"
        #else
        let os = "unknown"
        #endif
        #if arch(x86_64)
        return os + "-x86_64"
        #elseif arch(arm64)
        return os + "-arm64"
        #elseif arch(arm)
        return os + "-arm"
        #else
        return os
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

private final class LilaCacheLRUNode<Value> {
    let key: String
    var value: Value
    var prev: LilaCacheLRUNode<Value>?
    var next: LilaCacheLRUNode<Value>?

    init(key: String, value: Value) {
        self.key = key
        self.value = value
    }
}

/// LRU store with O(1) lookup/update/eviction through a doubly linked node list.
private struct LilaCacheLRUStore<Value> {
    var capacity: Int
    private var entries: [String: LilaCacheLRUNode<Value>] = [:]
    private var head: LilaCacheLRUNode<Value>?
    private var tail: LilaCacheLRUNode<Value>?

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var count: Int { entries.count }

    mutating func get(_ key: String) -> Value? {
        guard let node = entries[key] else { return nil }
        moveToFront(node)
        return node.value
    }

    mutating func set(_ key: String, _ value: Value) -> Int {
        if let node = entries[key] {
            node.value = value
            moveToFront(node)
            return 0
        }
        let node = LilaCacheLRUNode(key: key, value: value)
        entries[key] = node
        insertAtFront(node)
        return evictIfNeeded()
    }

    mutating func setCapacity(_ newCapacity: Int) -> Int {
        capacity = max(1, newCapacity)
        return evictIfNeeded()
    }

    mutating func removeAll() {
        for node in entries.values {
            node.prev = nil
            node.next = nil
        }
        entries.removeAll(keepingCapacity: false)
        head = nil
        tail = nil
    }

    mutating func removeValue(forKey key: String) -> Int {
        guard let node = entries.removeValue(forKey: key) else { return 0 }
        detach(node)
        return 1
    }

    func snapshotSorted() -> [(key: String, value: Value)] {
        entries.map { (key: $0.key, value: $0.value.value) }
            .sorted { $0.key < $1.key }
    }

    private mutating func insertAtFront(_ node: LilaCacheLRUNode<Value>) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil { tail = node }
    }

    private mutating func detach(_ node: LilaCacheLRUNode<Value>) {
        if let prev = node.prev {
            prev.next = node.next
        } else if head === node {
            head = node.next
        }
        if let next = node.next {
            next.prev = node.prev
        } else if tail === node {
            tail = node.prev
        }
        node.prev = nil
        node.next = nil
    }

    private mutating func moveToFront(_ node: LilaCacheLRUNode<Value>) {
        guard head !== node else { return }
        detach(node)
        insertAtFront(node)
    }

    private mutating func evictIfNeeded() -> Int {
        var evicted = 0
        while entries.count > capacity, let candidate = tail {
            detach(candidate)
            entries.removeValue(forKey: candidate.key)
            evicted += 1
        }
        return evicted
    }
}

/// Safe as `@unchecked Sendable`: `lock` guards `override` and `current()`
/// returns immutable cache references.
private final class LilaSharedCacheBox: @unchecked Sendable {
    private let lock = NSLock()
    private let base: LilaCompilationCache
    private var override: LilaCompilationCache?

    init(base: LilaCompilationCache) {
        self.base = base
    }

    func current() -> LilaCompilationCache {
        lock.lock()
        let cache = override ?? base
        lock.unlock()
        return cache
    }

    func install(_ cache: LilaCompilationCache) -> LilaCompilationCache? {
        lock.lock()
        let previous = override
        override = cache
        lock.unlock()
        return previous
    }

    func restore(_ previous: LilaCompilationCache?) {
        lock.lock()
        override = previous
        lock.unlock()
    }
}

private func lilaCacheDumpStatsAtExit() {
    let cache = LilaCompilationCache.shared
    if cache.statsDumpOnExit {
        FileHandle.standardError.write(Data((cache.formatStats() + "\n").utf8))
    }
    if cache.keyStatsEnabled {
        let output = cache.formatKeyStats()
        if let path = cache.keyStatsOutputPath {
            do {
                try output.write(toFile: path, atomically: true, encoding: .utf8)
            } catch {
                FileHandle.standardError.write(Data("failed to write key stats: \(error)\n".utf8))
            }
        } else {
            FileHandle.standardError.write(Data(output.utf8))
        }
    }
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
        public var userDeclHits = 0
        public var userDeclMisses = 0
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
        public var irChunkEntries = 0
        public var irChunkHits = 0
        public var irChunkMisses = 0
        public var irChunkFallbacks = 0
        public var irChunkSkipped = 0
        public var cArtifactEntries = 0
        public var cArtifactHits = 0
        public var cArtifactMisses = 0
        public var stdlibHeaderEntries = 0
        public var stdlibDeclEntries = 0
        public var userDeclEntries = 0
        public var typeSpecializationEntries = 0
        public var functionSpecializationEntries = 0
        public var comptimeSelectorHits = 0
        public var comptimeSelectorMisses = 0
        public var comptimeSelectorEntries = 0
        public var comptimePassHits = 0
        public var comptimePassMisses = 0
        public var comptimePassEntries = 0
        public var comptimeDeclHits = 0
        public var comptimeDeclMisses = 0
        public var comptimeDeclEntries = 0
        public var bytecodeHits = 0
        public var bytecodeMisses = 0
        public var bytecodeEntries = 0
        public var checkedProgramHits = 0
        public var checkedProgramMisses = 0
        public var checkedProgramEntries = 0
        public var parsedFileHits = 0
        public var parsedFileMisses = 0
        public var parsedFileEntries = 0

        public init() {}
    }

    public static var shared: LilaCompilationCache { sharedBox.current() }

    private static let sharedBox: LilaSharedCacheBox = {
        let cache = LilaCompilationCache()
        if cache.statsDumpOnExit || cache.keyStatsEnabled {
            atexit(lilaCacheDumpStatsAtExit)
        }
        return LilaSharedCacheBox(base: cache)
    }()

    /// Runs `body` with `cache` installed as `LilaCompilationCache.shared`.
    /// Used by tests that mutate global cache capacity so they do not evict
    /// the process-wide stdlib specialization entries of other tests.
    internal static func withSharedCacheForTesting<T>(
        _ cache: LilaCompilationCache,
        _ body: (LilaCompilationCache) async throws -> T
    ) async rethrows -> T {
        let previous = sharedBox.install(cache)
        defer { sharedBox.restore(previous) }
        return try await body(cache)
    }

    internal struct KeyStat {
        var hits = 0
        var misses = 0
        var stores = 0
    }

    private static func configuredCapacity() -> Int {
        if let raw = ProcessInfo.processInfo.environment["LILA_CACHE_MAX_ENTRIES"],
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return 2048
    }

    private let lock = NSLock()
    private let environmentDisabled: Bool
    private var enabledOverride: Bool? = nil
    private var checkedProgramCacheEnabled = true
    private var stats = Stats()
    private var stdlibResolutionEntries: LilaCacheLRUStore<LilaStdlibResolutionSnapshot>
    private var irModuleEntries: LilaCacheLRUStore<IRModule>
    private var irChunkEntries: LilaCacheLRUStore<PortableIRChunk>
    private var irChunkPlanEntries: LilaCacheLRUStore<LilaCachedIRChunkPlanEntry>
    private var cArtifactEntries: LilaCacheLRUStore<String>
    private var stdlibHeaderEntries: LilaCacheLRUStore<LilaCachedCheckDelta>
    private var stdlibDeclEntries: LilaCacheLRUStore<LilaCachedDeclEntry>
    private var userDeclEntries: LilaCacheLRUStore<LilaCachedDeclEntry>
    private var typeSpecializationEntries: LilaCacheLRUStore<LilaCachedCheckDelta>
    private var functionSpecializationEntries: LilaCacheLRUStore<LilaCachedCheckDelta>
    private var comptimeSelectorEntries: LilaCacheLRUStore<LilaCachedComptimeSelectorResult>
    private var comptimePassEntries: LilaCacheLRUStore<[LilaStmt]>
    private var comptimeDeclEntries: LilaCacheLRUStore<LilaCachedComptimeDeclEntry>
    private var bytecodeModuleEntries: LilaCacheLRUStore<BytecodeModule>
    private var checkedProgramEntries: LilaCacheLRUStore<LilaTypeChecker.CheckedProgram>
    private var parsedFileEntries: LilaCacheLRUStore<LilaCachedParseEntry>
    private var diskStore: LilaDiskCacheStore?
    private var keyStats: [String: KeyStat] = [:]
    fileprivate let statsDumpOnExit: Bool
    fileprivate let keyStatsEnabled: Bool
    fileprivate let keyStatsOutputPath: String?

    public init() {
        let env = ProcessInfo.processInfo.environment
        self.environmentDisabled = env["LILA_DISABLE_CACHE"] == "1" || env["LILA_DISABLE_CACHE"] == "true"
        let capacity = Self.configuredCapacity()
        self.stdlibResolutionEntries = LilaCacheLRUStore(capacity: capacity)
        self.irModuleEntries = LilaCacheLRUStore(capacity: capacity)
        self.irChunkEntries = LilaCacheLRUStore(capacity: capacity)
        self.irChunkPlanEntries = LilaCacheLRUStore(capacity: capacity)
        self.cArtifactEntries = LilaCacheLRUStore(capacity: capacity)
        self.stdlibHeaderEntries = LilaCacheLRUStore(capacity: capacity)
        self.stdlibDeclEntries = LilaCacheLRUStore(capacity: capacity)
        self.userDeclEntries = LilaCacheLRUStore(capacity: capacity)
        self.typeSpecializationEntries = LilaCacheLRUStore(capacity: capacity)
        self.functionSpecializationEntries = LilaCacheLRUStore(capacity: capacity)
        self.comptimeSelectorEntries = LilaCacheLRUStore(capacity: capacity)
        self.comptimePassEntries = LilaCacheLRUStore(capacity: capacity)
        self.comptimeDeclEntries = LilaCacheLRUStore(capacity: capacity)
        self.bytecodeModuleEntries = LilaCacheLRUStore(capacity: capacity)
        self.checkedProgramEntries = LilaCacheLRUStore(capacity: min(capacity, 32))
        self.parsedFileEntries = LilaCacheLRUStore(capacity: min(capacity, 64))
        let statsDump = env["LILA_CACHE_STATS"]
        self.statsDumpOnExit = statsDump == "1" || statsDump == "true"
        let keyStatsDump = env["LILA_CACHE_KEY_STATS"]
        self.keyStatsEnabled = keyStatsDump == "1" || keyStatsDump == "true"
        self.keyStatsOutputPath = env["LILA_CACHE_KEY_STATS_PATH"]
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
        return override ?? !environmentDisabled
    }

    public func setEnabled(_ enabled: Bool) {
        lock.lock()
        enabledOverride = enabled
        lock.unlock()
    }

    /// Enables/disables the whole-program checked/lowered snapshot cache. Used
    /// by cache tests that specifically exercise declaration/specialization
    /// tiers, and available for diagnostic isolation.
    internal func setCheckedProgramCacheEnabled(_ enabled: Bool) {
        lock.lock()
        checkedProgramCacheEnabled = enabled
        lock.unlock()
    }

    internal var isCheckedProgramCacheEnabled: Bool {
        lock.lock()
        let value = checkedProgramCacheEnabled
        lock.unlock()
        return value
    }

    /// Clears per-program/user-owned caches while preserving immutable
    /// stdlib-derived snapshots (resolution, header, declaration/specialization
    /// and stdlib comptime rewrite caches). Used by tests and REPL reset paths
    /// that need fresh user/artifact state without rebuilding the stdlib
    /// frontend from scratch.
    public func resetUserCaches(
        clearStdlibResolution: Bool = false,
        clearStdlibHeader: Bool = false
    ) {
        lock.lock()
        if clearStdlibResolution {
            stdlibResolutionEntries.removeAll()
        }
        if clearStdlibHeader {
            stdlibHeaderEntries.removeAll()
        }
        irModuleEntries.removeAll()
        irChunkEntries.removeAll()
        irChunkPlanEntries.removeAll()
        cArtifactEntries.removeAll()
        userDeclEntries.removeAll()
        comptimeSelectorEntries.removeAll()
        comptimePassEntries.removeAll()
        bytecodeModuleEntries.removeAll()
        checkedProgramEntries.removeAll()
        parsedFileEntries.removeAll()
        stats = Stats()
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        stdlibResolutionEntries.removeAll()
        irModuleEntries.removeAll()
        irChunkEntries.removeAll()
        irChunkPlanEntries.removeAll()
        cArtifactEntries.removeAll()
        stdlibHeaderEntries.removeAll()
        stdlibDeclEntries.removeAll()
        userDeclEntries.removeAll()
        typeSpecializationEntries.removeAll()
        functionSpecializationEntries.removeAll()
        comptimeSelectorEntries.removeAll()
        comptimePassEntries.removeAll()
        comptimeDeclEntries.removeAll()
        bytecodeModuleEntries.removeAll()
        checkedProgramEntries.removeAll()
        parsedFileEntries.removeAll()
        stats = Stats()
        lock.unlock()
    }

    /// Adjusts the per-bucket entry capacity (also useful for eviction tests).
    public func setMaxEntries(_ maxEntries: Int) {
        lock.lock()
        stats.evictions += stdlibResolutionEntries.setCapacity(maxEntries)
        stats.evictions += irModuleEntries.setCapacity(maxEntries)
        stats.evictions += irChunkEntries.setCapacity(maxEntries)
        stats.evictions += irChunkPlanEntries.setCapacity(maxEntries)
        stats.evictions += cArtifactEntries.setCapacity(maxEntries)
        stats.evictions += stdlibHeaderEntries.setCapacity(maxEntries)
        stats.evictions += stdlibDeclEntries.setCapacity(maxEntries)
        stats.evictions += userDeclEntries.setCapacity(maxEntries)
        stats.evictions += typeSpecializationEntries.setCapacity(maxEntries)
        stats.evictions += functionSpecializationEntries.setCapacity(maxEntries)
        stats.evictions += comptimeSelectorEntries.setCapacity(maxEntries)
        stats.evictions += comptimePassEntries.setCapacity(maxEntries)
        stats.evictions += comptimeDeclEntries.setCapacity(maxEntries)
        stats.evictions += bytecodeModuleEntries.setCapacity(maxEntries)
        stats.evictions += checkedProgramEntries.setCapacity(min(maxEntries, 32))
        stats.evictions += parsedFileEntries.setCapacity(min(maxEntries, 64))
        lock.unlock()
    }

    public func snapshotStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        var result = stats
        result.stdlibResolutionEntries = stdlibResolutionEntries.count
        result.irModuleEntries = irModuleEntries.count
        result.irChunkEntries = irChunkEntries.count
        result.cArtifactEntries = cArtifactEntries.count
        result.stdlibHeaderEntries = stdlibHeaderEntries.count
        result.stdlibDeclEntries = stdlibDeclEntries.count
        result.userDeclEntries = userDeclEntries.count
        result.typeSpecializationEntries = typeSpecializationEntries.count
        result.functionSpecializationEntries = functionSpecializationEntries.count
        result.comptimeSelectorEntries = comptimeSelectorEntries.count
        result.comptimePassEntries = comptimePassEntries.count
        result.comptimeDeclEntries = comptimeDeclEntries.count
        result.bytecodeEntries = bytecodeModuleEntries.count
        result.checkedProgramEntries = checkedProgramEntries.count
        result.parsedFileEntries = parsedFileEntries.count
        return result
    }

    public func formatStats() -> String {
        let s = snapshotStats()
        return """
        cache_stats stdlib_resolution_hits=\(s.stdlibResolutionHits) stdlib_resolution_misses=\(s.stdlibResolutionMisses) ir_hits=\(s.irModuleHits) ir_misses=\(s.irModuleMisses) ir_chunk_hits=\(s.irChunkHits) ir_chunk_misses=\(s.irChunkMisses) ir_chunk_fallbacks=\(s.irChunkFallbacks) ir_chunk_skipped=\(s.irChunkSkipped) c_hits=\(s.cArtifactHits) c_misses=\(s.cArtifactMisses) stdlib_header_hits=\(s.stdlibHeaderHits) stdlib_header_misses=\(s.stdlibHeaderMisses) stdlib_decl_hits=\(s.stdlibDeclHits) stdlib_decl_misses=\(s.stdlibDeclMisses) user_decl_hits=\(s.userDeclHits) user_decl_misses=\(s.userDeclMisses) type_hits=\(s.typeSpecializationHits) type_misses=\(s.typeSpecializationMisses) func_hits=\(s.functionSpecializationHits) func_misses=\(s.functionSpecializationMisses) skipped=\(s.skippedSpecializations) comptime_selector_hits=\(s.comptimeSelectorHits) comptime_selector_misses=\(s.comptimeSelectorMisses) comptime_pass_hits=\(s.comptimePassHits) comptime_pass_misses=\(s.comptimePassMisses) comptime_decl_hits=\(s.comptimeDeclHits) comptime_decl_misses=\(s.comptimeDeclMisses) bytecode_hits=\(s.bytecodeHits) bytecode_misses=\(s.bytecodeMisses) evictions=\(s.evictions) disk_hits=\(s.diskHits) disk_misses=\(s.diskMisses) disk_corrupt=\(s.diskCorrupt) disk_write_failures=\(s.diskWriteFailures) checked_program_hits=\(s.checkedProgramHits) checked_program_misses=\(s.checkedProgramMisses) parsed_file_hits=\(s.parsedFileHits) parsed_file_misses=\(s.parsedFileMisses) entries=(resolution:\(s.stdlibResolutionEntries),ir:\(s.irModuleEntries),ir_chunk:\(s.irChunkEntries),c:\(s.cArtifactEntries),header:\(s.stdlibHeaderEntries),decl:\(s.stdlibDeclEntries),userDecl:\(s.userDeclEntries),type:\(s.typeSpecializationEntries),func:\(s.functionSpecializationEntries),comptimeSelector:\(s.comptimeSelectorEntries),comptimePass:\(s.comptimePassEntries),comptimeDecl:\(s.comptimeDeclEntries),bytecode:\(s.bytecodeEntries),checkedProgram:\(s.checkedProgramEntries),parsedFile:\(s.parsedFileEntries))
        """
    }

    // MARK: Record Access

    internal func lookupIRModule(key: String) -> IRModule? {
        guard isEnabled else { return nil }
        lock.lock()
        if let module = irModuleEntries.get(key) {
            stats.irModuleHits += 1
            lock.unlock()
            return module
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheIRModuleDTO.self, tier: .irModule, key: key) {
            case .hit(let dto):
                let module = dto.toModel()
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
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += irModuleEntries.set(key, module)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(module.toCacheDTO(), tier: .irModule, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupIRChunk(key: String) -> PortableIRChunk? {
        guard isEnabled else { return nil }
        lock.lock()
        if let chunk = irChunkEntries.get(key) {
            stats.irChunkHits += 1
            lock.unlock()
            return chunk
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCachePortableIRChunkDTO.self, tier: .irChunk, key: key) {
            case .hit(let dto):
                let chunk = dto.toModel()
                lock.lock()
                stats.irChunkHits += 1
                stats.diskHits += 1
                stats.evictions += irChunkEntries.set(key, chunk)
                lock.unlock()
                return chunk
            case .corrupt:
                recordDiskCorrupt(counter: \.irChunkMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.irChunkMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeIRChunk(key: String, chunk: PortableIRChunk) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += irChunkEntries.set(key, chunk)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(chunk.toCacheDTO(), tier: .irChunk, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func removeIRChunk(key: String) {
        lock.lock()
        _ = irChunkEntries.removeValue(forKey: key)
        lock.unlock()
    }

    internal func recordIRChunkFallback() {
        lock.lock()
        stats.irChunkFallbacks += 1
        lock.unlock()
    }

    internal func recordIRChunkSkipped() {
        lock.lock()
        stats.irChunkSkipped += 1
        lock.unlock()
    }

    internal func allIRChunksForTesting() -> [PortableIRChunk] {
        lock.lock()
        defer { lock.unlock() }
        return irChunkEntries.snapshotSorted().map(\.value)
    }

    internal func lookupIRChunkPlan(key: String) -> LilaCachedIRChunkPlanEntry? {
        guard isEnabled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return irChunkPlanEntries.get(key)
    }

    internal func storeIRChunkPlan(key: String, entry: LilaCachedIRChunkPlanEntry) {
        guard isEnabled else { return }
        lock.lock()
        _ = irChunkPlanEntries.set(key, entry)
        lock.unlock()
    }

    internal func lookupCArtifact(key: String) -> String? {
        guard isEnabled else { return nil }
        lock.lock()
        if let artifact = cArtifactEntries.get(key) {
            stats.cArtifactHits += 1
            lock.unlock()
            return artifact
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheCArtifactDTO.self, tier: .cArtifact, key: key) {
            case .hit(let dto):
                let artifact = dto.source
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
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += cArtifactEntries.set(key, artifact)
        lock.unlock()
        guard isEnabled, let currentDisk = currentDiskStore() else { return }
        if !currentDisk.store(LilaCacheCArtifactDTO(source: artifact), tier: .cArtifact, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupStdlibResolution(snapshotID: String) -> LilaStdlibResolutionSnapshot? {
        guard isEnabled else { return nil }
        lock.lock()
        if let snapshot = stdlibResolutionEntries.get(snapshotID) {
            stats.stdlibResolutionHits += 1
            lock.unlock()
            return snapshot
        }
        lock.unlock()
        let diskKey = "resolution|\(LilaCacheConfig.platformName)|\(snapshotID)"
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheLilaStdlibResolutionSnapshotDTO.self, tier: .stdlibResolution, key: diskKey) {
            case .hit(let dto):
                let snapshot = dto.toModel()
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
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += stdlibResolutionEntries.set(snapshotID, snapshot)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        let diskKey = "resolution|\(LilaCacheConfig.platformName)|\(snapshotID)"
        if !disk.store(snapshot.toCacheDTO(), tier: .stdlibResolution, key: diskKey) {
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
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = stdlibHeaderEntries.get(snapshotID) {
            stats.stdlibHeaderHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        let diskKey = "\(LilaCacheConfig.platformName)|\(snapshotID)"
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheLilaCachedCheckDeltaDTO.self, tier: .stdlibHeader, key: diskKey) {
            case .hit(let dto):
                let entry = dto.toModel()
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
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += stdlibHeaderEntries.set(snapshotID, delta)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        let diskKey = "\(LilaCacheConfig.platformName)|\(snapshotID)"
        guard let dto = delta.makePersistableCacheDTO() else {
            recordDiskWriteFailure()
            return
        }
        if !disk.store(dto, tier: .stdlibHeader, key: diskKey) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupStdlibDecl(key: String) -> LilaCachedDeclEntry? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = stdlibDeclEntries.get(key) {
            stats.stdlibDeclHits += 1
            if keyStatsEnabled { recordKeyHit(key) }
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheLilaCachedDeclEntryDTO.self, tier: .stdlibDecl, key: key) {
            case .hit(let dto):
                let entry = dto.toModel()
                lock.lock()
                stats.stdlibDeclHits += 1
                stats.diskHits += 1
                stats.evictions += stdlibDeclEntries.set(key, entry)
                if keyStatsEnabled { recordKeyHit(key) }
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
        if keyStatsEnabled { recordKeyMiss(key) }
        lock.unlock()
        return nil
    }

    private func recordKeyHit(_ key: String) {
        guard keyStatsEnabled else { return }
        keyStats[key, default: KeyStat()].hits += 1
    }

    private func recordKeyMiss(_ key: String) {
        guard keyStatsEnabled else { return }
        keyStats[key, default: KeyStat()].misses += 1
    }

    private func recordKeyStore(_ key: String) {
        guard keyStatsEnabled else { return }
        keyStats[key, default: KeyStat()].stores += 1
    }

    public func formatKeyStats() -> String {
        lock.lock()
        let snapshot = keyStats
        lock.unlock()
        var lines = ["key\tlookups\tmisses\tstores\thits"]
        for key in snapshot.keys.sorted() {
            guard let stat = snapshot[key] else { continue }
            lines.append("\(key)\t\(stat.hits + stat.misses)\t\(stat.misses)\t\(stat.stores)\t\(stat.hits)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    internal func storeStdlibDecl(key: String, entry: LilaCachedDeclEntry) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += stdlibDeclEntries.set(key, entry)
        if keyStatsEnabled { recordKeyStore(key) }
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        guard let dto = entry.makePersistableCacheDTO() else {
            recordDiskWriteFailure()
            return
        }
        if !disk.store(dto, tier: .stdlibDecl, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupUserDecl(key: String) -> LilaCachedDeclEntry? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = userDeclEntries.get(key) {
            stats.userDeclHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheLilaCachedDeclEntryDTO.self, tier: .userDecl, key: key) {
            case .hit(let dto):
                let entry = dto.toModel()
                lock.lock()
                stats.userDeclHits += 1
                stats.diskHits += 1
                stats.evictions += userDeclEntries.set(key, entry)
                lock.unlock()
                return entry
            case .corrupt:
                recordDiskCorrupt(counter: \.userDeclMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.userDeclMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeUserDecl(key: String, entry: LilaCachedDeclEntry) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += userDeclEntries.set(key, entry)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        guard let dto = entry.makePersistableCacheDTO() else {
            recordDiskWriteFailure()
            return
        }
        if !disk.store(dto, tier: .userDecl, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func recordSkippedSpecialization() {
        lock.lock()
        stats.skippedSpecializations += 1
        lock.unlock()
    }

    internal func lookupTypeSpecialization(key: String) -> LilaCachedCheckDelta? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = typeSpecializationEntries.get(key) {
            stats.typeSpecializationHits += 1
            if keyStatsEnabled { recordKeyHit(key) }
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheLilaCachedCheckDeltaDTO.self, tier: .typeSpecialization, key: key) {
            case .hit(let dto):
                let entry = dto.toModel()
                lock.lock()
                stats.typeSpecializationHits += 1
                stats.diskHits += 1
                stats.evictions += typeSpecializationEntries.set(key, entry)
                if keyStatsEnabled { recordKeyHit(key) }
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
        if keyStatsEnabled { recordKeyMiss(key) }
        lock.unlock()
        return nil
    }

    internal func storeTypeSpecialization(key: String, delta: LilaCachedCheckDelta) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += typeSpecializationEntries.set(key, delta)
        if keyStatsEnabled { recordKeyStore(key) }
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        guard let dto = delta.makePersistableCacheDTO() else {
            recordDiskWriteFailure()
            return
        }
        if !disk.store(dto, tier: .typeSpecialization, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupFunctionSpecialization(key: String) -> LilaCachedCheckDelta? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = functionSpecializationEntries.get(key) {
            stats.functionSpecializationHits += 1
            if keyStatsEnabled { recordKeyHit(key) }
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheLilaCachedCheckDeltaDTO.self, tier: .functionSpecialization, key: key) {
            case .hit(let dto):
                let entry = dto.toModel()
                lock.lock()
                stats.functionSpecializationHits += 1
                stats.diskHits += 1
                stats.evictions += functionSpecializationEntries.set(key, entry)
                if keyStatsEnabled { recordKeyHit(key) }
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
        if keyStatsEnabled { recordKeyMiss(key) }
        lock.unlock()
        return nil
    }

    internal func storeFunctionSpecialization(key: String, delta: LilaCachedCheckDelta) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += functionSpecializationEntries.set(key, delta)
        if keyStatsEnabled { recordKeyStore(key) }
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        guard let dto = delta.makePersistableCacheDTO() else {
            recordDiskWriteFailure()
            return
        }
        if !disk.store(dto, tier: .functionSpecialization, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupComptimeSelector(key: String) -> LilaCachedComptimeSelectorResult? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = comptimeSelectorEntries.get(key) {
            stats.comptimeSelectorHits += 1
            lock.unlock()
            return entry
        }
        stats.comptimeSelectorMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeComptimeSelector(key: String, result: LilaCachedComptimeSelectorResult) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += comptimeSelectorEntries.set(key, result)
        lock.unlock()
    }

    internal func lookupComptimePass(key: String) -> [LilaStmt]? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = comptimePassEntries.get(key) {
            stats.comptimePassHits += 1
            lock.unlock()
            return entry
        }
        stats.comptimePassMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeComptimePass(key: String, statements: [LilaStmt]) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += comptimePassEntries.set(key, statements)
        lock.unlock()
    }

    internal func lookupComptimeDecl(key: String) -> LilaCachedComptimeDeclEntry? {
        guard isEnabled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let entry = comptimeDeclEntries.get(key) {
            stats.comptimeDeclHits += 1
            return entry
        }
        stats.comptimeDeclMisses += 1
        return nil
    }

    internal func storeComptimeDecl(key: String, entry: LilaCachedComptimeDeclEntry) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += comptimeDeclEntries.set(key, entry)
        lock.unlock()
    }

    internal func lookupBytecodeModule(key: String) -> BytecodeModule? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = bytecodeModuleEntries.get(key) {
            stats.bytecodeHits += 1
            lock.unlock()
            return entry
        }
        lock.unlock()
        if isEnabled, let disk = currentDiskStore() {
            switch disk.load(LilaCacheBytecodeModuleDTO.self, tier: .bytecodeModule, key: key) {
            case .hit(let dto):
                let module = dto.toModel()
                lock.lock()
                stats.bytecodeHits += 1
                stats.diskHits += 1
                stats.evictions += bytecodeModuleEntries.set(key, module)
                lock.unlock()
                return module
            case .corrupt:
                recordDiskCorrupt(counter: \.bytecodeMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.bytecodeMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeBytecodeModule(key: String, module: BytecodeModule) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += bytecodeModuleEntries.set(key, module)
        lock.unlock()
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(module.toCacheDTO(), tier: .bytecodeModule, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupCheckedProgram(key: String) -> LilaTypeChecker.CheckedProgram? {
        guard isEnabled, isCheckedProgramCacheEnabled else { return nil }
        lock.lock()
        if let program = checkedProgramEntries.get(key) {
            stats.checkedProgramHits += 1
            lock.unlock()
            return program
        }
        lock.unlock()
        if let disk = currentDiskStore() {
            switch disk.load(LilaCacheCheckedProgramDTO.self, tier: .checkedProgram, key: key) {
            case .hit(let dto):
                let program = dto.toModel()
                lock.lock()
                stats.checkedProgramHits += 1
                stats.diskHits += 1
                stats.evictions += checkedProgramEntries.set(key, program)
                lock.unlock()
                return program
            case .corrupt:
                recordDiskCorrupt(counter: \.checkedProgramMisses)
                return nil
            case .miss:
                lock.lock()
                stats.diskMisses += 1
                lock.unlock()
            }
        }
        lock.lock()
        stats.checkedProgramMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeCheckedProgram(key: String, program: LilaTypeChecker.CheckedProgram) {
        guard isEnabled, isCheckedProgramCacheEnabled else { return }
        lock.lock()
        stats.evictions += checkedProgramEntries.set(key, program)
        lock.unlock()
        guard let disk = currentDiskStore() else { return }
        if !disk.store(program.toCacheDTO(), tier: .checkedProgram, key: key) {
            recordDiskWriteFailure()
        }
    }

    internal func lookupParsedFile(key: String, source: String) -> LilaCachedParseResult? {
        guard isEnabled else { return nil }
        lock.lock()
        if let entry = parsedFileEntries.get(key), entry.source == source {
            stats.parsedFileHits += 1
            lock.unlock()
            return entry.result
        }
        stats.parsedFileMisses += 1
        lock.unlock()
        return nil
    }

    internal func storeParsedFile(key: String, source: String, result: LilaCachedParseResult) {
        guard isEnabled else { return }
        lock.lock()
        stats.evictions += parsedFileEntries.set(key, LilaCachedParseEntry(source: source, result: result))
        lock.unlock()
    }

    internal func lookupParsedFileFromDisk(key: String) -> LilaCacheParsedFileDTO? {
        guard isEnabled, let disk = currentDiskStore() else { return nil }
        switch disk.load(LilaCacheParsedFileDTO.self, tier: .parsedFile, key: key) {
        case .hit(let dto):
            lock.lock()
            stats.parsedFileHits += 1
            stats.diskHits += 1
            lock.unlock()
            return dto
        case .corrupt:
            recordDiskCorrupt(counter: \.parsedFileMisses)
            return nil
        case .miss:
            lock.lock()
            stats.diskMisses += 1
            lock.unlock()
            return nil
        }
    }

    internal func storeParsedFileToDisk(key: String, dto: LilaCacheParsedFileDTO) {
        guard isEnabled, let disk = currentDiskStore() else { return }
        if !disk.store(dto, tier: .parsedFile, key: key) {
            recordDiskWriteFailure()
        }
    }
}

struct LilaCachedDeclEntry: Sendable {
    let loweredStmt: LilaStmt?
    let delta: LilaCachedCheckDelta
}

struct LilaCachedComptimeDeclEntry: Sendable {
    let rewrittenStmt: LilaStmt?
}

struct LilaCachedIRChunkPlanEntry: Sendable {
    let digest: String
    let references: [String]
}


// MARK: - Cacheable Check State Snapshot & Delta

/// Additive per-template strictness delta so replaying a cached specialization
/// combines with specializations recorded by the current compilation.
struct LilaCachedTemplateStrictnessDelta: Equatable, Sendable {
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
    let sawAdaptingOperationAdded: Bool
}

/// Immutable, replayable delta between two state snapshots, built by
/// `LilaCheckStateJournal` from journaled mutation records.
struct LilaCachedCheckDelta: Sendable {
    var rootScopeChanges: LilaTypeScope?
    var nextUniqueIDMinimum: Int
    var instantiatedStructsChanges: [String: CheckedStructDef] = [:]
    var instantiatedUnionsChanges: [String: CheckedUnionDef] = [:]
    var instantiatedObjectsChanges: [String: CheckedObjectDef] = [:]
    var localNominalUnionsChanges: [String: CheckedUnionDef] = [:]
    var localNominalObjectsChanges: [String: CheckedObjectDef] = [:]
    var methodReferenceSignaturesChanges: [String: CheckedFunctionSig] = [:]
    var typespecDefaultHelpersChanges: [String: CheckedDefaultMethod] = [:]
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
    var adaptsSummariesChanges: [String: LilaAdaptsSummary] = [:]
    var loweredFuncDeclsByCanonicalChanges: [String: LilaStmt] = [:]
    var loweredTypeDeclsByCanonicalChanges: [String: LilaStmt] = [:]
    var topLevelLetComptimeInfoChanges: [String: LilaTypeChecker.TopLevelLetComptimeInfo] = [:]
    var whereLetComptimeDeclsChanges: [String: LilaStmt] = [:]
    var templateStrictnessAggregatesChanges: [String: LilaCachedTemplateStrictnessDelta] = [:]
    var templateStrictnessOrderAppended: [String] = []
    var emittedMonoDeclsByDepthAppended: [Int: [LilaStmt]] = [:]
    var genericMethodLoweredByOwnerChanges: [String: [String: LilaObjectMethod]] = [:]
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

    /// Materializes the header root scope on top of a fresh environment's
    /// built-in declarations. Callers cache this and assign it wholesale via
    /// copy-on-write instead of replaying every header dictionary per compile.
    func preparedRootScope() -> LilaTypeScope {
        var scope = LilaTypeEnv().scopes[0]
        if let scopeChanges = rootScopeChanges {
            applyScopeChanges(scopeChanges, to: &scope)
        }
        return scope
    }

    func apply(to ctx: inout LilaTypeChecker.CheckContext, applyRootScope: Bool = true) {
        if applyRootScope, let scopeChanges = rootScopeChanges {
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
        if !localNominalUnionsChanges.isEmpty {
            ctx.program.env.localNominalUnions.merge(localNominalUnionsChanges) { _, new in new }
        }
        if !localNominalObjectsChanges.isEmpty {
            ctx.program.env.localNominalObjects.merge(localNominalObjectsChanges) { _, new in new }
        }
        if !methodReferenceSignaturesChanges.isEmpty {
            ctx.program.env.methodReferenceSignatures.merge(methodReferenceSignaturesChanges) { _, new in new }
        }
        if !typespecDefaultHelpersChanges.isEmpty {
            ctx.program.env.typespecDefaultHelpers.merge(typespecDefaultHelpersChanges) { _, new in new }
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
        if !adaptsSummariesChanges.isEmpty {
            ctx.program.adaptsSummaries.merge(adaptsSummariesChanges) { _, new in new }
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
                    requiresMutatingViaTypespec: delta.requiresMutatingViaTypespec,
                    allowedWarnings: delta.annotations.allowedWarnings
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
            aggregate.sawAdaptingOperation = aggregate.sawAdaptingOperation
                || delta.sawAdaptingOperationAdded
            ctx.program.templateStrictnessAggregates[key] = aggregate
        }
        if !templateStrictnessOrderAppended.isEmpty {
            let existingKeys = Set(ctx.program.templateStrictnessOrder)
            for key in templateStrictnessOrderAppended where !existingKeys.contains(key) {
                ctx.program.templateStrictnessOrder.append(key)
            }
        }
        if !genericMethodLoweredByOwnerChanges.isEmpty {
            for owner in genericMethodLoweredByOwnerChanges.keys.sorted() {
                let additions = genericMethodLoweredByOwnerChanges[owner] ?? [:]
                var methods = ctx.program.genericMethodLoweredByOwner[owner] ?? [:]
                for name in additions.keys.sorted() {
                    if let method = additions[name] {
                        methods[name] = method
                    }
                }
                ctx.program.genericMethodLoweredByOwner[owner] = methods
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
    case .strictnessDirective, .documented, .allowWarnings, .moduleHeader, .moduleDecl, .openDecl,
         .assignment, .memberAssignment, .subscriptAssignment, .ifElse, .whileLoop,
         .forLoop, .forRangeLoop, .forEachLoop, .forEachPatternLoop, .breakStmt,
         .continueStmt, .returnStmt, .block, .matchStmt, .comptimeBlock,
         .comptimeIf, .comptimeMatch, .closureDecl, .stmtWithWhere, .expr:
        return nil
    }
}

/// Pulls pre-existing monomorphized dependencies of a cached unit into its delta
/// so the entry is self-contained even when the dependency was first created by
/// unrelated code earlier in another compilation.
func bundlePreExistingDependencies(
    into delta: inout LilaCachedCheckDelta,
    program: LilaTypeChecker.ProgramCheckState
) {
    let env = program.env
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
    for methods in delta.genericMethodLoweredByOwnerChanges.values {
        for name in methods.keys.sorted() {
            guard let method = methods[name] else { continue }
            addRefs(.funcDecl(
                visibility: method.visibility,
                annotations: method.annotations,
                isComptime: false,
                name: method.name,
                typeParams: method.typeParams,
                params: method.params,
                returnType: method.returnType,
                isSingleExprBody: method.isSingleExprBody,
                body: method.body,
                whereDecls: method.whereDecls
            ))
        }
    }

    guard !pendingQueue.isEmpty else { return }
    var declByName: [String: (depth: Int, stmt: LilaStmt)] = [:]
    for depth in program.emittedMonoDeclsByDepth.keys.sorted() {
        for stmt in program.emittedMonoDeclsByDepth[depth] ?? [] {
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
        if delta.instantiatedObjectsChanges[name] == nil, let def = env.instantiatedObjects[name] {
            if let found = declByName[name] {
                delta.instantiatedObjectsChanges[name] = def
                if delta.cachedMonoDeclsChanges[name] == nil, let mono = env.cachedMonoDecls[name] {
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
        if delta.instantiatedStructsChanges[name] == nil, let def = env.instantiatedStructs[name] {
            if let found = declByName[name] {
                delta.instantiatedStructsChanges[name] = def
                if delta.cachedMonoDeclsChanges[name] == nil, let mono = env.cachedMonoDecls[name] {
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
        if delta.instantiatedUnionsChanges[name] == nil, let def = env.instantiatedUnions[name] {
            if let found = declByName[name] {
                delta.instantiatedUnionsChanges[name] = def
                if delta.cachedMonoDeclsChanges[name] == nil, let mono = env.cachedMonoDecls[name] {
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
        if delta.instantiatedFunctionsChanges[name] == nil, let sig = env.instantiatedFunctions[name] {
            let found = declByName[name]
            if sig.isComptime || found != nil {
                delta.instantiatedFunctionsChanges[name] = sig
                if delta.specializedInvocationParamsChanges[name] == nil,
                   let params = env.specializedInvocationParams[name] {
                    delta.specializedInvocationParamsChanges[name] = params
                }
                if delta.specializedCallerEffectsChanges[name] == nil,
                   let effects = env.specializedCallerEffects[name] {
                    delta.specializedCallerEffectsChanges[name] = effects
                }
                if delta.comptimeFunctionsChanges[name] == nil,
                   let comptimeFn = env.comptimeFunctions[name] {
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
        .union(program.emittedMonoDeclsByDepth.keys)
    for depth in depths.sorted() {
        let existing = delta.emittedMonoDeclsByDepthAppended[depth] ?? []
        var names = Set<String>()
        var combined: [LilaStmt] = []
        for stmt in program.emittedMonoDeclsByDepth[depth] ?? [] {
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

    static func sourceContentHash(files: [LilaParsedFile]) -> String {
        var hasher = LilaSHA256Hasher()
        hasher.update("files=")
        hasher.update(String(files.count))
        hasher.update("\n")
        for file in files {
            let source = file.source ?? ""
            let name = file.filePath ?? file.name
            hasher.update(String(name.utf8.count))
            hasher.update(":")
            hasher.update(name)
            hasher.update("|")
            hasher.update(String(source.utf8.count))
            hasher.update(":")
            hasher.update(source)
            hasher.update("\n")
        }
        return hasher.finalizeHex()
    }

    static func loweredProgramCacheKey(
        files: [LilaParsedFile],
        stdlibSnapshotID: String,
        strictness: LilaStrictnessLevel,
        buildMode: LilaBuildMode,
        mainName: String?,
        mainReturnType: LilaType,
        sourceHash: String? = nil
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled else { return nil }
        return [
            "lowered",
            stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: buildMode),
            strictness.rawValue,
            mainName ?? "<none>",
            mainReturnType.mangledName,
            sourceHash ?? sourceContentHash(files: files),
        ].joined(separator: "|")
    }

    static func comptimeMemoIdentity(
        files: [LilaParsedFile],
        stdlibSnapshotID: String,
        strictness: LilaStrictnessLevel,
        buildMode: LilaBuildMode,
        sourceHash: String? = nil
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled else { return nil }
        return [
            "comptime",
            stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: buildMode),
            strictness.rawValue,
            sourceHash ?? sourceContentHash(files: files),
        ].joined(separator: "|")
    }

    static func checkedProgramKey(
        sourceHash: String,
        stdlibSnapshotID: String,
        strictness: LilaStrictnessLevel,
        buildMode: LilaBuildMode,
        requireEntryFile: Bool,
        sourceRoot: String?,
        stdlibPath: String?
    ) -> String? {
        guard LilaCompilationCache.shared.isEnabled else { return nil }
        return [
            "checked",
            stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: buildMode),
            strictness.rawValue,
            requireEntryFile ? "entry" : "lib",
            sourceRoot ?? "",
            stdlibPath ?? "",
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
        trackedCallerEffects: LilaEffectSet? = nil,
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
        let callerEffKey: String
        if let eff = trackedCallerEffects {
            callerEffKey = "callerEff:\(eff.names.sorted().joined(separator: ","))"
        } else {
            callerEffKey = "callerEff:-"
        }
        return [
            "func",
            ctx.program.stdlibSnapshotID,
            LilaCacheConfig.buildKey(for: ctx.program.buildMode),
            ctx.callable.strictness.rawValue,
            monoName,
            callerEffKey,
            baseKey,
            typeKeys.joined(separator: "|"),
            descriptorKeys.joined(separator: "&"),
        ].joined(separator: "|")
    }
}
