import AuthenticationServices
import SwiftUI
import WebKit
import Observation

private struct AudioParticipant: Decodable, Identifiable {
    var id: String { identity }
    let identity: String
    let name: String
    let speaking: Bool
}

private struct AudioEvent: Decodable {
    var state: String?
    var message: String?
    var muted: Bool?
    var deafened: Bool?
    var canSpeak: Bool?
    var canManage: Bool?
    var requested: Bool?
    var participants: [AudioParticipant]?
    var requests: [AudioParticipant]?
}

@Observable
@MainActor
private final class AudioRoomSession {
    var status = "Preparing audio…"
    var state = "connecting"
    var muted = true
    var deafened = false
    var canSpeak = false
    var canManage = false
    var requested = false
    var participants: [AudioParticipant] = []
    var requests: [AudioParticipant] = []
    @ObservationIgnored weak var webView: WKWebView?

    func event(_ value: AudioEvent) {
        if let state = value.state { self.state = state }
        if let message = value.message { status = message }
        if let muted = value.muted { self.muted = muted }
        if let deafened = value.deafened { self.deafened = deafened }
        if let canSpeak = value.canSpeak { self.canSpeak = canSpeak }
        if let canManage = value.canManage { self.canManage = canManage }
        if let requested = value.requested { self.requested = requested }
        if let participants = value.participants { self.participants = participants }
        if let requests = value.requests { self.requests = requests }
    }

    func command(_ action: String, participant: String = "") {
        guard let webView else { return }
        webView.callAsyncJavaScript("return await window.kindredlyAudio?.command(action, participant);",
                                    arguments: ["action": action, "participant": participant],
                                    in: nil, in: .page) { [weak self] result in
            if case .failure = result { self?.status = "The audio service could not complete this action." }
        }
    }
}

struct AudioChannelView: View {
    @Environment(KindredStore.self) private var store
    let community: Community
    let channel: CommunityChannel
    @State private var joined = false

    private var destination: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "KindredlyAudioRoomURL") as? String,
              var components = URLComponents(string: value), components.scheme == "https",
              components.host != nil, components.user == nil, components.password == nil,
              components.path == "/kindredly/audio-room", components.fragment == nil else { return nil }
        components.queryItems = [
            URLQueryItem(name: "community", value: community.id.uuidString.lowercased()),
            URLQueryItem(name: "channel", value: channel.id.uuidString.lowercased()),
            URLQueryItem(name: "kind", value: channel.kind == .stage ? "stage" : "voice")
        ]
        return components.url
    }

    var body: some View {
        PageContent {
            VStack(alignment: .leading, spacing: 13) {
                AssetLabel(channel.kind == .stage ? "Live stage" : "Voice room", channel.kind.icon).font(.headline)
                if !channel.topic.isEmpty { Text(channel.topic).foregroundStyle(.secondary) }
                if store.mode == .preview {
                    Text("Live audio is unavailable in the local preview.").font(.subheadline).foregroundStyle(.secondary)
                } else if destination == nil {
                    Text("Live audio hasn’t been configured for this workspace.").font(.subheadline).foregroundStyle(.secondary)
                } else if !community.allows(.connect, user: store.me, channel: channel) {
                    Text("Your role cannot join this room.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Button(channel.kind == .stage ? "Join stage" : "Join voice") { joined = true }.buttonStyle(.borderedProminent)
                }
            }.kindredCard()
        }
        .sheet(isPresented: $joined) {
            if let destination {
                AudioSessionView(url: destination, title: channel.name, stage: channel.kind == .stage)
            }
        }
    }
}

private struct AudioChallenge: Decodable {
    let id: String
    let nonce: String
}

private struct AudioAdmission: Decodable {
    let code: String
}

