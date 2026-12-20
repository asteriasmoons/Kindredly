import AuthenticationServices
import CryptoKit
import SwiftUI
import UIKit

/// A single-use value that ties an Apple identity token to this sign-in attempt.
struct AppleNonce {
    let value: String
    var hashed: String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", Int($0)) }.joined() }

    init() {
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz-._")
        var generator = SystemRandomNumberGenerator()
        value = String((0..<32).map { _ in alphabet.randomElement(using: &generator) ?? "0" })
    }
}

/// Asks Apple for a fresh authorization code. The server needs one to revoke Sign in with Apple when an account is deleted.
@MainActor
final class AppleConfirmation: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var continuation: CheckedContinuation<String, Error>?

    func code() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [ASAuthorizationAppleIDProvider().createRequest()])
            controller.delegate = self
            controller.presentationContextProvider = self
            controller.performRequests()
        }
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.keyWindow ?? scene.map { ASPresentationAnchor(windowScene: $0) } ?? ASPresentationAnchor()
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        let credential = authorization.credential as? ASAuthorizationAppleIDCredential
        if let data = credential?.authorizationCode { finish(.success(String(decoding: data, as: UTF8.self))) }
        else { finish(.failure(KindredError("Apple didn’t confirm your identity. Try again."))) }
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        finish(.failure((error as? ASAuthorizationError)?.code == .canceled ? CancellationError() : error))
    }

    private func finish(_ result: Result<String, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

struct AppleSignInButton: View {
    @Environment(KindredStore.self) private var store
    @State private var nonce = AppleNonce()

    var body: some View {
        SignInWithAppleButton(.continue) { request in
            nonce = AppleNonce()
            request.requestedScopes = [.fullName, .email]
            request.nonce = nonce.hashed
        } onCompletion: { result in
            switch result {
            case .success(let authorization):
                guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                      let token = credential.identityToken.map({ String(decoding: $0, as: UTF8.self) }) else {
                    store.error = "Apple didn’t return a sign-in token. Try again."
                    return
                }
                let name = credential.fullName?.formatted() ?? ""
                let nonce = nonce.value
                Task { await store.signIn(appleToken: token, nonce: nonce, name: name) }
            case .failure(let error):
                if (error as? ASAuthorizationError)?.code != .canceled { store.present(error) }
            }
        }
        .frame(height: 50)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .disabled(store.busy || store.configuration == nil)
    }
}
