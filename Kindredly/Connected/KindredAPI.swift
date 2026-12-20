import Foundation
import Supabase
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Public project settings. The URL and publishable key are safe to ship. Secret keys never belong in the app.
struct BackendConfiguration: Equatable {
    let url: URL
    let key: String
    static let callback = URL(string: "kindredly://auth-callback")

    init?(url: String?, key: String?) {
        guard let url = url?.cleaned, let key = key?.cleaned, let address = URL(string: url), let host = address.host,
              address.scheme == "https" || ["127.0.0.1", "localhost"].contains(host),
              !key.isEmpty, !key.hasPrefix("sb_secret_") else { return nil }
        self.url = address
        self.key = key
    }

    static let current = BackendConfiguration(
        url: Bundle.main.object(forInfoDictionaryKey: "KindredlySupabaseURL") as? String,
        key: Bundle.main.object(forInfoDictionaryKey: "KindredlySupabasePublishableKey") as? String
    )
}

struct APIFailure: LocalizedError, Equatable {
    let status: Int
    let code: String
    let message: String
    var retryAfter: Double?
    var errorDescription: String? { message }

    static let offline = APIFailure(status: 0, code: "offline", message: "You’re offline. Your changes are kept on this device.")

    var isOffline: Bool { status == 0 }
    /// The session is no longer valid, so signing in again is the only way forward.
    var endsSession: Bool { status == 401 }
    /// Trying the same request later can succeed.
    var isTemporary: Bool { status == 0 || status == 429 || status >= 500 }
    var isAccessLoss: Bool { status == 403 || status == 404 }
}

/// Typed access to the `kindredly` Edge Function and signed storage transfers.
@MainActor
final class KindredAPI {
    let configuration: BackendConfiguration
    let client: SupabaseClient
    private let transport: URLSession

    init(configuration: BackendConfiguration, client: SupabaseClient) {
        self.configuration = configuration
        self.client = client
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 30
        settings.waitsForConnectivity = false
        transport = URLSession(configuration: settings)
    }

    private func token() async throws -> String {
        do { return try await client.auth.session.accessToken }
        catch let error as URLError where error.code != .userAuthenticationRequired { throw APIFailure.offline }
        catch is CancellationError { throw CancellationError() }
        catch {
            // A stored session that fails to refresh for a network reason is still a valid session.
            if client.auth.currentSession != nil {
                guard let failure = error as? AuthError else { throw APIFailure.offline }
                if case let .api(_, _, _, response) = failure, response.statusCode == 429 || response.statusCode >= 500 {
                    throw APIFailure(status: 503, code: "unavailable", message: "Kindredly is unavailable right now. Try again in a moment.")
                }
            }
            throw APIFailure(status: 401, code: "unauthenticated", message: "Your session expired. Sign in again.")
        }
    }

    func send<Response: Decodable>(_ path: String, _ body: [String: JSONValue], as type: Response.Type = Response.self) async throws -> Response {
        var request = URLRequest(url: configuration.url.appendingPathComponent("functions/v1/kindredly/" + path))
        request.httpMethod = "POST"
        request.httpBody = try Wire.encoder.encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(configuration.key, forHTTPHeaderField: "apikey")
        request.setValue("Bearer " + (try await token()), forHTTPHeaderField: "Authorization")
        let data = try await perform { try await self.transport.data(for: request) }
        return try Wire.decoder.decode(Response.self, from: data)
    }

    private struct ErrorBody: Decodable {
        struct Detail: Decodable { let code: String; let message: String }
        let error: Detail
    }

