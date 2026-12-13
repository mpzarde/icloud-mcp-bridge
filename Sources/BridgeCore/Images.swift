import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum Images {
    /// Claude sees images up to about this size on the long edge without downscaling.
    public static let maxPixels = 1568

    public static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// Lets exactly one of several racing callbacks (result vs. timeout) proceed.
public final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    public init() {}

    public func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
