#if canImport(UIKit)
import UIKit
import XCTest
@testable import AppAgent

@MainActor
final class ChatFileCardTests: XCTestCase {
    func testImageOnlyAssistantReplyKeepsItsOwnThumbnail() {
        let photo = AIAgentMessage.Attachment.image(jpegData: Data(), name: "reply.jpg")
        let rows = ChatMessageAssembler.assemble([
            AIAgentMessage(role: .user, content: [.text("画张图")], turnID: 1),
            AIAgentMessage(role: .assistant, content: [.attachment(photo)], turnID: 1)
        ])
        XCTAssertEqual(rows.map(\.role), [.user, .assistant])
        XCTAssertEqual(rows.last?.attachments, [photo])
        XCTAssertEqual(rows.last?.text, "")
    }

    func testAssistantFilesSelectShareSheetOrFullScreenOriginal() throws {
        let session = AISession(id: UUID().uuidString)
        defer {
            try? ChatFile.removeFiles(for: session.id)
        }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300)).pngData { context in
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
        }
        for (name, data) in [("notes.text", Data("hello".utf8)), ("picture.png", png), ("snapshot", png)] {
            let output = try session.exportFile(data: data, named: name)
            let file = try XCTUnwrap(output.chatFile)
            let result = AIAgentMessage.ToolCallResult(toolCallId: "export", content: output.stringValue, file: file)
            let rows = ChatMessageAssembler.assemble([
                AIAgentMessage(role: .user, content: [.text("Export")], turnID: 1),
                AIAgentMessage(role: .user, content: [.toolResult(result)], turnID: 1)
            ])
            XCTAssertEqual(rows.last?.role, .assistant)
            XCTAssertEqual(rows.first?.files, [])
            XCTAssertEqual(rows.last?.files, [file])
            let card = ChatFileCard(file: file)
            let destination = card.destinationController()
            if data == png {
                let preview = try XCTUnwrap(destination as? ChatImagePreview)
                XCTAssertEqual(preview.modalPresentationStyle, .fullScreen)
                preview.view.frame = CGRect(x: 0, y: 0, width: 320, height: 640)
                preview.view.layoutIfNeeded()
                let scroll = try XCTUnwrap(preview.view.subviews.compactMap { view in
                    view as? UIScrollView
                }.first)
                let imageView = try XCTUnwrap(preview.viewForZooming(in: scroll) as? UIImageView)
                XCTAssertEqual(imageView.image?.cgImage?.width, UIImage(data: png)?.cgImage?.width)
                XCTAssertEqual(imageView.frame.size, CGSize(width: 320, height: 160))
                XCTAssertEqual(scroll.contentInset.top, 240, accuracy: 0.1)
                scroll.setZoomScale(2, animated: false)
                XCTAssertEqual(imageView.frame.size, CGSize(width: 640, height: 320))
                XCTAssertEqual(scroll.contentInset.top, 160, accuracy: 0.1)
            } else {
                XCTAssertTrue(destination is UIActivityViewController)
            }
        }
    }
}
#endif
