import Foundation
import CoreText
import ImageIO
import UniformTypeIdentifiers

/// Only the pixels carry the answer. No user content, chat history or host tools enter a probe.
struct ModelImageChallenge: Sendable {
    let code: String
    let attachment: AIAgentMessage.Attachment

    init?(code: String) {
        self.code = code
        guard let canvas = CGContext(data: nil, width: 224, height: 96, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 224, height: 96))
        canvas.setFillColor(gray: 0, alpha: 1)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: code, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]))
        canvas.textPosition = CGPoint(x: (224 - CTLineGetTypographicBounds(line, nil, nil, nil)) / 2, y: 22)
        CTLineDraw(line, canvas)
        let png = NSMutableData()
        guard let image = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        attachment = .init(kind: .image, name: "probe.png", mediaType: "image/png", byteCount: png.length,
                           image: .init(data: png as Data, mediaType: "image/png"))
    }
}
