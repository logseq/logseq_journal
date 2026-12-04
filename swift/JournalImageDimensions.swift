import Foundation
import ImageIO

struct JournalImageDimensions: Encodable, Sendable {
  let width: Int
  let height: Int

  static func read(path: String) -> Self? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, options),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, width > 0,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, height > 0
    else { return nil }

    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)
      .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) }
    switch orientation {
    case .left, .leftMirrored, .right, .rightMirrored:
      return Self(width: height, height: width)
    default:
      return Self(width: width, height: height)
    }
  }
}
