// LilaModuleLoader.swift
//
// Discovers and loads LILA standard library modules for `import` declarations.

import Foundation

public enum LilaModuleLoader {
    /// Locates the `LilaStandardLibrary` directory.
    public static func locateStandardLibrary(explicitPath: String? = nil) -> URL? {
        let fm = FileManager.default

        func isValidStdlib(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }

        if let explicitPath, !explicitPath.isEmpty {
            let url = URL(fileURLWithPath: explicitPath)
            if isValidStdlib(url) { return url }
        }

        if let envPath = ProcessInfo.processInfo.environment["LILA_STDLIB_PATH"], !envPath.isEmpty {
            let url = URL(fileURLWithPath: envPath)
            if isValidStdlib(url) { return url }
        }

        func walkUp(from start: URL) -> URL? {
            var dir = start.standardizedFileURL
            while true {
                let candidate = dir.appendingPathComponent("LilaStandardLibrary")
                if isValidStdlib(candidate) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path {
                    return nil
                }
                dir = parent
            }
        }

        if let found = walkUp(from: URL(fileURLWithPath: fm.currentDirectoryPath)) {
            return found
        }

        // Source-tree fallback for `swift test` and developer runs from any working directory.
        let sourceDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        if let found = walkUp(from: sourceDir) {
            return found
        }

        if let arg0 = CommandLine.arguments.first, !arg0.isEmpty {
            let exeDir = URL(fileURLWithPath: arg0).deletingLastPathComponent()
            if let found = walkUp(from: exeDir) {
                return found
            }
        }

        return nil
    }

    /// Expands top-level `.importDecl` statements in `statements`, returning the combined
    /// AST (imported declarations followed by the non-import statements).
    public static func resolveImports(
        in statements: [LilaStmt],
        loadedModules: inout Set<String>,
        stdlibPath: String? = nil
    ) throws -> [LilaStmt] {
        var importedDecls: [LilaStmt] = []
        var userStmts: [LilaStmt] = []
        var loadingStack: [String] = []

        for stmt in statements {
            if case .importDecl(let path) = stmt {
                let stmts = try loadModule(
                    path: path,
                    loadedModules: &loadedModules,
                    loadingStack: &loadingStack,
                    stdlibPath: stdlibPath
                )
                importedDecls.append(contentsOf: stmts)
            } else {
                userStmts.append(stmt)
            }
        }
        return importedDecls + userStmts
    }

    /// Loads the AST statements for a module path (either a directory of `.lila` files or a single `.lila` file),
    /// deduplicating via `loadedModules` and rejecting import cycles via `loadingStack`.
    public static func loadModule(
        path: [String],
        loadedModules: inout Set<String>,
        loadingStack: inout [String],
        stdlibPath: String? = nil
    ) throws -> [LilaStmt] {
        guard !path.isEmpty else {
            throw LilaCompileError.invalidImport("empty module path")
        }
        let moduleKey = path.joined(separator: ".")
        if loadedModules.contains(moduleKey) {
            return []
        }
        if loadingStack.contains(moduleKey) {
            throw LilaCompileError.circularImport(loadingStack + [moduleKey])
        }
        guard let root = locateStandardLibrary(explicitPath: stdlibPath) else {
            throw LilaCompileError.moduleNotFound(moduleKey)
        }

        var targetURL = root
        for segment in path {
            targetURL.appendPathComponent(segment)
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue {
            let entries = (try? fm.contentsOfDirectory(
                at: targetURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            let lilaFiles = entries
                .filter { $0.pathExtension == "lila" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            guard !lilaFiles.isEmpty else {
                throw LilaCompileError.moduleNotFound(moduleKey)
            }

            loadingStack.append(moduleKey)
            defer { loadingStack.removeLast() }

            var out: [LilaStmt] = []
            for fileURL in lilaFiles {
                let subName = fileURL.deletingPathExtension().lastPathComponent
                let subPath = path + [subName]
                let subKey = subPath.joined(separator: ".")
                if loadedModules.contains(subKey) {
                    continue
                }
                let stmts = try loadSingleFile(
                    fileURL,
                    moduleKey: subKey,
                    loadedModules: &loadedModules,
                    loadingStack: &loadingStack,
                    stdlibPath: stdlibPath
                )
                out.append(contentsOf: stmts)
            }
            loadedModules.insert(moduleKey)
            return out
        }

        let fileURL = targetURL.appendingPathExtension("lila")
        guard fm.fileExists(atPath: fileURL.path) else {
            throw LilaCompileError.moduleNotFound(moduleKey)
        }

        return try loadSingleFile(
            fileURL,
            moduleKey: moduleKey,
            loadedModules: &loadedModules,
            loadingStack: &loadingStack,
            stdlibPath: stdlibPath
        )
    }

    private static func loadSingleFile(
        _ fileURL: URL,
        moduleKey: String,
        loadedModules: inout Set<String>,
        loadingStack: inout [String],
        stdlibPath: String?
    ) throws -> [LilaStmt] {
        if loadedModules.contains(moduleKey) {
            return []
        }
        if loadingStack.contains(moduleKey) {
            throw LilaCompileError.circularImport(loadingStack + [moduleKey])
        }
        guard let data = try? Data(contentsOf: fileURL),
              let source = String(data: data, encoding: .utf8) else {
            throw LilaCompileError.moduleNotFound(moduleKey)
        }

        loadingStack.append(moduleKey)
        defer { loadingStack.removeLast() }

        let parsed = try parseLila(source: source)
        var result: [LilaStmt] = []
        for stmt in parsed {
            switch stmt {
            case .importDecl(let subPath):
                let nested = try loadModule(
                    path: subPath,
                    loadedModules: &loadedModules,
                    loadingStack: &loadingStack,
                    stdlibPath: stdlibPath
                )
                result.append(contentsOf: nested)
            case .letDecl, .varDecl, .funcDecl, .structDecl, .unionDecl, .objectDecl,
                 .newtypeDecl, .aliasDecl, .aliasTypeDecl, .genericAliasDecl, .typespecDecl,
                 .extendDecl, .comptimeBlock:
                result.append(stmt)
            default:
                throw LilaCompileError.invalidImport("module '\(moduleKey)' contains non-declaration statement")
            }
        }
        loadedModules.insert(moduleKey)
        return result
    }
}
