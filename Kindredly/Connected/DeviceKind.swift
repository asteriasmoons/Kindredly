import Foundation
#if canImport(UIKit)
import UIKit
#endif

enum DeviceKind {
    static var current: String {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #else
        "ios"
        #endif
    }
}
