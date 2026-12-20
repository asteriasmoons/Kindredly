import CloudKit
import Foundation

/// Reads the private iCloud workspace that earlier versions created.
///
/// This exists only so a person can copy their own posts into a Kindredly account. It never writes to or deletes from
/// iCloud, and nothing else in the app uses CloudKit.
@MainActor
final class LegacyCloudReader {
    private static let container = CKContainer(identifier: "iCloud.im.lystaria.Kindredly")
    private var database: CKDatabase { Self.container.privateCloudDatabase }

    func find() async throws -> [LegacyWorkspace] {
        guard try await Self.container.accountStatus() == .available else {
            throw KindredError("Sign in to iCloud in Settings to look for your earlier workspace.")
        }
        var found: [LegacyWorkspace] = []
        for zone in try await database.allRecordZones() where zone.zoneID.zoneName.hasPrefix("Kindredly-") {
            let id = CKRecord.ID(recordName: "workspace-v1", zoneID: zone.zoneID)
            guard let record = try await fetch(id), let asset = record["document"] as? CKAsset, let url = asset.fileURL else { continue }
            let workspace = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: url))
            found.append(LegacyWorkspace(id: zone.zoneID.zoneName, workspace: workspace, source: .iCloud))
        }
        return found
    }

    func file(for item: BlockMedia, in legacy: LegacyWorkspace) async throws -> URL {
        if case let .device(folder) = legacy.source {
            let url = WorkspaceFiles(key: folder.lastPathComponent).url(for: item)
            if FileManager.default.fileExists(atPath: url.path) { return url }
            throw KindredError("“\(item.filename)” is missing from the earlier workspace on this device.")
        }
        let zone = CKRecordZone.ID(zoneName: legacy.id, ownerName: CKCurrentUserDefaultName)
        guard let record = try await fetch(CKRecord.ID(recordName: item.id.uuidString, zoneID: zone)),
              let asset = record["attachment"] as? CKAsset, let url = asset.fileURL else {
            throw KindredError("“\(item.filename)” could not be read from iCloud.")
        }
        return url
    }

    private func fetch(_ id: CKRecord.ID) async throws -> CKRecord? {
        do { return try await database.records(for: [id])[id]?.get() }
        catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return nil }
    }
}
