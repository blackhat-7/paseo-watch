import Foundation
import XCTest
@testable import PaseoWatchCore

final class VoiceTraceTests: XCTestCase {
    private func entries(_ url: URL) throws -> [[String: Any]] {
        VoiceTrace.writer.sync {}
        return try Data(contentsOf: url).split(separator: 0x0A).map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }

    func testTraceHeaderIsScopedAndNeverAppliedToPollsOrPermissions() throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://example.org")), token: "private-test-token")
        let client = GatewayHTTPClient(config: config)
        let request = GatewayRequest.interpret("private words")
        let header = "X-Paseo-Trace"
        XCTAssertNil(try client.makeRequest(request).value(forHTTPHeaderField: header))
        let trace = VoiceTrace()
        try VoiceTrace.$current.withValue(trace) {
            for operation in [request, .prepareTranscription, .transcribe(Data(), format: .aac), .transcribe(Data()), .workspaces(), .message(agentId: "1", text: "Private", messageId: "2")] {
                XCTAssertEqual(try client.makeRequest(operation).value(forHTTPHeaderField: header), trace.id.uuidString)
            }
            for operation in [GatewayRequest.snapshot, .timeline(agentId: "1"),
                              .permission(requestId: "a", agentId: "1", behavior: .allow)] {
                XCTAssertNil(try client.makeRequest(operation).value(forHTTPHeaderField: header))
            }
        }
        XCTAssertNil(VoiceTrace.current)
    }

    @MainActor
    func testTranscriptionFailureRecordedBeforeErrorIsPresentedWithoutContent() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = VoiceTrace(file: url)
        let store = PaseoWatchStore(gatewayStorage: TraceConfig(), gatewayFactory: { _ in TraceGateway() })
        await store.loadForShortcut()
        try await VoiceTrace.$current.withValue(trace) {
            do {
                _ = try await store.transcribe(Data("private audio".utf8))
                XCTFail("HTTP failure expected")
            } catch is VoiceFailure {}
            trace.failed(GatewayHTTPClient.ClientError.network(-1200), computer: .pc)
            trace.failed(NSError(domain: "private details", code: 2), computer: .mac)
        }
        let rows = try entries(url)
        XCTAssertEqual(rows.compactMap { $0["stage"] as? String }, ["transcribe", "httpError", "networkError", "invalidResponse"])
        XCTAssertEqual(rows.compactMap { $0["code"] as? Int }, [400, -1200])
        XCTAssertTrue(rows.allSatisfy { $0["trace"] as? String == trace.id.uuidString })
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("private"))
    }

    func testRotationPreservesWholeEventsAndWritingFailureIsHarmless() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = VoiceTrace(file: url)
        for _ in 0..<400 { first.mark(.listening) }
        let second = VoiceTrace(file: url)
        second.mark(.silence)
        VoiceTrace(file: url.appendingPathComponent("invalid")).mark(.failed)
        let rows = try entries(url)
        XCTAssertTrue(rows.count < 400 && rows.count > 1)
        XCTAssertEqual(rows.first?["trace"] as? String, first.id.uuidString)
        XCTAssertEqual(rows.last?["trace"] as? String, second.id.uuidString)
        XCTAssertEqual(rows.last?["stage"] as? String, "silence")
        XCTAssertLessThanOrEqual(try Data(contentsOf: url).count, 32 * 1024)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
    }
}

private struct TraceConfig: GatewayConfigurationStorage {
    func load() throws -> GatewayConfig? {
        try GatewayConfig(baseURL: URL(string: "https://example.org")!, token: "private-test-token")
    }
}

private struct TraceGateway: GatewayClient {
    func request(_ request: GatewayRequest) async throws -> PaseoWireMessages.Object {
        if case .snapshot = request {
            return ["connected": .bool(true), "serverId": .string("private-server"),
                    "agents": .array([]), "permissions": .array([])]
        }
        XCTAssertNotNil(VoiceTrace.current)
        throw GatewayHTTPClient.ClientError.http(400)
    }
}
