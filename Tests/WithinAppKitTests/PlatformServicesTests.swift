import AppKit
import Foundation
import XCTest
@testable import WithinAppKit
import WithinCore

final class PlatformServicesTests: XCTestCase {
    func testStreamingResampler48kTo16kPreservesDurationAndEnergy() throws {
        let resampler = try StreamingResampler(inputSampleRate: 48_000, targetSampleRate: 16_000)
        // Generate 1.0 second of a 440 Hz sine wave at 48 kHz, fed in 100 ms chunks.
        let totalIn = 48_000
        let chunkSize = 4_800
        var out: [Float] = []
        for start in stride(from: 0, to: totalIn, by: chunkSize) {
            var chunk = [Float](repeating: 0, count: chunkSize)
            for i in 0..<chunkSize {
                let t = Double(start + i) / 48_000.0
                chunk[i] = Float(sin(2.0 * .pi * 440.0 * t) * 0.5)
            }
            out.append(contentsOf: try resampler.process(chunk))
        }
        out.append(contentsOf: try resampler.finish())
        // 1 s at 16 kHz should be ~16,000 samples (within filter-tail tolerance).
        XCTAssertTrue((15_500...16_500).contains(out.count), "unexpected resampled length: \(out.count)")
        let rms = sqrt(out.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(out.count))
        // 0.5 amplitude sine wave has RMS ~0.3535.
        XCTAssertGreaterThan(rms, 0.25)
        XCTAssertLessThan(rms, 0.45)
    }

    func testStreamingResamplerPassthroughAndInvalidRates() throws {
        let passthrough = try StreamingResampler(inputSampleRate: 16_000, targetSampleRate: 16_000)
        let input: [Float] = [0.1, -0.2, 0.3, 0.4]
        XCTAssertEqual(try passthrough.process(input), input)
        XCTAssertTrue(try passthrough.finish().isEmpty)

        XCTAssertThrowsError(try StreamingResampler(inputSampleRate: 4_000)) { error in
            XCTAssertEqual(error as? StreamingResamplerError, .invalidFormat)
        }
        XCTAssertThrowsError(try StreamingResampler(inputSampleRate: 384_000)) { error in
            XCTAssertEqual(error as? StreamingResamplerError, .invalidFormat)
        }
    }

    @MainActor
    func testShortcutModifierSideAndBareEscapeDetection() throws {
        // Explicit Left Control (side bit 0x1) vs Right Control (side bit 0x2000).
        XCTAssertTrue(ShortcutManager.modifierIsDown(keyCode: 59, eventFlags: 0x40001, eventKeyCode: 59))
        XCTAssertFalse(ShortcutManager.modifierIsDown(keyCode: 62, eventFlags: 0x40001, eventKeyCode: 59))
        XCTAssertTrue(ShortcutManager.modifierIsDown(keyCode: 62, eventFlags: 0x42000, eventKeyCode: 62))
        XCTAssertFalse(ShortcutManager.modifierIsDown(keyCode: 59, eventFlags: 0x42000, eventKeyCode: 62))
        // Remapped Caps Lock → Control (aggregate 0x40000, no hardware side bit) matches ONLY eventKeyCode.
        XCTAssertTrue(ShortcutManager.modifierIsDown(keyCode: 59, eventFlags: 0x40000, eventKeyCode: 59))
        XCTAssertFalse(ShortcutManager.modifierIsDown(keyCode: 62, eventFlags: 0x40000, eventKeyCode: 59))

        let bareEsc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        let cmdEsc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(ShortcutManager.isBareEscape(bareEsc))
        XCTAssertFalse(ShortcutManager.isBareEscape(cmdEsc))
    }

    @MainActor
    func testCompatibilityPasteIsolatedNamedBoardSnapshotAndRestore() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("com.madeordinary.within.test.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        // Plain string round-trip.
        board.clearContents()
        board.setString("previous text", forType: .string)
        let snap = try CompatibilityPaste.snapshot(board)
        XCTAssertFalse(snap.isPrivate)
        let leaseCount = board.prepareForNewContents(with: .currentHostOnly)
        board.setString("dictated text", forType: .string)
        let lease = ClipboardLease(ownedChangeCount: leaseCount)
        XCTAssertEqual(CompatibilityPaste.restore(snap, to: board, lease: lease), .restored)
        XCTAssertEqual(board.string(forType: .string), "previous text")

        // Concealed password clipboard is never read and stays cleared on restore.
        board.clearContents()
        let secret = NSPasteboardItem()
        secret.setString("s3cr3t", forType: .string)
        secret.setData(Data(), forType: CompatibilityPaste.concealed)
        board.writeObjects([secret])
        let privateSnap = try CompatibilityPaste.snapshot(board)
        XCTAssertTrue(privateSnap.isPrivate)
        XCTAssertTrue(privateSnap.items.isEmpty)
        let privateLease = ClipboardLease(ownedChangeCount: board.prepareForNewContents(with: .currentHostOnly))
        XCTAssertEqual(CompatibilityPaste.restore(privateSnap, to: board, lease: privateLease), .privateCleared)
        XCTAssertNil(board.string(forType: .string))

        // Newer user copy supersedes restoration.
        board.clearContents()
        board.setString("older", forType: .string)
        let olderSnap = try CompatibilityPaste.snapshot(board)
        let staleLease = ClipboardLease(ownedChangeCount: board.prepareForNewContents(with: .currentHostOnly))
        board.clearContents()
        board.setString("user copied newer", forType: .string)
        XCTAssertEqual(CompatibilityPaste.restore(olderSnap, to: board, lease: staleLease), .superseded)
        XCTAssertEqual(board.string(forType: .string), "user copied newer")
    }

    func testModelDownloadContentRangeValidation() {
        XCTAssertTrue(ModelDownloadBoundary.validContentRange("bytes 100-999/1000", expectedStart: 100, expectedTotal: 1000))
        XCTAssertFalse(ModelDownloadBoundary.validContentRange("bytes 0-999/1000", expectedStart: 100, expectedTotal: 1000))
        XCTAssertFalse(ModelDownloadBoundary.validContentRange("bytes 100-998/1000", expectedStart: 100, expectedTotal: 1000))
        XCTAssertFalse(ModelDownloadBoundary.validContentRange("bytes 100-999/2000", expectedStart: 100, expectedTotal: 1000))
        XCTAssertFalse(ModelDownloadBoundary.validContentRange(nil, expectedStart: 100, expectedTotal: 1000))
        XCTAssertFalse(ModelDownloadBoundary.validContentRange("items 100-999/1000", expectedStart: 100, expectedTotal: 1000))
    }
}
