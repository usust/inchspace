import CryptoKit
import Foundation
import XCTest
@testable import inchspace

@MainActor final class MacChunkTests: XCTestCase {
    private func directory() throws -> URL {
        let path = URL(fileURLWithPath: "/private/tmp/InchChunks-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: path) }
        return path
    }

    private func complete(_ browser: MacCloudBrowserModel) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while browser.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.busy)
    }

    private func checksum(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private func modificationDate(_ url: URL) throws -> Date {
        try XCTUnwrap(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    }

    private func extendedAttribute(_ url: URL, _ name: String) throws -> Data {
        let size = getxattr(url.path, name, nil, 0, 0, 0)
        guard size > 0 else { throw CocoaError(.fileReadUnknown) }
        var bytes = Data(count: size)
        let read = bytes.withUnsafeMutableBytes {
            getxattr(url.path, name, $0.baseAddress, size, 0, 0)
        }
        guard read == size else { throw POSIXError(.EIO) }
        return bytes
    }

    private func setExtendedAttribute(_ url: URL, _ name: String, _ data: Data) throws {
        let result = data.withUnsafeBytes {
            setxattr(url.path, name, $0.baseAddress, data.count, 0, 0)
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func openDirectory(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        return fd
    }

    private func serial(shareID: UUID, name: String, total: Int64, digest: Data) -> Data {
        Data(SHA256.hash(data: Data((shareID.uuidString + "/" + name + "/" + String(total)).utf8) + digest))
    }

    private func partialURL(in directory: URL, serial: Data) -> URL {
        directory.appending(path: ".inchspace-part-" + serial.map { String(format: "%02x", $0) }.joined())
    }

    private func createReadyPartial(in directory: URL, shareID: UUID, name: String,
                                    total: Int64, digest: Data) throws -> (URL, Data) {
        let serial = serial(shareID: shareID, name: name, total: total, digest: digest)
        let partial = partialURL(in: directory, serial: serial)
        let fd = open(partial.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0, ftruncate(fd, off_t(total)) == 0 else {
            if fd >= 0 { close(fd) }
            throw POSIXError(.EIO)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }
        close(fd)
        let marker = serial + Data("/\(info.st_dev)/\(info.st_ino)/\(info.st_size)/\(info.st_mtimespec.tv_sec)/\(info.st_mtimespec.tv_nsec)".utf8)
        try setExtendedAttribute(partial, "vip.lylab.inchspace.part", marker)
        return (partial, marker)
    }

    func testUploadAndDownloadResumeWithoutPublishingPartialOrOverwriting() async throws {
        let local = try directory(), remote = try directory()
        let file = local.appending(path: "视频.dat"), copy = local.appending(path: "副本.dat")
        var bytes = Data(repeating: 0xEA, count: MacFileRequest.maxBytes + 997)
        for i in stride(from: 0, to: bytes.count, by: 8192) { bytes[i] = UInt8(truncatingIfNeeded: i / 8192) }
        try bytes.write(to: file)
        let folder = try MacSharedDirectory(url: remote, writable: true)
        let share = MacCloudShare(id: folder.id, name: folder.name, writable: true)
        var failures = 2, uploaded: [Int64] = [], downloaded: [Int64] = []
        func make() -> MacCloudBrowserModel {
            MacCloudBrowserModel(share: share) { request in
                if let part = request.chunk {
                    if request.action == .upload && request.data != nil { uploaded.append(part.offset) }
                    if request.action == .download { downloaded.append(part.offset) }
                    if part.offset == MacFileChunk.bytes * 2 && failures == (request.action == .upload ? 2 : 1) {
                        failures -= 1
                        throw MacLinkError("测试连接断开。")
                    }
                }
                return try folder.perform(request)
            }
        }
        var browser = make()
        browser.refresh()
        try await complete(browser)
        browser.upload(file)
        try await complete(browser)
        XCTAssertNotNil(browser.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appending(path: file.lastPathComponent).path))
        browser = make()
        browser.refresh()
        try await complete(browser)
        XCTAssertTrue(browser.entries.isEmpty)
        browser.upload(file)
        try await complete(browser)
        XCTAssertNil(browser.error)
        XCTAssertEqual(uploaded.filter { $0 == 0 }.count, 1)
        let entry = try XCTUnwrap(browser.entries.first)
        XCTAssertEqual(try Data(contentsOf: remote.appending(path: entry.name)), bytes)
        browser.download(entry, to: copy)
        try await complete(browser)
        XCTAssertNotNil(browser.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        browser = make()
        browser.refresh()
        try await complete(browser)
        browser.download(entry, to: copy)
        try await complete(browser)
        XCTAssertNil(browser.error)
        XCTAssertEqual(downloaded.filter { $0 == 0 }.count, 1)
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertThrowsError(try extendedAttribute(copy, "vip.lylab.inchspace.part"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: local.path).count, 2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.path), [file.lastPathComponent])
    }

    func testTamperAndOffsetChecksAndReadOnlyGrants() throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        let part = MacFileChunk(offset: 0, total: 40 << 20, digest: Data(repeating: 23, count: 32))
        let bytes = Data(repeating: 9, count: MacFileChunk.bytes)
        var request = MacFileRequest(action: .upload, shareID: share.id, name: "大文件", data: bytes, chunk: part)
        XCTAssertThrowsError(try share.perform(request))
        request.checksum = Data(SHA256.hash(data: bytes))
        XCTAssertEqual(try share.perform(request).received, Int64(bytes.count))
        XCTAssertEqual(try share.perform(request).received, Int64(bytes.count))
        request.chunk = MacFileChunk(offset: .max, total: .max, digest: part.digest)
        XCTAssertThrowsError(try share.perform(request))
        let staging = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: remote, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(staging.lastPathComponent.hasPrefix(".inchspace-part-"))
        try Data([7]).write(to: staging)
        request.chunk = part
        request.data = nil
        XCTAssertThrowsError(try share.perform(request))
        let other = try MacSharedDirectory(url: remote, writable: false)
        request.shareID = other.id
        XCTAssertThrowsError(try other.perform(request))
        XCTAssertEqual(try Data(contentsOf: staging), Data([7]))
    }

    func testRepeatedIntermediateBlocksAreReadOnlyAndVerifyCommittedBytes() async throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        let folder = try openDirectory(remote)
        defer { close(folder) }
        let digest = Data(repeating: 0x73, count: 32)
        let first = Data(repeating: 0x11, count: MacFileChunk.bytes)
        let second = Data(repeating: 0x22, count: MacFileChunk.bytes)
        let last = Data(repeating: 0x33, count: 997)
        let total = Int64(MacFileRequest.maxBytes + last.count)
        func upload(_ offset: Int64, _ bytes: Data) -> MacFileRequest {
            .init(action: .upload, shareID: share.id, name: "幂等.bin", data: bytes, chunk: .init(offset: offset, total: total, digest: digest),
                  checksum: checksum(bytes))
        }
        let queryPart = MacFileChunk(offset: 0, total: total, digest: digest)
        let firstChunk = MacFileChunk(offset: 0, total: total, digest: digest)
        XCTAssertNil(try queryPart.committedOffset(in: folder, name: "幂等.bin", shareID: share.id))
        let firstRequest = upload(0, first)
        XCTAssertEqual(try share.perform(firstRequest).received, Int64(first.count))
        let staging = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: remote, includingPropertiesForKeys: nil).first)
        let attribute = "vip.lylab.inchspace.part"
        XCTAssertEqual(try queryPart.committedOffset(in: folder, name: "幂等.bin", shareID: share.id),
                       Int64(first.count))
        try await Task.sleep(for: .milliseconds(20))
        let initialDate = try modificationDate(staging), initialMarker = try extendedAttribute(staging, attribute)

        XCTAssertEqual(try share.perform(firstRequest).received, Int64(first.count))
        XCTAssertEqual(try modificationDate(staging), initialDate)
        XCTAssertEqual(try extendedAttribute(staging, attribute), initialMarker)

        let gap = upload(total - Int64(last.count), last)
        XCTAssertThrowsError(try share.perform(gap))
        XCTAssertEqual(try Data(contentsOf: staging), first)

        let secondRequest = upload(Int64(first.count), second)
        XCTAssertEqual(try share.perform(secondRequest).received, Int64(first.count + second.count))
        try await Task.sleep(for: .milliseconds(20))
        let committedDate = try modificationDate(staging), committedMarker = try extendedAttribute(staging, attribute)
        let committedBytes = try Data(contentsOf: staging)
        XCTAssertEqual(try queryPart.committedOffset(in: folder, name: "幂等.bin", shareID: share.id),
                       Int64(first.count + second.count))

        XCTAssertEqual(try share.perform(firstRequest).received, Int64(first.count + second.count))
        XCTAssertEqual(try modificationDate(staging), committedDate)
        XCTAssertEqual(try extendedAttribute(staging, attribute), committedMarker)
        XCTAssertEqual(try Data(contentsOf: staging), committedBytes)

        var tampered = first
        tampered[0] ^= 0xff
        XCTAssertThrowsError(try share.perform(upload(0, tampered)))
        var badChecksum = firstRequest
        badChecksum.checksum = Data(repeating: 0, count: 32)
        XCTAssertThrowsError(try share.perform(badChecksum))
        XCTAssertEqual(try modificationDate(staging), committedDate)
        XCTAssertEqual(try extendedAttribute(staging, attribute), committedMarker)
        XCTAssertEqual(try Data(contentsOf: staging), committedBytes)

        var probe = upload(total - Int64(last.count), last)
        probe.data = nil
        probe.checksum = nil
        XCTAssertEqual(try share.perform(probe).received, Int64(first.count + second.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appending(path: "幂等.bin").path))

        var expected: Data = first + second
        let chunkSize = Int64(MacFileChunk.bytes)
        let middleStart = Int64(first.count + second.count)
        let lastOffset = total - Int64(last.count)
        var offset = middleStart
        while offset < lastOffset {
            let middleByte = UInt8(truncatingIfNeeded: offset / chunkSize)
            let middle = Data(repeating: middleByte, count: MacFileChunk.bytes)
            XCTAssertEqual(try share.perform(upload(offset, middle)).received,
                           offset + Int64(middle.count))
            expected.append(middle)
            offset += chunkSize
        }
        let lastChunk = MacFileChunk(offset: total - Int64(last.count), total: total, digest: digest)
        XCTAssertThrowsError(try lastChunk.accept(last, checksum: checksum(last), in: folder, name: "幂等.bin",
                                                   shareID: share.id, checkLocation: {}, beforeRename: {
            throw MacLinkError("模拟 rename 前中断")
        }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appending(path: "幂等.bin").path))
        XCTAssertEqual(try lastChunk.recoveryState(in: folder, name: "幂等.bin", shareID: share.id), .ready)
        XCTAssertEqual(try Data(contentsOf: staging), expected + last)

        XCTAssertEqual(try lastChunk.accept(last, checksum: checksum(last), in: folder, name: "幂等.bin",
                                            shareID: share.id, checkLocation: {}), total)
        expected.append(last)
        let published = remote.appending(path: "幂等.bin")
        XCTAssertEqual(try Data(contentsOf: published), expected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.path), ["幂等.bin"])
        XCTAssertEqual(try lastChunk.recoveryState(in: folder, name: "幂等.bin", shareID: share.id), .published)
        let publishedMarker = try extendedAttribute(published, attribute)
        let publishedDate = try modificationDate(published)

        XCTAssertEqual(try firstChunk.accept(first, checksum: checksum(first), in: folder, name: "幂等.bin",
                                            shareID: share.id, checkLocation: {}), total)
        XCTAssertEqual(try lastChunk.accept(last, checksum: checksum(last), in: folder, name: "幂等.bin",
                                            shareID: share.id, checkLocation: {}), total)
        XCTAssertEqual(try extendedAttribute(published, attribute), publishedMarker)
        XCTAssertEqual(try modificationDate(published), publishedDate)
        XCTAssertEqual(try Data(contentsOf: published), expected)

        var tamperedPublished = first
        tamperedPublished[0] ^= 0xff
        XCTAssertThrowsError(try firstChunk.accept(tamperedPublished, checksum: checksum(tamperedPublished),
                                                  in: folder, name: "幂等.bin", shareID: share.id, checkLocation: {}))
        XCTAssertThrowsError(try firstChunk.accept(first, checksum: Data(repeating: 0, count: 32),
                                                  in: folder, name: "幂等.bin", shareID: share.id, checkLocation: {}))
        XCTAssertEqual(try extendedAttribute(published, attribute), publishedMarker)
        XCTAssertEqual(try modificationDate(published), publishedDate)
        XCTAssertEqual(try Data(contentsOf: published), expected)

        XCTAssertTrue(MacFileChunk.finishPublication(in: folder, name: "幂等.bin", shareID: share.id,
                                                     total: total, digest: digest))
        XCTAssertThrowsError(try extendedAttribute(published, attribute))
        XCTAssertEqual(try Data(contentsOf: published), expected)
    }

    func testReadyLegacyMarkerPublishesOnProbeAndKeepsMarkerUntilAcknowledged() throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        let total = Int64(MacFileRequest.maxBytes) + 257
        let digest = Data(repeating: 0x6d, count: 32)
        let chunk = MacFileChunk(offset: 0, total: total, digest: digest)
        let (partial, marker) = try createReadyPartial(in: remote, shareID: share.id, name: "旧标记.bin",
                                                       total: total, digest: digest)
        let serial = serial(shareID: share.id, name: "旧标记.bin", total: total, digest: digest)
        let fields = String(decoding: marker.dropFirst(serial.count), as: UTF8.self)
            .dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        XCTAssertEqual(fields.count, 5)

        let folder = try openDirectory(remote)
        defer { close(folder) }
        XCTAssertEqual(try chunk.committedOffset(in: folder, name: "旧标记.bin", shareID: share.id), total)
        XCTAssertEqual(try chunk.recoveryState(in: folder, name: "旧标记.bin", shareID: share.id), .ready)

        let probe = MacFileRequest(action: .upload, shareID: share.id, name: "旧标记.bin", chunk: chunk)
        XCTAssertEqual(try share.perform(probe).received, total)
        let published = remote.appending(path: "旧标记.bin")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: published.path)[.size] as? NSNumber,
                       NSNumber(value: total))
        XCTAssertEqual(try chunk.recoveryState(in: folder, name: "旧标记.bin", shareID: share.id), .published)
        XCTAssertEqual(try extendedAttribute(published, "vip.lylab.inchspace.part"), marker)

        XCTAssertTrue(MacFileChunk.finishPublication(in: folder, name: "旧标记.bin", shareID: share.id,
                                                     total: total, digest: digest))
        XCTAssertThrowsError(try extendedAttribute(published, "vip.lylab.inchspace.part"))
        XCTAssertEqual(try chunk.recoveryState(in: folder, name: "旧标记.bin", shareID: share.id), .conflict)
    }

    func testExternalTargetsAndMismatchedMarkersAreConflictsAndNeverOverwritten() throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        let total = Int64(MacFileRequest.maxBytes) + 97
        let digest = Data(repeating: 0x7a, count: 32)
        let first = Data(repeating: 0x41, count: MacFileChunk.bytes)
        let second = Data(repeating: 0x42, count: MacFileChunk.bytes)
        let firstPart = MacFileChunk(offset: 0, total: total, digest: digest)
        let secondPart = MacFileChunk(offset: Int64(first.count), total: total, digest: digest)
        let folder = try openDirectory(remote)
        defer { close(folder) }

        let external = remote.appending(path: "外部.bin")
        try Data("保留".utf8).write(to: external)
        XCTAssertEqual(try firstPart.recoveryState(in: folder, name: "外部.bin", shareID: share.id), .conflict)
        XCTAssertThrowsError(try share.perform(.init(action: .upload, shareID: share.id, name: "外部.bin",
                                                     data: first, chunk: firstPart, checksum: checksum(first))))
        XCTAssertEqual(try Data(contentsOf: external), Data("保留".utf8))

        XCTAssertEqual(try secondPart.recoveryState(in: folder, name: "竞态.bin", shareID: share.id), .absent)
        XCTAssertEqual(try firstPart.accept(first, checksum: checksum(first), in: folder, name: "竞态.bin",
                                            shareID: share.id, checkLocation: {}), Int64(first.count))
        let staged = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: remote, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".inchspace-part-") })
        let competing = remote.appending(path: "竞态.bin")
        try Data("同名".utf8).write(to: competing)
        XCTAssertEqual(try secondPart.recoveryState(in: folder, name: "竞态.bin", shareID: share.id), .conflict)
        XCTAssertThrowsError(try secondPart.accept(second, checksum: checksum(second), in: folder, name: "竞态.bin",
                                                   shareID: share.id, checkLocation: {}))
        XCTAssertEqual(try Data(contentsOf: staged), first)
        XCTAssertEqual(try Data(contentsOf: competing), Data("同名".utf8))

        XCTAssertEqual(try firstPart.accept(first, checksum: checksum(first), in: folder, name: "仿冒.bin",
                                            shareID: share.id, checkLocation: {}), Int64(first.count))
        let copiedSource = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: remote, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".inchspace-part-") && $0 != staged })
        let copiedMarker = try extendedAttribute(copiedSource, "vip.lylab.inchspace.part")
        try FileManager.default.removeItem(at: copiedSource)
        let impostor = remote.appending(path: "仿冒.bin")
        try Data(repeating: 0, count: Int(total)).write(to: impostor)
        XCTAssertEqual(chmod(impostor.path, 0o600), 0)
        try setExtendedAttribute(impostor, "vip.lylab.inchspace.part", copiedMarker)
        XCTAssertEqual(try firstPart.recoveryState(in: folder, name: "仿冒.bin", shareID: share.id), .conflict)
        XCTAssertThrowsError(try firstPart.accept(nil, checksum: nil, in: folder, name: "仿冒.bin",
                                                  shareID: share.id, checkLocation: {}))
        XCTAssertFalse(MacFileChunk.finishPublication(in: folder, name: "仿冒.bin", shareID: share.id,
                                                      total: total, digest: digest))
        XCTAssertEqual(try extendedAttribute(impostor, "vip.lylab.inchspace.part"), copiedMarker)
        XCTAssertEqual(try Data(contentsOf: impostor), Data(repeating: 0, count: Int(total)))
    }

    func testUncheckpointedTailIsDiscardedBeforeResuming() async throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        let folder = try openDirectory(remote)
        defer { close(folder) }
        let digest = Data(repeating: 0x41, count: 32)
        let first = Data(repeating: 0x51, count: MacFileChunk.bytes)
        let second = Data(repeating: 0x52, count: MacFileChunk.bytes)
        let last = Data(repeating: 0x53, count: 313)
        let total = Int64(MacFileRequest.maxBytes + last.count)
        func upload(_ offset: Int64, _ bytes: Data) -> MacFileRequest {
            .init(action: .upload, shareID: share.id, name: "恢复.bin", data: bytes,
                  chunk: .init(offset: offset, total: total, digest: digest), checksum: checksum(bytes))
        }
        XCTAssertEqual(try share.perform(upload(0, first)).received, Int64(first.count))
        let staging = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: remote, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: staging)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0xa5, count: 8192))
        try handle.close()
        XCTAssertGreaterThan(try Data(contentsOf: staging).count, first.count)
        let tailSize = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? NSNumber).int64Value
        let tailDate = try modificationDate(staging)
        XCTAssertEqual(try MacFileChunk(offset: 0, total: total, digest: digest)
            .committedOffset(in: folder, name: "恢复.bin", shareID: share.id), Int64(first.count))
        let sizeAfterQuery = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? NSNumber).int64Value
        XCTAssertEqual(sizeAfterQuery, tailSize)
        XCTAssertEqual(try modificationDate(staging), tailDate)

        XCTAssertEqual(try share.perform(upload(Int64(first.count), second)).received,
                       Int64(first.count + second.count))
        XCTAssertEqual(try Data(contentsOf: staging), first + second)

        var expected = first + second
        let block = Int64(MacFileChunk.bytes)
        var offset = Int64(first.count + second.count)
        while offset < total - Int64(last.count) {
            let middle = Data(repeating: UInt8(truncatingIfNeeded: offset / block), count: MacFileChunk.bytes)
            XCTAssertEqual(try share.perform(upload(offset, middle)).received, offset + block)
            expected.append(middle)
            offset += block
        }
        XCTAssertEqual(try share.perform(upload(total - Int64(last.count), last)).received, total)
        expected.append(last)
        XCTAssertEqual(try Data(contentsOf: remote.appending(path: "恢复.bin")), expected)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.path), ["恢复.bin"])
    }

    func testActivePartialLimitPreventsUnboundedStagingFiles() throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        for index in 0..<64 {
            let suffix = String(index, radix: 16)
            let name = ".inchspace-part-" + String(repeating: "0", count: 64 - suffix.count) + suffix
            try Data().write(to: remote.appending(path: name))
        }
        let bytes = Data(repeating: 0x61, count: MacFileChunk.bytes)
        let request = MacFileRequest(action: .upload, shareID: share.id, name: "新文件.bin", data: bytes,
                                     chunk: .init(offset: 0, total: 40 << 20, digest: Data(repeating: 0x62, count: 32)),
                                     checksum: checksum(bytes))
        XCTAssertThrowsError(try share.perform(request)) {
            XCTAssertTrue(($0 as? MacLinkError)?.message.contains("临时文件过多") == true)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remote.path).count, 64)
    }

    func testPartialScanStopsAtHardEntryLimit() throws {
        let remote = try directory()
        let share = try MacSharedDirectory(url: remote, writable: true)
        for index in 0..<8193 {
            let url = remote.appending(path: "entry-\(index)")
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            close(fd)
        }
        let folder = try openDirectory(remote)
        defer { close(folder) }
        let bytes = Data(repeating: 0x61, count: MacFileChunk.bytes)
        let part = MacFileChunk(offset: 0, total: Int64(MacFileRequest.maxBytes) + 1,
                                digest: Data(repeating: 0x62, count: 32))
        XCTAssertThrowsError(try part.accept(bytes, checksum: checksum(bytes), in: folder, name: "新文件.bin",
                                             shareID: share.id, checkLocation: {})) {
            XCTAssertTrue(($0 as? MacLinkError)?.message.contains("条目过多") == true)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: remote.path)
            .contains { $0.hasPrefix(".inchspace-part-") })
    }
}
