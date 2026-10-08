import AppKit
import CloudKit
import Security

// Throwaway feasibility probe: does CloudKit work for a Developer ID-signed, non-sandboxed build launched outside Xcode?
// Writes a plain-text report to ~/Library/Application Support/melodiniq/cloudkit-probe.txt and exits.
let containerID = "iCloud.com.example.Melodiniq"
var lines: [String] = []
func note(_ s: String) { lines.append(s); print(s) }

func entitlement(_ key: String) -> String {
    guard let task = SecTaskCreateFromSelf(nil),
          let v = SecTaskCopyValueForEntitlement(task, key as CFString, nil) else { return "(absent)" }
    return "\(v)"
}

func run() async {
    note("sandboxed: \(entitlement("com.apple.security.app-sandbox"))")
    note("icloud-container-environment: \(entitlement("com.apple.developer.icloud-container-environment"))")
    note("icloud-services: \(entitlement("com.apple.developer.icloud-services"))")
    note("container-identifiers: \(entitlement("com.apple.developer.icloud-container-identifiers"))")
    let container = CKContainer(identifier: containerID)
    var verdict = "FAIL"
    do {
        let status = try await container.accountStatus()
        note("accountStatus: \(status.rawValue) (1 = available)")
        guard status == .available else { throw NSError(domain: "probe", code: 1, userInfo: [NSLocalizedDescriptionKey: "iCloud account not available"]) }
        let db = container.privateCloudDatabase
        let zone = CKRecordZone(zoneName: "ProbeZone")
        _ = try await db.modifyRecordZones(saving: [zone], deleting: [])
        note("zone saved")
        let id = CKRecord.ID(recordName: "probe-\(UUID().uuidString)", zoneID: zone.zoneID)
        let rec = CKRecord(recordType: "ProbeRecord", recordID: id)
        rec["note"] = "hello" as CKRecordValue
        // modifyRecords reports per-record failures in its results instead of throwing; check them.
        let saved = try await db.modifyRecords(saving: [rec], deleting: [])
        for (_, r) in saved.saveResults { _ = try r.get() }
        note("record saved")
        let back = try await db.record(for: id)
        note("record fetched: \(back["note"] as? String ?? "nil")")
        let deleted = try await db.modifyRecords(saving: [], deleting: [id])
        for (_, r) in deleted.deleteResults { try r.get() }
        note("record deleted")
        verdict = "PASS"
    } catch {
        note("error: \(error)")
        if let ck = error as? CKError { note("CKError code \(ck.code.rawValue): \(ck.localizedDescription)") }
    }
    note("VERDICT: \(verdict)")
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("melodiniq")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("cloudkit-probe.txt"), atomically: true, encoding: .utf8)
    exit(0)
}

Task { await run() }
NSApplication.shared.run()
