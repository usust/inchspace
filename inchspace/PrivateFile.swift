import Darwin
import Foundation

nonisolated enum PrivateFile {
    /// Create a private file on the destination volume before writing any content.
    /// A single rename also replaces a pre-existing file's more permissive mode.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        let manager = FileManager.default
        let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                      appropriateFor: url, create: true)
        defer { try? manager.removeItem(at: staging) }
        let path = staging.appending(path: "contents").path
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try file.write(contentsOf: data)
        try file.close()
        guard Darwin.rename(path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
