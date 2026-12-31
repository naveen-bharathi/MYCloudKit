import CloudKit
import XCTest
@testable import MYCloudKit

final class EncryptedDataResetRecoveryTests: XCTestCase {
    func testPendingZoneResyncIDsPersistAndDeduplicate() throws {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let firstCache = makeCache(at: directoryURL)
        let firstZone = CKRecordZone.ID(zoneName: "Project", ownerName: "owner-a")
        let secondZone = CKRecordZone.ID(zoneName: "Project", ownerName: "owner-b")

        try firstCache.addPendingZoneResyncIDs([firstZone, firstZone, secondZone])

        let restoredCache = makeCache(at: directoryURL)
        XCTAssertEqual(Set(restoredCache.pendingZoneResyncIDs()), Set([firstZone, secondZone]))

        try restoredCache.removePendingZoneResyncIDs([firstZone])
        XCTAssertEqual(makeCache(at: directoryURL).pendingZoneResyncIDs(), [secondZone])

        try restoredCache.removePendingZoneResyncIDs([secondZone])
        XCTAssertTrue(makeCache(at: directoryURL).pendingZoneResyncIDs().isEmpty)
    }

    func testDeletingEncodedSystemFieldsOnlyAffectsResetZone() throws {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let cache = makeCache(at: directoryURL)
        let resetZone = CKRecordZone.ID(zoneName: "Reset", ownerName: "owner")
        let unaffectedZone = CKRecordZone.ID(zoneName: "Unaffected", ownerName: "owner")
        let resetRecord = CKRecord(
            recordType: "Item",
            recordID: .init(recordName: "reset-record", zoneID: resetZone)
        )
        let unaffectedRecord = CKRecord(
            recordType: "Item",
            recordID: .init(recordName: "unaffected-record", zoneID: unaffectedZone)
        )

        cache.saveEncodedSystemFields(
            data: resetRecord.encodedSystemFields,
            for: resetRecord.recordID.recordName
        )
        cache.saveEncodedSystemFields(
            data: unaffectedRecord.encodedSystemFields,
            for: unaffectedRecord.recordID.recordName
        )

        cache.deleteEncodedSystemFields(in: resetZone)

        XCTAssertNil(cache.getEncodedSystemFields(for: resetRecord.recordID.recordName))
        XCTAssertNotNil(cache.getEncodedSystemFields(for: unaffectedRecord.recordID.recordName))
    }

    func testDefaultDelegateImplementationKeepsRecoveryPending() async {
        let delegate = DelegateWithoutRecoveryOptIn()

        let acknowledged = await delegate.didReceiveGroupIDsToResync(["Project"])

        XCTAssertFalse(acknowledged)
    }

    // MARK: - Resets reported as an error

    private let ownZone = CKRecordZone.ID(zoneName: "Own", ownerName: CKCurrentUserDefaultName)
    private let otherZone = CKRecordZone.ID(zoneName: "Other", ownerName: CKCurrentUserDefaultName)
    private let sharedZone = CKRecordZone.ID(zoneName: "Shared", ownerName: "owner")
    private let resetError = CKError(.zoneNotFound, userInfo: [CKErrorUserDidResetEncryptedDataKey: NSNumber(value: true)])

    func testZoneFetchFailureFromAResetIsNotJustAMissingZone() {
        var changes = MYSyncEngine.ZoneChanges()

        changes.recordFailure(resetError, for: ownZone)
        changes.recordFailure(CKError(.zoneNotFound), for: otherZone)

        XCTAssertEqual(changes.encryptedDataResetZoneIDs, [ownZone])
        XCTAssertEqual(changes.missingZoneIDs, [otherZone])
        XCTAssertTrue(changes.errors.isEmpty)
    }

    func testResetFoundWhenRetryingAnExpiredZoneIsKept() {
        var changes = MYSyncEngine.ZoneChanges()
        changes.recordFailure(CKError(.changeTokenExpired), for: ownZone)
        var retry = MYSyncEngine.ZoneChanges()
        retry.recordFailure(resetError, for: ownZone)

        changes.replaceResults(for: [ownZone], with: retry)

        XCTAssertEqual(changes.encryptedDataResetZoneIDs, [ownZone])
        XCTAssertTrue(changes.expiredZoneErrors.isEmpty)
    }

