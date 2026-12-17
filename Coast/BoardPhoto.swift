import CoreImage
import Observation
import OSLog
import UIKit
import Vision

/// The rider's own picture of their board, shown in place of the model's top view. It stays on this iPhone.
@MainActor @Observable
final class BoardPhoto {
    static let shared = BoardPhoto()
    /// The longest side kept, enough for the Board tab at 3x.
    nonisolated static let maxSide: CGFloat = 1536

    private(set) var image: UIImage?

    private static var file: URL { URL.applicationSupportDirectory.appending(path: "BoardPhoto.png") }
    private nonisolated static let log = Logger(subsystem: "Coast", category: "BoardPhoto")

    private init() {
        image = UIImage(contentsOfFile: Self.file.path(percentEncoded: false))
    }

    /// Saves a picked photo, cut out from its background when Vision finds the board. False when it can't be read.
    func set(_ data: Data) async -> Bool {
        guard let png = await Task.detached(priority: .userInitiated, operation: { Self.prepare(data) }).value,
              let picture = UIImage(data: png) else { return false }
        do {
            try FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
            try png.write(to: Self.file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var file = Self.file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
        } catch {
            Self.log.error("Board photo not saved, code \((error as NSError).code).")
            return false
        }
        image = picture
        return true
    }

    func remove() {
        do {
            try FileManager.default.removeItem(at: Self.file)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            Self.log.error("Board photo not removed, code \((error as NSError).code).")
        }
        image = nil
    }

    /// Upright, scaled down and, when Vision separates a subject, cut out. PNG keeps the transparency.
    nonisolated static func prepare(_ data: Data) -> Data? {
        guard let source = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let scale = min(1, maxSide / max(source.extent.width, source.extent.height))
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let picture = cutout(scaled) ?? scaled
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CIContext().pngRepresentation(of: picture, format: .RGBA8, colorSpace: space)
    }

    /// The photo's subjects on a clear background, cropped to them. Nil when Vision finds none or isn't
    /// available, as on some simulators; the whole photo is used then.
    nonisolated static func cutout(_ image: CIImage) -> CIImage? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(ciImage: image)
        do {
            try handler.perform([request])
            guard let result = request.results?.first, !result.allInstances.isEmpty else { return nil }
            let buffer = try result.generateMaskedImage(ofInstances: result.allInstances, from: handler,
                                                        croppedToInstancesExtent: true)
            return CIImage(cvPixelBuffer: buffer)
        } catch {
            log.info("No cut-out for the board photo, code \((error as NSError).code).")
            return nil
        }
    }
}
