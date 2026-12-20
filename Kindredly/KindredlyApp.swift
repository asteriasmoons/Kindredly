import Supabase
import SwiftUI
import UIKit

@main
struct KindredlyApp: App {
    @UIApplicationDelegateAdaptor(KindredlyAppDelegate.self) private var appDelegate
    @State private var store = KindredStore(
        vault: AccountVault(storage: KeychainLocalStorage(service: "im.lystaria.Kindredly.accounts")),
        configuration: .current
    )

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(store)
                .task {
                    appDelegate.store = store
                    UIApplication.shared.registerForRemoteNotifications()
                }
        }
    }
}

/// Passes the device's push token to the signed-in account. Delivery stays off until push is configured on the server.
@MainActor
final class KindredlyAppDelegate: NSObject, UIApplicationDelegate {
    weak var store: KindredStore?

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        store?.registerDevice(token: deviceToken.map { String(format: "%02x", Int($0)) }.joined())
    }
}