private enum AudioAuthentication {
    static func request<Response: Decodable>(
        _ action: String, base: URL, values: [String: String], response: Response.Type
    ) async throws -> Response {
        guard var destination = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw KindredError("The audio service URL is invalid.")
        }
        destination.path = "/kindredly/api/audio/" + action
        destination.queryItems = nil
        destination.fragment = nil
        guard let url = destination.url else { throw KindredError("The audio service URL is invalid.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(values)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: RejectAudioRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, reply) = try await session.data(for: request)
        guard let reply = reply as? HTTPURLResponse, reply.statusCode == 200 else {
            throw KindredError("The configured audio service did not authorize this request.")
        }
        return try JSONDecoder().decode(response, from: data)
    }

    static func parameters(_ url: URL) -> [String: String] {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var result: [String: String] = [:]
        for part in parts where ["community", "channel", "kind"].contains(part.name) {
            result[part.name] = part.value
        }
        return result
    }
}

private final class RejectAudioRedirects: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct AudioSessionView: View {
    @Environment(KindredStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let url: URL
    let title: String
    let stage: Bool
    @State private var session = AudioRoomSession()
    @State private var end = false
    @State private var challenge: AudioChallenge?
    @State private var admission: AudioAdmission?
    @State private var authenticating = false
    @State private var authenticationError: String?

    var body: some View {
        NavigationStack {
            PageContent {
                if admission == nil {
                    authentication
                } else {
                    Text(session.status).font(.headline).accessibilityAddTraits(.updatesFrequently)
                }
                if session.state == "connected" {
                    controls
                    SectionHeading("In the room")
                    ForEach(session.participants) { person in
                        HStack {
                            Text(person.name)
                            Spacer()
                            if person.speaking { AssetLabel("Speaking", "micfill", size: 15).font(.caption) }
                            if stage && session.canManage {
                                Menu("Actions") {
                                    Button("Move to audience") { session.command("demote", participant: person.identity) }
                                }
                            }
                        }.kindredCard(padding: 10)
                    }
                    if stage && session.canManage && !session.requests.isEmpty {
                        SectionHeading("Speaker requests")
                        ForEach(session.requests) { person in
                            HStack {
                                Text(person.name)
                                Spacer()
                                Button("Approve") { session.command("approve", participant: person.identity) }
                                Button("Decline") { session.command("decline", participant: person.identity) }
                            }.kindredCard(padding: 10)
                        }
                    }
                }
                if let admission {
                    AudioRoomWebView(url: url, admission: admission.code, session: session)
                        .frame(height: session.state == "connected" ? 50 : 240)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .task { await refreshChallenge() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Leave", role: .destructive) { session.command("leave"); dismiss() }
                }
            }
            .confirmationDialog("End the stage for everyone?", isPresented: $end, titleVisibility: .visible) {
                Button("End stage", role: .destructive) { session.command("end") }
            }
        }
    }

    @ViewBuilder
    private var authentication: some View {
        if let authenticationError {
            Text(authenticationError).font(.subheadline).foregroundStyle(.secondary)
        }
        if authenticating {
            ProgressView("Contacting the audio service…")
        } else if let challenge {
            Text("Verify your account to join this room.").font(.headline)
            SignInWithAppleButton(.continue) { request in
                request.nonce = challenge.nonce
            } onCompletion: { result in
                switch result {
                case let .success(authorization):
                    guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                          credential.user == store.appleUser,
                          let data = credential.identityToken, let token = String(data: data, encoding: .utf8) else {
                        authenticationError = "Use the Apple account signed in to Kindredly."
                        return
                    }
                    Task { await authorize(token, challenge: challenge.id) }
                case let .failure(error):
                    if (error as? ASAuthorizationError)?.code != .canceled { authenticationError = error.localizedDescription }
                }
            }.frame(height: 48)
        } else {
            Button("Try again") { Task { await refreshChallenge() } }.buttonStyle(.bordered)
        }
    }

    private func refreshChallenge() async {
        guard !authenticating, admission == nil else { return }
        authenticating = true
        defer { authenticating = false }
        do {
            challenge = try await AudioAuthentication.request(
                "challenge", base: url, values: AudioAuthentication.parameters(url), response: AudioChallenge.self
            )
            authenticationError = nil
        } catch { authenticationError = error.localizedDescription }
    }

    private func authorize(_ token: String, challenge: String) async {
        authenticating = true
        defer { authenticating = false }
        do {
            var values = AudioAuthentication.parameters(url)
            values["identityToken"] = token
            values["challenge"] = challenge
            admission = try await AudioAuthentication.request("authorize", base: url, values: values, response: AudioAdmission.self)
            authenticationError = nil
        } catch {
            self.challenge = nil
            authenticationError = error.localizedDescription
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.canSpeak {
                Button {
                    session.command("microphone")
                } label: { AssetLabel(session.muted ? "Unmute microphone" : "Mute microphone", "micfill") }
                    .buttonStyle(.borderedProminent)
            } else if stage {
                Button(session.requested ? "Speaker request sent" : "Request to speak") { session.command("request") }
                    .buttonStyle(.bordered).disabled(session.requested)
            }
            Button(session.deafened ? "Resume room audio" : "Deafen") { session.command("deafen") }.buttonStyle(.bordered)
            if stage && session.canManage { Button("End stage", role: .destructive) { end = true } }
        }
    }
}

private struct AudioRoomWebView: UIViewRepresentable {
    let url: URL
    let admission: String
    let session: AudioRoomSession

    func makeCoordinator() -> Coordinator { Coordinator(url: url, session: session) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(context.coordinator, name: "kindredlyAudio")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        session.webView = web
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(["admission": admission])
        web.load(request)
        return web
    }

    func updateUIView(_ webView: WKWebView, context: Context) { }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "kindredlyAudio")
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let url: URL
        weak var session: AudioRoomSession?

        init(url: URL, session: AudioRoomSession) {
            self.url = url
            self.session = session
        }

        private func sameOrigin(_ candidate: URL?) -> Bool {
            guard let candidate else { return false }
            return candidate.scheme == "https" && candidate.host == url.host &&
                (candidate.port ?? 443) == (url.port ?? 443)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, sameOrigin(message.frameInfo.request.url),
                  let body = message.body as? [String: Any], JSONSerialization.isValidJSONObject(body),
                  let data = try? JSONSerialization.data(withJSONObject: body),
                  let event = try? JSONDecoder().decode(AudioEvent.self, from: data) else { return }
            session?.event(event)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            decisionHandler(sameOrigin(action.request.url) ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
            let allowed = type == .microphone && frame.isMainFrame && sameOrigin(frame.request.url) &&
                origin.host == url.host && origin.protocol == "https" && (origin.port == 0 ? 443 : origin.port) == (url.port ?? 443)
            decisionHandler(allowed ? .prompt : .deny)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            session?.state = "error"
            session?.status = "Couldn’t reach the audio service."
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            session?.state = "error"
            session?.status = "Audio disconnected. Leave and rejoin the room."
        }
    }
}
