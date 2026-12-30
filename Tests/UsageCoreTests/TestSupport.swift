import Foundation
@testable import UsageCore

func loadFixture(_ name: String) -> Data {
    let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!
    return try! Data(contentsOf: url)
}

/// Thread-safe box for capturing values inside @Sendable stub closures.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    func mutate(_ transform: (inout T) -> Void) {
        lock.withLock { transform(&_value) }
    }
}

/// Until `condition` holds, however slow the machine is: true as soon as it
/// does. Some two thousand tests start at once, and every step an engine takes
/// off the main actor waits its turn among them, on CI for more than a minute.
/// So the limit is only for what never comes, and proves nothing: what an
/// engine does by itself meanwhile, like the scan a minute after a write or the
/// poll after three, is for the test to rule out.
@MainActor
func eventually(_ condition: @MainActor () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(aWaitRanOut ? 20 : 180)
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    if await condition() { return true }
    aWaitRanOut = true
    return false
}

/// The run has failed by then. With an engine that does nothing at all, the
/// whole limit for each test in turn would take a suite an hour.
@MainActor private var aWaitRanOut = false

/// How long a client waits for a reply that must come. It crosses the main
/// actor, which other tests hold for seconds on a busy machine: only a real
/// hang takes this long.
let replyPatience: TimeInterval = 180

/// An answer the stand-in for the network keeps back until the test lets it
/// go, so that a request is out for as long as the test needs.
///
/// All stubbed requests of the process share one thread. Holding one stops
/// every other suite's, and so does a sleep in a handler: let it go soon.
final class HeldAnswer: Sendable {
    private let held = Box(false)
    private let gate = DispatchSemaphore(value: 0)

    /// For the handler. The limit is for a test that waits for the end of a
    /// request nobody took back, and shorter than the one of the tests whose
    /// requests wait behind it.
    func wait() {
        held.value = true
        // Signalled again: once open it stays open.
        if gate.wait(timeout: .now() + 120) == .success { gate.signal() }
        held.value = false
    }

    /// The request is out, and its answer isn't.
    var isHeld: Bool { held.value }

    func letGo() { gate.signal() }
}

/// URLProtocol stub that routes by bearer token, so concurrently running
/// suites never trample each other's handlers: every test registers its own
/// unique token and only sees its own requests.
final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    typealias FullHandler = @Sendable (URLRequest) throws -> (Int, Data, [String: String]?)

    private static let registry = Box<[String: FullHandler]>([:])

    static func register(token: String, handler: @escaping Handler) {
        registerWithHeaders(token: token) { request in
            let (status, data) = try handler(request)
            return (status, data, nil)
        }
    }

    /// Variant for tests that need response headers (e.g. Retry-After).
    static func registerWithHeaders(token: String, handler: @escaping FullHandler) {
        registry.mutate { $0[token] = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            let token = auth.replacingOccurrences(of: "Bearer ", with: "")
            guard let handler = Self.registry.value[token] else {
                throw URLError(.unsupportedURL)
            }
            let (status, data, headers) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

func uniqueToken() -> String {
    "tok-\(UUID().uuidString)"
}

func stubbedClient() -> UsageClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    // Not the usual minute: a request may wait behind a held one.
    config.timeoutIntervalForRequest = replyPatience
    return UsageClient(session: URLSession(configuration: config))
}

struct StubCredentialSource: CredentialSource {
    let name = "stub"
    let result: Result<String, CredentialError>

    func readCredential() throws -> Credential {
        Credential(accessToken: try result.get(), sourceName: name)
    }
}

func temporaryCache() -> UsageCache {
    UsageCache(directory: FileManager.default.temporaryDirectory
        .appending(path: "claude-usage-tests-\(UUID().uuidString)"))
}

func makeService(
    token: String,
    credential: Result<String, CredentialError>? = nil,
    cache: UsageCache
) -> UsageService {
    UsageService(
        provider: ClaudeProvider(
            credentials: CredentialChain(
                sources: [StubCredentialSource(result: credential ?? .success(token))]),
            client: stubbedClient()),
        cache: cache,
        retryDelay: .zero
    )
}

/// A snapshot built the way the Claude provider builds one — the shorthand
/// most suites want when they just need "a decoded snapshot of this fixture".
func makeSnapshot(
    response: UsageResponse, fetchedAt: Date = Date(),
    thresholds: Thresholds = .standard
) -> Snapshot {
    MeterBuilder.snapshot(from: response, fetchedAt: fetchedAt, thresholds: thresholds)
}
