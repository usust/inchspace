import Foundation

struct RunnerPersistence {
    let fileURL: URL

    nonisolated init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("vip.lylab.inchspace", isDirectory: true)
                .appendingPathComponent("runner-library.json")
        }
    }

    func load() throws -> RunnerLibrary {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return RunnerLibrary() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let library = try decoder.decode(RunnerLibrary.self, from: data)
        guard (0...1).contains(library.version),
              Set(library.tasks.map(\.id)).count == library.tasks.count,
              Set(library.taskGroups.map(\.id)).count == library.taskGroups.count,
              Set(library.servers.map(\.id)).count == library.servers.count else {
            throw RunnerError.processFailed("任务库版本不受支持或存在重复标识。")
        }
        return library
    }

    func save(_ library: RunnerLibrary) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.writeAtomically(encoder.encode(library), to: fileURL)
    }
}
