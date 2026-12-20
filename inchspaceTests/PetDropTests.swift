import AppKit
import AVFoundation
import PDFKit
import UniformTypeIdentifiers
import XCTest
@testable import inchspace

@MainActor
final class PetDropTests: XCTestCase {
    private func directory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeSink() throws -> PetAlertSink {
        let suite = "PetDropTests.\(UUID())"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return PetAlertSink(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), factory: { _, _ in nil })
    }

    private func file(_ name: String, in folder: URL, _ content: String = "Sample content") throws -> PetFile {
        let url = folder.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return try XCTUnwrap(PetFile(url))
    }

    func testDelayedCopyCannotOverwriteNewerContent() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sink = try makeSink()
        board.clearContents()
        XCTAssertTrue(board.setString("old", forType: .string))
        let reservation = PetCopyReservation(board)
        board.clearContents()
        XCTAssertTrue(board.setString("new", forType: .string))
        XCTAssertThrowsError(try reservation.write("late" as NSString, sink: sink))
        XCTAssertEqual(board.string(forType: .string), "new")
        try PetCopyReservation(board).write("ready" as NSString, sink: sink)
        XCTAssertEqual(board.string(forType: .string), "ready")
        XCTAssertTrue(PetAlertSink.isOwnCopy(board))
    }

    func testDragChecksMasterAndIndividualOptionsAndPrivateMarker() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sink = try makeSink()
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        board.clearContents()
        board.setString("https://example.org/greeting", forType: .string)
        XCTAssertFalse(PetDropHandler.accept(board, sink: sink))
        sink.setEnabled(.drop, true)
        XCTAssertTrue(PetDropHandler.accept(board, sink: sink))
        XCTAssertEqual(sink.notice?.detail, "example.org")
        XCTAssertEqual(sink.notice?.actions.map(\.title), ["收藏到启动台", "复制二维码"])
        sink.setAllowed(.bookmark, false)
        XCTAssertNil(sink.notice)
        XCTAssertTrue(PetDropHandler.accept(board, sink: sink))
        XCTAssertEqual(sink.notice?.actions.map(\.title), ["复制二维码"])
        board.clearContents()
        board.setString("测试文字", forType: .string)
        XCTAssertTrue(PetDropHandler.accept(board, sink: sink))
        XCTAssertEqual(sink.notice?.actions.map(\.title), ["翻译", "朗读", "AI 草稿…"])
        board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        XCTAssertFalse(PetDropHandler.accept(board, sink: sink))
        board.clearContents()
        board.setString("https://a:b@example.org/path", forType: .string)
        XCTAssertFalse(PetDropHandler.accept(board, sink: sink))
        XCTAssertEqual(Set(PetDropAction.groups.flatMap(\.1)), Set(PetDropAction.allCases))
        XCTAssertEqual(PetDropAction.groups.flatMap(\.1).count, PetDropAction.allCases.count)
        for action in PetDropAction.allCases {
            sink.setAllowed(action, false)
            XCTAssertFalse(sink.allows(action))
            sink.setAllowed(action, true)
            XCTAssertTrue(sink.allows(action))
        }
    }

    func testDraggedFilesOfferTypeSpecificActionsAndRejectStaleFiles() throws {
        let folder = try directory()
        let sink = try makeSink()
        let app = folder.appending(path: "Sample.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        func titles(_ urls: [URL]) throws -> [String] { try PetDroppedFiles(urls).alert(sink: sink).actions.map(\.title) }
        XCTAssertEqual(try titles([folder]), ["打开终端", "自动归档…", "创建同步任务…", "在访达中显示"])
        XCTAssertEqual(try titles([app]), ["修改语言…", "检查启动问题", "在访达中显示"])
        let examples: [(String, [String])] = [
            ("image.png", ["压缩…", "转换格式…", "提取并复制文字", "翻译"]),
            ("sample.pdf", ["压缩 PDF…", "按页拆分…", "提取并复制文字"]),
            ("sample.zip", ["解压", "查看内容", "清理 Mac 隐藏文件…"]),
            ("sample.mp4", ["压缩视频…", "提取音频…", "转换格式…"]),
            ("sample.txt", ["翻译", "总结草稿…", "格式化并复制"])
        ]
        for (name, labels) in examples {
            let item = try file(name, in: folder)
            XCTAssertEqual(Array(try titles([item.url]).prefix(labels.count)), labels)
        }
        let a = try file("a.png", in: folder), b = try file("b.jpg", in: folder)
        let c = try file("c.pdf", in: folder), d = try file("d.pdf", in: folder)
        XCTAssertEqual(try titles([a.url, b.url]), ["批量压缩…", "合并为 PDF…", "批量改名…", "打包 ZIP…", "分类整理…", "在访达中显示"])
        XCTAssertEqual(try titles([c.url, d.url]).first, "合并 PDF…")
        XCTAssertEqual(try titles([a.url, c.url]).first, "批量改名…")
        XCTAssertThrowsError(try PetDroppedFiles([c.url, c.url]))
        XCTAssertThrowsError(try PetDroppedFiles([a.url, folder]))
        let link = folder.appending(path: "link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: c.url)
        XCTAssertThrowsError(try PetDroppedFiles([link]))
        let alert = try PetDroppedFiles([a.url, c.url]).alert(sink: sink)
        XCTAssertTrue(alert.isValid())
        try Data("another file".utf8).write(to: a.url, options: .atomic)
        XCTAssertFalse(alert.isValid())
        PetFileRoute.prepare(app, for: .appLanguage)
        XCTAssertNil(PetFileRoute.shared.take(.appRepair))
        XCTAssertEqual(PetFileRoute.shared.take(.appLanguage), app)
        XCTAssertNil(PetFileRoute.shared.take(.appLanguage))
    }

    func testFileURLsOnNamedPasteboardReachBatchMenu() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let sink = try makeSink()
        sink.setEnabled(.drop, true)
        sink.setPetVisible(true)
        defer { sink.setPetVisible(false) }
        let folder = try directory()
        let urls = try ["a.png", "b.jpg"].map { try file($0, in: folder).url as NSURL }
        board.clearContents()
        XCTAssertTrue(board.writeObjects(urls))
        XCTAssertTrue(PetDropHandler.accept(board, sink: sink))
        let stop = ContinuousClock.now + .seconds(2)
        while sink.notice == nil && ContinuousClock.now < stop { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sink.notice?.kind, .drop)
        XCTAssertEqual(sink.notice?.actions.first?.title, "批量压缩…")
    }

    func testRenameAndOrganizePlansArePreviewableAndRefuseCollisionsAndLinks() throws {
        let folder = try directory()
        let items = try ["demo.txt", "image.png", "sample.zip"].map { try file($0, in: folder) }
        for prefix in [".", "../x", "", "a:b", "x\ny", "~$temp"] { XCTAssertThrowsError(try PetFileBatch.rename(items, prefix: prefix)) }
        let rename = try PetFileBatch.rename(items, prefix: "学习")
        XCTAssertEqual(rename.map(\.target.lastPathComponent), ["学习-01.txt", "学习-02.png", "学习-03.zip"])
        XCTAssertTrue(items.allSatisfy(\.current))
        try Data("keep me".utf8).write(to: rename[1].target)
        XCTAssertThrowsError(try PetFileBatch.execute(rename))
        XCTAssertTrue(items.allSatisfy(\.current))
        XCTAssertEqual(try String(contentsOf: rename[1].target, encoding: .utf8), "keep me")
        try FileManager.default.removeItem(at: rename[1].target)
        let renamed = try PetFileBatch.execute(rename).map { try XCTUnwrap(PetFile($0)) }
        let destination = try directory()
        let link = destination.appending(path: "文档")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertThrowsError(try PetFileBatch.plan(renamed, destination: destination))
        try FileManager.default.removeItem(at: link)
        let plan = try PetFileBatch.plan(renamed, destination: destination)
        XCTAssertTrue(renamed.allSatisfy(\.current))
        XCTAssertEqual(plan.map { $0.target.deletingLastPathComponent().lastPathComponent }, ["文档", "图片", "压缩包"])
        let organized = try PetFileBatch.execute(plan)
        XCTAssertTrue(organized.allSatisfy { PetFile($0)?.current == true })
        XCTAssertFalse(renamed.contains(where: \.current))
    }

    func testBatchRollsBackAfterLateFailureAndRefusesNewPartialDownload() throws {
        let folder = try directory()
        let a = try file("first.txt", in: folder), b = try file("second.txt", in: folder)
        let moves = [PetFileMove(file: a, target: folder.appending(path: "renamed.txt")),
                     PetFileMove(file: b, target: folder.appending(path: "absent/parent/final.txt"))]
        XCTAssertNoThrow(try PetFileBatch.validate(moves))
        XCTAssertThrowsError(try PetFileBatch.execute(moves))
        XCTAssertEqual(try String(contentsOf: a.url, encoding: .utf8), "Sample content")
        XCTAssertFalse(FileManager.default.fileExists(atPath: moves[0].target.path))
        let marker = b.url.appendingPathExtension("part")
        try Data([1]).write(to: marker)
        XCTAssertThrowsError(try b.archive(in: try directory()))
        XCTAssertTrue(b.current)
    }

    func testZIPPackageAndListingStayInsideSelectedFolderAndNeverOverwrite() throws {
        let folder = try directory()
        let files = try ["a b.txt", "-two.txt", "中文.txt"].map { try file($0, in: folder) }
        let destination = folder.appending(path: "package.zip")
        try PetFileBatch.package(files, destination: destination)
        let zip = try XCTUnwrap(PetFile(destination))
        let entries = try ArchiveCleaner.entries(in: destination, limits: zip.zipLimits())
        XCTAssertEqual(Set(entries.map(String.init)), Set(files.map(\.url.lastPathComponent)))
        XCTAssertEqual(try ArchiveCleaner.preview(destination, limits: zip.zipLimits()).matched, 0)
        XCTAssertThrowsError(try PetFileBatch.package(files, destination: destination))
        XCTAssertThrowsError(try PetFileBatch.package([files[0], files[0]], destination: destination))
        XCTAssertTrue(zip.current)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, files.count + 1)
    }

    func testImageAndPDFExportsRoundTripInTemporaryDirectory() throws {
        let folder = try directory()
        let source = try PetClipboardTools.qrCode(for: XCTUnwrap(URL(string: "https://example.org/")))
        let images = try ["first.png", "second.png"].map { name in
            let url = folder.appending(path: name)
            try PetClipboardTools.save(source, to: url)
            return try XCTUnwrap(PetFile(url))
        }
        let jpeg = folder.appending(path: "test.jpg")
        try PetImageSource.file(images[0]).save(to: jpeg, type: .jpeg, compress: true)
        XCTAssertEqual(try XCTUnwrap(PetFile(jpeg)).image().width, source.width)
        XCTAssertThrowsError(try PetImageSource.file(images[0]).save(to: jpeg, type: .jpeg, compress: true))
        let batch = folder.appending(path: "small")
        try PetFileMedia.compressedImages(images, to: batch)
        XCTAssertEqual(try PetFile.contents(of: batch).count, images.count)
        let document = folder.appending(path: "images.pdf")
        try PetFileMedia.imagesPDF(images, to: document)
        let pdf = try XCTUnwrap(PetFile(document))
        let dom = try XCTUnwrap(PDFDocument(url: document))
        XCTAssertEqual(dom.pageCount, 2)
        XCTAssertEqual(dom.page(at: 0)?.bounds(for: .mediaBox).width, CGFloat(source.width))
        XCTAssertThrowsError(try PetFileMedia.pdfText(pdf))
        let split = folder.appending(path: "pages")
        try PetFileMedia.splitPDF(pdf, to: split)
        let pages = try PetFile.contents(of: split)
        XCTAssertEqual(pages.count, 2)
        XCTAssertTrue(pages.allSatisfy { PDFDocument(url: $0.url)?.pageCount == 1 })
        let merged = folder.appending(path: "merged.pdf")
        try PetFileMedia.mergePDF(pages, to: merged)
        XCTAssertEqual(PDFDocument(url: merged)?.pageCount, 2)
        let compressed = folder.appending(path: "compressed.pdf")
        try PetFileMedia.compressedPDF(pdf, to: compressed)
        XCTAssertEqual(PDFDocument(url: compressed)?.pageCount, 2)
        XCTAssertTrue(pdf.current)
        XCTAssertTrue(images.allSatisfy(\.current))
    }

    func testExtractTextFromPDFAndGuardTextFileContents() throws {
        let folder = try directory()
        let destination = folder.appending(path: "content.pdf")
        var box = CGRect(x: 0, y: 0, width: 500, height: 240)
        let context = try XCTUnwrap(CGContext(destination as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 10, y: 100)
        let text = NSAttributedString(string: "Synthetic invoice", attributes: [.font: NSFont.systemFont(ofSize: 16)])
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        context.endPDFPage()
        context.closePDF()
        let pdf = try XCTUnwrap(PetFile(destination))
        XCTAssertEqual(try PetFileMedia.pdfText(pdf), text.string)
        let plain = try file("sample.md", in: folder, "你好，世界")
        XCTAssertEqual(try PetTextTools.read(plain), "你好，世界")
        let privateText = try file("private.txt", in: folder, "password: sample")
        XCTAssertThrowsError(try PetTextTools.read(privateText))
        let large = try file("huge.txt", in: folder, String(repeating: "a", count: PetClipboardValue.textLimit + 1))
        XCTAssertThrowsError(try PetTextTools.read(large))
    }

    func testVideoAndAudioExportsUseGeneratedMedia() async throws {
        try await Self.checkMediaExports(in: directory())
    }

    @concurrent private static func checkMediaExports(in folder: URL) async throws {
        let original = folder.appending(path: "generated.mov")
        let writer = try AVAssetWriter(url: original, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 128
        ])
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                        size: .init(width: 128, height: 128))
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for index in 0..<4 {
            var buffer = try CVMutablePixelBuffer(attributes)
            buffer.accessUnsafeMutableRawPlaneBytes { planes in
                for plane in planes { plane.bytes.initializeMemory(as: UInt8.self, repeating: UInt8(index * 50)) }
            }
            try await receiver.append(CVReadOnlyPixelBuffer(buffer), with: CMTime(value: Int64(index), timescale: 8))
        }
        receiver.finish()
        await writer.finishWriting()
        let file = try XCTUnwrap(PetFile(original))
        let mp4 = folder.appending(path: "compressed.mp4")
        try await PetFileMedia.exportVideo(file, operation: .shrink, destination: mp4)
        let output = folder.appending(path: "converted.mov")
        try await PetFileMedia.exportVideo(XCTUnwrap(PetFile(mp4)), operation: .mov, destination: output)
        let videoTracks = try await AVURLAsset(url: output).loadTracks(withMediaType: .video)
        XCTAssertEqual(videoTracks.count, 1)
        let m4a = folder.appending(path: "audio.m4a")
        do {
            try await PetFileMedia.exportVideo(file, operation: .audio, destination: m4a)
            XCTFail("An audio-less movie cannot be exported as M4A")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: m4a.path)) }
        let wav = folder.appending(path: "sample.wav")
        try autoreleasepool {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
            let audio = try AVAudioFile(forWriting: wav, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength))
            try audio.write(from: buffer)
        }
        try await PetFileMedia.exportVideo(XCTUnwrap(PetFile(wav)), operation: .audio, destination: m4a)
        let audioTracks = try await AVURLAsset(url: m4a).loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertTrue(file.current)
    }
}
