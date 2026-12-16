import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AppAgent

final class SessionScreenshotPerformanceTests: XCTestCase {
    func testPairedBenchmark() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["APPAGENT_SCREENSHOT_BENCHMARK"] else {
            throw XCTSkip("Set APPAGENT_SCREENSHOT_BENCHMARK=offline or to a local Demo config path.")
        }
        let offline = mode == "offline"
        let iterations = Int(env["APPAGENT_SCREENSHOT_SAMPLES"] ?? "") ?? (offline ? 20 : 5)
        let provider: AnthropicProvider
        if offline {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ScreenshotBenchmarkTransport.self]
            provider = AnthropicProvider(baseURL: "https://screenshot-pilot.invalid", apiKey: "fixture",
                                        apiProtocol: .openaiCompletions,
                                        models: [.init(id: "fixture", inputModalities: ["text", "image"])],
                                        requestTimeout: 10, session: URLSession(configuration: config))
        } else {
            provider = try BenchmarkEndpoint.provider(from: mode)
        }
        let image = try syntheticScreenshot()
        let history = screenshotHistory(image)
        let screenshotID = try XCTUnwrap(SessionScreenshots(history).ordered.first?.id)
        let cases = [
            BenchmarkCase(name: "text", prompt: "Check the earlier written note (TEXT CHECK). Reply with its exact code only.", answer: "TEXT-OK"),
            BenchmarkCase(name: "selected", prompt: "Look at \(screenshotID) (SELECTED CHECK). Reply with the exact large code visible inside the saved screenshot. Use the pixels.", answer: "PIXEL-7342"),
            BenchmarkCase(name: "reread", prompt: "Check the saved display (REREAD CHECK). Reply with the exact large code visible inside the earlier screenshot. Read the saved image if needed.", answer: "PIXEL-7342")
        ]
        let metrics = ScreenshotBenchmarkMetrics()
        let previousLogger = (Logger.isEnabled, Logger.minimumLevel, Logger.logsProviderPayloads, Logger.handler)
        Logger.handler = { _, line in
            metrics.capture(line)
        }
        Logger.logsProviderPayloads = false
        Logger.minimumLevel = .debug
        Logger.isEnabled = true
        defer {
            Logger.isEnabled = previousLogger.0
            Logger.minimumLevel = previousLogger.1
            Logger.logsProviderPayloads = previousLogger.2
            Logger.handler = previousLogger.3
        }
        print("SCREENSHOT_BENCH mode=\(offline ? "offline" : "live") model=\(provider.models[0].id) image_bytes=\(Data(base64Encoded: image.base64)?.count ?? 0) samples=\(iterations)")
        for item in cases {
            var baseline: [Sample] = []
            var pilot: [Sample] = []
            if offline {
                _ = await sample(item, enabled: false, history: history, provider: provider, metrics: metrics)
                _ = await sample(item, enabled: true, history: history, provider: provider, metrics: metrics)
            }
            for index in 0..<max(1, iterations) {
                for enabled in index.isMultiple(of: 2) ? [false, true] : [true, false] {
                    let value = await sample(item, enabled: enabled, history: history, provider: provider, metrics: metrics)
                    if enabled {
                        pilot.append(value)
                    } else {
                        baseline.append(value)
                    }
                    if let error = value.error {
                        print("SCREENSHOT_BENCH failure case=\(item.name) pilot=\(enabled) kind=\(error)")
                    }
                }
            }
            report(baseline, item: item.name, policy: "baseline")
            report(pilot, item: item.name, policy: "pilot")
            if offline {
                XCTAssertTrue((baseline + pilot).allSatisfy {
                    $0.answerMs != nil && !$0.bytes.isEmpty
                })
                XCTAssertTrue(pilot.allSatisfy {
                    $0.bytes.count == (item.name == "reread" ? 2 : 1)
                })
                if item.name != "selected" {
                    XCTAssertLessThan(pilot.first?.bytes.first ?? .max, baseline.first?.bytes.first ?? 0)
                }
            }
        }
    }

    private struct BenchmarkCase {
        let name: String
        let prompt: String
        let answer: String
    }

    private struct Sample {
        let answerMs: Int?
        let bytes: [Int]
        let error: String?
    }

    private func sample(
        _ item: BenchmarkCase, enabled: Bool, history: [AIAgentMessage],
        provider: any ModelProvider, metrics: ScreenshotBenchmarkMetrics
    ) async -> Sample {
        let (agent, session) = await makeScreenshotPilotSession(provider: provider, history: history, enabled: enabled)
        defer {
            withExtendedLifetime(agent) {
            }
        }
        metrics.clear()
        let start = DispatchTime.now().uptimeNanoseconds
        var attempt = ""
        var firstAnswer: Int?
        var valid = false
        var failure: String?
        for await event in session.sendMessage(item.prompt) {
            switch event {
            case .streamingContent(let text):
                attempt += text
                if firstAnswer == nil, attempt.contains(item.answer) {
                    firstAnswer = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                }
            case .completed(let finish):
                valid = finish.text.trimmingCharacters(in: .whitespacesAndNewlines) == item.answer
                if !valid {
                    failure = "incorrect_answer"
                }
            case .error(let error):
                failure = ErrorClassifier.classify(error).reason.rawValue
            default:
                break
            }
        }
        return Sample(answerMs: valid ? firstAnswer : nil, bytes: metrics.sizes, error: failure)
    }

    private func report(_ samples: [Sample], item: String, policy: String) {
        func p95(_ values: [Int]) -> String {
            let sorted = values.sorted()
            guard !sorted.isEmpty else {
                return "NA"
            }
            return String(sorted[Int(ceil(0.95 * Double(sorted.count))) - 1])
        }
        let times = samples.compactMap(\.answerMs)
        let firstBytes = samples.compactMap {
            $0.bytes.first
        }
        let totalBytes = samples.map {
            $0.bytes.reduce(0, +)
        }
        print("SCREENSHOT_BENCH case=\(item) policy=\(policy) success=\(times.count)/\(samples.count)"
              + " p95_first_bytes=\(p95(firstBytes))"
              + " p95_total_bytes=\(p95(totalBytes)) p95_answer_ms=\(p95(times))")
    }

    private func syntheticScreenshot() throws -> AIAgentMessage.ImageAttachment {
        let width = 960, height = 600
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let pixels = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        var seed: UInt32 = 42
        for index in 0..<(width * height * 4) {
            seed ^= seed << 13
            seed ^= seed >> 17
            seed ^= seed << 5
            pixels[index] = UInt8(truncatingIfNeeded: seed)
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 80, y: 170, width: 800, height: 250))
        context.textPosition = CGPoint(x: 155, y: 262)
        let text = NSAttributedString(string: "PIXEL-7342", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 100, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ])
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return .init(data: data as Data, mediaType: "image/jpeg")
    }
}

