import UIKit
import XCTest
@testable import TinyWeb

/// `PhotoWallImagePrep`: the pure image preparation behind
/// posting a photo to the wall — decode (which bakes in the
/// correct orientation), downscale to a 2048px longest side,
/// JPEG at 0.85. No client involved, so no mocking.
final class PhotoWallImagePrepTests: XCTestCase {

    /// A solid-colour PNG at an exact pixel size (renderer
    /// scale pinned to 1 so points are pixels).
    private func pngData(width: Int, height: Int) throws -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format)
            .image { context in
                UIColor.red.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        return try XCTUnwrap(image.pngData())
    }

    private func assertJPEG(_ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8],
                       "prepared bytes must be a JPEG", file: file, line: line)
    }

    func testDownscalesLongestSideTo2048() throws {
        let jpeg = try PhotoWallImagePrep.prepareJPEG(
            from: pngData(width: 4096, height: 1024))
        assertJPEG(jpeg)
        let decoded = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertEqual(decoded.size.width, 2048)
        XCTAssertEqual(decoded.size.height, 512)
        XCTAssertEqual(decoded.imageOrientation, .up)
    }

    func testSmallImageKeepsItsSizeAndBecomesJPEG() throws {
        let jpeg = try PhotoWallImagePrep.prepareJPEG(
            from: pngData(width: 640, height: 480))
        assertJPEG(jpeg)
        let decoded = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertEqual(decoded.size.width, 640)
        XCTAssertEqual(decoded.size.height, 480)
        XCTAssertEqual(decoded.imageOrientation, .up)
    }

    /// A photo whose stored orientation is a quarter turn
    /// must come out upright with its displayed (swapped)
    /// dimensions, not the raw pixel dimensions: orientation
    /// is baked in by the decode-and-redraw, never left to
    /// chance.
    func testOrientationIsBakedInUpright() throws {
        let raw = try XCTUnwrap(UIImage(data: pngData(width: 400, height: 200))?.cgImage)
        let sideways = UIImage(cgImage: raw, scale: 1, orientation: .right)
        XCTAssertEqual(sideways.size.width, 200)
        XCTAssertEqual(sideways.size.height, 400)
        let picked = try XCTUnwrap(sideways.jpegData(compressionQuality: 1))

        let jpeg = try PhotoWallImagePrep.prepareJPEG(from: picked)
        assertJPEG(jpeg)
        let decoded = try XCTUnwrap(UIImage(data: jpeg))
        XCTAssertEqual(decoded.imageOrientation, .up)
        XCTAssertEqual(decoded.size.width, 200)
        XCTAssertEqual(decoded.size.height, 400)
    }

    func testUndecodableDataThrowsPlainWordError() {
        XCTAssertThrowsError(
            try PhotoWallImagePrep.prepareJPEG(from: Data("not a photo".utf8))
        ) { error in
            XCTAssertEqual(error as? PhotoWallImagePrep.PrepError, .notAnImage)
        }
        XCTAssertThrowsError(
            try PhotoWallImagePrep.prepareJPEG(from: Data())
        ) { error in
            XCTAssertEqual(error as? PhotoWallImagePrep.PrepError, .notAnImage)
        }
    }
}