    private func perform(_ work: () async throws -> (Data, URLResponse)) async throws -> Data {
        let data: Data, response: URLResponse
        do { (data, response) = try await work() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch is URLError { throw APIFailure.offline }
        guard let response = response as? HTTPURLResponse else { throw APIFailure.offline }
        if (200..<300).contains(response.statusCode) { return data }
        let detail = try? JSONDecoder().decode(ErrorBody.self, from: data).error
        throw APIFailure(status: response.statusCode, code: detail?.code ?? "unavailable",
                         message: detail?.message ?? "Kindredly is unavailable right now. Try again in a moment.",
                         retryAfter: response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
    }

    func read(_ section: RemoteSection, after page: PageCursor? = nil) async throws -> ReadResponse {
        let request = section.request.merging(page?.request ?? [:]) { _, new in new }
        do { return try await send("read", request) }
        catch let failure as APIFailure where failure.status >= 500 {
            // Reading changes nothing, so a brief server interruption is worth one more try before telling the person.
            try await Task.sleep(for: .milliseconds(600))
            return try await send("read", request)
        }
    }

    // MARK: Media

    private struct Reservation: Decodable {
        let state: String
        let bucket: String
        let path: String
    }
    private struct State: Decodable { let state: String }
    private struct Download: Decodable { let path: String }

    /// Reserves an identifier, uploads the file with the person's own session, then asks the server to inspect it.
    func upload(_ item: BlockMedia, from file: URL, progress: @escaping @MainActor (Double) -> Void) async throws {
        guard let mime = MediaRules.mimeType(for: item.contentType) else {
            throw APIFailure(status: 415, code: "unsupported_media", message: "“\(item.filename)” is not a supported file type.")
        }
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
        let reservation: Reservation = try await send("media/reserve", [
            "id": .id(item.id), "filename": .string(item.filename), "contentType": .string(item.contentType),
            "mime": .string(mime), "bytes": .integer(size)
        ])
        guard reservation.state != "ready" else { return }
        var request = URLRequest(url: configuration.url.appendingPathComponent("storage/v1/object/\(reservation.bucket)/\(reservation.path)"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        request.setValue("false", forHTTPHeaderField: "x-upsert")
        request.setValue(configuration.key, forHTTPHeaderField: "apikey")
        request.setValue("Bearer " + (try await token()), forHTTPHeaderField: "Authorization")
        do { _ = try await perform { try await UploadTransfer.send(request, file: file, progress: progress) } }
        catch let failure as APIFailure where failure.status == 409 || failure.status == 400 {
            // An earlier attempt may have stored the file before the connection dropped. The inspection below decides.
        }
        let _: State = try await send("media/finish", ["id": .id(item.id)])
    }

    func download(_ item: BlockMedia) async throws -> Data {
        let link: Download = try await send("media/resolve", ["id": .id(item.id)])
        guard let url = URL(string: link.path, relativeTo: configuration.url) else { throw APIFailure(status: 404, code: "not_found", message: "This attachment is unavailable.") }
        return try await perform { try await self.transport.data(from: url) }
    }

    func file(at path: String) async throws -> Data {
        guard let url = URL(string: path, relativeTo: configuration.url) else { throw APIFailure.offline }
        return try await perform { try await self.transport.data(from: url) }
    }
}

/// Reports upload progress, which the async URLSession methods do not expose on every platform.
private final class UploadTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let progress: @MainActor (Double) -> Void
    private let lock = NSLock()
    private nonisolated(unsafe) var body = Data()
    private nonisolated(unsafe) var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    private init(progress: @escaping @MainActor (Double) -> Void) { self.progress = progress }

    static func send(_ request: URLRequest, file: URL, progress: @escaping @MainActor (Double) -> Void) async throws -> (Data, URLResponse) {
        let transfer = UploadTransfer(progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: transfer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.uploadTask(with: request, fromFile: file)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(continuation)
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    private nonisolated func start(_ value: CheckedContinuation<(Data, URLResponse), Error>) {
        lock.withLock { continuation = value }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                                totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        let report = progress
        Task { @MainActor in report(fraction) }
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { body.append(data) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (waiting, data) = lock.withLock { () -> (CheckedContinuation<(Data, URLResponse), Error>?, Data) in
            defer { continuation = nil }
            return (continuation, body)
        }
        if let error { waiting?.resume(throwing: error) }
        else if let response = task.response { waiting?.resume(returning: (data, response)) }
        else { waiting?.resume(throwing: URLError(.badServerResponse)) }
    }
}
