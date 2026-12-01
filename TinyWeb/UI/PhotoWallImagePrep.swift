import Foundation
import UIKit

/// Prepares a picked photo for the wall: decode it with
/// `UIImage` (which applies the photo's orientation, so a
/// sideways photo is baked upright instead of staying
/// sideways), downscale so the longest side is at most
/// `maxLongestSide` pixels, and encode as JPEG at
/// `jpegQuality`. The result is the exact byte payload the
/// wall stores and displays — no wrapping layer — so it goes
/// to `Client.uploadBlob(_:kind:)` as-is.
public enum PhotoWallImagePrep {

    /// Longest-side cap, in pixels, for a posted wall photo.
    public static let maxLongestSide: CGFloat = 2048

    /// JPEG compression quality for a posted wall photo.
    public static let jpegQuality: CGFloat = 0.85

    /// A preparation failure, in plain words. Never a silent
    /// no-op: undecodable data and encode failures both throw.
    public enum PrepError: Error, Equatable {
        /// The bytes could not be decoded as an image.
        case notAnImage
        /// The decoded image could not be encoded as JPEG.
        case encodingFailed

        /// Plain-words reason, safe to show after a
        /// "couldn't be posted" lead-in.
        public var plainMessage: String {
            switch self {
            case .notAnImage:
                return "It couldn't be read as a photo."
            case .encodingFailed:
                return "It couldn't be prepared to send."
            }
        }
    }

    /// Decodes `data`, bakes its orientation upright,
    /// downscales the longest side to at most
    /// `maxLongestSide` pixels (never upscales), and returns
    /// JPEG bytes at `jpegQuality`.
    ///
    /// Throws `PrepError.notAnImage` when `data` is not a
    /// decodable image, and `PrepError.encodingFailed` when
    /// the prepared image cannot be encoded as JPEG.
    public static func prepareJPEG(from data: Data) throws -> Data {
        guard let image = UIImage(data: data), let cgImage = image.cgImage else {
            throw PrepError.notAnImage
        }
        // `image.size` is in points and already swapped for a
        // quarter-turn orientation; work in raw pixels off the
        // CGImage so the cap is exact whatever the scale is.
        let quarterTurn: Bool
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            quarterTurn = true
        default:
            quarterTurn = false
        }
        let pixelWidth = CGFloat(quarterTurn ? cgImage.height : cgImage.width)
        let pixelHeight = CGFloat(quarterTurn ? cgImage.width : cgImage.height)
        let longest = max(pixelWidth, pixelHeight)
        let factor = longest > maxLongestSide ? maxLongestSide / longest : 1
        let targetSize = CGSize(
            width: max(1, (pixelWidth * factor).rounded()),
            height: max(1, (pixelHeight * factor).rounded()))

        // Drawing the decoded image flattens its orientation
        // into the pixels (the renderer's image is `.up`), so
        // the JPEG that comes out displays upright everywhere.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format)
            .image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        guard let jpeg = rendered.jpegData(compressionQuality: jpegQuality) else {
            throw PrepError.encodingFailed
        }
        return jpeg
    }
}
