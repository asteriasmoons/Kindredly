import Foundation
import Supabase

/// One signed-in account on this device. Sessions are separate, so switching never mixes two people's data.
struct KnownAccount: Codable, Identifiable, Equatable {
    var id: UUID
    var slot: UUID
    var name: String
    var handle: String
    var email: String?
}

/// Remembers which accounts are on this device. Each account's session lives in its own Keychain entry.
@MainActor
final class AccountVault {
    private struct Registry: Codable {
        var accounts: [KnownAccount] = []
        var active: UUID?
        /// Kept until an emailed link returns to the app, because that link needs the verifier stored in this slot.
        var signIn = UUID()
        var installation = UUID()
    }

    private static let key = "account-registry"
    private let storage: any AuthLocalStorage
    private var registry: Registry

    init(storage: any AuthLocalStorage) {
        self.storage = storage
        if let data = try? storage.retrieve(key: Self.key), let value = try? JSONDecoder().decode(Registry.self, from: data) { registry = value }
        else { registry = Registry() }
    }

    var accounts: [KnownAccount] { registry.accounts }
    var active: KnownAccount? { registry.accounts.first { $0.id == registry.active } }
    var signInSlot: UUID { registry.signIn }
    var installation: UUID { registry.installation }

    func client(for slot: UUID, configuration: BackendConfiguration) -> SupabaseClient {
        SupabaseClient(supabaseURL: configuration.url, supabaseKey: configuration.key, options: SupabaseClientOptions(
            auth: .init(storage: storage, redirectToURL: BackendConfiguration.callback, storageKey: "session-" + slot.uuidString,
                        flowType: .pkce, emitLocalSessionAsInitialSession: true)
        ))
    }

    /// Records a finished sign-in. Signing in again to a known account reuses that account instead of adding a duplicate.
    func adopt(id: UUID, email: String?) throws {
        var account = registry.accounts.first { $0.id == id } ?? KnownAccount(id: id, slot: registry.signIn, name: "", handle: "", email: email)
        if account.slot != registry.signIn { try? storage.remove(key: "session-" + account.slot.uuidString) }
        account.slot = registry.signIn
        account.email = email ?? account.email
        registry.accounts.removeAll { $0.id == id }
        registry.accounts.insert(account, at: 0)
        registry.active = id
        registry.signIn = UUID()
        try save()
    }

    func activate(_ id: UUID?) throws {
        registry.active = id
        try save()
    }

    func describe(_ person: Person) {
        guard let index = registry.accounts.firstIndex(where: { $0.id == person.id }),
              registry.accounts[index].name != person.name || registry.accounts[index].handle != person.handle else { return }
        registry.accounts[index].name = person.name
        registry.accounts[index].handle = person.handle
        try? save()
    }

    func remove(_ id: UUID) {
        if let account = registry.accounts.first(where: { $0.id == id }) { try? storage.remove(key: "session-" + account.slot.uuidString) }
        registry.accounts.removeAll { $0.id == id }
        if registry.active == id { registry.active = nil }
        try? save()
    }

    private func save() throws { try storage.store(key: Self.key, value: JSONEncoder().encode(registry)) }
}
