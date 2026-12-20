import Foundation
import ImageIO
import UniformTypeIdentifiers

extension Simulator {
    /// The saved PNG and the returned bytes always have the same dimensions.
    @discardableResult
    public func screenshot(path: String? = nil, scale: Double = 1) throws -> Data {
        guard scale > 0, scale <= 1 else { throw LeanSimError.invalid("scale must be in (0, 1].") }
        // Xcode 27.2 can treat "-" as a literal filename even though help promises stdout.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let output = try xcode.simctl(["io", udid, "screenshot", "--type=png", file.path])
        var png = try Data(contentsOf: file)
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            throw LeanSimError.malformed(tool: "simctl io", reason: "Expected a PNG", stderr: output.stderr)
        }
        if scale < 1 { png = try downscalePNG(png, scale: scale) }
        if let path { try png.write(to: Self.screenshotDestination(path), options: .atomic) }
        return png
    }

    /// Where a screenshot may be saved: a `.png` path whose folder exists, and never over
    /// something that is not already a PNG (a symlink, a folder or any other file).
    static func screenshotDestination(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.pathExtension.lowercased() == "png" else {
            throw LeanSimError.invalid("Screenshots are saved as .png files; \(path) is not one.")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw LeanSimError.invalid("The folder for \(path) does not exist.")
        }
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
            let signature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle in
                defer { try? handle.close() }
                return try? handle.read(upToCount: 8)
            }
            guard attributes[.type] as? FileAttributeType == .typeRegular, head == signature else {
                throw LeanSimError.invalid("\(path) exists and is not a PNG. Refusing to overwrite it.")
            }
        }
        return url
    }
}

/// A PNG at a fraction of its size (longest side scaled), for returning images to a model.
public func downscalePNG(_ png: Data, scale: Double) throws -> Data {
    guard scale > 0, scale <= 1 else { throw LeanSimError.invalid("scale must be in (0, 1].") }
    guard scale < 1 else { return png }
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = info[kCGImagePropertyPixelWidth] as? Int,
          let height = info[kCGImagePropertyPixelHeight] as? Int else {
        throw LeanSimError.invalid("Expected a PNG.")
    }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: max(1, Int(Double(max(width, height)) * scale)),
    ]
    let data = NSMutableData()
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { throw LeanSimError.invalid("Could not resize screenshot.") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw LeanSimError.invalid("Could not encode PNG.") }
    return data as Data
}
