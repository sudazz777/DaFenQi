import Foundation

final class GitHubStub: URLProtocol {
    enum Scenario: String { case publicFile, fallback, limited }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let scenario = Scenario(rawValue: url.deletingPathExtension().lastPathComponent)!
        let api = url.host == "api.github.com"
        let response: (Int, [String: String], String)
        switch (scenario, api) {
        case (.publicFile, false):
            response = (200, [:], "raw")
        case (.fallback, false), (.limited, false):
            response = (503, [:], "")
        case (.fallback, true):
            precondition(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.raw+json")
            response = (200, [:], "fallback")
        case (.publicFile, true), (.limited, true):
            response = (403, ["X-RateLimit-Remaining": "0"], "")
        }
        let http = HTTPURLResponse(url: url, statusCode: response.0, httpVersion: nil, headerFields: response.1)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.2.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
struct RepositoryTests {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GitHubStub.self]
        let source = Repository(session: URLSession(configuration: config))
        let raw = try await source.read("publicFile.json")
        precondition(raw == Data("raw".utf8))
        let fallback = try await source.read("fallback.zip")
        precondition(fallback == Data("fallback".utf8))
        do {
            _ = try await source.read("limited.json")
            fatalError("Rate-limited API was accepted")
        } catch let error as ManagerError {
            precondition(error.text.contains("限制了更新查询"))
        }
        print("PASS public file first, API fallback, and rate limit messages")
    }
}
