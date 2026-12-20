import Foundation
import UniformTypeIdentifiers

/// The file types the storage bucket accepts. The server checks the same list and the file's actual contents.
enum MediaRules {
    private static let supported: Set<String> = [
        "image/jpeg", "image/png", "image/heic", "image/heif", "image/gif", "image/webp",
        "video/mp4", "video/quicktime", "application/pdf", "text/plain"
    ]

    static func mimeType(for identifier: String) -> String? {
        guard let type = UTType(identifier) else { return nil }
        if type.conforms(to: .plainText) { return "text/plain" }
        guard let mime = type.preferredMIMEType?.lowercased(), supported.contains(mime) else { return nil }
        return mime
    }
}