    func testSaveAndDeleteFailuresFromAResetAreFound() {
        let result: MYSyncEngine.ModifyRecordsResult = (
            saveResults: [
                .init(recordName: "a", zoneID: ownZone): .failure(resetError),
                .init(recordName: "b", zoneID: ownZone): .failure(resetError)
            ],
            deleteResults: [.init(recordName: "c", zoneID: otherZone): .failure(resetError)]
        )

        XCTAssertEqual(Set(MYSyncEngine.encryptedDataResetZoneIDs(in: result)), [ownZone, otherZone])
        XCTAssertEqual(MYSyncEngine.encryptedDataResetZoneIDs(in: result).count, 2)
    }

    /// A first upload fails with a plain `zoneNotFound`, and only its owner can re-create a shared zone.
    func testOtherMissingZonesAreNotResets() {
        let notReset = CKError(.zoneNotFound, userInfo: [CKErrorUserDidResetEncryptedDataKey: NSNumber(value: false)])

        XCTAssertFalse(MYSyncEngine.isEncryptedDataReset(CKError(.zoneNotFound), in: ownZone))
        XCTAssertFalse(MYSyncEngine.isEncryptedDataReset(notReset, in: ownZone))
        XCTAssertFalse(MYSyncEngine.isEncryptedDataReset(CKError(.userDeletedZone), in: ownZone))
        XCTAssertFalse(MYSyncEngine.isEncryptedDataReset(resetError, in: sharedZone))
    }

    /// The request survives a relaunch, so the zone can be re-created straight away.
    func testAResetIsRememberedAndOnlyItsZoneIsForgotten() throws {
        let directoryURL = temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let suiteName = "MYCloudKitTests-\(UUID().uuidString)"
        let userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removePersistentDomain(forName: suiteName) }
        let cache = makeCache(at: directoryURL)
        cache.setZoneIDs([ownZone, otherZone])
        for zoneID in [ownZone, otherZone] {
            let record = CKRecord(recordType: "Item", recordID: .init(recordName: zoneID.zoneName, zoneID: zoneID))
            cache.saveEncodedSystemFields(data: record.encodedSystemFields, for: zoneID.zoneName)
        }

        try MYSyncEngine.prepareForEncryptedDataReset(in: [ownZone, ownZone], userDefaults: userDefaults, cache: cache)

        XCTAssertEqual(makeCache(at: directoryURL).pendingZoneResyncIDs(), [ownZone])
        XCTAssertEqual(cache.getZoneIDs(), [otherZone])
        XCTAssertNil(cache.getEncodedSystemFields(for: "Own"))
        XCTAssertNotNil(cache.getEncodedSystemFields(for: "Other"))
    }

    private func makeCache(at directoryURL: URL) -> MYSyncEngine.Cache {
        .init(
            cacheDirectoryURL: directoryURL,
            logger: .init(currentLevel: .none)
        )
    }

    private func temporaryDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MYCloudKitTests")
            .appendingPathComponent(UUID().uuidString)
    }
}

private final class DelegateWithoutRecoveryOptIn: MYSyncDelegate {
    func didReceiveRecordsToSave(_ records: [MYSyncEngine.FetchedRecord]) async -> Bool {
        true
    }

    func didReceiveRecordsToDelete(
        _ records: [(myRecordID: String, myRecordType: MYRecordType)]
    ) async -> Bool {
        true
    }

    func didReceiveGroupIDsToDelete(_ ids: [String]) async -> Bool {
        true
    }

    func handleUnsyncableRecord(
        recordID: String,
        recordType: MYRecordType,
        reason: String,
        error: Error
    ) -> [any MYRecordConvertible]? {
        nil
    }

    func syncableRecordTypesInDependencyOrder() -> [MYRecordType] {
        ["Item"]
    }
}
