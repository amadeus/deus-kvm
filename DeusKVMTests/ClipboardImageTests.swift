import AppKit
import UniformTypeIdentifiers
import XCTest

final class ClipboardImageTests: XCTestCase {
    private func png() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32
        ))
        let pixels: [UInt8] = [128, 0, 0, 128, 0, 0, 255, 255]
        for (index, byte) in pixels.enumerated() {
            bitmap.bitmapData?[index] = byte
        }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testTiffCaptureBecomesPngAndNativeItemOffersBothImageFormats() throws {
        let board = NSPasteboard(name: .init("DeusKVMTests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let image = try XCTUnwrap(ClipboardImage.decode(png()))
        try board.setData(XCTUnwrap(ClipboardImage.encode(image, type: .tiff)), forType: .tiff)
        let captured = try XCTUnwrap(ClipboardImage.capture(board))
        let item = try XCTUnwrap(ClipboardImage.item(captured))
        XCTAssertNotNil(item.data(forType: .png))
        XCTAssertNotNil(item.data(forType: .tiff))
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: captured))
        XCTAssertEqual(decoded.pixelsWide, 2)
        XCTAssertEqual(try XCTUnwrap(decoded.colorAt(x: 0, y: 0)).alphaComponent, 0.5, accuracy: 0.01)
        XCTAssertNil(ClipboardImage.item(Data("not an image".utf8)))
    }

    func testImageSnapshotHonorsPrivacyAndDoesNotFallBackToText() throws {
        for privateCopy in [false, true] {
            let board = NSPasteboard(name: .init("DeusKVMTests.\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            let item = NSPasteboardItem()
            try item.setData(png(), forType: .png)
            item.setString("screenshot label", forType: .string)
            if privateCopy { item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) }
            board.writeObjects([item])
            let snapshot = expectation(description: "image snapshot")
            let clipboard = ClipboardPasteboard(board: board, snapshot: { value in
                XCTAssertNil(value.text)
                XCTAssertEqual(value.file?.contentType, privateCopy ? nil : "image/png")
                snapshot.fulfill()
            }, yielded: { _, _ in })
            clipboard.configure(epoch: 1, enabled: true)
            wait(for: [snapshot], timeout: 3)
            clipboard.configure(epoch: 1, enabled: false)
        }
    }

    func testImageEncodingSurvivesOnlyEnabledEpochChangesWithTheSameRevision() throws {
        let board = NSPasteboard(name: .init("DeusKVMTests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let bytes = try png()
        XCTAssertTrue(board.setData(bytes, forType: .png))
        let encodes = expectation(description: "initial, new copy, and re-enabled")
        encodes.expectedFulfillmentCount = 3
        encodes.assertForOverFulfill = true
        let epochs = (1 ... 4).map { expectation(description: "epoch \($0)") }
        let clipboard = ClipboardPasteboard(board: board, captureImage: { board in
            encodes.fulfill()
            return ClipboardImage.capture(board)
        }, snapshot: { value in
            XCTAssertEqual(value.file?.contentType, "image/png")
            epochs[Int(value.epoch) - 1].fulfill()
        }, yielded: { _, _ in })
        for index in epochs.indices {
            let epoch = UInt32(index + 1)
            if index == 2 {
                board.clearContents()
                XCTAssertTrue(board.setData(bytes, forType: .png))
            }
            if index == 3 { clipboard.configure(epoch: epoch, enabled: false) }
            clipboard.configure(epoch: epoch, enabled: true)
            wait(for: [epochs[index]], timeout: 3)
        }
        wait(for: [encodes], timeout: 1)
        clipboard.configure(epoch: 4, enabled: false)
    }

    func testImageSourceRangesAndWireLimits() throws {
        let bytes = try png()
        let source = try XCTUnwrap(ClipboardFile(png: bytes))
        XCTAssertEqual(source.read(offset: 0, count: bytes.count), bytes)
        XCTAssertEqual(source.read(offset: UInt32(bytes.count)), Data())
        XCTAssertNil(source.read(offset: UInt32(bytes.count + 1)))
        XCTAssertNil(source.read(offset: 0, count: FileNetworkCrypto.maximumBlock + 1))
        var offer = ClipboardFileOffer(
            epoch: 1, clipboardSequence: 2, sequence: 3, name: "Screenshot.png",
            size: bytes.count, contentType: "image/png"
        )
        XCTAssertTrue(offer.valid)
        let encoded = try JSONEncoder().encode(offer)
        XCTAssertTrue(try JSONDecoder().decode(ClipboardFileOffer.self, from: encoded).isImage)
        offer.contentType = "image/jpeg"
        XCTAssertFalse(offer.valid)
        XCTAssertFalse(ClipboardFileOffer(
            epoch: 1, clipboardSequence: 2, sequence: 3, name: "Screenshot.png",
            size: ClipboardFile.maximumImageBytes + 1, contentType: "image/png"
        ).valid)
        XCTAssertFalse(ClipboardFileOffer(
            epoch: 1, clipboardSequence: 2, sequence: 3, name: "Screenshot.png", size: 0, contentType: "image/png"
        ).valid)
    }

    func testScreenshotImageTakesPrecedenceOverFileUrl() throws {
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            try assertFileAndImageSnapshot(type: type, concealed: false)
        }
    }

    func testFileUrlAloneStaysAFileAndMixedPrivateImagesStayPrivate() throws {
        try assertFileAndImageSnapshot(type: nil, concealed: false)
        try assertFileAndImageSnapshot(type: .png, concealed: true)
    }

    /// Finder publishes the copied file's icon as TIFF beside the URL; the file must win.
    func testFinderFileCopyStaysAFileDespiteItsIconImage() throws {
        for marker in ClipboardPasteboard.fileIconTypes {
            try assertFileAndImageSnapshot(type: .tiff, concealed: false, fileIcon: marker)
        }
    }

    private func assertFileAndImageSnapshot(type: NSPasteboard.PasteboardType?, concealed: Bool, fileIcon: String? = nil) throws {
        let board = NSPasteboard(name: .init("DeusKVMTests.\(UUID().uuidString)"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: url) }
        let bytes = try png()
        try bytes.write(to: url)
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        if let type {
            let data = type == .png ? bytes : try XCTUnwrap(ClipboardImage.encode(
                XCTUnwrap(ClipboardImage.decode(bytes)), type: .tiff
            ))
            item.setData(data, forType: type)
        }
        if concealed { item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")) }
        if let fileIcon { item.setData(Data([0]), forType: .init(fileIcon)) }
        XCTAssertTrue(board.writeObjects([item]))
        let snapshot = expectation(description: "file/image classification")
        let clipboard = ClipboardPasteboard(board: board, snapshot: { value in
            XCTAssertNil(value.text)
            if concealed {
                XCTAssertNil(value.file)
            } else if type != nil, fileIcon == nil {
                XCTAssertEqual(value.file?.contentType, "image/png")
                XCTAssertNotNil(value.file.flatMap { $0.read(offset: 0) }.flatMap(ClipboardImage.decode))
            } else {
                XCTAssertEqual(value.file?.url, url)
                XCTAssertNil(value.file?.contentType)
            }
            snapshot.fulfill()
        }, yielded: { _, _ in })
        clipboard.configure(epoch: 1, enabled: true)
        wait(for: [snapshot], timeout: 3)
        clipboard.configure(epoch: 1, enabled: false)
    }

    func testImageOfferCannotReplaceANewerLocalCopy() {
        let board = NSPasteboard(name: .init("DeusKVMTests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.setString("initial", forType: .string)
        let revision = board.changeCount
        let primed = expectation(description: "primed")
        let changed = expectation(description: "newer local copy")
        let requested = expectation(description: "obsolete image must not download")
        requested.isInverted = true
        let clipboard = ClipboardPasteboard(board: board, snapshot: { snapshot in
            if snapshot.revision == revision { primed.fulfill() } else { changed.fulfill() }
        }, yielded: { _, _ in })
        clipboard.requestImage = { _, _ in requested.fulfill() }
        clipboard.configure(epoch: 1, enabled: true)
        wait(for: [primed], timeout: 2)
        board.clearContents(); board.setString("new local copy", forType: .string)
        clipboard.writeFile(ClipboardFileOffer(
            epoch: 1, clipboardSequence: 2, sequence: 3, name: "Screenshot.png", size: 100, contentType: "image/png"
        ), revision: revision)
        wait(for: [changed, requested], timeout: 0.5)
        XCTAssertEqual(board.string(forType: .string), "new local copy")
        clipboard.configure(epoch: 1, enabled: false)
    }

    func testCachedScreenshotPastesAsAFileWithoutChangingTheNativeImageClipboard() throws {
        let board = NSPasteboard(name: .init("DeusKVMTests.\(UUID().uuidString)"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: folder) }
        let bytes = try png()
        XCTAssertTrue(try board.writeObjects([XCTUnwrap(ClipboardImage.item(bytes))]))
        let revision = board.changeCount
        for name in ["Screenshot.png", "Second paste.png"] {
            let destination = folder.appendingPathComponent(name)
            XCTAssertNil(ClipboardImageFile.write(bytes, to: destination) { board.changeCount == revision })
            XCTAssertEqual(try Data(contentsOf: destination), bytes)
            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            XCTAssertEqual((attributes[.posixPermissions] as? Int).map { $0 & 0o777 }, 0o600)
        }
        XCTAssertEqual(board.changeCount, revision)
        XCTAssertEqual(board.data(forType: .png), bytes)
        XCTAssertNotNil(board.data(forType: .tiff))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
    }

    func testCachedScreenshotFilePasteDoesNotOverwriteAndCleansUpCanceledWrites() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("Screenshot.png")
        let original = Data("existing user file".utf8), bytes = try png()
        try original.write(to: destination)
        XCTAssertNotNil(ClipboardImageFile.write(bytes, to: destination) { true })
        XCTAssertEqual(try Data(contentsOf: destination), original)
        try FileManager.default.removeItem(at: destination)
        var checks = 0
        XCTAssertNotNil(ClipboardImageFile.write(bytes, to: destination) { checks += 1; return checks == 1 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertNotNil(ClipboardImageFile.write(bytes, to: destination) { false })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
}
