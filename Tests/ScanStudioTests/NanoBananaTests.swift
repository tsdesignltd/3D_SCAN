import XCTest
@testable import ScanStudio

final class NanoBananaTests: XCTestCase {
    func testBlankNotesUseStandardPrompt() {
        let standard = NanoBananaClient.prompt(azimuth: 90, elevation: 35)
        XCTAssertEqual(standard, NanoBananaClient.prompt(azimuth: 90, elevation: 35, instructions: "  \n　"))
        XCTAssertFalse(standard.contains("user instructions"))
    }

    func testJapaneseNotesReachEveryRequest() throws {
        let notes = "幌は開いた状態。\n「白い車体」と純正ホイールを維持。"
        let client = NanoBananaClient(apiKey: "test-only", instructions: notes)
        for view in NanoBananaClient.angles(count: 12) {
            let req = try client.request(references: [Data([1])], azimuth: view.azimuth, elevation: view.elevation)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
            let contents = try XCTUnwrap(json["contents"] as? [[String: Any]])
            let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
            let prompt = try XCTUnwrap(parts.last?["text"] as? String)
            XCTAssertTrue(prompt.hasSuffix(notes))
            XCTAssertTrue(prompt.contains("azimuth \(view.azimuth) degrees"))
            XCTAssertTrue(prompt.contains("elevation \(view.elevation) degrees"))
        }
    }

    func testRequest() throws {
        let request = try NanoBananaClient(apiKey: "test-only").request(references: [Data([1, 2, 3])], azimuth: 90, elevation: 35)
        XCTAssertEqual(request.url?.absoluteString, "https://generativelanguage.googleapis.com/v1beta/models/gemini-nano-banana-3:generateContent")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "test-only")
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let contents = try XCTUnwrap(json["contents"] as? [[String: Any]])
        let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual((parts[0]["inlineData"] as? [String: String])?["data"], "AQID")
        XCTAssertTrue((parts[1]["text"] as? String)?.contains("90 degrees") == true)
        let config = try XCTUnwrap(json["generationConfig"] as? [String: Any])
        XCTAssertEqual(config["responseModalities"] as? [String], ["IMAGE"])
        XCTAssertEqual((config["imageConfig"] as? [String: String])?["imageSize"], "1K")
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("test-only"))
    }

    func testResponseSkipsThought() throws {
        let response = """
        {"candidates":[{"content":{"parts":[{"thought":true,"inlineData":{"mimeType":"image/png","data":"AQ=="}},{"text":"caption"},{"inlineData":{"mimeType":"image/jpeg","data":"AgM="}}]}}]}
        """
        XCTAssertEqual(try NanoBananaClient.image(from: Data(response.utf8)), Data([2, 3]))
        XCTAssertThrowsError(try NanoBananaClient.image(from: Data("{\"candidates\":[]}".utf8)))
    }

    func testSixViewsAllowSparseInputs() {
        XCTAssertEqual(NanoBananaClient.counts, [6, 12, 18, 24])
        let views = NanoBananaClient.angles(count: 6)
        XCTAssertEqual(views.filter { $0.elevation == 0 }.count, 4)
        XCTAssertEqual(views.filter { $0.elevation == 35 }.count, 2)
        for originals in 1...3 {
            XCTAssertGreaterThanOrEqual(originals + views.count, NanoBananaClient.minimumImages(supplemented: true))
        }
        XCTAssertEqual(NanoBananaClient.minimumImages(supplemented: false), 10)
    }

    func testOrbitCounts() {
        for count in NanoBananaClient.counts {
            let angles = NanoBananaClient.angles(count: count)
            XCTAssertEqual(angles.count, count)
            XCTAssertEqual(Set(angles.map { "\($0.azimuth)-\($0.elevation)" }).count, count)
            XCTAssertTrue(angles.contains { $0.elevation == 35 })
            XCTAssertTrue(angles.allSatisfy { (0..<360).contains($0.azimuth) })
        }
    }
}