private final class ScreenshotBenchmarkMetrics: @unchecked Sendable {
    @Locked private(set) var sizes: [Int] = []
    func clear() {
        sizes = []
    }
    func capture(_ line: String) {
        guard line.contains(" phase=request_size "),
              let start = line.range(of: "payload=\"bytes=")?.upperBound,
              let count = Int(line[start...].prefix(while: \.isNumber)) else {
                  return
              }
        $sizes.mutate {
            $0.append(count)
        }
    }
}

private struct BenchmarkEndpoint: Decodable {
    let baseUrl: String
    let apiKey: String
    let api: APIProtocol
    let headers: [String: String]?
    let models: [ModelSpec]

    private struct Config: Decodable {
        struct Agents: Decodable {
            struct Defaults: Decodable {
                struct Model: Decodable {
                    let primary: String
                }
                let model: Model
            }
            let defaults: Defaults
        }
        let providers: [String: BenchmarkEndpoint]
        let agents: Agents
    }

    static func provider(from path: String) throws -> AnthropicProvider {
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let parts = config.agents.defaults.model.primary.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let endpoint = config.providers[String(parts[0])],
              let model = endpoint.models.first(where: {
                  $0.id == parts[1]
              }), model.allowsImageInput else {
            throw XCTSkip("The configured primary model does not declare compatible image input.")
        }
        return AnthropicProvider(baseURL: endpoint.baseUrl, apiKey: endpoint.apiKey, apiProtocol: endpoint.api,
                                 customHeaders: endpoint.headers ?? [:], models: [model],
                                 requestTimeout: 15, defaultRequestMaxTokens: 512)
    }
}

private final class ScreenshotBenchmarkTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, url.host == "screenshot-pilot.invalid", let body = bodyData() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let text = String(decoding: body, as: UTF8.self)
        let hasPixels = text.contains("\"type\":\"image_url\"")
        let isTextCase = text.contains("TEXT CHECK")
        let statusOrAnswer: String
        if isTextCase || hasPixels {
            let answer = isTextCase ? "TEXT-OK" : "PIXEL-7342"
            let response = #"{"choices":[{"delta":{"content":"\#(answer)"},"finish_reason":"stop"}]}"#
            statusOrAnswer = #"""
                data: \#(response)

                """#
        } else if let start = text.range(of: "screenshot_id=ss_")?.upperBound {
            let id = "ss_" + text[start...].prefix {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
            }
            let arguments = #"{"op":"read_image","screenshot_id":"\#(id)"}"#
            let chunk: [String: Any] = ["choices": [[
                "delta": ["tool_calls": [["index": 0, "id": "read", "type": "function",
                                          "function": ["name": "session", "arguments": arguments]]]],
                "finish_reason": "tool_calls"
            ]]]
            guard let data = try? JSONSerialization.data(withJSONObject: chunk) else {
                return
            }
            statusOrAnswer = "data: " + String(decoding: data, as: UTF8.self) + "\n\n"
        } else {
            statusOrAnswer = "data: {\"choices\":[{\"delta\":{\"content\":\"UNAVAILABLE\"},\"finish_reason\":\"stop\"}]}\n\n"
        }
        let delay = 0.15 + Double(body.count) * 8 / 20_000_000
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "text/event-stream"]) else {
                                                     return
                                                 }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((statusOrAnswer + "\ndata: [DONE]\n\n").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func bodyData() -> Data? {
        if let data = request.httpBody {
            return data
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer {
            stream.close()
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                return nil
            }
            if count == 0 {
                return data
            }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    override func stopLoading() {
    }
}
