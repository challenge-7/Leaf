### Arquivo: \⁠ ./Leaf/Repository/Enum/CollaborationLinker.swift\ ⁠
⁠ swift
//
//  CollaborationLinker.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation
import CloudKit

/// Connects completion counts to resident profiles for the collaboration chart.
///
/// `TaskRepositoryProtocol.completionCounts(during:)` returns counts keyed by
/// iCloud **account** record IDs. A resident's own record ID
/// (`ResidentProfile.id`) is a different identifier, so the link goes through
/// `ResidentProfile.accountRecordName`.
///
/// Usage:
/// ```swift
/// let counts = try await taskRepository.completionCounts(during: interval)
/// let residents = try await residentRepository.fetchAllResidents(householdID: householdID, in: context)
/// let summary = CollaborationLinker.link(residents: residents, counts: counts.counts)
/// ```
enum CollaborationLinker {

    /// Matches counts to residents by account record name.
    ///
    /// - Keys are compared by `recordName` only. The zone embedded in a
    ///   `CKRecord.ID` can differ between the value returned by
    ///   `userRecordID()` and the creator recorded on a record, while the
    ///   record name identifies the account.
    /// - Several keys with the same record name are added together.
    /// - Every resident appears in the result, with zero when there is no key.
    /// - Counts with no matching resident are returned in `unmatchedCounts`.
    /// - The resident name is never used to match.
    ///
    /// - Parameters:
    ///   - residents: All residents of the household.
    ///   - counts: The `counts` value returned by `completionCounts(during:)`.
    static func link(
        residents: [ResidentProfile],
        counts: [CKRecord.ID: Int]
    ) -> CollaborationSummary {
        var countsByAccount: [String: Int] = [:]
        for (accountID, count) in counts {
            countsByAccount[accountID.recordName, default: 0] += count
        }

        var seenResidentIDs = Set<CKRecord.ID>()
        var matchedAccounts = Set<String>()
        var contributions: [ResidentContribution] = []

        for resident in residents where seenResidentIDs.insert(resident.id).inserted {
            matchedAccounts.insert(resident.accountRecordName)
            contributions.append(
                ResidentContribution(
                    resident: resident,
                    completionCount: countsByAccount[resident.accountRecordName] ?? 0
                )
            )
        }

        contributions.sort(by: isOrderedBefore)

        let unmatched = countsByAccount.filter { !matchedAccounts.contains($0.key) }

        return CollaborationSummary(
            contributions: contributions,
            unmatchedCounts: unmatched
        )
    }

    private static func isOrderedBefore(
        _ lhs: ResidentContribution,
        _ rhs: ResidentContribution
    ) -> Bool {
        if lhs.completionCount != rhs.completionCount {
            return lhs.completionCount > rhs.completionCount
        }

        let nameOrder = lhs.resident.name.localizedCaseInsensitiveCompare(rhs.resident.name)
        if nameOrder != .orderedSame {
            return nameOrder == .orderedAscending
        }

        return lhs.resident.id.recordName < rhs.resident.id.recordName
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Enum/CloudKitSupport.swift\ ⁠
⁠ swift
//
//  CloudKitSupport.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation
import CloudKit

/// Helpers shared by the CloudKit repositories.
enum CloudKitSupport {

    /// Runs a CloudKit operation and turns CloudKit errors into ``HouseholdRepositoryError``.
    ///
    /// - Parameters:
    ///   - recordID: The record involved, used in `.recordNotFound` and `.saveConflict`.
    ///   - operation: The work to run.
    static func performCloudKitOperation<T>(
        recordID: @autoclosure () -> CKRecord.ID? = nil,
        operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch let error as HouseholdRepositoryError {
            throw error
        } catch let ckError as CKError {
            #if DEBUG
            print("[Leaf/CloudKit] \(ckError.leafMessage)")
            print("[Leaf/CloudKit] Código \(ckError.code.rawValue): \(ckError.localizedDescription)")
            #endif

            throw mapError(ckError, recordID: recordID())
        }
    }

    /// Checks that a record belongs to the zone of the context.
    ///
    /// - Throws: ``HouseholdRepositoryError/zoneMismatch(expected:actual:)`` when it does not.
    static func validateZoneMatch(
        recordID: CKRecord.ID,
        context: HouseholdContext
    ) throws {
        guard recordID.zoneID == context.zoneID else {
            throw HouseholdRepositoryError.zoneMismatch(
                expected: context.zoneID,
                actual: recordID.zoneID
            )
        }
    }

    /// Fetches a record, or returns `nil` if it does not exist.
    static func fetchExistingRecord(
        withID recordID: CKRecord.ID,
        in database: CKDatabase
    ) async throws -> CKRecord? {
        do {
            return try await database.record(for: recordID)
        } catch let ckError as CKError where ckError.code == .unknownItem {
            return nil
        }
    }

    /// Maps a `CKError` to the ``HouseholdRepositoryError`` that the app shows.
    static func mapError(
        _ ckError: CKError,
        recordID: CKRecord.ID? = nil
    ) -> HouseholdRepositoryError {
        switch ckError.code {
        case .networkUnavailable, .networkFailure:
            return .networkUnavailable
        case .notAuthenticated:
            return .notAuthenticated
        case .permissionFailure:
            return .permissionFailure
        case .zoneNotFound, .userDeletedZone:
            return .zoneDeleted
        case .requestRateLimited, .serviceUnavailable, .zoneBusy:
            return .rateLimited(retryAfterSeconds: ckError.retryAfterSeconds)
        case .unknownItem:
            if let recordID {
                return .recordNotFound(recordID)
            }
            return .cloudKit(ckError.code)
        case .serverRecordChanged:
            if let recordID {
                return .saveConflict(recordID)
            }
            return .cloudKit(ckError.code)
        default:
            return .cloudKit(ckError.code)
        }
    }

}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Models/HolseholdTaskIdentity.swift\ ⁠
⁠ swift
//
//  HolseholdTaskIdentity.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import Foundation
import CloudKit

/// Finds who created a household task.
enum HouseholdTaskIdentity {
    /// The account record name of the task creator, or `nil` if the task has no creator.
    ///
    /// CloudKit reports the signed-in user as the default user name, so it is replaced by `currentAccountID`.
    ///
    /// - Parameters:
    ///   - task: The task record.
    ///   - currentAccountID: The signed-in account.
    static func authorAccountName(of task: CKRecord, currentAccountID: CKRecord.ID) -> String? {
        guard let creator = task.creatorUserRecordID else {
            return nil
        }
        
        if creator.recordName == CKCurrentUserDefaultName {
            return currentAccountID.recordName
        }
        
        return creator.recordName
    }
    
    /// The tasks created by a resident.
    ///
    /// - Parameters:
    ///   - tasks: The tasks to filter.
    ///   - resident: The resident. Pass `nil` to keep every task.
    ///   - currentAccountID: The signed-in account.
    static func tasks(_ tasks: [CKRecord], for resident: ResidentProfile?, currentAccountID: CKRecord.ID) -> [CKRecord] {
        guard let resident else { return tasks }
        
        return tasks.filter {
            authorAccountName(of: $0, currentAccountID: currentAccountID) == resident.accountRecordName
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Models/ResidentProfile.swift\ ⁠
⁠ swift
//
//  ResidentProfile.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit

/// The editable profile fields, before anything is saved.
///
/// A draft can be incomplete. `avatar` is the stable key of an illustration in
/// the app catalog (`Face.rawValue`, for example `"Avatar3"`), never image data.
/// `Codable` so an unfinished profile can be kept on the device until the
/// household is known.
struct ResidentDraft: Codable, Equatable, Sendable {
    /// The resident's name. `nil` means "do not change" when updating.
    var name: String?
    /// The post-it color asset name. `nil` means "do not change" when updating.
    var color: String?
    /// The avatar asset name. `nil` means "do not change" when updating.
    var avatar: String?

    /// Creates a draft. Pass `nil` for the fields that should stay as saved.
    init(name: String?, color: String?, avatar: String?) {
        self.name = name
        self.color = color
        self.avatar = avatar
    }

    /// The avatar as a ``Face``, or `nil` if the draft has no valid avatar.
    var face: Face? {
        avatar.flatMap { Face(rawValue: $0) }
    }
}

/// A person who lives in the household.
struct ResidentProfile: Identifiable, Equatable, Sendable {
    /// The record ID of the profile in the household zone.
    let id: CKRecord.ID
    /// The resident's name.
    let name: String
    /// The post-it color asset name. It matches the avatar (see ``Face/postItColor``).
    let color: String
    /// The avatar asset name, for example `"Avatar3"`.
    let avatar: String
    /// The record name of the resident's iCloud account. Match task creators with it, never by name.
    let accountRecordName: String
    /// The record ID of the household the resident belongs to.
    let householdID: CKRecord.ID

    /// Creates a resident profile.
    init(
        id: CKRecord.ID,
        name: String,
        color: String,
        avatar: String,
        accountRecordName: String,
        householdID: CKRecord.ID
    ) {
        self.id = id
        self.name = name
        self.color = color
        self.avatar = avatar
        self.accountRecordName = accountRecordName
        self.householdID = householdID
    }

    /// The avatar as a ``Face``. Falls back to ``Face/avatar1`` for an unknown value.
    var face: Face {
        Face(rawValue: avatar) ?? .avatar1
    }
}

/// One page of residents from a query.
struct ResidentPage: Equatable, Sendable {
    /// The residents of the page.
    let residents: [ResidentProfile]
    /// The cursor of the next page, or `nil` if this is the last one.
    let nextCursor: CKQueryOperation.Cursor?

    /// Creates a page.
    init(residents: [ResidentProfile], nextCursor: CKQueryOperation.Cursor?) {
        self.residents = residents
        self.nextCursor = nextCursor
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Models/CollaborationSummary.swift\ ⁠
⁠ swift
//
//  CollaborationSummary.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation
import CloudKit

/// A resident together with the number of completions credited to their account.
struct ResidentContribution: Identifiable, Equatable, Sendable {
    /// The resident to display (name, avatar, color).
    let resident: ResidentProfile
    /// Completions credited to the resident's iCloud account. Zero when the
    /// account has none in the period.
    let completionCount: Int

    /// The resident's record ID, which identifies this entry.
    var id: CKRecord.ID { resident.id }

    /// Creates the entry of a resident.
    ///
    /// - Parameters:
    ///   - resident: The resident.
    ///   - completionCount: How many tasks the resident completed.
    init(resident: ResidentProfile, completionCount: Int) {
        self.resident = resident
        self.completionCount = completionCount
    }
}

/// The collaboration chart data: one entry per resident, plus completions that
/// belong to accounts without a resident profile.
struct CollaborationSummary: Equatable, Sendable {
    /// Every resident of the household, including those with zero completions.
    /// Sorted by completions (highest first), then by name.
    let contributions: [ResidentContribution]

    /// Completions whose account has no `Resident` in the list, keyed by the
    /// account record name. This happens when someone completed a task but has
    /// not finished their profile, or left the household. They are kept so the
    /// UI can show "account without a profile" instead of silently dropping them.
    let unmatchedCounts: [String: Int]

    /// Sum of `unmatchedCounts`.
    var unmatchedTotal: Int {
        unmatchedCounts.values.reduce(0, +)
    }

    /// Creates the summary.
    ///
    /// - Parameters:
    ///   - contributions: One entry per resident.
    ///   - unmatchedCounts: Completions by accounts that match no resident, keyed by account record name.
    init(contributions: [ResidentContribution], unmatchedCounts: [String: Int]) {
        self.contributions = contributions
        self.unmatchedCounts = unmatchedCounts
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Models/HouseholdInfo.swift\ ⁠
⁠ swift
//
//  HouseholdInfo.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit

/// The household stored in CloudKit.
struct HouseholdInfo: Identifiable, Equatable, Sendable {
    /// The record ID of the household in its zone.
    let id: CKRecord.ID
    /// The household name.
    let name: String
    /// When the household was created.
    let createdAt: Date
    /// The record ID of the resident who administers the household.
    let adminResidentID: CKRecord.ID
    /// The identifier of the household time zone, for example `America/Sao_Paulo`.
    let timeZoneIdentifier: String
    
    /// The household time zone.
    ///
    /// - Throws: ``HouseholdRepositoryError/invalidTimeZone(identifier:)`` if the identifier is unknown.
    var timeZone: TimeZone {
            get throws {
                guard let zone = TimeZone(identifier: timeZoneIdentifier) else {
                    throw HouseholdRepositoryError.invalidTimeZone(identifier: timeZoneIdentifier)
                }
                return zone
            }
        }
    
    /// Creates the household info.
    init(id: CKRecord.ID, name: String, createdAt: Date, adminResidentID: CKRecord.ID, timeZoneIdentifier: String) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.adminResidentID = adminResidentID
        self.timeZoneIdentifier = timeZoneIdentifier
    }
}

/// Where a household lives: the CloudKit database and the zone.
///
/// The owner uses the private database and participants use the shared database.
struct HouseholdContext: Equatable, Sendable {
    /// The private or the shared database.
    let database: CKDatabase
    /// The household zone.
    let zoneID: CKRecordZone.ID
    /// Creates a context from a database and a zone.
    init(database: CKDatabase, zoneID: CKRecordZone.ID) {
        self.database = database
        self.zoneID = zoneID
    }
}

 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Models/HouseholdWeeklyReport.swift\ ⁠
⁠ swift
//
//  HouseholdWeeklyReport.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import Foundation
import CloudKit

/// How many tasks there were and how many were completed.
struct TaskProgress {
    /// The number of tasks.
    var total = 0
    /// The number of completed tasks.
    var completed = 0
}

/// The progress of one day.
struct DailyTaskProgress {
    /// The start of the day in the household time zone.
    let day: Date
    /// The tasks and completions of the day.
    let progress: TaskProgress
}

/// The progress of the household during one week.
struct HouseholdWeeklyReport {
    /// One entry for each day of the week.
    let days: [DailyTaskProgress]
    /// The progress of each task author, keyed by account record name.
    let byAccountName: [String: TaskProgress]
    /// How many records could not be read while building the report.
    let failureCount: Int
}

extension TaskRepositoryProtocol {
    /// Builds the weekly report for the ISO week that contains `selectedDay`.
    ///
    /// - Parameters:
    ///   - selectedDay: Any day of the week.
    ///   - timeZone: The household time zone.
    ///   - currentAccountID: The signed-in account.
    func weeklyReport(containing selectedDay: Date, timeZone: TimeZone, currentAccountID: CKRecord.ID) async throws -> HouseholdWeeklyReport {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        
        guard let week = calendar.dateInterval(of: .weekOfYear, for: selectedDay) else {
            throw CloudKitError.invalidDayInterval
        }
        
        var days: [DailyTaskProgress] = []
        var byAccountName: [String: TaskProgress] = [:]
        var countedUnscheduledTaskIDs = Set<CKRecord.ID>()
        var completedUnscheduledTaskIDs = Set<CKRecord.ID>()
        var failureCount = 0
        
        for offset in 0..<7 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: week.start) else {
                throw CloudKitError.invalidDayInterval
            }
            
            let pending = try await listPendingTasks(for: day, timeZone: timeZone)
            let completed = try await listCompletedTasks(for: day, timeZone: timeZone)
            
            failureCount += pending.failureCount + completed.failureCount
            
            let completedIDs = Set(completed.tasks.map(\.recordID))
            var seen = Set<CKRecord.ID>()
            var daily = TaskProgress()
            
            for task in pending.tasks + completed.tasks {
                guard seen.insert(task.recordID).inserted else { continue }
                
                let isCompleted = completedIDs.contains(task.recordID)
                daily.total += 1
                
                if isCompleted {
                    daily.completed += 1
                }
                
                guard let accountName = HouseholdTaskIdentity.authorAccountName(of: task, currentAccountID: currentAccountID) else {
                    failureCount += 1
                    continue
                }
                
                let repeatDays = task["repeatDays"] as? [String] ?? []
                let isUnscheduled = task["scheduledDate"] == nil && repeatDays.isEmpty
                
                if isUnscheduled {
                    if countedUnscheduledTaskIDs.insert(task.recordID).inserted {
                        byAccountName[accountName, default: TaskProgress()].total += 1
                    }
                    
                    if isCompleted && completedUnscheduledTaskIDs.insert(task.recordID).inserted {
                        byAccountName[accountName, default: TaskProgress()].completed += 1
                    }
                } else {
                    byAccountName[accountName, default: TaskProgress()].total += 1

                    if isCompleted {
                        byAccountName[accountName, default: TaskProgress()].completed += 1
                    }
                }
            }
            
            days.append(DailyTaskProgress(day: day, progress: daily))
        }
        
        return HouseholdWeeklyReport(days: days, byAccountName: byAccountName, failureCount: failureCount)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Models/ChoreDraft.swift\ ⁠
⁠ swift
//
//  ChoreDraft.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation

/// A day of the week, used to repeat a task.
enum WeekDay: String {
    /// Monday.
    case monday
    /// Tuesday.
    case tuesday
    /// Wednesday.
    case wednesday
    /// Thursday.
    case thursday
    /// Friday.
    case friday
    /// Saturday.
    case saturday
    /// Sunday.
    case sunday
}

/// The values of a task before it is saved.
struct ChoreDraft {
    /// The task title.
    let title: String
    /// The asset name of the task icon.
    let iconKey: String
    /// The day the task happens, or `nil` for an unscheduled task.
    let scheduledDate: Date?
    /// The days of the week on which the task repeats. Empty for a task that does not repeat.
    let repeatDays: Set<WeekDay>
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/CloudKitHouseholdRepository.swift\ ⁠
⁠ swift
//
//  CloudKitHouseholdRepository.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit

/// Reads and writes the `Household` record in CloudKit.
///
/// The record lives in the household zone, in the private database for the owner and in the shared database for participants.
struct CloudKitHouseholdRepository: HouseholdRepositoryProtocol {
    
    private let residentRepository: any ResidentRepositoryProtocol
    
    /// Creates the repository with a custom resident repository, for example in tests.
    ///
    /// - Parameter residentRepository: The repository used to find the current resident.
    init(residentRepository: any ResidentRepositoryProtocol) {
        self.residentRepository = residentRepository
    }
    
    /// Creates the repository for a CloudKit container.
    ///
    /// - Parameter container: The container that holds the household data. Defaults to the app's container.
    init(container: CKContainer = .default()) {
        self.residentRepository = CloudKitResidentRepository(container: container)
    }
    
    /// Whether `resident` is the Leaf administrator of `household`.
    ///
    /// This reads the `adminResident` field only. It says nothing about the
    /// permissions the person has in the CKShare.
    func isAdmin(
        resident: ResidentProfile,
        for household: HouseholdInfo
    ) -> Bool {
        resident.id == household.adminResidentID
    }
    
    /// Returns the household of the zone, or `nil` if it does not exist yet.
    ///
    /// - Parameter context: The database and zone to read.
    func fetchHousehold(
        in context: HouseholdContext
    ) async throws -> HouseholdInfo? {
        let householdRecordID = Self.householdRecordID(in: context.zoneID)
        
        return try await CloudKitSupport.performCloudKitOperation(recordID: householdRecordID) {
            guard let record = try await CloudKitSupport.fetchExistingRecord(
                withID: householdRecordID,
                in: context.database
            ) else {
                return nil
            }
            
            #if DEBUG
                        let scope = context.database.databaseScope == .shared ? "Shared" : "Private"
                        let zone = record.recordID.zoneID
                        
                        print("""
            [Leaf] Leitura da residência
            Banco: \(scope)
            Zona: \(zone.zoneName)
            Proprietário da zona: \(zone.ownerName)
            Record name: \(record.recordID.recordName)
            Record type: \(record.recordType)
            Campos: \(record.allKeys().sorted())
            """)
            #endif
            
            return try Self.makeHouseholdInfo(from: record)
        }
    }
    
    /// Returns the household of the zone, creating it if it does not exist.
    ///
    /// If the household already exists it is returned unchanged.
    ///
    /// - Parameters:
    ///   - name: The household name.
    ///   - timeZone: The time zone that the whole household uses.
    ///   - adminResidentID: The record ID of the resident who administers the household.
    ///   - context: The database and zone where the household is stored.
    func getOrCreateHousehold(
        name: String,
        timeZone: TimeZone,
        adminResidentID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> HouseholdInfo {
        try CloudKitSupport.validateZoneMatch(
            recordID: adminResidentID,
            context: context
        )
        try Self.validateZoneOwnership(context: context)
        
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw HouseholdRepositoryError.missingRequiredName
        }
        
        let householdRecordID = Self.householdRecordID(in: context.zoneID)
        
        return try await CloudKitSupport.performCloudKitOperation(recordID: householdRecordID) {
            let expectedAdminID = try await residentRepository.currentResidentRecordID(in: context)
            guard adminResidentID == expectedAdminID else {
                throw HouseholdRepositoryError.adminResidentMismatch(
                    expected: expectedAdminID,
                    actual: adminResidentID
                )
            }
            
            if let existingRecord = try await CloudKitSupport.fetchExistingRecord(
                withID: householdRecordID,
                in: context.database
            ) {
                return try Self.makeHouseholdInfo(from: existingRecord)
            }
            
            let newRecord = CKRecord(
                recordType: "Household",
                recordID: householdRecordID
            )
            newRecord["name"] = trimmedName as CKRecordValue
            newRecord["createdAt"] = Date() as CKRecordValue
            newRecord["timeZoneIdentifier"] = timeZone.identifier as CKRecordValue
            newRecord["adminResident"] = CKRecord.Reference(
                recordID: adminResidentID,
                action: .none
            )
            
            do {
                let savedRecord = try await context.database.save(newRecord)
                return try Self.makeHouseholdInfo(from: savedRecord)
            } catch let ckError as CKError where ckError.code == .serverRecordChanged {
                let winnerRecord: CKRecord

                if let server = ckError.serverRecord, server.recordID == householdRecordID {
                    winnerRecord = server
                } else {
                    winnerRecord = try await context.database.record(for: householdRecordID)
                }
                return try Self.makeHouseholdInfo(from: winnerRecord)
            }
        }
    }
    
    /// Removes a resident from the household. Only the administrator can do it.
    ///
    /// Deletes the `Resident` record and removes the person from the zone share. Tasks and completions stay. Removing someone twice is not an error.
    ///
    /// - Throws: `.notHouseholdAdmin`, `.cannotRemoveAdministrator`, `.zoneMismatch` or a mapped CloudKit error.
    func removeResident(
        _ resident: ResidentProfile,
        from household: HouseholdInfo,
        in context: HouseholdContext
    ) async throws {
        try CloudKitSupport.validateZoneMatch(recordID: resident.id, context: context)
        try CloudKitSupport.validateZoneMatch(recordID: household.id, context: context)
        try Self.validateZoneOwnership(context: context)
        
        guard resident.id != household.adminResidentID else {
            throw HouseholdRepositoryError.cannotRemoveAdministrator
        }
        
        try await CloudKitSupport.performCloudKitOperation(recordID: resident.id) {
            let currentResidentID = try await residentRepository.currentResidentRecordID(in: context)
            guard currentResidentID == household.adminResidentID else {
                throw HouseholdRepositoryError.notHouseholdAdmin
            }
            
            var recordsToSave: [CKRecord] = []
            
            if let share = try await Self.fetchShare(in: context),
               let participant = share.participants.first(where: {
                   $0.userIdentity.userRecordID?.recordName == resident.accountRecordName
               }) {
                share.removeParticipant(participant)
                recordsToSave.append(share)
            }
            
            let result = try await context.database.modifyRecords(
                saving: recordsToSave,
                deleting: [resident.id]
            )
            
            for (_, saveResult) in result.saveResults {
                _ = try saveResult.get()
            }
            
            for (_, deleteResult) in result.deleteResults {
                do {
                    try deleteResult.get()
                } catch let ckError as CKError where ckError.code == .unknownItem {
                    // Already deleted: removing twice is not an error.
                }
            }
        }
    }
    
    /// Permanently deletes the household zone and every record in it. Only the administrator can do it.
    ///
    /// - Throws: `.notHouseholdAdmin`, `.recordNotFound` or a mapped CloudKit error.
    func deleteHousehold(
        _ household: HouseholdInfo,
        in context: HouseholdContext
    ) async throws {
        try CloudKitSupport.validateZoneMatch(recordID: household.id, context: context)
        try Self.validateZoneOwnership(context: context)
        
        guard context.database.databaseScope == .private,
              context.zoneID.zoneName == "Household" else {
            throw HouseholdRepositoryError.notHouseholdAdmin
        }
        
        async let residentIDRead = residentRepository.currentResidentRecordID(
            in: context
        )
        
        guard let savedHousehold = try await fetchHousehold(in: context),
              savedHousehold.id == household.id else {
            throw HouseholdRepositoryError.recordNotFound(household.id)
        }
        
        let currentResidentID = try await residentIDRead
        
        guard currentResidentID == savedHousehold.adminResidentID else {
            throw HouseholdRepositoryError.notHouseholdAdmin
        }
        
        try await CloudKitSupport.performCloudKitOperation {
            _ = try await context.database.deleteRecordZone(withID: context.zoneID)
        }
    }
    
    // MARK: - Private Helpers
    
    private static func fetchShare(in context: HouseholdContext) async throws -> CKShare? {
        let zone = try await context.database.recordZone(for: context.zoneID)
        
        guard let reference = zone.share else {
            return nil
        }
        
        let record = try await context.database.record(for: reference.recordID)
        return record as? CKShare
    }
    
    private static func validateZoneOwnership(
        context: HouseholdContext
    ) throws {
        guard context.zoneID.ownerName == CKCurrentUserDefaultName else {
            throw HouseholdRepositoryError.notZoneOwner(
                ownerName: context.zoneID.ownerName
            )
        }
    }
    
    private static func householdRecordID(
        in zoneID: CKRecordZone.ID
    ) -> CKRecord.ID {
        CKRecord.ID(
            recordName: "household",
            zoneID: zoneID
        )
    }
    
    private static func makeHouseholdInfo(from record: CKRecord) throws -> HouseholdInfo {
        guard record.recordType == "Household" else {
            throw HouseholdRepositoryError.invalidRecordType(
                expected: "Household",
                actual: record.recordType
            )
        }
        
        guard let name = record["name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HouseholdRepositoryError.corruptedRecord(field: "name")
        }
        
        guard let createdAt = record["createdAt"] as? Date else {
            throw HouseholdRepositoryError.corruptedRecord(field: "createdAt")
        }
        
        guard let timeZoneIdentifier = record["timeZoneIdentifier"] as? String,
              !timeZoneIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HouseholdRepositoryError.corruptedRecord(field: "timeZoneIdentifier")
        }
        
        guard TimeZone(identifier: timeZoneIdentifier) != nil else {
            throw HouseholdRepositoryError.invalidTimeZone(identifier: timeZoneIdentifier)
        }
        
        guard let adminRef = record["adminResident"] as? CKRecord.Reference else {
            throw HouseholdRepositoryError.corruptedRecord(field: "adminResident")
        }
        
        return HouseholdInfo(
            id: record.recordID,
            name: name,
            createdAt: createdAt,
            adminResidentID: adminRef.recordID,
            timeZoneIdentifier: timeZoneIdentifier
        )
    }
    
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/CloudKitTaskRepository.swift\ ⁠
⁠ swift
//
//  CloudKitTaskRepository.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation
import CloudKit

/// Manages household sharing, tasks, and task completions in CloudKit.
///
/// Each account can own or participate in one household. The owner accesses
/// the household zone through the private database. Invited residents access
/// the same zone through their shared database after accepting the invitation.
struct CloudKitTaskRepository: TaskRepositoryProtocol {
    
    private let readContext: HouseholdContext?

    /// Creates the repository.
    ///
    /// - Parameter readContext: A fixed household to read from. Pass `nil` to find the household of the signed-in account.
    init(readContext: HouseholdContext? = nil) {
        self.readContext = readContext
    }
    
    /// Creates the household zone for the signed-in account.
    ///
    /// - Throws: ``CloudKitError/alreadyParticipatesInHousehold`` or ``CloudKitError/alreadyOwnsHousehold`` if the account already has a household.
    func createHousehold() async throws {
        let container = CKContainer.default()
        
        try await createHousehold(
            lookupZone: { scope in
                let database = container.database(with: scope)
                return try await findHouseholdZoneID(in: database)
            },
            saveZone: { zone in
                _ = try await container.privateCloudDatabase.save(zone)
            }
        )
    }
    
    /// Applies the one-household rule using the supplied lookup and save operations.
    ///
    /// - Parameters:
    ///   - lookupZone: Looks up the household zone in the requested database
    ///     scope. Returns `nil` when the user has no household in that scope.
    ///   - saveZone: Saves the new household zone. Called only when both the
    ///     shared and private lookups return `nil`.
    /// - Throws: `CloudKitError.alreadyParticipatesInHousehold` if the shared
    ///   lookup finds a household, or an error from either supplied operation.
    func createHousehold(
        lookupZone: (CKDatabase.Scope) async throws -> CKRecordZone.ID?,
        saveZone: (CKRecordZone) async throws -> Void
    ) async throws {
        if try await lookupZone(.shared) != nil {
            throw CloudKitError.alreadyParticipatesInHousehold
        }
        
        if try await lookupZone(.private) != nil {
            return
        }
        
        try await saveZone(CKRecordZone(zoneName: "Household"))
    }
    
    /// Returns the zone share that is used to invite people, creating it if needed.
    func prepareHouseholdShare() async throws -> CKShare {
        let container = CKContainer.default()
        let privateDatabase = container.privateCloudDatabase

        let zoneID = CKRecordZone.ID(zoneName: "Household",ownerName: CKCurrentUserDefaultName)

        let householdZone: CKRecordZone
        do {
            householdZone = try await privateDatabase.recordZone(for: zoneID)
        } catch let error as CKError
            where error.code == .zoneNotFound || error.code == .unknownItem {
            throw CloudKitError.cannotFindHousehold
        }

        let householdZoneID = householdZone.zoneID
        
        if let sharedReference = householdZone.share {
            let sharedRecord = try await privateDatabase.record(for: sharedReference.recordID)
            
            guard let existingShare = sharedRecord as? CKShare else {
                throw CloudKitError.unexpectedRecordType
            }
            
            return existingShare
        }
        
        let newShare = CKShare(recordZoneID: householdZoneID)
        let savedRecord = try await privateDatabase.save(newShare)
        
        guard let share = savedRecord as? CKShare else {
            throw CloudKitError.unexpectedRecordType
        }
        
        return share
    }
    
    /// Accepts an invitation to join another account's household.
    ///
    /// - Parameter metadata: The metadata of the share that the user opened.
    /// - Throws: ``CloudKitError/alreadyOwnsHousehold`` or ``CloudKitError/alreadyParticipatesInHousehold`` if the account already has a household.
    func acceptHouseholdInvitation(_ metadata: CKShare.Metadata) async throws {
        let container = CKContainer(identifier: metadata.containerIdentifier)

        async let ownedZone = findHouseholdZoneID(
            in: container.privateCloudDatabase
        )

        if let currentZone = try await findHouseholdZoneID(
            in: container.sharedCloudDatabase
        ) {
            if currentZone == metadata.share.recordID.zoneID {
                return
            }

            throw CloudKitError.alreadyParticipatesInHousehold
        }

        if try await ownedZone != nil {
            throw CloudKitError.alreadyOwnsHousehold
        }

        _ = try await container.accept(metadata)
    }
    
    @discardableResult
    func createTask(_ draft: ChoreDraft) async throws -> CKRecord {
        let household = try await resolveHousehold()
        let taskID = CKRecord.ID(
            recordName: UUID().uuidString,
            zoneID: household.zoneID
        )

        let record = makeTaskRecord(from: draft, id: taskID)
        return try await household.database.save(record)
    }

    /// Builds an unsaved, pending task record from a draft.
    ///
    /// - Parameters:
    ///   - draft: The user-entered task fields.
    ///   - id: The record identifier, including the destination household zone.
    /// - Returns: A new `Task` record ready to save.
    func makeTaskRecord(from draft: ChoreDraft, id: CKRecord.ID) -> CKRecord {
        let record = CKRecord(recordType: "Task", recordID: id)
        apply(draft, to: record)
        record["status"] = "pending"
        return record
    }
    
    /// Copies the editable draft fields into the task record in memory.
    /// A `nil` scheduled date clears any date already stored on the record.
    private func apply(_ draft: ChoreDraft, to record: CKRecord) {
        record["title"] = draft.title
        record["iconKey"] = draft.iconKey
        record["repeatDays"] = draft.repeatDays.map(\.rawValue).sorted()

        if let scheduledDate = draft.scheduledDate {
            record["scheduledDate"] = scheduledDate
        } else {
            record["scheduledDate"] = nil
        }
    }
    
    /// Lists every task of the household.
    ///
    /// - Returns: The task records and how many records could not be read.
    func listTasks() async throws -> (tasks: [CKRecord], failureCount: Int) {
        let household = try await readHousehold()
        let query = CKQuery(recordType: "Task", predicate: NSPredicate(value: true))
        
        let result = try await fetchRecords(matching: query, in: household.zoneID, database: household.database)
        
        return (tasks: result.records, failureCount: result.failureCount)
    }
    
    /// Lists every task of the household in a given zone.
    ///
    /// - Parameter context: The database and zone to read.
    func listTasks(in context: HouseholdContext) async throws -> (tasks: [CKRecord], failureCount: Int) {
        try await CloudKitTaskRepository(readContext: context).listTasks()
    }
    
    /// Builds the weekly report: tasks and completions for each day of the ISO week that contains `selectedDay`, plus totals by task author.
    ///
    /// - Parameters:
    ///   - selectedDay: Any day of the week.
    ///   - timeZone: The household time zone, which decides where each day starts.
    ///   - currentAccountID: The signed-in account, used to name the author of its tasks.
    func weeklyReport(containing selectedDay: Date, timeZone: TimeZone, currentAccountID: CKRecord.ID) async throws -> HouseholdWeeklyReport {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone

        guard let week = calendar.dateInterval(of: .weekOfYear, for: selectedDay) else {
            throw CloudKitError.invalidDayInterval
        }

        let household = try await readHousehold()

        async let taskFetch = fetchRecords(
            matching: CKQuery(
                recordType: "Task",
                predicate: NSPredicate(value: true)
            ),
            in: household.zoneID,
            database: household.database,
            desiredKeys: ["scheduledDate", "repeatDays"]
        )

        async let completionFetch = fetchRecords(
            matching: CKQuery(
                recordType: "Completion",
                predicate: NSPredicate(
                    format: "occurrenceDate >= %@ AND occurrenceDate < %@",
                    week.start as NSDate,
                    week.end as NSDate
                )
            ),
            in: household.zoneID,
            database: household.database,
            desiredKeys: ["chore", "occurrenceDate"]
        )

        let (tasks, completions) = try await (taskFetch, completionFetch)
        try Task.checkCancellation()

        let unscheduledIDs = Set(
            tasks.records.filter { isUnscheduled($0) }.map(\.recordID)
        )

        let history = try await unscheduledCompletionHistory(
            for: Array(unscheduledIDs),
            before: week.end,
            in: household.zoneID,
            database: household.database
        )

        var failureCount = tasks.failureCount
            + completions.failureCount
            + history.failureCount

        var completedByDay: [Date: Set<CKRecord.ID>] = [:]

        for completion in completions.records {
            guard let reference = completion["chore"] as? CKRecord.Reference,
                  let occurrence = completion["occurrenceDate"] as? Date else {
                failureCount += 1
                continue
            }

            let day = calendar.startOfDay(for: occurrence)
            completedByDay[day, default: []].insert(reference.recordID)
        }

        var days: [DailyTaskProgress] = []
        var byAccountName: [String: TaskProgress] = [:]
        var countedUnscheduled = Set<CKRecord.ID>()
        var countedUnscheduledCompletions = Set<CKRecord.ID>()

        for offset in 0..<7 {
            try Task.checkCancellation()

            guard let day = calendar.date(byAdding: .day, value: offset, to: week.start),
                  let nextDay = calendar.date(byAdding: .day, value: 1, to: day) else {
                throw CloudKitError.invalidDayInterval
            }

            let completedIDs = completedByDay[day] ?? []
            var daily = TaskProgress()

            for task in tasks.records {
                let id = task.recordID
                let completed = completedIDs.contains(id)
                let unscheduled = unscheduledIDs.contains(id)

                // Uma conclusão feita fora do dia previsto também conta no relatório.
                if !completed {
                    guard occurs(task, on: day, timeZone: timeZone) else { continue }

                    if unscheduled {
                        guard !history.uncertainIDs.contains(id) else { continue }

                        if let completedAt = history.firstCompletion[id],
                           completedAt < nextDay {
                            continue
                        }
                    } else if completions.failureCount > 0 {
                        // Uma página parcial pode ter omitido a conclusão da tarefa.
                        continue
                    }
                }

                daily.total += 1
                if completed {
                    daily.completed += 1
                }

                guard let account = HouseholdTaskIdentity.authorAccountName(
                    of: task,
                    currentAccountID: currentAccountID
                ) else {
                    failureCount += 1
                    continue
                }

                if !unscheduled || countedUnscheduled.insert(id).inserted {
                    byAccountName[account, default: TaskProgress()].total += 1
                }

                if completed {
                    if !unscheduled || countedUnscheduledCompletions.insert(id).inserted {
                        byAccountName[account, default: TaskProgress()].completed += 1
                    }
                }
            }

            days.append(DailyTaskProgress(day: day, progress: daily))
        }

        return HouseholdWeeklyReport(
            days: days,
            byAccountName: byAccountName,
            failureCount: failureCount
        )
    }

    private func unscheduledCompletionHistory(for taskIDs: [CKRecord.ID], before cutoff: Date, in zoneID: CKRecordZone.ID, database: CKDatabase) async throws -> (firstCompletion: [CKRecord.ID: Date], uncertainIDs: Set<CKRecord.ID>, failureCount: Int) {
        var firstCompletion: [CKRecord.ID: Date] = [:]
        var uncertainIDs = Set<CKRecord.ID>()
        var failureCount = 0

        for start in stride(from: 0, to: taskIDs.count, by: 50) {
            try Task.checkCancellation()

            let end = min(start + 50, taskIDs.count)
            let batch = taskIDs[start..<end]
            let references = batch.map {
                CKRecord.Reference(recordID: $0, action: .none)
            }

            let result = try await fetchRecords(
                matching: CKQuery(
                    recordType: "Completion",
                    predicate: NSPredicate(
                        format: "chore IN %@ AND completedAt < %@",
                        references as NSArray,
                        cutoff as NSDate
                    )
                ),
                in: zoneID,
                database: database,
                desiredKeys: ["chore", "completedAt"]
            )

            failureCount += result.failureCount

            if result.failureCount > 0 {
                uncertainIDs.formUnion(batch)
            }

            for completion in result.records {
                guard let reference = completion["chore"] as? CKRecord.Reference,
                      let date = completion["completedAt"] as? Date else {
                    failureCount += 1
                    uncertainIDs.formUnion(batch)
                    continue
                }

                let id = reference.recordID
                firstCompletion[id] = min(firstCompletion[id] ?? date, date)
            }
        }

        return (firstCompletion, uncertainIDs, failureCount)
    }
    
    /// Lists the pending and the completed tasks of a day in one call.
    func listTaskOverview(on day: Date, timeZone: TimeZone) async throws -> (pending: [CKRecord], completed: [CKRecord], failureCount: Int) {
        let household = try await readHousehold()

        let tasks = try await fetchRecords(
            matching: CKQuery(
                recordType: "Task",
                predicate: NSPredicate(value: true)
            ),
            in: household.zoneID,
            database: household.database
        )

        let singleTasks = tasks.records.filter { task in
            let days = task["repeatDays"] as? [String] ?? []
            return days.isEmpty
        }

        async let singleRead = completionIDsForSingleTasks(
            singleTasks,
            in: household
        )

        let today: (taskIDs: Set<CKRecord.ID>, failureCount: Int)
        if singleTasks.count == tasks.records.count {
            today = ([], 0)
        } else {
            today = try await completedTaskIDs(
                for: day,
                timeZone: timeZone,
                in: household
            )
        }

        let single = try await singleRead
        try Task.checkCancellation()

        var pending: [CKRecord] = []
        var completed: [CKRecord] = []

        for task in tasks.records {
            let days = task["repeatDays"] as? [String] ?? []

            if days.isEmpty {
                if single.done.contains(task.recordID) {
                    completed.append(task)
                } else if !single.unknown.contains(task.recordID) {
                    pending.append(task)
                }
            } else if today.taskIDs.contains(task.recordID) {
                completed.append(task)
            } else if today.failureCount == 0 {
                pending.append(task)
            }
        }

        return (
            pending,
            completed,
            tasks.failureCount + today.failureCount + single.failures
        )
    }
    
    private func completionIDsForSingleTasks(_ tasks: [CKRecord], in household: (database: CKDatabase, zoneID: CKRecordZone.ID)) async throws -> (done: Set<CKRecord.ID>, unknown: Set<CKRecord.ID>, failures: Int) {
        var done = Set<CKRecord.ID>()
        var unknown = Set<CKRecord.ID>()
        var failures = 0

        for start in stride(from: 0, to: tasks.count, by: 50) {
            try Task.checkCancellation()

            let end = min(start + 50, tasks.count)
            let batch = tasks[start..<end]
            let references = batch.map {
                CKRecord.Reference(recordID: $0.recordID, action: .none)
            }

            let result = try await fetchRecords(
                matching: CKQuery(
                    recordType: "Completion",
                    predicate: NSPredicate(
                        format: "chore IN %@",
                        references as NSArray
                    )
                ),
                in: household.zoneID,
                database: household.database,
                desiredKeys: ["chore", "occurrenceDate"]
            )

            var batchFailures = result.failureCount

            for record in result.records {
                if let chore = record["chore"] as? CKRecord.Reference,
                   record["occurrenceDate"] is Date {
                    done.insert(chore.recordID)
                } else {
                    batchFailures += 1
                }
            }

            if batchFailures > 0 {
                unknown.formUnion(batch.map(\.recordID))
            }

            failures += batchFailures
        }

        return (done, unknown, failures)
    }
    
    /// Lists the tasks that are pending on a day.
    ///
    /// Scheduled and repeating tasks are checked against that day. An unscheduled task is pending from its creation day until it is completed.
    func listPendingTasks(for day: Date, timeZone: TimeZone) async throws -> (tasks: [CKRecord], failureCount: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        
        guard let interval = calendar.dateInterval(of: .day, for: day) else {
            throw CloudKitError.invalidDayInterval
        }
        
        let household = try await readHousehold()
        let query = CKQuery(recordType: "Task", predicate: NSPredicate(value: true))
        let result = try await fetchRecords(matching: query, in: household.zoneID, database: household.database)
        
        let candidates = result.records.filter {
            occurs($0, on: day, timeZone: timeZone)
        }
        
        var pending: [CKRecord] = []
        var failureCount = result.failureCount
        
        let scheduled = candidates.filter { !isUnscheduled($0) }
        if !scheduled.isEmpty {
            let completed = try await completedTaskIDs(for: day, timeZone: timeZone, in: household)
            failureCount += completed.failureCount
            
            if completed.failureCount == 0 {
                pending.append(contentsOf: scheduled.filter {
                    !completed.taskIDs.contains($0.recordID)
                })
            }
        }
        
        let unscheduledTasks = candidates.filter {isUnscheduled($0)}
        let batchSize = 50
        
        for start in stride(from: 0, to: unscheduledTasks.count, by: batchSize) {
            let end = min(start + batchSize, unscheduledTasks.count)
            let batch = unscheduledTasks[start..<end]
            
            let completed = try await completedUnscheduledTaskIDs(
                for: batch.map(\.recordID),
                before: interval.end,
                in: household.zoneID,
                database: household.database
            )
            
            failureCount += completed.failureCount
            guard completed.failureCount == 0 else { continue }
            
            let pendingTasks = batch.filter { !completed.taskIDs.contains($0.recordID) }
            pending.append(contentsOf: pendingTasks)
        }
        
        return (tasks: pending, failureCount: failureCount)
    }
    
    /// Lists the tasks that were completed on a day.
    func listCompletedTasks(for day: Date, timeZone: TimeZone) async throws -> (tasks: [CKRecord], failureCount: Int) {
        let household = try await readHousehold()
        let completed = try await completedTaskIDs(for: day, timeZone: timeZone, in: household)
        
        guard !completed.taskIDs.isEmpty else {
            return (tasks: [], failureCount: completed.failureCount)
        }
        
        let taskIDs = Array(completed.taskIDs)
        let batchSize = 50
        
        var tasks: [CKRecord] = []
        var failureCount = completed.failureCount
        
        for start in stride(from: 0, to: taskIDs.count, by: batchSize) {
            let end = min(start + batchSize, taskIDs.count)
            let batch = Array(taskIDs[start..<end])
            
            let results = try await household.database.records(for: batch, desiredKeys: nil)
            
            for result in results.values {
                switch result {
                case .success(let task) where task.recordType == "Task":
                    tasks.append(task)
                case .success, .failure:
                    failureCount += 1
                }
            }
        }
        
        return (tasks: tasks, failureCount: failureCount)
    }
    
    func completionCounts(during interval: DateInterval) async throws -> [CKRecord.ID: Int] {
        let household = try await readHousehold()

        let query = CKQuery(
            recordType: "Completion",
            predicate: NSPredicate(
                format: "completedAt >= %@ AND completedAt < %@",
                interval.start as NSDate,
                interval.end as NSDate
            )
        )
        let result = try await fetchRecords(
            matching: query,
            in: household.zoneID,
            database: household.database,
            desiredKeys: ["completedAt"]
        )

        return result.records.reduce(into: [:]) { counts, completion in
            guard let creator = completion.creatorUserRecordID else { return }
            counts[creator, default: 0] += 1
        }
    }
    
    /// Fetches all pages of a query and collects the records that load successfully.
    ///
    /// - Parameters:
    ///   - query: The record type and conditions to match.
    ///   - zoneID: The zone in which to run the query.
    ///   - database: The database through which the user accesses the zone.
    ///   - desiredKeys: Fields to fetch on every page. Use `nil` for all fields or an empty array for system fields only.
    /// - Returns: The successfully loaded records and the number of individual record results that failed across all pages.
    /// - Throws: A CloudKit error if a page request fails. In that case, the method propagates the error instead of returning a partial result.
    private func fetchRecords(
        matching query: CKQuery,
        in zoneID: CKRecordZone.ID,
        database: CKDatabase,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> (records: [CKRecord], failureCount: Int) {
        
        var page = try await database.records(
            matching: query,
            inZoneWith: zoneID,
            desiredKeys: desiredKeys,
            resultsLimit: CKQueryOperation.maximumResults
        )
        
        var records: [CKRecord] = []
        var failureCount = 0
        
        while true {
            for(_, result) in page.matchResults {
                switch result {
                case .success(let record):
                    records.append(record)
                case .failure:
                    failureCount += 1
                }
            }
            
            guard let cursor = page.queryCursor else {
                break
            }
            
            try Task.checkCancellation()
            
            page = try await database.records(
                continuingMatchFrom: cursor,
                desiredKeys: desiredKeys,
                resultsLimit: CKQueryOperation.maximumResults
            )
        }
        
        return (records: records, failureCount: failureCount)
    }
    
    /// Resolves the household database and checks that the supplied ID belongs
    /// to the household zone. The task record itself is not fetched.
    ///
    /// - Parameter taskID: The record identifier whose zone must match the household.
    /// - Returns: The database associated with the current household.
    /// - Throws: `CloudKitError.taskOutsideHousehold` if the zones differ, or an error from resolving the household.
    private func databaseForTask(withID taskID: CKRecord.ID) async throws -> CKDatabase {
        let household = try await resolveHousehold()

        guard taskID.zoneID == household.zoneID else {
            throw CloudKitError.taskOutsideHousehold
        }

        return household.database
    }
    
    /// Fetches a household task and verifies that the current user created it.
    ///
    /// - Parameter taskID: The identifier of the task to edit, complete, or delete.
    /// - Returns: The fetched task and the database to use for the mutation.
    /// - Throws: `CloudKitError.unexpectedRecordType` if the record is not a task,
    ///   or `CloudKitError.taskCreatorRequired` if its creator is missing or differs from the current user.
    ///   Household and CloudKit lookup errors also propagate.
    private func taskForMutation(withID taskID: CKRecord.ID) async throws -> (database: CKDatabase, task: CKRecord) {
        let database = try await databaseForTask(withID: taskID)
        let task = try await database.record(for: taskID)

        guard task.recordType == "Task" else {
            throw CloudKitError.unexpectedRecordType
        }

        guard let creatorID = task.creatorUserRecordID else {
            throw CloudKitError.taskCreatorRequired
        }
        
        if creatorID.recordName != CKCurrentUserDefaultName {
            let currentUserID = try await CKContainer.default().userRecordID()
            
            guard currentUserID == creatorID else {
                throw CloudKitError.taskCreatorRequired
            }
        }
        
        return (database: database, task: task)
    }
    
    /// Builds a stable completion identifier in the task's zone.
    ///
    /// An unscheduled task uses the same identifier for every completion attempt.
    /// A scheduled or repeating task uses one identifier per occurrence day, calculated in the supplied time zone.
    private func completionID(for task: CKRecord, occurrenceDate: Date, timeZone: TimeZone) -> CKRecord.ID {
        
        let taskID = task.recordID
        
        if isUnscheduled(task) {
            return CKRecord.ID(recordName: "completion-\(taskID.recordName)-once", zoneID: taskID.zoneID)
        }
        
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        
        let year = calendar.component(.year, from: occurrenceDate)
        let month = calendar.component(.month, from: occurrenceDate)
        let day = calendar.component(.day, from: occurrenceDate)
        
        let recordName = "completion-\(taskID.recordName)-\(year)-\(month)-\(day)"
        
        return CKRecord.ID(recordName: recordName, zoneID: taskID.zoneID)
    }
    
    /// Builds an unsaved completion record linked to its task.
    ///
    /// - Parameters:
    ///   - id: The completion identifier for this occurrence.
    ///   - taskID: The task to reference. Deleting it also deletes the linked completion.
    ///   - occurrenceDate: The occurrence being marked complete. The record stores this value in `occurrenceDate` and the current time in `completedAt`.
    private func makeCompletion(id: CKRecord.ID, for taskID: CKRecord.ID, occurrenceDate: Date) -> CKRecord {
        let completion = CKRecord(recordType: "Completion", recordID: id)
        completion["chore"] = CKRecord.Reference(recordID: taskID, action: .deleteSelf)
        completion["occurrenceDate"] = occurrenceDate
        completion["completedAt"] = Date()
        
        return completion
    }
    
    /// Marks a task occurrence as completed and returns the `Completion` record.
    ///
    /// Completing the same occurrence twice returns the existing record.
    func completeTask(id: CKRecord.ID, occurrenceDate: Date, timeZone: TimeZone) async throws -> CKRecord {
        let (database, task) = try await taskForMutation(withID: id)
        
        let idForOccurrence = completionID(for: task, occurrenceDate: occurrenceDate, timeZone: timeZone)
        
        do {
            let existingCompletion = try await database.record(for: idForOccurrence)
            guard existingCompletion.recordType == "Completion" else {
                throw CloudKitError.unexpectedRecordType
            }
            return existingCompletion
        } catch let error as CKError where error.code == .unknownItem {
            // No completion exists for this occurrence yet. Create it below.
        }
        
        let completion = makeCompletion(
            id: idForOccurrence,
            for: task.recordID,
            occurrenceDate: occurrenceDate
        )
        
        do {
            return try await database.save(completion)
        } catch let error as CKError where error.code == .serverRecordChanged {
            let savedCompletion: CKRecord

            if let server = error.serverRecord, server.recordID == idForOccurrence {
                savedCompletion = server
            } else {
                savedCompletion = try await database.record(for: idForOccurrence)
            }
            
            guard savedCompletion.recordType == "Completion" else {
                throw CloudKitError.unexpectedRecordType
            }
            
            return savedCompletion
        }
    }
    
    /// Lists completion records whose occurrence date falls on the requested day.
    ///
    /// - Parameters:
    ///   - day: A date within the occurrence day to query.
    ///   - timeZone: The time zone used to determine the day's boundaries.
    /// - Returns: The completion records retrieved successfully and the number
    ///   of individual records that failed to load.
    /// - Throws: `CloudKitError.invalidDayInterval` if the day interval cannot be determined,
    ///   `CloudKitError.cannotFindHousehold` if the household cannot be retrieved, or the query fails.
    private func listCompletions(
        for day: Date,
        timeZone: TimeZone,
        in household: (database: CKDatabase, zoneID: CKRecordZone.ID),
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) async throws -> (completions: [CKRecord], failureCount: Int) {
        
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        
        guard let interval = calendar.dateInterval(of: .day, for: day) else {
            throw CloudKitError.invalidDayInterval
        }
        
        let predicate = NSPredicate(
            format: "occurrenceDate >= %@ AND occurrenceDate < %@",
            interval.start as NSDate,
            interval.end as NSDate
        )
        
        let query = CKQuery(recordType: "Completion", predicate: predicate)
        
        let result = try await fetchRecords(
            matching: query,
            in: household.zoneID,
            database: household.database,
            desiredKeys: desiredKeys
        )
        
        return (completions: result.records, failureCount: result.failureCount)
    }
    
    /// Reads the task identifier from a completion's `chore` reference.
    ///
    /// - Throws: `CloudKitError.missingChoreReference` if the field is absent
    ///   or does not contain a record reference.
    private func completedTaskID(from completion: CKRecord) throws -> CKRecord.ID {
        guard let reference = completion["chore"] as? CKRecord.Reference else {
            throw CloudKitError.missingChoreReference
        }
        
        return reference.recordID
    }
    
    /// Collects the distinct task identifiers referenced by a day's completions.
    ///
    /// - Parameters:
    ///   - day: A date within the occurrence day to query.
    ///   - timeZone: The time zone used to determine the day's boundaries.
    /// - Returns: The referenced task identifiers and a failure count that
    ///   includes unreadable completions and missing task references.
    /// - Throws: `CloudKitError.invalidDayInterval` if the day interval cannot be determined,
    ///   `CloudKitError.missingChoreReference` if the completed chore reference cannot be found, or the query fails.
    private func completedTaskIDs(
        for day: Date,
        timeZone: TimeZone,
        in household: (database: CKDatabase, zoneID: CKRecordZone.ID)
    ) async throws -> (taskIDs: Set<CKRecord.ID>, failureCount: Int) {
        
        let result = try await listCompletions(for: day, timeZone: timeZone, in: household, desiredKeys: ["chore"])
        var taskIDs = Set<CKRecord.ID>()
        var failureCount = result.failureCount
        
        for completion in result.completions {
            do {
                let taskID = try completedTaskID(from: completion)
                taskIDs.insert(taskID)
            } catch CloudKitError.missingChoreReference {
                failureCount += 1
            }
        }
        
        return (taskIDs: taskIDs, failureCount: failureCount)
    }
    
    /// Returns the Leaf weekday for the given instant in the supplied time zone, using the Gregorian calendar.
    private func weekday(for day: Date, timeZone: TimeZone) -> WeekDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        
        let weekdayNumber = calendar.component(.weekday, from: day)
        
        switch weekdayNumber {
        case 1: return WeekDay.sunday
        case 2: return WeekDay.monday
        case 3: return WeekDay.tuesday
        case 4: return WeekDay.wednesday
        case 5: return WeekDay.thursday
        case 6: return WeekDay.friday
        case 7: return WeekDay.saturday
        default: preconditionFailure("Gregorian weekday must be between 1 and 7")
        }
    }
    
    /// Returns whether the task's stored repeat days include the given weekday.
    private func repeats(_ task: CKRecord, on weekday: WeekDay) -> Bool {
        let repeatDays = task["repeatDays"] as? [String] ?? []
        return repeatDays.contains(weekday.rawValue)
    }
    
    /// Returns whether the task's explicit scheduled date falls on the given calendar day in the supplied time zone.
    private func isScheduled(_ task: CKRecord, on day: Date, timeZone: TimeZone) -> Bool {
        guard let scheduledDate = task["scheduledDate"] as? Date else {
            return false
        }
        
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        
        return calendar.isDate(scheduledDate, inSameDayAs: day)
    }
    
    /// Returns whether the task has neither a scheduled date nor any repeat days.
    private func isUnscheduled(_ task: CKRecord) -> Bool {
        let repeatDays = task["repeatDays"] as? [String] ?? []
        return task["scheduledDate"] == nil && repeatDays.isEmpty
    }
    
    /// Finds which unscheduled tasks in a batch were completed before a cutoff.
    ///
    /// - Parameters:
    ///   - taskIDs: The task identifiers to check. An empty batch returns
    ///     immediately with no matches or failures.
    ///   - endOfDay: The exclusive upper bound for the stored `completedAt` value.
    ///   - zoneID: The household zone containing the completion records.
    ///   - database: The database through which the user accesses that zone.
    /// - Returns: Distinct task identifiers and a failure count covering unreadable
    ///   records and missing task references.
    /// - Throws: A CloudKit error if the completion query fails.
    private func completedUnscheduledTaskIDs(
        for taskIDs: [CKRecord.ID],
        before endOfDay: Date,
        in zoneID: CKRecordZone.ID,
        database: CKDatabase
    ) async throws -> (taskIDs: Set<CKRecord.ID>, failureCount: Int) {
        
        guard !taskIDs.isEmpty else {
            return (taskIDs: [], failureCount: 0)
        }
        
        let references = taskIDs.map { taskID in
            CKRecord.Reference(recordID: taskID, action: .none)
        }
        
        let predicate = NSPredicate(
            format: "chore IN %@ AND completedAt < %@",
            references as NSArray,
            endOfDay as NSDate
        )
        
        let query = CKQuery(recordType: "Completion", predicate: predicate)
        let result = try await fetchRecords(
            matching: query,
            in: zoneID,
            database: database,
            desiredKeys: ["chore"]
        )
        
        var completedIDs = Set<CKRecord.ID>()
        var failureCount = result.failureCount
        
        for completion in result.records {
            do {
                let taskID = try completedTaskID(from: completion)
                completedIDs.insert(taskID)
            } catch CloudKitError.missingChoreReference {
                failureCount += 1
            }
        }
        
        return (taskIDs: completedIDs, failureCount: failureCount)
    }
    
    /// Determines whether the task belongs on the household schedule for a day.
    ///
    /// A task occurs on its explicit scheduled date. It also occurs on matching
    /// repeat days, starting on the scheduled date when one is present.
    /// An unscheduled task occurs from its creation day onward, provided its
    /// creation date is available.
    ///
    /// The caller checks completion history separately to determine whether
    /// the task is still pending on that day.
    private func occurs(_ task: CKRecord, on day: Date, timeZone: TimeZone) -> Bool {
        if isScheduled(task, on: day, timeZone: timeZone) {
            return true
        }
        
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        
        if isUnscheduled(task) {
            guard let creationDate = task.creationDate else {
                return false
            }
            
            return calendar.compare(day, to: creationDate, toGranularity: .day) != .orderedAscending
        }
        
        if let firstDate = task["scheduledDate"] as? Date,
            calendar.compare(day, to: firstDate, toGranularity: .day) == .orderedAscending {
            return false
        }
        
        let selectedWeekday = weekday(for: day, timeZone: timeZone)
        return repeats(task, on: selectedWeekday)
    }
    
    /// Changes a task with the values of a draft.
    func editTask(id: CKRecord.ID, using draft: ChoreDraft) async throws {
        let (database, task) = try await taskForMutation(withID: id)
        apply(draft, to: task)
        
        _ = try await database.save(task)
    }
    
    /// Deletes a task and returns its record ID.
    func deleteTask(id: CKRecord.ID) async throws -> CKRecord.ID {
        let (database, task) = try await taskForMutation(withID: id)
        return try await database.deleteRecord(withID: task.recordID)
    }
    
    /// Registers for background change notifications from the supplied database.
    ///
    /// If a subscription with this identifier already exists, the method returns without modifying it.
    ///
    /// - Parameters:
    ///   - database: The private or shared database to observe.
    ///   - id: The stable subscription identifier used to recognize its notifications.
    /// - Throws: A CloudKit error if fetching or saving subscriptions fails.
    private func registerSubscription(in database: CKDatabase,id: String) async throws {
        do {
            _ = try await database.subscription(for: id)
            return
        } catch let error as CKError where error.code == .unknownItem {
            // Primeira inscrição deste banco.
        }

        let subscription = CKDatabaseSubscription(subscriptionID: id)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info

        _ = try await database.save(subscription)
    }

    /// Subscribes to changes of the private and shared household databases, so the app is notified when another member changes data.
    func registerHouseholdSubscriptions() async throws {
        let container = CKContainer.default()

        async let owner: Void = registerSubscription(
            in: container.privateCloudDatabase,
            id: "household-private-changes"
        )

        async let participant: Void = registerSubscription(
            in: container.sharedCloudDatabase,
            id: "household-shared-changes"
        )

        _ = try await (owner, participant)
    }
    
    /// Finds the zone named `Household` in the supplied database.
    ///
    /// - Returns: The full zone identifier, including its owner, or `nil` if the
    ///   database contains no matching zone.
    /// - Throws: A CloudKit error if the zones cannot be fetched.
    private func findHouseholdZoneID(in database: CKDatabase) async throws -> CKRecordZone.ID? {
        let zones = try await database.allRecordZones()
        let residence = zones.first { zone in
            zone.zoneID.zoneName == "Household"
        }
        
        return residence?.zoneID
    }
    
    /// Locates the current user's household and the database used to access it.
    ///
    /// Looks in the shared database first for a household the user joined, then
    /// in the private database for a household the user owns.
    ///
    /// - Returns: The database and zone identifier to use together for household operations.
    /// - Throws: `CloudKitError.cannotFindHousehold` if neither database contains
    ///   a household, or a CloudKit error if a lookup fails.
    private func resolveHousehold() async throws -> (database: CKDatabase, zoneID: CKRecordZone.ID) {
        let container = CKContainer.default()
        let sharedDatabase = container.sharedCloudDatabase
        let privateDatabase = container.privateCloudDatabase
        
        if let zoneID = try await findHouseholdZoneID(in: sharedDatabase) {
            return (database: sharedDatabase, zoneID: zoneID)
        }
        
        if let zoneID = try await findHouseholdZoneID(in: privateDatabase) {
            return (database: privateDatabase, zoneID: zoneID)
        }
        
        throw CloudKitError.cannotFindHousehold
    }
    
    /// The database and zone of the signed-in account's household.
    func householdContext() async throws -> HouseholdContext {
        let household = try await resolveHousehold()
        
        return HouseholdContext(database: household.database, zoneID: household.zoneID)
    }

    private func readHousehold() async throws -> (database: CKDatabase,zoneID: CKRecordZone.ID) {
        if let readContext {
            return (readContext.database, readContext.zoneID)
        }

        return try await resolveHousehold()
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/CloudKitResidentRepository.swift\ ⁠
⁠ swift
//
//  CloudKitResidentRepository.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit
import os

/// Reads and writes the `Resident` records of a household in CloudKit.
///
/// The record ID is `"resident-"` plus the iCloud account's record name, so one account always has the same profile.
struct CloudKitResidentRepository: ResidentRepositoryProtocol {

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Leaf",
        category: "CloudKitResidentRepository"
    )

    private let container: CKContainer

    /// Creates the repository for a CloudKit container.
    ///
    /// - Parameter container: The container that holds the household data. Defaults to the app's container.
    init(container: CKContainer = .default()) {
        self.container = container
    }

    /// The record ID of the current account's resident in the zone. The record may not exist yet.
    func currentResidentRecordID(
        in context: HouseholdContext
    ) async throws -> CKRecord.ID {
        try await CloudKitSupport.performCloudKitOperation {
            let currentAccountID = try await container.userRecordID()
            return Self.residentRecordID(
                forAccountRecordName: currentAccountID.recordName,
                in: context.zoneID
            )
        }
    }

    /// Returns the current account's resident, creating it from the draft if it does not exist.
    func getOrCreateCurrentResident(
        draft: ResidentDraft,
        householdID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> ResidentProfile {
        try CloudKitSupport.validateZoneMatch(
            recordID: householdID,
            context: context
        )

        var residentRecordID: CKRecord.ID?

        return try await CloudKitSupport.performCloudKitOperation(recordID: residentRecordID) {
            let currentAccountID = try await container.userRecordID()
            let accountRecordName = currentAccountID.recordName
            let targetID = Self.residentRecordID(
                forAccountRecordName: accountRecordName,
                in: context.zoneID
            )
            residentRecordID = targetID

            if let existingRecord = try await CloudKitSupport.fetchExistingRecord(
                withID: targetID,
                in: context.database
            ) {
                return try Self.makeResidentProfile(from: existingRecord)
            }

            let validatedDraft = try Self.validateDraftForCreation(draft)

            let newRecord = CKRecord(
                recordType: "Resident",
                recordID: targetID
            )
            newRecord["accountRecordName"] = accountRecordName as CKRecordValue
            newRecord["household"] = CKRecord.Reference(
                recordID: householdID,
                action: .none
            )
            newRecord["name"] = validatedDraft.name as CKRecordValue
            newRecord["color"] = validatedDraft.color as CKRecordValue
            newRecord["avatar"] = validatedDraft.avatar as CKRecordValue

            do {
                let savedRecord = try await context.database.save(newRecord)
                return try Self.makeResidentProfile(from: savedRecord)
            } catch let ckError as CKError where ckError.code == .serverRecordChanged {
                let winnerRecord: CKRecord

                if let server = ckError.serverRecord, server.recordID == targetID {
                    winnerRecord = server
                } else {
                    winnerRecord = try await context.database.record(for: targetID)
                }
                return try Self.makeResidentProfile(from: winnerRecord)
            }
        }
    }

    /// Returns the current account's resident, or `nil` if it does not exist.
    func fetchCurrentResident(
        in context: HouseholdContext
    ) async throws -> ResidentProfile? {
        var residentRecordID: CKRecord.ID?

        return try await CloudKitSupport.performCloudKitOperation(recordID: residentRecordID) {
            let targetID = try await currentResidentRecordID(in: context)
            residentRecordID = targetID

            guard let existingRecord = try await CloudKitSupport.fetchExistingRecord(
                withID: targetID,
                in: context.database
            ) else {
                return nil
            }

            return try Self.makeResidentProfile(from: existingRecord)
        }
    }

    /// Changes only the fields present in the draft and returns the saved resident.
    ///
    /// - Throws: `.recordNotFound` if the profile does not exist, or a mapped CloudKit error.
    func updateCurrentResident(
        draft: ResidentDraft,
        in context: HouseholdContext
    ) async throws -> ResidentProfile {
        var residentRecordID: CKRecord.ID?

        return try await CloudKitSupport.performCloudKitOperation(recordID: residentRecordID) {
            let targetID = try await currentResidentRecordID(in: context)
            residentRecordID = targetID

            let record = try await context.database.record(for: targetID)

            if draft.name == nil && draft.color == nil && draft.avatar == nil {
                return try Self.makeResidentProfile(from: record)
            }

            try Self.applyDraft(draft, to: record)
            let savedRecord = try await context.database.save(record)
            return try Self.makeResidentProfile(from: savedRecord)
        }
    }

    /// Returns one page of the household's residents. See ``ResidentRepositoryProtocol/fetchResidents(householdID:cursor:limit:in:)``.
    func fetchResidents(
        householdID: CKRecord.ID,
        cursor: CKQueryOperation.Cursor?,
        limit: Int?,
        in context: HouseholdContext
    ) async throws -> ResidentPage {
        try CloudKitSupport.validateZoneMatch(
            recordID: householdID,
            context: context
        )

        let pageLimit: Int
        if let limit {
            pageLimit = max(1, limit)
        } else {
            pageLimit = CKQueryOperation.maximumResults
        }

        return try await CloudKitSupport.performCloudKitOperation {
            let rawResults: (
                matchResults: [(CKRecord.ID, Result<CKRecord, Error>)],
                queryCursor: CKQueryOperation.Cursor?
            )

            if let cursor {
                rawResults = try await context.database.records(
                    continuingMatchFrom: cursor,
                    desiredKeys: nil,
                    resultsLimit: pageLimit
                )
            } else {
                let householdRef = CKRecord.Reference(
                    recordID: householdID,
                    action: .none
                )
                let predicate = NSPredicate(
                    format: "household == %@",
                    householdRef
                )
                let query = CKQuery(
                    recordType: "Resident",
                    predicate: predicate
                )
                
                let keys = [
                    "name",
                    "avatar",
                    "color",
                    "household",
                    "accountRecordName"
                ]

                rawResults = try await context.database.records(
                    matching: query,
                    inZoneWith: context.zoneID,
                    desiredKeys: keys,
                    resultsLimit: pageLimit
                )
            }

            var residents: [ResidentProfile] = []
            residents.reserveCapacity(rawResults.matchResults.count)

            // Skip malformed or failed individual records instead of failing the whole page
            // so valid residents still render in the list and collaboration chart.
            for (recordID, itemResult) in rawResults.matchResults {
                switch itemResult {
                case .success(let record):
                    do {
                        let profile = try Self.makeResidentProfile(from: record)
                        residents.append(profile)
                    } catch {
                        Self.logger.warning(
                            "Skipping invalid Resident record \(recordID.recordName, privacy: .private): \(String(describing: error), privacy: .private)"
                        )
                    }
                case .failure(let itemError):
                    Self.logger.warning(
                        "Skipping failed Resident record \(recordID.recordName, privacy: .private): \(itemError.localizedDescription, privacy: .private)"
                    )
                }
            }

            return ResidentPage(
                residents: residents,
                nextCursor: rawResults.queryCursor
            )
        }
    }

    // MARK: - Private Helpers

    private static func validateDraftForCreation(
        _ draft: ResidentDraft
    ) throws -> (name: String, color: String, avatar: String) {
        let trimmedName = draft.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedName.isEmpty else {
            throw HouseholdRepositoryError.missingRequiredName
        }

        let trimmedColor = draft.color?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedAvatar = draft.avatar?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedColor.isEmpty, !trimmedAvatar.isEmpty else {
            throw HouseholdRepositoryError.missingRequiredProfileFields
        }

        return (
            name: trimmedName,
            color: trimmedColor,
            avatar: trimmedAvatar
        )
    }

    private static func applyDraft(
        _ draft: ResidentDraft,
        to record: CKRecord
    ) throws {
        if let draftName = draft.name {
            let trimmedName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw HouseholdRepositoryError.missingRequiredName
            }
            record["name"] = trimmedName as CKRecordValue
        }

        if let draftColor = draft.color {
            let trimmedColor = draftColor.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedColor.isEmpty else {
                throw HouseholdRepositoryError.missingRequiredProfileFields
            }
            record["color"] = trimmedColor as CKRecordValue
        }

        if let draftAvatar = draft.avatar {
            let trimmedAvatar = draftAvatar.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedAvatar.isEmpty else {
                throw HouseholdRepositoryError.missingRequiredProfileFields
            }
            record["avatar"] = trimmedAvatar as CKRecordValue
        }
    }

    // Resident recordName is "resident-" + userRecordID().recordName.
    // Deterministic across devices and retries so concurrent creations converge on one record.
    // Independent of resident name, which can change over time.
    private static func residentRecordID(
        forAccountRecordName accountRecordName: String,
        in zoneID: CKRecordZone.ID
    ) -> CKRecord.ID {
        CKRecord.ID(
            recordName: "resident-\(accountRecordName)",
            zoneID: zoneID
        )
    }

    private static func makeResidentProfile(from record: CKRecord) throws -> ResidentProfile {
        guard record.recordType == "Resident" else {
            throw HouseholdRepositoryError.invalidRecordType(
                expected: "Resident",
                actual: record.recordType
            )
        }

        guard let accountRecordName = record["accountRecordName"] as? String,
              !accountRecordName.isEmpty else {
            throw HouseholdRepositoryError.corruptedRecord(field: "accountRecordName")
        }

        guard let householdRef = record["household"] as? CKRecord.Reference else {
            throw HouseholdRepositoryError.corruptedRecord(field: "household")
        }

        guard let name = record["name"] as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HouseholdRepositoryError.corruptedRecord(field: "name")
        }

        guard let color = record["color"] as? String,
              !color.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HouseholdRepositoryError.corruptedRecord(field: "color")
        }

        guard let avatar = record["avatar"] as? String,
              !avatar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HouseholdRepositoryError.corruptedRecord(field: "avatar")
        }

        return ResidentProfile(
            id: record.recordID,
            name: name,
            color: color,
            avatar: avatar,
            accountRecordName: accountRecordName,
            householdID: householdRef.recordID
        )
    }

}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Error/CloudKitError.swift\ ⁠
⁠ swift
//
//  CloudKitError.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation

/// Errors of the task repository.
enum CloudKitError: Error {
    /// The account has no household. Create one or accept an invitation.
    case cannotFindHousehold
    /// The account already belongs to another household.
    case alreadyParticipatesInHousehold
    /// CloudKit returned a record of a type that was not expected.
    case unexpectedRecordType
    /// The account already owns a household.
    case alreadyOwnsHousehold
    /// The task is assigned to someone who is not in the household.
    case assigneeOutsideHousehold
    /// The task does not belong to the household.
    case taskOutsideHousehold
    /// Only the person who created the task can do this.
    case taskCreatorRequired
    /// The start and end of the day could not be calculated.
    case invalidDayInterval
    /// A completion record has no reference to its task.
    case missingChoreReference
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Error/LeafErrorMessage.swift\ ⁠
⁠ swift
//
//  LeafErrorMessage.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 09/12/26.
//

import CloudKit
import Foundation

extension Error {
    /// A Portuguese message suitable for a Leaf screen or alert.
    var leafMessage: String {
        if let householdError = self as? HouseholdRepositoryError {
            return householdError.leafDescription
        }

        if let taskError = self as? CloudKitError {
            return taskError.leafDescription
        }

        if let cloudError = self as? CKError {
            return LeafCloudKitMessage.describe(cloudError)
        }

        if self is CancellationError {
            return "A operação foi cancelada."
        }

        if let error = self as? LocalizedError,
           let description = error.errorDescription,
           !description.isEmpty {
            return description
        }

        let error = self as NSError
        return """
        Não foi possível concluir a operação. Tente novamente. \
        Se continuar, informe ao suporte a referência \(error.domain) (\(error.code)).
        """
    }
}

// MARK: - Household and resident errors

private extension HouseholdRepositoryError {
    /// The message in Portuguese that is shown to the user.
    var leafDescription: String {
        switch self {
        case .missingRequiredName:
            return "Preencha o nome antes de continuar."

        case .missingRequiredProfileFields:
            return "Escolha um avatar e uma cor para completar o perfil."

        case .zoneMismatch:
            return """
            Este item pertence a outra residência. \
            Volte à tela inicial e abra novamente a residência correta.
            """

        case .notZoneOwner:
            return "Somente o proprietário da residência pode realizar essa ação."

        case .adminResidentMismatch:
            return """
            O perfil desta conta não corresponde ao administrador cadastrado. \
            Verifique qual Conta Apple está conectada ao iCloud.
            """

        case .notHouseholdAdmin:
            return "Somente o administrador da residência pode realizar essa ação."

        case .cannotRemoveAdministrator:
            return "O administrador não pode ser removido da própria residência."

        case .invalidTimeZone(let identifier):
            return "O fuso horário salvo para a residência é inválido: \(identifier)."

        case let .invalidRecordType(expected, actual):
            return """
            O Leaf encontrou um registro incompatível nesta residência. \
            Era esperado “\(expected)”, mas foi encontrado “\(actual)”. \
            Informe esses dois nomes ao suporte.
            """

        case .corruptedRecord(let field):
            return """
            Um registro da residência está incompleto ou contém um valor inválido \
            no campo “\(field)”. Informe esse campo ao suporte.
            """

        case .recordNotFound:
            return "O item não foi encontrado no iCloud. Atualize a tela."

        case .saveConflict:
            return """
            O item foi alterado em outro aparelho. \
            Atualize a tela, confira os dados e tente salvar novamente.
            """

        case .permissionFailure:
            return LeafCloudKitMessage.describe(.permissionFailure)

        case .zoneDeleted:
            return """
            A zona da residência está indisponível ou foi excluída. \
            Volte à tela inicial e confira se a residência ainda está acessível.
            """

        case .rateLimited(let seconds):
            return LeafCloudKitMessage.waitMessage(seconds)

        case .networkUnavailable:
            return """
            Não foi possível acessar o iCloud. \
            Verifique a conexão com a internet e tente novamente.
            """

        case .notAuthenticated:
            return LeafCloudKitMessage.describe(.notAuthenticated)

        case .cloudKit(let code):
            return LeafCloudKitMessage.describe(code)
        }
    }
}

// MARK: - Task and invitation errors defined by Leaf

private extension CloudKitError {
    /// The message in Portuguese that is shown to the user.
    var leafDescription: String {
        switch self {
        case .cannotFindHousehold:
            return """
            Nenhuma residência foi encontrada para esta conta. \
            Crie uma residência ou aceite um convite.
            """

        case .alreadyParticipatesInHousehold:
            return "Você já participa de uma residência compartilhada."

        case .unexpectedRecordType:
            return """
            O iCloud devolveu um tipo de registro diferente do esperado pelo Leaf. \
            Se o problema continuar, entre em contato com o suporte.
            """

        case .alreadyOwnsHousehold:
            return "Você já é proprietário de uma residência."

        case .assigneeOutsideHousehold:
            return "Escolha um responsável que faça parte desta residência."

        case .taskOutsideHousehold:
            return "Essa tarefa pertence a outra residência. Atualize a lista de tarefas."

        case .taskCreatorRequired:
            return "Somente quem criou essa tarefa pode realizar essa ação."

        case .invalidDayInterval:
            return """
            Não foi possível calcular o período para a data escolhida. \
            Selecione o dia novamente.
            """

        case .missingChoreReference:
            return """
            Uma conclusão está sem a referência da tarefa correspondente. \
            Se o problema continuar, informe ao suporte.
            """
        }
    }
}

// MARK: - Errors returned by Apple's CloudKit framework

private enum LeafCloudKitMessage {
    /// The message of a `CKError`. A partial failure joins the messages of its items.
    static func describe(_ error: CKError) -> String {
        if error.code == .partialFailure,
           let errors = error.partialErrorsByItemID,
           !errors.isEmpty {
            let messages = Set(errors.values.map { $0.leafMessage }).sorted()
            return "Parte da operação falhou. " + messages.joined(separator: " ")
        }

        if let seconds = error.retryAfterSeconds {
            switch error.code {
            case .requestRateLimited, .serviceUnavailable, .zoneBusy:
                return waitMessage(seconds)
            default:
                break
            }
        }

        return describe(error.code)
    }

    /// The message for a busy iCloud, with the wait time if CloudKit gave one.
    static func waitMessage(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds > 0 else {
            return "O iCloud está ocupado. Aguarde um momento e tente novamente."
        }

        let delay = seconds.rounded(.up).formatted(.number.precision(.fractionLength(0)))
        return "O iCloud está ocupado. Tente novamente em \(delay) s."
    }

    /// The message for a CloudKit error code.
    static func describe(_ code: CKError.Code) -> String {
        switch code {
        case .internalError:
            return "O iCloud encontrou um erro interno. Tente novamente em instantes."

        case .partialFailure:
            return "Alguns itens não puderam ser processados. Atualize a tela e confira o resultado."

        case .networkUnavailable:
            return "Sem conexão com a internet. Conecte o aparelho e tente novamente."

        case .networkFailure:
            return "A comunicação com o iCloud falhou. Verifique a conexão e tente novamente."

        case .badContainer, .missingEntitlement, .badDatabase:
            return """
            Esta versão do Leaf não conseguiu acessar o banco configurado no iCloud. \
            Informe ao suporte a referência CloudKit \(code.rawValue).
            """

        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return waitMessage(nil)

        case .notAuthenticated:
            return """
            O iCloud não conseguiu autenticar sua conta. \
            Abra Ajustes, confira se sua Conta Apple está conectada ao iCloud \
            e volte ao Leaf.
            """

        case .permissionFailure:
            return """
            Sua conta não tem permissão para essa ação. \
            Confira com o administrador se você ainda tem acesso à residência.
            """

        case .unknownItem:
            return "O item não foi encontrado no iCloud. Atualize a tela."

        case .invalidArguments, .serverRejectedRequest:
            return """
            O iCloud recusou a solicitação do Leaf. \
            Se continuar, informe ao suporte a tela e a ação realizada. \
            Referência CloudKit \(code.rawValue).
            """

        case .resultsTruncated, .limitExceeded:
            return """
            A solicitação excedeu um limite do iCloud. \
            Se o problema persistir, informe ao suporte qual lista estava aberta.
            """

        case .serverRecordChanged:
            return "O item mudou em outro aparelho. Atualize a tela antes de salvar novamente."

        case .assetFileNotFound, .assetNotAvailable:
            return "Um arquivo necessário está indisponível. Reabra o item e tente novamente."

        case .assetFileModified:
            return "O arquivo mudou durante o envio. Selecione-o novamente."

        case .incompatibleVersion:
            return "Esta versão do Leaf é incompatível com os dados. Verifique se há atualização."

        case .constraintViolation, .referenceViolation:
            return """
            O iCloud encontrou dados incompatíveis ou uma referência inválida. \
            Atualize a residência. Se continuar, informe ao suporte.
            """

        case .operationCancelled:
            return "A operação foi cancelada."

        case .changeTokenExpired:
            return "A sincronização ficou desatualizada. Recarregue os dados da residência."

        case .batchRequestFailed:
            return "Uma operação do grupo falhou. Atualize a tela e confira quais itens foram salvos."

        case .quotaExceeded:
            return """
            O espaço disponível no iCloud é insuficiente para salvar. \
            Verifique o armazenamento da conta proprietária dos dados.
            """

        case .zoneNotFound, .userDeletedZone:
            return "A zona da residência não foi encontrada. Confira se a casa ainda existe."

        case .tooManyParticipants:
            return "A residência atingiu o limite de participantes do compartilhamento."

        case .alreadyShared:
            return "Este item já está compartilhado. Abra o compartilhamento existente."

        case .managedAccountRestricted:
            return "As regras da sua Conta Apple gerenciada restringem esta ação."

        case .participantMayNeedVerification:
            return "O participante pode precisar verificar sua Conta Apple para acessar o convite."

        case .serverResponseLost:
            return """
            O iCloud não confirmou o resultado. \
            Atualize a tela antes de repetir a ação, pois ela pode ter sido concluída.
            """

        case .accountTemporarilyUnavailable:
            return "Sua conta iCloud está temporariamente indisponível. Tente novamente em instantes."

        case .participantAlreadyInvited:
            return "Essa pessoa já recebeu um convite para a residência."

        @unknown default:
            return """
            O iCloud encontrou um problema. Tente novamente. \
            Se continuar, informe ao suporte a referência CloudKit \(code.rawValue).
            """
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Error/HouseholdRepositoryError.swift\ ⁠
⁠ swift
//
//  HouseholdRepositoryError.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit

/// Errors of the household and resident repositories.
enum HouseholdRepositoryError: Error, Equatable, Sendable {
    /// The name is empty.
    case missingRequiredName
    /// The color or the avatar is missing.
    case missingRequiredProfileFields
    /// A record is not in the zone of the context.
    case zoneMismatch(expected: CKRecordZone.ID, actual: CKRecordZone.ID)
    /// Only the owner of the household zone can do this.
    case notZoneOwner(ownerName: String)
    /// The household names a different administrator than the current resident.
    case adminResidentMismatch(expected: CKRecord.ID, actual: CKRecord.ID)
    /// The current account is not the household administrator.
    case notHouseholdAdmin
    /// The administrator cannot be removed from their own household.
    case cannotRemoveAdministrator
    /// The time zone identifier is unknown.
    case invalidTimeZone(identifier: String)
    /// A record has a different type than expected.
    case invalidRecordType(expected: String, actual: String)
    /// A record is missing a field or has an invalid value.
    case corruptedRecord(field: String)
    /// The record does not exist.
    case recordNotFound(CKRecord.ID)
    /// The record changed on the server while it was edited.
    case saveConflict(CKRecord.ID)
    /// The account is not allowed to do this. A participant may only have read access.
    case permissionFailure
    /// The household zone was deleted.
    case zoneDeleted
    /// CloudKit asked the app to wait before trying again.
    case rateLimited(retryAfterSeconds: TimeInterval?)
    /// There is no internet connection.
    case networkUnavailable
    /// The user is not signed in to iCloud.
    case notAuthenticated
    /// Any other CloudKit error.
    case cloudKit(CKError.Code)
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Protocols/ResidentRepositoryProtocol.swift\ ⁠
⁠ swift
//
//  ResidentRepositoryProtocol.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit

/// Reads and writes the `Resident` records that represent the people in a household.
///
/// ## Identity
/// Two different identifiers exist and they are not interchangeable:
/// - `ResidentProfile.id` is the CloudKit record ID of the profile inside the
///   household zone (`"resident-" + account record name`). Use it to edit the
///   profile or to reference it from other records.
/// - `ResidentProfile.accountRecordName` is the iCloud account's
///   `userRecordID().recordName`. The keys returned by
///   `TaskRepositoryProtocol.completionCounts(during:)` are account IDs, so
///   match them with this value (see `CollaborationLinker`). Never use the
///   resident name to match.
///
/// The record ID is deterministic per account. That is what lets the same
/// person find the same profile from another iPhone, after renaming, and
/// makes two simultaneous creations converge on a single record.
protocol ResidentRepositoryProtocol: Sendable {

    /// The record ID the current account's resident has (or will have) in the zone.
    ///
    /// Pure computation plus one account lookup. It does not require the
    /// record to exist, which is what allows the household to name its
    /// administrator before the administrator's profile is saved.
    func currentResidentRecordID(
        in context: HouseholdContext
    ) async throws -> CKRecord.ID

    /// Returns the current account's resident, creating it from `draft` if absent.
    ///
    /// If the profile already exists it is returned unchanged and `draft` is
    /// not even validated, so a reinstall or a second iPhone can recover the
    /// profile with an empty draft. The draft is validated only when a new
    /// record must be created.
    ///
    /// - Throws: `.missingRequiredName` or `.missingRequiredProfileFields` when
    ///   creating from an incomplete draft, `.zoneMismatch`, or a mapped
    ///   CloudKit error. `.permissionFailure` usually means the share does not
    ///   allow this participant to write.
    func getOrCreateCurrentResident(
        draft: ResidentDraft,
        householdID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> ResidentProfile

    /// Returns the current account's resident, or `nil` if it does not exist.
    ///
    /// "Does not exist" (`nil`) is different from a connection problem, which
    /// throws `.networkUnavailable`.
    func fetchCurrentResident(
        in context: HouseholdContext
    ) async throws -> ResidentProfile?

    /// Changes only the fields present in `draft`; `nil` fields stay as saved.
    ///
    /// The record ID never changes. Throws `.recordNotFound` if the profile
    /// does not exist and `.saveConflict` if the record changed on the server
    /// while editing.
    func updateCurrentResident(
        draft: ResidentDraft,
        in context: HouseholdContext
    ) async throws -> ResidentProfile

    /// Returns one page of the household's residents.
    ///
    /// ## Pagination contract
    /// - Pass `cursor: nil` for the first page, then the previous page's
    ///   `nextCursor`. Stop only when `nextCursor` is `nil`.
    /// - A page can hold fewer residents than `limit` without being the last
    ///   one, because malformed or failed records are skipped and logged
    ///   instead of failing the whole list.
    /// - The order is the one the server returns. Sort in the UI if needed:
    ///   sorting each page separately would not give a sorted list.
    /// - Use `fetchAllResidents(householdID:in:)` when the whole list is needed.
    func fetchResidents(
        householdID: CKRecord.ID,
        cursor: CKQueryOperation.Cursor?,
        limit: Int?,
        in context: HouseholdContext
    ) async throws -> ResidentPage

}

extension ResidentRepositoryProtocol {

    /// Reads every page and returns all residents of the household.
    ///
    /// Residents are de-duplicated by record ID, so a repeated record across
    /// pages appears once. Intended for small lists such as a household.
    func fetchAllResidents(
        householdID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> [ResidentProfile] {
        var residents: [ResidentProfile] = []
        var seenIDs = Set<CKRecord.ID>()
        var cursor: CKQueryOperation.Cursor?

        repeat {
            let page = try await fetchResidents(
                householdID: householdID,
                cursor: cursor,
                limit: nil,
                in: context
            )

            for resident in page.residents where seenIDs.insert(resident.id).inserted {
                residents.append(resident)
            }

            cursor = page.nextCursor
        } while cursor != nil

        return residents
    }

}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Protocols/TaskRepositoryProtocol.swift\ ⁠
⁠ swift
//
//  TaskRepositoryProtocol.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation
import CloudKit

/// Provides access to the current user's household, tasks, and completion history.
///
/// A user can own one household or participate in one shared by another user.
protocol TaskRepositoryProtocol {
    
    /// Creates a pending task in the current user's household.
    ///
    /// - Parameter draft: The title, icon, repeat days and schedule for the new task.
    /// - Throws: `CloudKitError.cannotFindHousehold` if the user has no household,
    ///   or a CloudKit error if the household lookup or save fails.
    @discardableResult
    func createTask(_ draft: ChoreDraft) async throws -> CKRecord
    
    /// Creates a household for the current user if they do not already own one.
    ///
    /// Calling this method again as the owner succeeds and preserves the
    /// existing household.
    ///
    /// - Throws: `CloudKitError.alreadyParticipatesInHousehold` if the user
    ///   already participates in a shared household. Errors encountered while
    ///   looking up or saving the household are also propagated.
    func createHousehold() async throws
    
    /// Retrieves or creates the share for the current user's household zone.
    ///
    /// Repeated calls return the existing share. The caller can present the
    /// returned share to let the owner invite residents.
    ///
    /// - Returns: The saved share for the owner's household zone.
    /// - Throws: `CloudKitError.cannotFindHousehold` if the user has no owned
    ///   household, `CloudKitError.unexpectedRecordType` if the share record
    ///   has an unexpected type, or a CloudKit error if a request fails.
    func prepareHouseholdShare() async throws -> CKShare
    
    /// Accepts an invitation to join a household.
    ///
    /// Opening an invitation to a household the user already participates in
    /// succeeds without accepting the share a second time.
    ///
    /// - Parameter metadata: The share metadata delivered by the system when
    ///   the user opens the invitation.
    /// - Throws: `CloudKitError.alreadyParticipatesInHousehold` if the user
    ///   participates in a different household, `CloudKitError.alreadyOwnsHousehold`
    ///   if the user owns a household, or a CloudKit error if a request fails.
    func acceptHouseholdInvitation(_ metadata: CKShare.Metadata) async throws
    
    /// Lists the tasks in the current user's household.
    ///
    /// - Returns: `tasks` contains the records loaded successfully.
    ///   `failureCount` is the number of individual records that failed to load
    ///   across all fetched pages. An empty list with zero failures means the
    ///   query found no tasks.
    /// - Throws: `CloudKitError.cannotFindHousehold` if the user has no household.
    ///   Errors that prevent the query or a subsequent page from loading are
    ///   propagated to the caller.
    func listTasks() async throws -> (tasks: [CKRecord], failureCount: Int)
    
    /// Lists every task of the household in a given zone.
    ///
    /// The default implementation ignores `context` and reads the household of the signed-in account.
    func listTasks(in context: HouseholdContext) async throws -> (tasks: [CKRecord], failureCount: Int)
    
    /// Lists the pending and the completed tasks of a day in one call.
    func listTaskOverview(on day: Date, timeZone: TimeZone) async throws -> (pending: [CKRecord], completed: [CKRecord], failureCount: Int)
    
    /// Lists household tasks that are pending for a calendar day.
    ///
    /// Scheduled and repeating tasks are checked against that day's occurrences.
    /// An unscheduled task is eligible from its creation day until it has a
    /// completion before the end of the requested day.
    ///
    /// - Parameters:
    ///   - day: A date within the day to display.
    ///   - timeZone: The time zone used to determine day boundaries and weekdays.
    /// - Returns: The tasks identified as pending and the number of individual
    ///   failures encountered. A partial completion lookup can cause a whole
    ///   group of tasks to be omitted, so `failureCount` is not a count of
    ///   omitted tasks.
    /// - Throws: `CloudKitError.invalidDayInterval` if the day interval cannot be determined,
    ///   `CloudKitError.cannotFindHousehold` if the household cannot be resolved,
    ///   `CloudKitError.missingChoreReference` if the completed chore reference cannot be found, or a CloudKit request fails.
    func listPendingTasks(for day: Date, timeZone: TimeZone) async throws -> (tasks: [CKRecord], failureCount: Int)
    
    /// Lists distinct household tasks with a completion for the requested occurrence day.
    ///
    /// - Parameters:
    ///   - day: A date within the occurrence day to display.
    ///   - timeZone: The time zone used to determine the day's boundaries.
    /// - Returns: The task records retrieved successfully and the combined
    ///   failure count from reading completions and retrieving their tasks.
    /// - Throws: `CloudKitError.invalidDayInterval` if the day interval cannot be determined,
    ///   `CloudKitError.cannotFindHousehold` if the household cannot be resolved,
    ///   `CloudKitError.missingChoreReference` if the completed chore reference cannot be found, or a CloudKit request fails.
    func listCompletedTasks(for day: Date, timeZone: TimeZone) async throws -> (tasks: [CKRecord], failureCount: Int)
    
    /// Records a completion for a task created by the current user.
    ///
    /// An unscheduled task has one completion. A scheduled or repeating task
    /// can have one completion per occurrence day. Completing the same
    /// occurrence again returns its existing completion.
    ///
    /// - Parameters:
    ///   - id: The identifier of the task being completed.
    ///   - occurrenceDate: The occurrence being marked complete. The repository
    ///     records the actual completion time separately in `completedAt`.
    ///   - timeZone: The time zone used to identify the occurrence's calendar day.
    /// - Returns: The existing or newly saved `Completion` record.
    /// - Throws: `CloudKitError.taskCreatorRequired` if the task fails household or creator validation,
    ///   `CloudKitError.unexpectedRecordType` if a record has an unexpected type,
    ///   `CloudKitError.taskOutsideHousehold` if the record is outside the household,
    ///   `CloudKitError.cannotFindHousehold` if the household cannot be retrieved, or a CloudKit request fails.
    func completeTask(id: CKRecord.ID, occurrenceDate: Date, timeZone: TimeZone) async throws -> CKRecord
    
    /// Updates a household task created by the current user.
    ///
    /// The draft supplies all editable fields. Passing `nil` as its scheduled
    /// date clears the previous date.
    ///
    /// - Parameters:
    ///   - id: The identifier of the task to update.
    ///   - draft: The replacement values for the task's editable fields.
    /// - Returns: The saved task with its original record identifier.
    /// - Throws: `CloudKitError.cannotFindHousehold` if the household cannot be retrieved,
    ///   `CloudKitError.taskOutsideHousehold` if the record is outside the household or
    ///   `CloudKitError.unexpectedRecordType` if has an unexpected type,
    ///   `CloudKitError.taskCreatorRequired`  if the user is not its creator, or the save fails.
    func editTask(id: CKRecord.ID, using draft: ChoreDraft) async throws
    
    /// Deletes a household task created by the current user.
    ///
    /// Deleting the task also removes completion records linked to it through
    /// the repository's cascading task reference.
    ///
    /// - Parameter id: The identifier of the task to delete.
    /// - Returns: The identifier of the deleted task.
    /// - Throws: `CloudKitError.cannotFindHousehold` if the household cannot be retrieved,
    ///   `CloudKitError.taskOutsideHousehold` if belongs to another household,
    ///   `CloudKitError.unexpectedRecordType` if has an unexpected type,
    ///   `CloudKitError.taskCreatorRequired` if has a different or unknown creator, or the delete fails.
    func deleteTask(id: CKRecord.ID) async throws -> CKRecord.ID
    
    /// Registers for database changes in the private and shared CloudKit databases.
    ///
    /// Existing subscriptions with the household subscription identifiers are reused.
    /// - Throws: A CloudKit error if subscriptions cannot be retrieved or saved.
    func registerHouseholdSubscriptions() async throws
    
    /// The database and zone of the signed-in account's household.
    func householdContext() async throws -> HouseholdContext
    
    /// Builds the weekly report of tasks and completions for the ISO week that contains `selectedDay`.
    func weeklyReport(containing selectedDay: Date, timeZone: TimeZone, currentAccountID: CKRecord.ID) async throws -> HouseholdWeeklyReport
    
    /// Completions in the interval, keyed by the account that created each `Completion`.
    func completionCounts(during interval: DateInterval) async throws -> [CKRecord.ID: Int]
}

extension TaskRepositoryProtocol {
    /// Default implementations of ``TaskRepositoryProtocol``.
    func listTasks(in context: HouseholdContext) async throws -> (tasks: [CKRecord], failureCount: Int) {
        try await listTasks()
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Repository/Protocols/HouseholdRepositoryProtocol.swift\ ⁠
⁠ swift
//
//  HouseholdRepositoryProtocol.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 07/12/26.
//

import Foundation
import CloudKit

/// Reads and creates the `Household` record that describes a residence.
///
/// The record lives in the household zone with the fixed record name
/// `"household"`, so every zone has at most one. All operations receive the
/// database and zone through a `HouseholdContext` and report failures as
/// `HouseholdRepositoryError`.
///
/// ## Administrator versus sharing permissions
/// The record stores the administrator in `adminResident`. That is a Leaf
/// concept used by the app to decide what to show. It grants no CloudKit
/// permission. What each person can do in the shared zone comes only from the
/// `CKShare` (for example `.allowReadWrite` chosen in the sharing sheet).
/// Compare `HouseholdInfo.adminResidentID` with `ResidentProfile.id` to answer
/// "is this resident the administrator?".
protocol HouseholdRepositoryProtocol: Sendable {

    /// Returns the household record of the zone, or `nil` if it was not created yet.
    ///
    /// Residents who joined through a share use this to read the household
    /// name and the time zone (`HouseholdInfo.timeZone`) the task repository
    /// needs for daily queries.
    ///
    /// - Throws: `HouseholdRepositoryError.corruptedRecord` or
    ///   `.invalidTimeZone` if the stored record is incomplete, plus the
    ///   mapped CloudKit errors.
    func fetchHousehold(
        in context: HouseholdContext
    ) async throws -> HouseholdInfo?

    /// Creates the household record, or returns the existing one unchanged.
    ///
    /// Repeating the call never creates a second record and never overwrites
    /// the stored name, time zone or administrator. It also works when the zone
    /// exists but an earlier attempt failed before saving the record.
    ///
    /// Only the zone owner can create the household, and `adminResidentID`
    /// must be the owner's own resident record ID, obtained from
    /// `ResidentRepositoryProtocol.currentResidentRecordID(in:)`.
    ///
    /// - Parameters:
    ///   - name: The household name. Surrounding whitespace is trimmed.
    ///   - timeZone: Stored as `timeZoneIdentifier`. The household time zone
    ///     is the single source for "what day is it" in task queries.
    ///   - adminResidentID: Record ID of the administrator's resident record.
    ///     The resident record does not need to exist yet.
    /// - Throws: `.notZoneOwner`, `.adminResidentMismatch`, `.zoneMismatch`,
    ///   `.missingRequiredName`, or a mapped CloudKit error.
    func getOrCreateHousehold(
        name: String,
        timeZone: TimeZone,
        adminResidentID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> HouseholdInfo

    /// Removes a resident from the household. Only the administrator can do this.
    ///
    /// Deletes the resident's `Resident` record and removes their account from
    /// the household `CKShare`, so they lose access to the zone. Repeating the
    /// call for a resident that is already gone succeeds.
    ///
    /// The tasks and completions the person created are not deleted. They stay
    /// in the household, and their account no longer matches a resident (see
    /// `CollaborationSummary.unmatchedCounts`).
    ///
    /// - Parameters:
    ///   - resident: The resident to remove.
    ///   - household: The household the resident belongs to. Its
    ///     `adminResidentID` identifies the administrator.
    /// - Throws: `.cannotRemoveAdministrator` if `resident` is the administrator,
    ///   `.notZoneOwner` and `.notHouseholdAdmin` if the current account is not
    ///   the administrator, `.zoneMismatch`, or a mapped CloudKit error.
    func removeResident(
        _ resident: ResidentProfile,
        from household: HouseholdInfo,
        in context: HouseholdContext
    ) async throws
    
    /// Permanently deletes the household zone and all records it contains.
    func deleteHousehold(_ household: HouseholdInfo, in context: HouseholdContext) async throws

}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/Toolbar.swift\ ⁠
⁠ swift
//
//  Toolbar.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 03/12/26.
//

import SwiftUI
/// The toolbar of the main screens, with a button to add a task.
struct AppToolbar: ToolbarContent {
    /// Called when the user opens the notifications.
    ///
    /// - Note: No notifications button is shown yet, so this closure is not called.
    var onNotificacoes: () -> Void
    /// Called when the user taps the add button.
    var onAdicionar: () -> Void

    /// The button that adds a task.
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onAdicionar) {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderedProminent)
            .tint(Color("AccentColor"))
            .accessibilityLabel("Adicionar tarefa")
        }
    }
}

#Preview {
    NavigationStack {
        Color.clear
            .navigationTitle("Tarefas")
            .toolbar {
                AppToolbar(
                    onNotificacoes: { },
                    onAdicionar: { }
                )
            }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/TaskNotificationService.swift\ ⁠
⁠ swift
//
//  TaskNotificationService.swift
//  Leaf
//

import CloudKit
import Foundation
import UserNotifications
import os

/// Shows the task notifications of Leaf.
///
/// Each call to ``refresh()`` does two things:
/// 1. Reads what changed in the household zone since the last call, and
///    alerts the user when another resident created or completed a task.
/// 2. Replaces the reminders of the current user's scheduled and repeating
///    tasks. See ``TaskReminderPlanner``.
///
/// Residents who joined through an invitation reach the household through the
/// shared database, where CloudKit only offers database subscriptions, which
/// can't carry an alert text. So the subscriptions stay silent, and this
/// service turns each change into a local notification.
///
/// Call ``refresh()`` when a CloudKit push arrives, when the app becomes
/// active, and after the user changes a task.
final class TaskNotificationService {
    /// The instance used by the app.
    static let shared = TaskNotificationService()

    /// Changes older than this are not announced, for example after days offline.
    private let maximumEventAge: TimeInterval = 24 * 60 * 60
    /// Above this number of events, a single summary notification is shown.
    private let maximumEventNotifications = 5

    private let repository: any TaskRepositoryProtocol
    private let households: any HouseholdRepositoryProtocol
    private let container: CKContainer
    private let center: UNUserNotificationCenter
    private let defaults: UserDefaults
    private let planner = TaskReminderPlanner()
    private let logger = Logger(subsystem: "Leaf", category: "TaskNotifications")

    private var isRefreshing = false
    private var needsAnotherRefresh = false

    /// Creates a service with the given dependencies.
    init(
        repository: any TaskRepositoryProtocol = CloudKitTaskRepository(),
        households: any HouseholdRepositoryProtocol = CloudKitHouseholdRepository(),
        container: CKContainer = .default(),
        center: UNUserNotificationCenter = .current(),
        defaults: UserDefaults = .standard
    ) {
        self.repository = repository
        self.households = households
        self.container = container
        self.center = center
        self.defaults = defaults
    }

    /// Starts ``refresh()`` without waiting for it.
    func refreshInBackground() {
        Task { await refresh() }
    }

    /// Announces new household events and updates the task reminders.
    ///
    /// When a refresh is already running, it runs once more after the current one ends.
    func refresh() async {
        if isRefreshing {
            needsAnotherRefresh = true
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        repeat {
            needsAnotherRefresh = false
            await performRefresh()
        } while needsAnotherRefresh
    }


    private func performRefresh() async {
        do {
            let context = try await repository.householdContext()
            async let accountRead = container.userRecordID()

            guard let household = try await households.fetchHousehold(in: context) else {
                return
            }

            let timeZone = try household.timeZone
            let canNotify = await NotificationPermission.isAuthorized()
            let accountID = try await accountRead

            // The change token always advances, so events that happened while
            // notifications were off are not announced later.
            try await announceChanges(in: context, accountID: accountID, canNotify: canNotify)

            if canNotify {
                try await scheduleReminders(in: context, accountID: accountID, timeZone: timeZone)
            }
        } catch CloudKitError.cannotFindHousehold {
            await removeAllReminders()
        } catch {
            logger.error("Task notification refresh failed: \(error.localizedDescription, privacy: .public)")
        }
    }


    /// Reads the zone changes since the last saved token and announces the new ones.
    ///
    /// The first time a zone is read, the changes are only recorded, so the
    /// user isn't flooded with every task that already exists.
    private func announceChanges(
        in context: HouseholdContext,
        accountID: CKRecord.ID,
        canNotify: Bool
    ) async throws {
        let tokenKey = "householdChangeToken.\(context.zoneID.ownerName).\(context.zoneID.zoneName)"
        var token = loadToken(forKey: tokenKey)
        let isFirstRead = token == nil
        var changed: [CKRecord] = []

        do {
            var moreComing = true
            while moreComing {
                let changes = try await context.database.recordZoneChanges(
                    inZoneWith: context.zoneID,
                    since: token
                )
                for result in changes.modificationResultsByID.values {
                    if case .success(let modification) = result {
                        if !isFirstRead && canNotify {
                            changed.append(modification.record)
                        }
                    }
                }
                token = changes.changeToken
                moreComing = changes.moreComing
            }
        } catch let error as CKError where error.code == .changeTokenExpired {
            // Start over. The next read only records the current state.
            defaults.removeObject(forKey: tokenKey)
            return
        }

        if let token {
            saveToken(token, forKey: tokenKey)
        }

        guard !isFirstRead, canNotify else { return }

        let events = changed.filter { isNewEvent($0, accountID: accountID) }
        guard !events.isEmpty else { return }

        if events.count > maximumEventNotifications {
            await post(
                id: "household-event-summary-\(UUID().uuidString)",
                title: "Novidades na casa",
                body: "Há \(events.count) novidades nas tarefas da casa."
            )
            return
        }

        let tasksByID = Dictionary(
            changed.filter { $0.recordType == "Task" }.map { ($0.recordID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var missing = Set<CKRecord.ID>()

        for event in events {
            if let account = HouseholdTaskIdentity.authorAccountName(
                of: event,
                currentAccountID: accountID
            ) {
                missing.insert(
                    CKRecord.ID(
                        recordName: "resident-\(account)",
                        zoneID: context.zoneID
                    )
                )
            }

            if let reference = event["chore"] as? CKRecord.Reference,
               tasksByID[reference.recordID] == nil {
                missing.insert(reference.recordID)
            }
        }

        var lookup = tasksByID

        if !missing.isEmpty {
            let results = try? await context.database.records(
                for: Array(missing),
                desiredKeys: ["title", "name"]
            )

            for (id, result) in results ?? [:] {
                if case .success(let record) = result {
                    lookup[id] = record
                }
            }
        }

        for event in events {
            guard let author = HouseholdTaskIdentity.authorAccountName(
                of: event,
                currentAccountID: accountID
            ) else {
                continue
            }

            let authorID = CKRecord.ID(
                recordName: "resident-\(author)",
                zoneID: context.zoneID
            )

            let storedName = (lookup[authorID]?["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = storedName.flatMap { $0.isEmpty ? nil : $0 } ?? "Alguém"

            switch event.recordType {
            case "Task":
                let title = event["title"] as? String ?? "uma tarefa"

                await post(
                    id: "household-event-\(event.recordID.recordName)",
                    title: "Nova tarefa na casa",
                    body: "\(name) criou a tarefa “\(title)”."
                )

            case "Completion":
                guard let reference = event["chore"] as? CKRecord.Reference,
                      let task = lookup[reference.recordID] else {
                    continue
                }

                let title = task["title"] as? String ?? "uma tarefa"

                await post(
                    id: "household-event-\(event.recordID.recordName)",
                    title: "Tarefa concluída",
                    body: "\(name) concluiu a tarefa “\(title)”."
                )

            default:
                continue
            }
        }
    }

    /// Whether a changed record is a recent task or completion created by another resident.
    ///
    /// Edits are ignored: only records whose modification date matches their
    /// creation date count as new.
    private func isNewEvent(_ record: CKRecord, accountID: CKRecord.ID) -> Bool {
        guard record.recordType == "Task" || record.recordType == "Completion",
              let created = record.creationDate,
              Date().timeIntervalSince(created) < maximumEventAge
        else { return false }

        if let modified = record.modificationDate, modified.timeIntervalSince(created) > 5 {
            return false
        }

        guard let author = HouseholdTaskIdentity.authorAccountName(of: record, currentAccountID: accountID) else {
            return false
        }
        return author != accountID.recordName
    }


    /// Replaces the reminders of the current user's tasks.
    private func scheduleReminders(
        in context: HouseholdContext,
        accountID: CKRecord.ID,
        timeZone: TimeZone
    ) async throws {
        let now = Date()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let startOfDay = calendar.startOfDay(for: now)

        async let taskRead = repository.listTasks(in: context)
        async let completionRead = completionRecordNames(
            since: startOfDay,
            in: context
        )

        let (loaded, completed) = try await (taskRead, completionRead)

        guard loaded.failureCount == 0 else { return }

        let tasks = loaded.tasks.filter {
            HouseholdTaskIdentity.authorAccountName(
                of: $0,
                currentAccountID: accountID
            ) == accountID.recordName
        }
        let reminders = planner.reminders(
            for: tasks,
            completedRecordNames: completed,
            now: now,
            timeZone: timeZone
        )

        await removeAllReminders()

        for reminder in reminders {
            let interval = reminder.fireDate.timeIntervalSince(now)
            guard interval > 0 else { continue }

            let content = UNMutableNotificationContent()
            content.title = "Lembrete de tarefa"
            content.body = "Está na hora de “\(reminder.title)”."
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: reminder.id,
                content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            )
            do {
                try await center.add(request)
            } catch {
                logger.error("Could not schedule reminder: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// The record names of the completions from a day onward.
    private func completionRecordNames(since start: Date, in context: HouseholdContext) async throws -> Set<String> {
        let query = CKQuery(
            recordType: "Completion",
            predicate: NSPredicate(format: "occurrenceDate >= %@", start as NSDate)
        )

        var names = Set<String>()
        var page = try await context.database.records(
            matching: query,
            inZoneWith: context.zoneID,
            desiredKeys: [],
            resultsLimit: CKQueryOperation.maximumResults
        )
        names.formUnion(page.matchResults.map { $0.0.recordName })

        while let cursor = page.queryCursor {
            page = try await context.database.records(
                continuingMatchFrom: cursor,
                desiredKeys: [],
                resultsLimit: CKQueryOperation.maximumResults
            )
            names.formUnion(page.matchResults.map { $0.0.recordName })
        }

        return names
    }

    /// Removes every pending task reminder.
    private func removeAllReminders() async {
        let pending = await center.pendingNotificationRequests()
        let ids = pending
            .map(\.identifier)
            .filter { $0.hasPrefix(TaskReminderPlanner.identifierPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }


    /// Shows a notification right away.
    private func post(id: String, title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        do {
            try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        } catch {
            logger.error("Could not show notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func loadToken(forKey key: String) -> CKServerChangeToken? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    private func saveToken(_ token: CKServerChangeToken, forKey key: String) {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) else {
            return
        }
        defaults.set(data, forKey: key)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/NotificationPermission.swift\ ⁠
⁠ swift
//
//  NotificationPermission.swift
//  Leaf
//

import Foundation
import UserNotifications

/// Asks for permission to show notifications, in a single place.
enum NotificationPermission {
    /// Asks for permission the first time, and reports whether notifications can be shown.
    ///
    /// The system prompt appears only while the status is `.notDetermined`.
    /// After that, the method only reads the current status.
    ///
    /// - Returns: `true` if Leaf can show alerts.
    @discardableResult
    static func requestIfNeeded() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()

        switch settings.authorizationStatus {
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    /// Whether Leaf can show alerts, without asking.
    static func isAuthorized() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional || status == .ephemeral
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/ResidentNameValidator.swift\ ⁠
⁠ swift
//
//  ResidentNameValidator.swift
//  Leaf
//

import Foundation

/// Validates resident names with the rules in ``TextFieldRules/residentName``.
///
/// A valid name:
/// - Has 2 to 20 characters, ignoring spaces at the start and end.
/// - Uses only letters, Portuguese accents and single spaces. Digits aren't accepted.
/// - Has at most 2 emojis. A name with an emoji needs at least 3 letters.
/// - Doesn't mention drugs, crimes or weapons. See ``BlockedTermsFilter``.
nonisolated enum ResidentNameValidator {
    /// The rules applied to resident names.
    static let rules = TextFieldRules.residentName

    /// The maximum number of characters. Each emoji counts as one.
    static let maxLength = rules.maxLength

    /// Whether the name can be saved.
    static func isValid(_ name: String) -> Bool {
        issue(in: name) == nil
    }

    /// The first reason why the name can't be saved, or `nil` if it is valid.
    static func issue(in name: String) -> TextValidationIssue? {
        TextContentValidator.issue(in: name, rules: rules)
    }

    /// Cleans the name while the user types. See ``TextContentValidator/sanitize(_:rules:)``.
    static func sanitize(_ name: String) -> String {
        TextContentValidator.sanitize(name, rules: rules)
    }

    /// The name to save: trimmed, with single spaces between words.
    static func normalized(_ name: String) -> String {
        TextContentValidator.normalized(name)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/Navigation/MainTabView.swift\ ⁠
⁠ swift
//
//  MainTabView.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 07/12/26.
//

import SwiftUI
/// The tabs of the main interface.
enum MainTab: Hashable {
    /// The "Leaf" tab, with the tasks of the selected day. See ``HomeView``.
    case home
    /// The "Tarefas" tab, where tasks are listed, created and edited. See ``TaskView``.
    case tasks
    /// The "Gestão" tab, with household members and reports. See ``ManagementView``.
    case management
}

/// The tab bar shown after onboarding.
struct MainTabView: View {
    /// The selected tab.
    @Binding var selectedTab: MainTab
    
    /// The tab bar with the home, tasks and management tabs.
    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Leaf", systemImage: "leaf", value: .home) {
                HomeView()
            }
            
            Tab("Tarefas", systemImage: "pencil.and.list.clipboard", value: .tasks) {
                TaskView()
            }
            
            Tab("Gestão", systemImage: "gear", value: .management) {
                ManagementView(isSelected: selectedTab == .management)
            }
        }
    }
}

#Preview {
    
    @Previewable @State var selectedTab: MainTab = .home
    
    MainTabView(selectedTab: $selectedTab)
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/ComponentButton.swift\ ⁠
⁠ swift
//
//  Button.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI

/// The primary call-to-action button of Leaf: a full-width capsule with the accent color and a glass effect.
///
/// ```swift
/// ComponentButton(textButton: "Criar perfil") {
///     createProfile()
/// }
/// ``
struct ComponentButton: View {
    /// The button title. Defaults to "Continuar".
    var textButton: String = "Continuar"
    /// Called when the user taps the button.
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(textButton)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .glassEffect(
                    .regular.tint(Color("AccentColor")),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .frame(width: 298, height: 40)
    }
}

#Preview {
    ComponentButton(textButton: "Criar perfil") {}
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/AppDelegate.swift\ ⁠
⁠ swift
//
//  AppDelegate.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation
import UIKit
import CloudKit
import UserNotifications

/// Configures household change notifications and connects new scenes to the delegate that handles CloudKit invitations.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    
    /// The repository used to register household subscriptions.
    private let repository: any TaskRepositoryProtocol = CloudKitTaskRepository()
    
    /// Assigns the Leaf scene delegate to a connecting scene session.
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(
            name: nil,
            sessionRole: session.role
        )
        
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    /// Registers for remote notifications and starts household subscription setup.
    ///
    /// Subscription registration continues asynchronously after launch.
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey : Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        
        Task {
            do {
                try await repository.registerHouseholdSubscriptions()
            } catch {
                #if DEBUG
                print("[Leaf] Falha ao registrar as notificações da residência: \(error.leafMessage)")
                print("[Leaf] Detalhe técnico: \(String(reflecting: error))")
                #endif
            }
        }
        
        return true
    }
    
    /// Posts a local household-change notification for recognized CloudKit subscriptions.
    ///
    /// Observers can use the notification to refresh their data. This handler reports `.noData` because it performs no fetch itself.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable : Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo),
              let subscriptionID = notification.subscriptionID else {
            completionHandler(.noData)
            return
        }
        
        guard subscriptionID == "household-private-changes" || subscriptionID == "household-shared-changes" else {
            completionHandler(.noData)
            return
        }
        
        print("Received CloudKit notification for subscription: ", subscriptionID)
        
        NotificationCenter.default.post(name: .householdDatabaseDidChange, object: nil)
        
        // The push is silent: turn the change into task notifications.
        Task {
            await TaskNotificationService.shared.refresh()
            completionHandler(.newData)
        }
    }
    
    /// Shows task notifications as banners while Leaf is open.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/TextContentValidator.swift\ ⁠
⁠ swift
//
//  TextContentValidator.swift
//  Leaf
//

import Foundation

/// The limits that a free-text field accepts, such as a task title or a resident name.
///
/// Use the presets ``taskTitle`` and ``residentName``, or build your own:
///
/// ```swift
/// let rules = TextFieldRules(minLetters: 3, maxLength: 30, allowsDigits: true, maxEmojis: 2)
/// let issue = TextContentValidator.issue(in: "Lavar a louça 🍽️", rules: rules)
/// ```
nonisolated struct TextFieldRules: Equatable, Sendable {
    /// The minimum number of letters when the text has no emoji.
    var minLetters: Int
    /// The minimum number of letters when the text has at least one emoji.
    ///
    /// A text can't be made of emojis alone, so this value is never lower than ``minLetters``.
    var minLettersWithEmoji: Int
    /// The maximum number of characters, counting each emoji as one.
    var maxLength: Int
    /// Whether the digits `0` to `9` are accepted.
    var allowsDigits: Bool
    /// The maximum number of emojis.
    var maxEmojis: Int

    /// Creates the rules of a text field.
    ///
    /// - Parameters:
    ///   - minLetters: The minimum number of letters.
    ///   - minLettersWithEmoji: The minimum number of letters when the text has
    ///     an emoji. Defaults to `3`, raised to `minLetters` if that is higher.
    ///   - maxLength: The maximum number of characters.
    ///   - allowsDigits: Whether digits are accepted.
    ///   - maxEmojis: The maximum number of emojis.
    init(
        minLetters: Int,
        minLettersWithEmoji: Int = 3,
        maxLength: Int,
        allowsDigits: Bool,
        maxEmojis: Int = 2
    ) {
        self.minLetters = minLetters
        self.minLettersWithEmoji = max(minLetters, minLettersWithEmoji)
        self.maxLength = maxLength
        self.allowsDigits = allowsDigits
        self.maxEmojis = maxEmojis
    }

    /// The rules of a task title: 3 to 30 characters, digits allowed, at most 2 emojis.
    ///
    /// Thirty characters fit in two lines of the square task card.
    static let taskTitle = TextFieldRules(minLetters: 3, maxLength: 30, allowsDigits: true)

    /// The rules of a resident name: 2 to 20 characters, no digits, at most 2 emojis.
    ///
    /// Short names such as "Li" are accepted, but a name with an emoji needs at least 3 letters.
    static let residentName = TextFieldRules(minLetters: 2, maxLength: 20, allowsDigits: false)
}

/// A reason why a text can't be saved.
nonisolated enum TextValidationIssue: Equatable, Sendable {
    /// The text is empty or has only spaces.
    case empty
    /// The text has fewer letters than required.
    ///
    /// - Parameter minimum: The number of letters required.
    case tooFewLetters(minimum: Int)
    /// The text is longer than allowed.
    ///
    /// - Parameter maximum: The maximum number of characters.
    case tooLong(maximum: Int)
    /// The text has a character that isn't a letter, a Portuguese accent, a
    /// space, an allowed digit or an emoji.
    case invalidCharacters
    /// The text has more emojis than allowed.
    ///
    /// - Parameter maximum: The maximum number of emojis.
    case tooManyEmojis(maximum: Int)
    /// The text mentions drugs, crimes or weapons. See ``BlockedTermsFilter``.
    case blockedTerm

    /// A message in Portuguese that explains the issue to the user.
    var message: String {
        switch self {
        case .empty:
            return "Preencha este campo."
        case .tooFewLetters(let minimum):
            return "Use pelo menos \(minimum) letras."
        case .tooLong(let maximum):
            return "Use no máximo \(maximum) caracteres."
        case .invalidCharacters:
            return "Use apenas letras, acentos e espaços."
        case .tooManyEmojis(let maximum):
            return "Use no máximo \(maximum) emojis."
        case .blockedTerm:
            return "Esse texto tem palavras que não são permitidas no Leaf."
        }
    }
}

/// Cleans and validates the free text that users type in Leaf.
///
/// The validator accepts:
/// - Letters from `a` to `z`, in upper or lower case.
/// - The Portuguese letters `á à â ã é ê í ó ô õ ú ü ç`, in upper or lower case.
/// - Single spaces between words.
/// - Digits, when ``TextFieldRules/allowsDigits`` is `true`.
/// - Up to ``TextFieldRules/maxEmojis`` emojis, as long as the text also has enough letters.
///
/// Use ``sanitize(_:rules:)`` while the user types, ``issue(in:rules:)`` to
/// decide whether the text can be saved, and ``normalized(_:)`` to get the
/// value to save.
nonisolated enum TextContentValidator {
    /// The letters with Portuguese diacritics that are accepted.
    static let portugueseLetters: Set<Character> = [
        "á", "à", "â", "ã", "é", "ê", "í", "ó", "ô", "õ", "ú", "ü", "ç",
        "Á", "À", "Â", "Ã", "É", "Ê", "Í", "Ó", "Ô", "Õ", "Ú", "Ü", "Ç",
    ]

    // MARK: - Cleaning

    /// Cleans text while the user types.
    ///
    /// The method removes characters that aren't accepted, removes spaces at
    /// the start, replaces runs of spaces with a single space, drops emojis
    /// beyond the limit and cuts the text at ``TextFieldRules/maxLength``.
    /// A space at the end is kept, so the user can type the next word.
    ///
    /// Call it from `onChange(of:)` and assign the result only when it differs,
    /// to avoid an update loop:
    ///
    /// ```swift
    /// .onChange(of: title) { _, newValue in
    ///     let clean = TextContentValidator.sanitize(newValue, rules: .taskTitle)
    ///     if clean != newValue { title = clean }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - text: The text typed by the user.
    ///   - rules: The rules of the field.
    /// - Returns: The cleaned text.
    static func sanitize(_ text: String, rules: TextFieldRules) -> String {
        var result = ""
        var emojiCount = 0
        var length = 0

        for character in text {
            guard length < rules.maxLength else { break }

            if character.isWhitespace {
                // No space at the start, and never two spaces in a row.
                guard let last = result.last, last != " " else { continue }
                result.append(" ")
                length += 1
                continue
            }

            if isEmoji(character) {
                guard emojiCount < rules.maxEmojis else { continue }
                emojiCount += 1
            } else if !isAllowedCharacter(character, rules: rules) {
                continue
            }

            result.append(character)
            length += 1
        }

        return result
    }

    /// Returns the text to save: trimmed, with single spaces between words.
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: - Validation

    /// Returns the first reason why the text can't be saved, or `nil` if it is valid.
    ///
    /// The text is normalized with ``normalized(_:)`` before it's checked, so
    /// extra spaces don't make it invalid.
    ///
    /// - Parameters:
    ///   - text: The text to check.
    ///   - rules: The rules of the field.
    /// - Returns: The issue to show to the user, or `nil` when the text is valid.
    static func issue(in text: String, rules: TextFieldRules) -> TextValidationIssue? {
        let value = normalized(text)

        guard !value.isEmpty else { return .empty }

        if value.count > rules.maxLength {
            return .tooLong(maximum: rules.maxLength)
        }

        var letters = 0
        var emojis = 0

        for character in value {
            if character == " " { continue }

            if isEmoji(character) {
                emojis += 1
            } else if isLetter(character) {
                letters += 1
            } else if !isAllowedCharacter(character, rules: rules) {
                return .invalidCharacters
            }
        }

        if emojis > rules.maxEmojis {
            return .tooManyEmojis(maximum: rules.maxEmojis)
        }

        let minimumLetters = emojis > 0 ? rules.minLettersWithEmoji : rules.minLetters
        if letters < minimumLetters {
            return .tooFewLetters(minimum: minimumLetters)
        }

        if BlockedTermsFilter.containsBlockedTerm(value) {
            return .blockedTerm
        }

        return nil
    }

    /// Whether the text can be saved with the given rules.
    static func isValid(_ text: String, rules: TextFieldRules) -> Bool {
        issue(in: text, rules: rules) == nil
    }

    // MARK: - Characters

    /// Whether a character is an unaccented Latin letter or an accepted Portuguese letter.
    static func isLetter(_ character: Character) -> Bool {
        if portugueseLetters.contains(character) { return true }
        guard character.isASCII, let value = character.asciiValue else { return false }
        return (65...90).contains(value) || (97...122).contains(value)
    }

    /// Whether a character is shown as an emoji.
    ///
    /// Digits, `#` and `*` also have emoji forms in Unicode, but they only
    /// count as emojis when they are followed by an emoji selector, as in "1️⃣".
    static func isEmoji(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }

        if first.properties.isEmojiPresentation { return true }
        if scalars.count > 1 && scalars.contains(where: { $0.properties.isEmoji }) {
            return first.properties.isEmoji
        }
        return false
    }

    private static func isAllowedCharacter(_ character: Character, rules: TextFieldRules) -> Bool {
        if isLetter(character) { return true }
        if rules.allowsDigits, character.isASCII, character.isNumber { return true }
        return false
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/TaskReminderPlanner.swift\ ⁠
⁠ swift
//
//  TaskReminderPlanner.swift
//  Leaf
//

import CloudKit
import Foundation

/// A local notification that reminds the user of a task occurrence.
struct TaskReminder: Equatable {
    /// The notification identifier. It is stable for each task occurrence.
    let id: String
    /// The task title.
    let title: String
    /// When the reminder fires.
    let fireDate: Date
}

/// Decides which task reminders to schedule. It has no side effects, so it can be tested.
///
/// - A task with a scheduled date is reminded at that date and time.
/// - A repeating task is reminded on each repeat day, at the time of its
///   scheduled date, or at ``defaultHour`` when it has no date.
/// - A task with neither a date nor repeat days has no reminder.
/// - Occurrences already completed, or already in the past, are skipped.
struct TaskReminderPlanner {
    /// The prefix of every reminder identifier, used to replace them all at once.
    static let identifierPrefix = "task-reminder-"

    /// How many days ahead to schedule repeating tasks.
    var horizonDays = 14
    /// The maximum number of reminders. iOS keeps at most 64 pending notifications.
    var limit = 50
    /// The hour used for repeating tasks without a scheduled time.
    var defaultHour = 9

    /// Plans the reminders for the given tasks.
    ///
    /// - Parameters:
    ///   - tasks: The tasks to remind. Pass only the tasks of the current user.
    ///   - completedRecordNames: The record names of the `Completion` records
    ///     of today and later, which mark occurrences as done.
    ///   - now: The current date.
    ///   - timeZone: The household time zone.
    /// - Returns: The reminders, soonest first, limited to ``limit``.
    func reminders(
        for tasks: [CKRecord],
        completedRecordNames: Set<String>,
        now: Date,
        timeZone: TimeZone
    ) -> [TaskReminder] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        var result: [TaskReminder] = []

        for task in tasks {
            let title = (task["title"] as? String) ?? "Tarefa"
            let scheduledDate = task["scheduledDate"] as? Date
            let repeatDays = Set((task["repeatDays"] as? [String] ?? []).compactMap(WeekDay.init(rawValue:)))

            if repeatDays.isEmpty {
                guard let scheduledDate, scheduledDate > now else { continue }
                append(task, title: title, fireDate: scheduledDate, calendar: calendar,
                       completed: completedRecordNames, to: &result)
                continue
            }

            let hour = scheduledDate.map { calendar.component(.hour, from: $0) } ?? defaultHour
            let minute = scheduledDate.map { calendar.component(.minute, from: $0) } ?? 0
            let firstDay = calendar.startOfDay(for: max(now, scheduledDate ?? now))

            for offset in 0..<horizonDays {
                guard let day = calendar.date(byAdding: .day, value: offset, to: firstDay),
                      repeatDays.contains(Self.weekday(of: day, calendar: calendar)),
                      let fireDate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day),
                      fireDate > now
                else { continue }

                append(task, title: title, fireDate: fireDate, calendar: calendar,
                       completed: completedRecordNames, to: &result)
            }
        }

        return Array(result.sorted { $0.fireDate < $1.fireDate }.prefix(limit))
    }

    /// The record name of the `Completion` of a task occurrence.
    ///
    /// Matches the identifier built by ``CloudKitTaskRepository`` for scheduled and repeating tasks.
    static func completionRecordName(taskRecordName: String, day: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return "completion-\(taskRecordName)-\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    /// The reminder identifier of a task occurrence.
    static func identifier(taskRecordName: String, day: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return "\(identifierPrefix)\(taskRecordName)-\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func append(
        _ task: CKRecord,
        title: String,
        fireDate: Date,
        calendar: Calendar,
        completed: Set<String>,
        to result: inout [TaskReminder]
    ) {
        let name = task.recordID.recordName
        guard !completed.contains(Self.completionRecordName(taskRecordName: name, day: fireDate, calendar: calendar)) else {
            return
        }
        result.append(TaskReminder(
            id: Self.identifier(taskRecordName: name, day: fireDate, calendar: calendar),
            title: title,
            fireDate: fireDate
        ))
    }

    private static func weekday(of day: Date, calendar: Calendar) -> WeekDay {
        switch calendar.component(.weekday, from: day) {
        case 1: return .sunday
        case 2: return .monday
        case 3: return .tuesday
        case 4: return .wednesday
        case 5: return .thursday
        case 6: return .friday
        default: return .saturday
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/OptionToggle.swift\ ⁠
⁠ swift
//
//  OptionToggle.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 03/12/26.
//

import SwiftUI

/// A row with a label and a switch. Tapping anywhere on the row toggles the value.
struct OptionToggle: View {
    /// The label shown on the leading side.
    var text: String
    /// The value controlled by the switch.
    @Binding var isOn: Bool

    /// The label and the toggle.
    var body: some View {
        HStack {
            Text(text)

            Spacer()

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(Color("AccentColor"))
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation {
                isOn.toggle()
            }
        }
    }
}

#Preview {
    OptionToggle(text: "Toggle Text", isOn: .constant(true))
        .padding()
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/SceneDelegate.swift\ ⁠
⁠ swift
//
//  SceneDelegate.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation
import UIKit
import CloudKit

/// Handles household invitations delivered when a scene connects or while an existing scene is available.
final class SceneDelegate: NSObject, UIWindowSceneDelegate {
    
    /// Starts processing a household invitation included in the scene's connection options.
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        
        guard let metadata = connectionOptions.cloudKitShareMetadata else {
            return
        }
        
        handleShareInvitation(metadata)
    }
    
    /// Forwards a CloudKit invitation delivered to an existing window scene to the household invitation handler.
    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        handleShareInvitation(metadata)
    }
    
    /// Asks the repository to accept a household invitation and logs any failure.
    ///
    /// - Parameter metadata: The share metadata supplied by the scene callback.
    private func handleShareInvitation(_ metadata: CKShare.Metadata) {
        HouseholdInvitationInbox.shared.receive(metadata)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Core/BlockedTermsFilter.swift\ ⁠
⁠ swift
//
//  BlockedTermsFilter.swift
//  Leaf
//

import Foundation

/// Finds words about drugs, crimes and weapons in task titles and resident names.
///
/// Before comparing, the filter makes small evasions useless:
/// - Upper case and accents are ignored, so "COCAÍNA" matches "cocaina".
/// - Digits that look like letters are read as letters, so "r0ub4r" matches "roubar".
/// - Repeated letters count once, so "maaaconha" matches "maconha".
/// - Spaced-out letters are joined, so "m a c o n h a" matches "maconha".
///
/// Words are compared whole or by their stem, never as any substring, so
/// household words such as "drogaria", "tráfego", "roupa" and "armário" are
/// accepted. Common words with a household meaning, such as "pó", "bala",
/// "erva", "coca", "bomba", "revolver" and "matar", aren't blocked.
///
/// ```swift
/// BlockedTermsFilter.containsBlockedTerm("Comprar maconha")   // true
/// BlockedTermsFilter.containsBlockedTerm("Ir à drogaria")     // false
/// ```
nonisolated enum BlockedTermsFilter {
    /// Words blocked only when they appear whole.
    static let blockedWords: Set<String> = normalizedSet([
        // Drugs
        "droga", "drogas", "drogado", "drogada", "drogados", "drogadas",
        "crack", "lsd", "mdma", "ecstasy", "extasy", "heroina", "skank",
        "cannabis", "marijuana", "ketamina", "cetamina", "opio", "lolo",
        // Crimes
        "crime", "crimes", "criminoso", "criminosa", "criminosos", "criminosas",
        "bandido", "bandida", "bandidos", "bandidas",
        "ladrao", "ladra", "ladroes", "propina", "propinas",
        // Weapons
        "arma", "armas", "pistola", "pistolas", "fuzil", "fuzis",
        "municao", "municoes", "metralhadora", "metralhadoras",
    ])

    /// Stems blocked at the start of any word, which covers every inflection.
    ///
    /// For example, "roub" blocks "roubo", "roubar" and "roubaram".
    static let blockedStems: [String] = normalizedList([
        // Drugs
        "maconh", "cocain", "anfetamin", "metanfetamin", "haxix",
        "entorpecent", "narcotic",
        // Crimes
        "roub", "furt", "assalt", "sequestr", "estupr", "assassin",
        "homicid", "latrocini", "trafic", "contraband", "extorq", "extors",
        "suborn", "estelionat", "pedofil", "tortur", "chacin",
    ])

    /// Expressions of more than one word.
    static let blockedPhrases: [String] = normalizedList([
        "lanca perfume", "boca de fumo",
    ])

    /// Words also searched in the text with its spaces removed.
    ///
    /// They are long enough not to appear by chance across two ordinary words.
    static let blockedWhenJoined: [String] = normalizedList([
        "maconha", "cocaina", "metanfetamina", "haxixe", "ecstasy",
        "sequestro", "estupro", "assassinato", "traficante", "metralhadora",
    ])

    /// Whether the text contains a blocked word, stem or expression.
    static func containsBlockedTerm(_ text: String) -> Bool {
        let words = normalize(text)
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }

        guard !words.isEmpty else { return false }

        for word in words {
            if blockedWords.contains(word) { return true }
            if blockedStems.contains(where: { word.hasPrefix($0) }) { return true }
        }

        let sentence = " " + words.joined(separator: " ") + " "
        if blockedPhrases.contains(where: { sentence.contains(" \($0) ") }) {
            return true
        }

        let joined = words.joined()
        return blockedWhenJoined.contains(where: { joined.contains($0) })
    }

    /// Prepares text for comparison.
    ///
    /// The result is lower case, without accents or emojis, with look-alike
    /// digits replaced by letters, repeated letters reduced to one and words
    /// separated by single spaces.
    static func normalize(_ text: String) -> String {
        let folded = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "pt_BR"))
            .lowercased()

        var result = ""
        for character in folded {
            let mapped = lookAlikes[character] ?? character

            if mapped.isLetter, mapped.isASCII {
                if result.last != mapped { result.append(mapped) }
            } else if result.last != " " {
                result.append(" ")
            }
        }

        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Digits and symbols that are often used in place of letters.
    private static let lookAlikes: [Character: Character] = [
        "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "8": "b", "@": "a", "$": "s",
    ]

    private static func normalizedSet(_ terms: [String]) -> Set<String> {
        Set(terms.map(normalize))
    }

    private static func normalizedList(_ terms: [String]) -> [String] {
        terms.map(normalize)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Resources/Videos/vaiter.swift\ ⁠
⁠ swift
//
//  vaiter.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 26/11/26.
//

 ⁠

---

### Arquivo: \⁠ ./Leaf/Resources/Fonts/AppFont.swift\ ⁠
⁠ swift
//
//  FontesApp.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 07/12/26.
//

import SwiftUI

/// Leaf text styles for use with SwiftUI’s `font(_:)` modifier.
///
/// To apply fonts in accordance with the Design System, use the `.font` modifier as shown in the example below.
///
/// ```swift
/// VStack(alignment: .leading) {
///     Text("House Task")
///         .font(AppFont.largeTitle)
///     Text("Today")
///         .font(AppFont.title2Emphasized)
///     Text("Wash the dishes")
///         .font(AppFont.body)
/// }
/// ```
enum AppFont {

    private static let regular = "Grandstander-Regular"
    private static let bold = "Grandstander-Bold"
    private static let extraBold = "Grandstander-ExtraBold"

    /// Main screen title in Grandstander ExtraBold, with a base size of 34 pt.
    static let largeTitle = Font.custom(bold, size: 34, relativeTo: .largeTitle)
    
    /// Emphasized variant of the main title in Grandstander Bold, with a base size of 34 pt.
    static let largeTitleEmphasized = Font.custom(extraBold, size: 34, relativeTo: .largeTitle)

    /// First-level heading in Grandstander Regular, with a base size of 28 pt.
    static let title1 = Font.custom(regular, size: 28, relativeTo: .title)
    
    /// First-level heading in Grandstander Bold, with a base size of 28 pt.
    static let title1Emphasized = Font.custom(bold, size: 28, relativeTo: .title)

    /// Second-level heading in Grandstander Regular, with a base size of 22 pt.
    static let title2 = Font.custom(regular, size: 22, relativeTo: .title2)
    
    /// Second-level heading in Grandstander Bold, with a base size of 22 pt.
    static let title2Emphasized = Font.custom(bold, size: 22, relativeTo: .title2)

    /// Third-level heading in SF Pro Rounded Regular, with a base size of 20 pt.
    static let title3 = Font.system(.title3, design: .rounded)
    
    /// Main reading text in SF Pro Rounded Regular, with a base size of 17 pt.
    static let body = Font.system(.body, design: .rounded)
    
    /// Highlighted excerpt within the body text in SF Pro Rounded Bold, with a base size of 17 pt.
    static let bodyEmphasized = Font.system(.body, design: .rounded).weight(.bold)
    
    /// Supporting text in SF Pro Rounded Regular, with a base size of 16 pt.
    static let callout = Font.system(.callout, design: .rounded)
    
    /// Subtitle or secondary information in SF Pro Rounded Regular, with a base size of 15 pt.
    static let subheadline = Font.system(.subheadline, design: .rounded)
    
    /// Supplementary note in SF Pro Rounded Regular, with a base size of 13 pt.
    static let footnote = Font.system(.footnote, design: .rounded)
    
    /// Caption in SF Pro Rounded Regular, with a base size of 12 pt.
    static let caption1 = Font.system(.caption, design: .rounded)
    
    /// Compact caption in SF Pro Rounded Regular, with a base size of 11 pt.
    static let caption2 = Font.system(.caption2, design: .rounded)
}

 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Home/Components/HomeWeekPicker.swift\ ⁠
⁠ swift
import SwiftUI

/// The week strip of the Home tab, with a button that opens a calendar.
struct HomeWeekPicker: View {
    /// The day that is selected.
    let selectedDay: Date
    /// The household time zone, which decides where each day starts.
    let timeZone: TimeZone
    /// Called with the day the user picks.
    let onSelect: (Date) -> Void
    
    @State private var referenceDate = Date.now
    @State private var pendingDate = Date.now
    @State private var isShowingDatePicker = false
    
    private let weekOffsets = -52...52
    private let locale = Locale(identifier: "pt_BR")
    
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        calendar.timeZone = timeZone
        calendar.firstWeekday = 1
        return calendar
    }
    
    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
    }
    
    /// The week of days and the calendar button.
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    pendingDate = selectedDay
                    isShowingDatePicker = true
                } label: {
                    HStack(spacing: 5) {
                        Text(selectedDay.formatted(dateFormat.month(.abbreviated).year()))
                            .font(.headline)
                        
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(minHeight: 44)
                }
                .accessibilityLabel("Selecionar outra data")
                .accessibilityValue(selectedDay.formatted(dateFormat.month(.wide).year()))
                
                Spacer()
                
                weekButton(
                    symbol: "chevron.left",
                    label: "Semana anterior",
                    offset: selectedWeekOffset - 1
                )
                
                weekButton(
                    symbol: "chevron.right",
                    label: "Próxima semana",
                    offset: selectedWeekOffset + 1
                )
            }
            
            TabView(selection: Binding(
                get: { selectedWeekOffset },
                set: { selectWeek($0) }
            )) {
                ForEach(weekOffsets, id: \.self) { offset in
                    weekRow(offset: offset)
                        .tag(offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: 64)
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $isShowingDatePicker) {
            datePickerSheet
        }
    }
    
    private func weekButton(
        symbol: String,
        label: String,
        offset: Int
    ) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) {
                selectWeek(offset)
            }
        } label: {
            Image(systemName: symbol)
                .font(.title3.weight(.medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
        .disabled(!weekOffsets.contains(offset))
    }
    
    private func weekRow(offset: Int) -> some View {
        let start = startOfWeek(offset: offset)
        let days = (0..<7).compactMap {
            calendar.date(byAdding: .day, value: $0, to: start)
        }
        
        return HStack(spacing: 5) {
            ForEach(days, id: \.self) { day in
                dayButton(day)
            }
        }
    }
    
    private func dayButton(_ day: Date) -> some View {
        let isSelected = calendar.isDate(day, inSameDayAs: selectedDay)
        let isToday = calendar.isDateInToday(day)
        let shape = RoundedRectangle(cornerRadius: 8)
        
        return Button {
            selectDay(day)
        } label: {
            VStack(spacing: 5) {
                Text(day.formatted(dateFormat.weekday(.abbreviated)))
                    .font(.caption2)
                
                Text(day.formatted(dateFormat.day(.twoDigits)))
                    .font(.headline)
                    .fontWeight(isSelected || isToday ? .bold : .regular)
            }
            .foregroundStyle(isSelected ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background {
                if isSelected {
                    shape.fill(Color.accentColor)
                } else {
                    shape.fill(.quinary)
                }
            }
            .overlay {
                if isToday && !isSelected {
                    shape.strokeBorder(Color.accentColor, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(
            day.formatted(dateFormat.weekday(.wide).day().month(.wide).year())
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    
    private var datePickerSheet: some View {
        NavigationStack {
            DatePicker(
                "Data",
                selection: $pendingDate,
                in: availableDates,
                displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .labelsHidden()
            .padding()
            .navigationTitle("Ir para uma data")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") {
                        isShowingDatePicker = false
                    }
                }
                
                ToolbarItem(placement: .confirmationAction) {
                    Button("Ir") {
                        selectDay(pendingDate)
                        isShowingDatePicker = false
                    }
                }
            }
        }
        .environment(\.locale, locale)
        .environment(\.calendar, calendar)
        .environment(\.timeZone, timeZone)
    }
    
    /// Week zero is the week in which this calendar was opened.
    private var referenceWeekStart: Date {
        calendar.dateInterval(of: .weekOfYear, for: referenceDate)?.start
        ?? calendar.startOfDay(for: referenceDate)
    }
    
    private func startOfWeek(offset: Int) -> Date {
        calendar.date(byAdding: .weekOfYear, value: offset, to: referenceWeekStart)
        ?? referenceWeekStart
    }
    
    private var selectedWeekOffset: Int {
        guard let week = calendar.dateInterval(of: .weekOfYear, for: selectedDay),
              let days = calendar.dateComponents(
                [.day],
                from: referenceWeekStart,
                to: week.start
              ).day else {
            return 0
        }
        
        return days / 7
    }
    
    private var availableDates: ClosedRange<Date> {
        let firstDay = startOfWeek(offset: weekOffsets.lowerBound)
        let end = startOfWeek(offset: weekOffsets.upperBound + 1)
        return firstDay...end.addingTimeInterval(-1)
    }
    
    /// Moving between weeks preserves the selected weekday.
    private func selectWeek(_ offset: Int) {
        guard weekOffsets.contains(offset), offset != selectedWeekOffset else {
            return
        }
        
        let weekday = calendar.component(.weekday, from: selectedDay)
        let daysFromSunday = weekday - 1
        
        if let day = calendar.date(
            byAdding: .day,
            value: daysFromSunday,
            to: startOfWeek(offset: offset)
        ) {
            selectDay(day)
        }
    }
    
    private func selectDay(_ day: Date) {
        guard !calendar.isDate(day, inSameDayAs: selectedDay) else { return }
        onSelect(calendar.startOfDay(for: day))
    }
}

#Preview {
    @Previewable @State var day = Date.now
    
    HomeWeekPicker(
        selectedDay: day,
        timeZone: TimeZone(identifier: "America/Sao_Paulo") ?? .current,
        onSelect: { day = $0 }
    )
    .padding()
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Home/Components/HomeTaskCard.swift\ ⁠
⁠ swift
//
//  HomeTaskCard.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import SwiftUI

/// A full-width card for a task on the home screen, colored with the creator's color.
struct HomeTaskCard: View {
    /// The task to display.
    let task: TaskCardData

    /// The task title, the date and the author.
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 16) {
                Text(task.title)
                    .font(.headline)
                    .lineLimit(2)

                Spacer(minLength: 0)

                HStack(spacing: 6) {
                    Image(Face.postItAssetName(forAvatar: task.memberAvatar))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .accessibilityHidden(true)

                    Text(task.memberName)
                        .font(.caption)
                }
            }

            Spacer(minLength: 0)

            TaskIconView(key: task.icon)
                .frame(width: 76, height: 76)
                .opacity(0.55)
                .accessibilityHidden(true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
        .background(Color(task.memberColor), in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Home/View/HomeView.swift\ ⁠
⁠ swift
//
//  HomeView.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 07/12/26.
//

import SwiftUI

/// The "Leaf" tab: a week picker and the pending tasks of the selected day.
///
/// The content is provided by ``HouseholdTasksScreen`` in the ``HouseholdTasksMode/home`` mode.
struct HomeView: View {
    /// The task list of the Home tab.
    var body: some View {
        HouseholdTasksScreen(mode: .home)
    }
}

#Preview {
    HomeView()
}

#Preview("Empty State - Home") {
    ZStack {
        Color.appBg
            .ignoresSafeArea()

        VStack(spacing: 10) {
            Image(systemName: "app.slash")
                .font(.system(size: 48, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("Nenhuma tarefa prevista")
                .font(.custom("Grandstander-Bold", size: 20))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            Text("Não há tarefas pendentes neste dia para ver por aqui.")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 270)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 24)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/ViewModel/TaskEditorViewModel.swift\ ⁠
⁠ swift
//
//  MembersViewModel.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import CloudKit
import Foundation

/// Holds the fields of the task editor and saves them as a new or an existing task.
@MainActor
@Observable
final class TaskEditorViewModel {
    /// The task title.
    var title: String
    /// The asset name of the task icon.
    var iconKey: String
    /// The scheduled date, or `nil` for an unscheduled task.
    var scheduledDate: Date?
    /// The weekdays on which the task repeats.
    var repeatDays: Set<WeekDay>

    /// Whether a save is in progress.
    private(set) var isSaving = false
    /// The error of the last save, if it failed.
    private(set) var saveError: (any Error)?
    
    private(set) var createdTask: CKRecord?

    private let repository: any TaskRepositoryProtocol
    /// The task being edited, or `nil` when creating a task.
    private let taskID: CKRecord.ID?

    /// Creates an editor for a new task, or for an existing one.
    ///
    /// - Parameters:
    ///   - repository: The repository that saves the task.
    ///   - task: The task to edit. Pass `nil` to create a task. The fields are
    ///     filled from the record.
    init(
        repository: any TaskRepositoryProtocol,
        task: CKRecord? = nil
    ) {
        self.repository = repository
        self.taskID = task?.recordID

        title = task?["title"] as? String ?? ""
        let storedIconKey = (task?["iconKey"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let storedIconKey, !storedIconKey.isEmpty {
            iconKey = storedIconKey
        } else {
            iconKey = TaskIconChoice.general.rawValue
        }
        scheduledDate = task?["scheduledDate"] as? Date

        let storedDays = task?["repeatDays"] as? [String] ?? []
        repeatDays = Set(storedDays.compactMap(WeekDay.init(rawValue:)))
    }

    /// The reason why the title can't be saved, or `nil` if it is valid.
    ///
    /// See ``TaskTitleValidator`` for the rules.
    var titleIssue: TextValidationIssue? {
        TaskTitleValidator.issue(in: title)
    }

    /// Whether the title is valid, an icon is chosen and no save is in progress.
    var canSave: Bool {
        !isSaving
            && titleIssue == nil
            && !iconKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Creates or updates the task with the current fields.
    ///
    /// The title is saved with single spaces between words, without spaces at
    /// the start and end.
    ///
    /// - Returns: `true` if the task was saved. Otherwise, ``saveError`` describes the failure.
    func save() async -> Bool {
        guard canSave else { return false }

        isSaving = true
        saveError = nil
        createdTask = nil

        let draft = ChoreDraft(
            title: TaskTitleValidator.normalized(title),
            iconKey: iconKey.trimmingCharacters(in: .whitespacesAndNewlines),
            scheduledDate: scheduledDate,
            repeatDays: repeatDays
        )

        do {
            if let taskID {
                try await repository.editTask(id: taskID, using: draft)
            } else {
                createdTask = try await repository.createTask(draft)
            }

            isSaving = false
            return true
        } catch {
            saveError = error
            isSaving = false
            return false
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/ViewModel/TaskTitleValidator.swift\ ⁠
⁠ swift
//
//  TaskTitleValidator.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import Foundation

/// Validates task titles with the rules in ``TextFieldRules/taskTitle``.
///
/// A valid title:
/// - Has 3 to 30 characters, ignoring spaces at the start and end.
/// - Uses only letters, Portuguese accents, digits and single spaces.
/// - Has at most 2 emojis, and at least 3 letters.
/// - Doesn't mention drugs, crimes or weapons. See ``BlockedTermsFilter``.
nonisolated enum TaskTitleValidator {
    /// The rules applied to task titles.
    static let rules = TextFieldRules.taskTitle

    /// The minimum number of letters.
    static let minLength = rules.minLetters
    /// The maximum number of characters. Each emoji counts as one.
    static let maxLength = rules.maxLength

    /// Whether the title can be saved.
    static func isValid(_ title: String) -> Bool {
        issue(in: title) == nil
    }

    /// The first reason why the title can't be saved, or `nil` if it is valid.
    static func issue(in title: String) -> TextValidationIssue? {
        TextContentValidator.issue(in: title, rules: rules)
    }

    /// Cleans the title while the user types. See ``TextContentValidator/sanitize(_:rules:)``.
    static func sanitize(_ title: String) -> String {
        TextContentValidator.sanitize(title, rules: rules)
    }

    /// The title to save: trimmed, with single spaces between words.
    static func normalized(_ title: String) -> String {
        TextContentValidator.normalized(title)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/ViewModel/TaskViewModel.swift\ ⁠
⁠ swift
//
//  TaskViewModel.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import CloudKit
import Foundation
import Observation

/// Loads the pending and completed tasks of a day, and completes or deletes tasks.
///
/// Only the creator of a task can complete or delete it. See ``canManage(_:)``.
@MainActor
@Observable
final class TaskViewModel {
    /// The day whose tasks are loaded.
    private(set) var selectedDay: Date
    /// The tasks still pending on the selected day.
    private(set) var pendingTasks: [CKRecord] = []
    /// The tasks completed on the selected day.
    private(set) var completedTasks: [CKRecord] = []
    /// The number of records that failed to load. When greater than zero, the lists may be incomplete.
    private(set) var failureCount = 0
    
    /// Whether a load is in progress.
    private(set) var isLoading = false
    /// The error of the last load, if it failed.
    private(set) var loadError: (any Error)?
    /// The error of the last completion or deletion, if it failed.
    private(set) var mutationError: (any Error)?
    /// The tasks with a completion or deletion in progress.
    private(set) var busyTaskIDs: Set<CKRecord.ID> = []
    
    /// The resident used to filter the visible tasks, or `nil` to show every task.
    var selectedResident: ResidentProfile?
    
    private let repository: any TaskRepositoryProtocol
    private let currentAccountID: CKRecord.ID
    private let timeZone: TimeZone
    private let showsAllTasks: Bool
    private var latestLoadID: UUID?
    private let pendingOnly: Bool
    private var recentDays: [(day: Date, tasks: [CKRecord])] = []
    private var recentCreations: [(record: CKRecord, savedAt: Date)] = []
    
    private struct RecentCompletion {
        let task: CKRecord
        let occurrenceDate: Date
        let confirmedAt: Date
    }

    private var recentCompletions: [RecentCompletion] = []

    private func isSameHouseholdDay(_ first: Date, _ second: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.isDate(first, inSameDayAs: second)
    }

    private func applies(_ completion: RecentCompletion, to day: Date) -> Bool {
        let task = completion.task
        let repeatDays = task["repeatDays"] as? [String] ?? []

        if showsAllTasks && repeatDays.isEmpty {
            return true
        }

        if pendingOnly && repeatDays.isEmpty && task["scheduledDate"] == nil {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar.startOfDay(for: day)
                >= calendar.startOfDay(for: completion.occurrenceDate)
        }

        return isSameHouseholdDay(completion.occurrenceDate, day)
    }

    func didCreateTask(_ record: CKRecord) {
        guard showsAllTasks else { return }

        invalidateDayCache()

        let id = record.recordID
        recentCreations.removeAll { $0.record.recordID == id }
        recentCreations.insert((record: record, savedAt: .now), at: 0)

        pendingTasks.removeAll { $0.recordID == id }
        pendingTasks.insert(record, at: 0)
    }
    
    private func pendingAfterReload(
        _ pending: [CKRecord],
        completed: [CKRecord]
    ) -> [CKRecord] {
        guard showsAllTasks, !recentCreations.isEmpty else {
            return pending
        }

        let returnedIDs = Set(pending.map(\.recordID))
            .union(completed.map(\.recordID))

        let cutoff = Date.now.addingTimeInterval(-60)

        recentCreations.removeAll { creation in
            returnedIDs.contains(creation.record.recordID)
                || creation.savedAt < cutoff
        }

        return recentCreations.map(\.record) + pending
    }

    /// Forgets the tasks kept for the recent days, so the next load reads them again.
    func invalidateDayCache() {
        recentDays.removeAll()
    }
    
    /// Creates a view model for a household.
    ///
    /// - Parameters:
    ///   - repository: The repository that reads and changes tasks.
    ///   - currentAccountID: The current iCloud account.
    ///   - timeZone: The household time zone.
    ///   - selectedDay: The day to load first.
    init(
        repository: any TaskRepositoryProtocol,
        currentAccountID: CKRecord.ID,
        timeZone: TimeZone,
        selectedDay: Date = .now,
        showsAllTasks: Bool = false,
        pendingOnly: Bool = false
    ) {
        self.repository = repository
        self.currentAccountID = currentAccountID
        self.timeZone = timeZone
        self.selectedDay = selectedDay
        self.showsAllTasks = showsAllTasks
        self.pendingOnly = pendingOnly
    }
    
    /// The pending tasks, filtered by ``selectedResident``.
    var visiblePendingTasks: [CKRecord] {
        HouseholdTaskIdentity.tasks(
            pendingTasks,
            for: selectedResident,
            currentAccountID: currentAccountID
        )
    }
    
    /// The completed tasks, filtered by ``selectedResident``.
    var visibleCompletedTasks: [CKRecord] {
        HouseholdTaskIdentity.tasks(
            completedTasks,
            for: selectedResident,
            currentAccountID: currentAccountID
        )
    }
    
    /// Whether the current user created the task, and so can edit, complete or delete it.
    func canManage(_ task: CKRecord) -> Bool {
        HouseholdTaskIdentity.authorAccountName(
            of: task,
            currentAccountID: currentAccountID
        ) == currentAccountID.recordName
    }
    
    /// Selects a day and loads its tasks.
    ///
    /// The lists are cleared first when the day changes, so tasks of the previous
    /// day are never shown as tasks of the new day.
    func selectDay(_ day: Date) async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        if !calendar.isDate(day, inSameDayAs: selectedDay) {
            let key = calendar.startOfDay(for: day)
            pendingTasks = recentDays.first { $0.day == key }?.tasks ?? []
            completedTasks = []
            failureCount = 0
        }

        selectedDay = day
        await reload()
    }
    
    /// Loads the pending and completed tasks of the selected day.
    ///
    /// When loads overlap, only the latest one updates the state.
    func reload() async {
        let loadID = UUID()
        let day = showsAllTasks ? Date.now : selectedDay

        latestLoadID = loadID
        isLoading = true
        loadError = nil

        defer {
            if latestLoadID == loadID {
                isLoading = false
            }
        }

        do {
            let result: (
                pending: [CKRecord],
                completed: [CKRecord],
                failureCount: Int
            )

            if showsAllTasks {
                result = try await repository.listTaskOverview(
                    on: day,
                    timeZone: timeZone
                )
            } else {
                let pending = try await repository.listPendingTasks(
                    for: day,
                    timeZone: timeZone
                )

                guard latestLoadID == loadID else { return }
                try Task.checkCancellation()

                let completed: (tasks: [CKRecord], failureCount: Int)

                if pendingOnly {
                    completed = ([], 0)
                } else {
                    completed = try await repository.listCompletedTasks(
                        for: day,
                        timeZone: timeZone
                    )
                }

                result = (
                    pending: pending.tasks,
                    completed: completed.tasks,
                    failureCount: pending.failureCount + completed.failureCount
                )
            }

            guard latestLoadID == loadID else { return }
            try Task.checkCancellation()
            
            let cutoff = Date.now.addingTimeInterval(-60)
            let serverCompletedIDs = Set(result.completed.map(\.recordID))

            recentCompletions.removeAll { completion in
                completion.confirmedAt < cutoff
                    || (applies(completion, to: day)
                        && serverCompletedIDs.contains(completion.task.recordID))
            }

            let localCompletions = recentCompletions.filter { applies($0, to: day) }
            let localCompletedIDs = Set(localCompletions.map { $0.task.recordID })

            let mergedPending = pendingAfterReload(
                result.pending,
                completed: result.completed
            ).filter { !localCompletedIDs.contains($0.recordID) }

            let mergedCompleted: [CKRecord] = pendingOnly
                ? []
                : localCompletions.map(\.task) + result.completed

            if pendingOnly {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                let key = calendar.startOfDay(for: day)

                recentDays.removeAll { $0.day == key }

                if result.failureCount == 0 {
                    recentDays.append((key, mergedPending))

                    if recentDays.count > 7 {
                        recentDays.removeFirst()
                    }
                }
            }

            pendingTasks = mergedPending
            completedTasks = mergedCompleted
            failureCount = result.failureCount
        } catch {
            guard latestLoadID == loadID, !Task.isCancelled else { return }

            invalidateDayCache()

            if let cloud = error as? CKError,
               [.permissionFailure, .notAuthenticated, .zoneNotFound, .userDeletedZone]
                .contains(cloud.code) {
                pendingTasks = []
                completedTasks = []
                recentCreations.removeAll()
                recentCompletions.removeAll()
            }

            loadError = error
        }
    }
    
    /// Marks a task as completed on the selected day, then reloads the tasks.
    ///
    /// - Returns: `true` if the task was completed, `false` if the user cannot
    ///   manage it, if it is already busy, or if the request failed. In that case,
    ///   ``mutationError`` describes the failure.
    func complete(_ task: CKRecord,onConfirmed: () -> Void = {}) async -> Bool {
        let id = task.recordID

        guard canManage(task), busyTaskIDs.insert(id).inserted else {
            return false
        }

        defer { busyTaskIDs.remove(id) }

        let requestedDate = showsAllTasks ? Date.now : selectedDay
        mutationError = nil

        do {
            let saved = try await repository.completeTask(
                id: id,
                occurrenceDate: requestedDate,
                timeZone: timeZone
            )

            // Se a ocorrência já existia, o repositório devolve o registro
            // existente. Nesse caso, vale a data que está no CloudKit.
            let occurrenceDate = saved["occurrenceDate"] as? Date ?? requestedDate
            let confirmation = RecentCompletion(
                task: task,
                occurrenceDate: occurrenceDate,
                confirmedAt: .now
            )

            recentCreations.removeAll { $0.record.recordID == id }
            recentCompletions.removeAll {
                $0.task.recordID == id
                    && isSameHouseholdDay($0.occurrenceDate, occurrenceDate)
            }
            recentCompletions.insert(confirmation, at: 0)
            invalidateDayCache()

            let visibleDay = showsAllTasks ? Date.now : selectedDay

            if applies(confirmation, to: visibleDay) {
                pendingTasks.removeAll { $0.recordID == id }

                if !pendingOnly {
                    completedTasks.removeAll { $0.recordID == id }
                    completedTasks.insert(task, at: 0)
                }
            }

            onConfirmed()
            await reload()
            return true
        } catch {
            mutationError = error
            return false
        }
    }
    
    /// Deletes a task, then reloads the tasks.
    ///
    /// - Returns: `true` if the task was deleted, `false` if the user cannot
    ///   manage it, if it is already busy, or if the request failed. In that case,
    ///   ``mutationError`` describes the failure.
    func delete(_ task: CKRecord) async -> Bool {
        do {
            return try await deleteIfAllowed(task)
        } catch {
            return false
        }
    }

    /// Deletes a task if the current user may manage it.
    ///
    /// - Returns: `true` if the task was deleted, `false` if the user cannot manage it or it is already being changed.
    func deleteIfAllowed(_ task: CKRecord) async throws -> Bool {
        guard canManage(task),
              busyTaskIDs.insert(task.recordID).inserted else {
            return false
        }

        defer {
            busyTaskIDs.remove(task.recordID)
        }

        mutationError = nil

        do {
            let deletedID = try await repository.deleteTask(id: task.recordID)
            recentCreations.removeAll { $0.record.recordID == deletedID }
            
            recentCompletions.removeAll { $0.task.recordID == deletedID }

            pendingTasks.removeAll { $0.recordID == deletedID }
            completedTasks.removeAll { $0.recordID == deletedID }
        } catch {
            mutationError = error
            throw error
        }
        
        invalidateDayCache()

        await reload()
        return true
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/TaskGrid.swift\ ⁠
⁠ swift
//
//  TaskGrid.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import SwiftUI

/// A grid of ``TaskCard`` views.
struct TaskGrid: View {

    /// The tasks to show.
    let tasks: [TaskCardData]
    /// Called with the task the user taps.
    var onTaskTap: (TaskCardData) -> Void = { _ in }

    private let columns = [
        GridItem(.adaptive(minimum: 179, maximum: 179), spacing: 12)
    ]

    /// The cards in a two-column grid.
    var body: some View {
        LazyVGrid(
            columns: columns,
            alignment: .center,
            spacing: 12
        ) {
            ForEach(tasks) { task in
                Button {
                    onTaskTap(task)
                } label: {
                    TaskCard(
                        title: task.title,
                        date: task.date,
                        icon: task.icon,
                        memberName: task.memberName,
                        memberAvatar: task.memberAvatar,
                        memberColor: task.memberColor
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    let tasks = [
        TaskCardData(
            title: "Lavar a louça",
            date: "13 dez. 2026",
            icon: "Dish",
            memberName: "Mirella",
            memberAvatar: "Avatar5",
            memberColor: "postItPink",
        ),
        TaskCardData(
            title: "Organizar o quarto",
            date: "14 dez. 2026",
            icon: "Cleaning",
            memberName: "Marcus",
            memberAvatar: "Avatar1",
            memberColor: "postItBlue",
        )
    ]

    ScrollView {
        TaskGrid(tasks: tasks)
            .padding(.horizontal, 8)
            .padding(.vertical, 16)
    }
}


 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/EditTask/Components/SegmentedControl.swift\ ⁠
⁠ swift
//
//  SegmentedControl.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import SwiftUI

/// A two-segment control that switches between pending and completed tasks.
struct SegmentedControl: View {
    
    @Environment(\.colorScheme) private var colorScheme
    
    /// The selected section.
    @Binding var selection: TaskSection
    @Namespace private var animation
    
    /// The task lists the control switches between.
    enum TaskSection: String, CaseIterable {
        /// Tasks still to do ("A fazer").
        case toDo = "A Fazer"
        /// Completed tasks ("Concluídas").
        case completed = "Concluídas"
    }
    
    /// The segments and the selected one.
    var body: some View {
        HStack(spacing: 5) {
            ForEach(TaskSection.allCases, id: \.self) { tab in
                Text(tab.rawValue)
                    .font(.subheadline.bold())
                    .foregroundStyle(.primary)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .background {
                        if selection == tab {
                            Capsule()
                                .fill(Color(uiColor: colorScheme == .dark ? .systemGray2 : .white))
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "background", in: animation)
                        }
                    }
                    .contentShape(Capsule())
                    .onTapGesture {
                        withAnimation(.snappy(duration: 0.3)) {
                            selection = tab
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(4)
        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    }
}

#Preview {
    @Previewable @State var selection: SegmentedControl.TaskSection = .toDo
    
    VStack {
        SegmentedControl(selection: $selection)
    }
    .padding()
}

 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/EditTask/View/SheetEditTask.swift\ ⁠
⁠ swift
//
//  SheetEditTask.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 07/12/26.
//

import CloudKit
import SwiftUI

/// A sheet that edits or deletes an existing task.
///
/// It shows ``SheetAddTask`` in editing mode.
struct SheetEditTask: View {
    /// The repository that saves the task.
    let repository: any TaskRepositoryProtocol
    /// The task to edit.
    let task: CKRecord
    /// Called after the task is saved.
    let onSaved: () -> Void
    /// Deletes the task and returns whether it succeeded.
    let onDelete: () async throws -> Bool

    /// The edit sheet, which reuses ``SheetAddTask``.
    var body: some View {
        SheetAddTask(
            repository: repository,
            task: task,
            onDelete: onDelete,
            onSaved: onSaved
        )
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/TaskCardData.swift\ ⁠
⁠ swift
//
//  TaskCardData.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import Foundation
import CloudKit

/// The values displayed by the task cards and the task detail sheet.
struct TaskCardData: Identifiable {

    /// The record ID of the task.
    var id: CKRecord.ID = CKRecord.ID(recordName: UUID().uuidString)

    /// The task title.
    let title: String
    /// The formatted date of the day being displayed.
    let date: String
    /// The asset name of the task icon.
    let icon: String

    /// The name of the resident who created the task.
    let memberName: String
    /// The avatar asset of the resident who created the task.
    let memberAvatar: String
    /// The color asset of the resident who created the task.
    let memberColor: String

    /// Whether the task is completed on the displayed day.
    var isCompleted: Bool = false
}

 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/SheetTaskDetail.swift\ ⁠
⁠ swift
//
//  SheetTaskDetail.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import SwiftUI

/// A sheet that shows a task, with buttons to edit and complete it.
///
/// The buttons appear only when ``canManage`` is `true`, and the complete
/// button only while the task is not completed.
struct SheetTaskDetail: View {
    
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) var colorScheme
    
    /// The task to show.
    let task: TaskCardData
    
    /// Whether the current user can edit and complete the task.
    var canManage = true
    /// Whether an operation on the task is in progress. Disables the buttons.
    var isBusy = false
    /// A message describing the last failed operation.
    var errorMessage: String?
    
    /// Called when the user taps the edit button.
    var onEdit: () -> Void = {}
    /// Called when the user taps the button to complete the task.
    var onComplete: () -> Void = {}
    
    private let cornerRadius: CGFloat = 22
    
    /// The task details and the button to complete it.
    var body: some View {
        
        NavigationStack {
            
            VStack(spacing: 20) {
                
                
                VStack(alignment: .leading, spacing: 12) {
                    Text(task.title)
                        .font(.custom("Grandstander", size: 16))
                        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                        .lineLimit(2)

                    Text(task.date)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(colorScheme == .light ? Color.white.opacity(0.55) : Color.black.opacity(0.55))
                        .clipShape(Capsule())

                    Spacer(minLength: 0)

                    HStack(alignment: .bottom) {

                        TaskIconView(key: task.icon)
                            .frame(width: 90, height: 80)
                            .opacity(0.65)

                        Spacer()

                        VStack(spacing: 2) {
                            Image(Face.postItAssetName(forAvatar: task.memberAvatar))
                                .resizable()
                                .scaledToFit()
                                .frame(width: 36, height: 36)

                            Text(task.memberName)
                                .font(.custom("Grandstander", size: 10))
                                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(16)
                .frame(width: 232, height: 232)
                .background(Color(task.memberColor))
                .clipShape(
                    RoundedRectangle(cornerRadius: cornerRadius)
                )
                .shadow(
                    color: .black.opacity(0.12),
                    radius: 12,
                    y: 5
                )
                
                Spacer(minLength: 0)
                
                
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if canManage && !task.isCompleted {
                    Button(action: onComplete) {
                        HStack(spacing: 8) {
                            if isBusy {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }

                            Text(isBusy ? "Concluindo…" : "Concluir tarefa")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .glassEffect(
                            .regular.tint(Color("AccentColor")),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(width: 298, height: 40)
                    .disabled(isBusy)
                    .accessibilityLabel(isBusy ? "Concluindo tarefa" : "Concluir tarefa")
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))
            
            
            .toolbar {
                
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) {
                        dismiss()
                    }
                }
                
                ToolbarItem(placement: .principal) {
                    Text(task.title)
                        .font(.headline)
                        .lineLimit(1)
                }
                
                ToolbarItem(placement: .confirmationAction) {
                    if canManage {
                        Button(action: onEdit) {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.glassProminent)
                        .tint(Color("AccentColor"))
                        .disabled(isBusy)
                    }
                }
            }
        }
    }
}

#Preview {
    SheetTaskDetail(
        task: TaskCardData(
            title: "Lavar a louça",
            date: "13 dez. 2026",
            icon: "Dish",
            memberName: "Mirella",
            memberAvatar: "Avatar5",
            memberColor: "postItPink"
        )
    )
    .presentationDetents([.medium])
    .presentationDragIndicator(.hidden)
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/TaskCard.swift\ ⁠
⁠ swift
//
//  TaskCard.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import SwiftUI

/// A square post-it card for a task, colored with the creator's color.
struct TaskCard: View {
    
    @Environment(\.colorScheme) var colorScheme

    /// The task title.
    let title: String
    /// The formatted date shown in a capsule.
    let date: String
    /// The asset name of the task icon.
    let icon: String
    /// The name of the task creator.
    let memberName: String
    /// The avatar asset of the task creator.
    let memberAvatar: String
    /// The color asset used as the card background.
    let memberColor: String

    private let cornerRadius: CGFloat = 18

    /// The card with the icon, the title and the author.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {

            Text(title)
                .font(.custom("Grandstander", size: 16))
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                .lineLimit(2)

            Text(date)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(colorScheme == .light ? Color.white.opacity(0.55) : Color.black.opacity(0.55))
                .clipShape(Capsule())

            Spacer(minLength: 0)

            HStack(alignment: .bottom) {

                TaskIconView(key: icon)
                    .frame(width: 90, height: 80)
                    .opacity(0.65)

                Spacer()

                VStack(spacing: 2) {
                    Image(Face.postItAssetName(forAvatar: memberAvatar))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 36, height: 36)

                    Text(memberName)
                        .font(.custom("Grandstander", size: 10))
                        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                        .lineLimit(1)
                }
            }
        }
        .padding(10)
        .frame(width: 179, height: 179)
        .background(Color(memberColor))
        .clipShape(
            RoundedRectangle(cornerRadius: cornerRadius)
        )
        .glassEffect(
            .regular,
            in: RoundedRectangle(cornerRadius: cornerRadius)
        )
    }
}

#Preview {
    TaskCard(
        title: "Lavar a louça",
        date: "13 dez. 2026",
        icon: "Dish",
        memberName: "Mirella",
        memberAvatar: "Avatar5",
        memberColor: "postItPink"
    )
    .padding()
}

#Preview("Escuro") {
    TaskCard(
        title: "Lavar a louça",
        date: "13 dez. 2026",
        icon: "Dish",
        memberName: "Sarah",
        memberAvatar: "Avatar7",
        memberColor: "postItYellow"
    )
    .padding()
    .preferredColorScheme(.dark)
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/AddTask/Components/TaskTextField.swift\ ⁠
⁠ swift
//
//  TaskTextField.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 07/12/26.
//

import SwiftUI

/// A text field in a gray capsule, used for the task title.
struct TaskTextField: View {


    /// The text being edited.
    @Binding var text: String

    /// The text shown while the field is empty.
    var placeholder: String = "Título"

    /// The text field with a rounded background.
    var body: some View {
        TextField(placeholder, text: $text)
            .font(.system(size: 14, weight: .regular))
            .foregroundStyle(.primary)
            .tint(Color("AccentColor"))
            .padding(.horizontal, 16)
            .frame(height: 53)
            .background(Color(.systemGray6))
            .clipShape(Capsule())
    }
}


#Preview {
    @Previewable @State var text = ""

    VStack(spacing: 16) {

        TaskTextField(
            text: $text,
            placeholder: "Título"
        )

    }
    .padding(16)
    .background(Color(.systemBackground))
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/AddTask/Components/TaskIconView.swift\ ⁠
⁠ swift
//
//  TaskIconView.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 09/12/26.
//

import SwiftUI

/// The icons a task can have.
///
/// The raw value is the key stored in the task record.
enum TaskIconChoice: String, CaseIterable, Identifiable {
    /// A general task.
    case general = "House"
    /// Sweeping.
    case sweep = "Sweeping"
    /// Washing dishes.
    case dishes = "Dish"
    /// Laundry.
    case laundry = "Laundry"
    /// Cleaning.
    case cleaning = "Cleaning"
    /// Dusting.
    case dust = "Dusting"
    /// Cooking.
    case cooking = "Cooking"
    /// Pet care.
    case pet = "Pet"
    /// Plant care.
    case plants = "Plant"
    /// Shopping at the market.
    case market = "Market"
    /// Cleaning products.
    case cleaningProducts = "Cleaning products"
    /// Maintenance and repairs.
    case maintenance = "Maintence"

    /// The raw value, which identifies the icon.
    var id: String { rawValue }

    /// The name shown to the user, in Portuguese.
    var title: String {
        switch self {
        case .general: "Geral"
        case .sweep: "Varrer"
        case .dishes: "Louça"
        case .laundry: "Roupa"
        case .cleaning: "Limpeza"
        case .dust: "Tirar pó"
        case .cooking: "Cozinhar"
        case .pet: "Pet"
        case .plants: "Plantas"
        case .market: "Mercado"
        case .cleaningProducts: "Produtos"
        case .maintenance: "Reparos"
        }
    }

    /// The name of the image asset.
    var assetName: String {
        switch self {
        case .sweep: "Sweep"
        case .dishes: "Dishes"
        case .laundry: "Clothing"
        case .dust: "Dust"
        case .plants: "Plants"
        default: rawValue
        }
    }

    /// The icon for a stored key. It also accepts an asset name. Returns `nil` for an unknown key.
    static func matching(_ key: String) -> Self? {
        Self(rawValue: key) ?? allCases.first { $0.assetName == key }
    }
}

/// The image of a task icon.
struct TaskIconView: View {
    /// The stored icon key.
    let key: String

    /// The icon image.
    var body: some View {
        Image(TaskIconChoice.matching(key)?.assetName ?? key)
            .resizable()
            .scaledToFit()
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/AddTask/Components/DeleteTaskButton.swift\ ⁠
⁠ swift
//
//  DeleteTaskButton.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 07/12/26.
//

import SwiftUI

/// A full-width red button with a glass effect, for destructive actions.
struct DestructiveButton: View {

    /// The button title.
    let text: String
    /// Called when the user taps the button.
    let action: () -> Void

    /// The delete button and its confirmation.
    var body: some View {
        SwiftUI.Button(role: .destructive, action: action) {
            Text(text)
                .font(.headline)
                .fontWeight(.medium)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .clipShape(
                    RoundedRectangle(cornerRadius: 20)
                )
        }
        .buttonStyle(.glass)
        .foregroundStyle(.red)
    }
}

#Preview {
    VStack(spacing: 20) {
        DestructiveButton(
            text: "Deletar Tarefa",
            action: {}
        )
    }
    .padding()
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/Components/AddTask/View/SheetAddTask.swift\ ⁠
⁠ swift
//
//  SheetAddTask.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 07/12/26.
//

import SwiftUI
import CloudKit

private enum ScheduleMode: Hashable {
    /// When the task happens.
    case unscheduled
    /// The task has no date.
    case once
    /// The task happens on one day.
    case weekly
/// The task repeats on days of the week.
}

/// A sheet that creates a task or edits an existing one.
///
/// The user enters a title that follows ``TaskTitleValidator``, chooses an icon,
/// and can schedule the task or select the days on which it repeats.
/// When editing, the user can also delete the task.
struct SheetAddTask: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var editor: TaskEditorViewModel
    @State private var scheduleMode: ScheduleMode
    @State private var selectedDate: Date
    @State private var confirmDelete = false
    @State private var isDeleting = false
    @State private var deleteError: String?

    private let isEditing: Bool
    private let onSaved: () -> Void
    private let onCreated: (CKRecord) -> Void
    private let onDelete: (() async throws -> Bool)?

    private let weekdays = ["S", "T", "Q", "Q", "S", "S", "D"]

    private let weekdayValues: [WeekDay] = [
        .monday, .tuesday, .wednesday, .thursday,
        .friday, .saturday, .sunday
    ]

    private var weekdayNames: [String] {
        [
            "Segunda-feira", "Terça-feira", "Quarta-feira",
            "Quinta-feira", "Sexta-feira", "Sábado", "Domingo"
        ]
    }

    private var expansion: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.25)
    }

    private var panel: Color { Color(uiColor: .systemGray5) }
    private var tile: Color { Color(uiColor: .systemGray4) }

    /// Creates the sheet.
    ///
    /// - Parameters:
    ///   - repository: The repository that saves the task.
    ///   - task: The task to edit. Pass `nil` to create one.
    ///   - onDelete: Deletes the task. Pass `nil` to hide the delete button.
    ///   - onSaved: Called after the task was saved.
    init(
        repository: any TaskRepositoryProtocol = CloudKitTaskRepository(),
        task: CKRecord? = nil,
        onDelete: (() async throws -> Bool)? = nil,
        onCreated: @escaping (CKRecord) -> Void = { _ in },
        onSaved: @escaping () -> Void = {}
    ) {
        let model = TaskEditorViewModel(repository: repository, task: task)

        _editor = State(initialValue: model)
        _selectedDate = State(initialValue: model.scheduledDate ?? .now)

        let initialMode: ScheduleMode
        if !model.repeatDays.isEmpty {
            initialMode = .weekly
        } else if model.scheduledDate != nil {
            initialMode = .once
        } else {
            initialMode = .unscheduled
        }

        _scheduleMode = State(initialValue: initialMode)

        self.isEditing = task != nil
        self.onDelete = onDelete
        self.onSaved = onSaved
        self.onCreated = onCreated
    }

    /// Whether the title breaks a rule of ``TaskTitleValidator``.
    private var isTitleInvalid: Bool {
        editor.titleIssue != nil
    }

    /// The message shown under the title, once the user has typed something.
    private var titleMessage: String? {
        guard !editor.title.isEmpty else { return nil }
        return editor.titleIssue?.message
    }

    private var canConfirm: Bool {
        !isTitleInvalid
            && editor.canSave
            && !isDeleting
            && (scheduleMode != .weekly || !editor.repeatDays.isEmpty)
    }

    /// The form, the toolbar and the alerts.
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(
                        "Título",
                        text: $editor.title,
                        prompt: Text("Título").foregroundColor(.secondary)
                    )
                    .font(AppFont.body)
                    .textInputAutocapitalization(.sentences)
                    .submitLabel(.done)
                    .accessibilityLabel("Título da tarefa")
                    .listRowBackground(panel)
                    .onChange(of: editor.title) { _, newValue in
                        let clean = TaskTitleValidator.sanitize(newValue)
                        if clean != newValue {
                            editor.title = clean
                        }
                    }
                } footer: {
                    titleFooter
                }

                iconSection
                schedulingSection

                if let error = editor.saveError {
                    errorRow(error.leafMessage)
                }

                if let onDelete {
                    deleteSection(onDelete)
                }

                if let deleteError {
                    errorRow(deleteError)
                }
            }
            .formStyle(.grouped)
            .listSectionSpacing(16)
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: .systemBackground))
            .contentMargins(.top, 8, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
            .tint(.accentColor)
            .disabled(editor.isSaving || isDeleting)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetsToolbar(
                    onConfirm: saveTask,
                    onClose: { dismiss() },
                    title: isEditing ? "Editar Tarefa" : "Nova Tarefa",
                    isConfirmDisabled: !canConfirm,
                    isSaving: editor.isSaving
                )
            }
            .interactiveDismissDisabled(editor.isSaving)
        }
    }

    // MARK: - Task icons

    private var iconSection: some View {
        Section {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(minimum: 0), spacing: 8),
                    count: 4
                ),
                spacing: 12
            ) {
                ForEach(TaskIconChoice.allCases) { choice in
                    iconButton(choice)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(panel, in: RoundedRectangle(cornerRadius: 30))
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        } header: {
            sectionTitle("Ícone da Tarefa")
        }
    }

    private func iconButton(_ choice: TaskIconChoice) -> some View {
        let isSelected = TaskIconChoice.matching(editor.iconKey) == choice

        return Button {
            editor.iconKey = choice.rawValue
        } label: {
            VStack(spacing: 5) {
                Image(choice.assetName ?? "")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: 40)
                    .accessibilityHidden(true)

                Text(choice.title)
                    .font(.caption.weight(.bold))
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.primary)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 76)
            .background(tile, in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 22)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    
    // MARK: - Scheduling

    private var schedulingSection: some View {
        Section {
            Picker("Agendamento", selection: $scheduleMode.animation(expansion)) {
                Text("Sem agendamento").tag(ScheduleMode.unscheduled)
                Text("Uma vez").tag(ScheduleMode.once)
                Text("Toda semana").tag(ScheduleMode.weekly)
            }
            .pickerStyle(.menu)
            .listRowBackground(panel)

            switch scheduleMode {
            case .unscheduled:
                EmptyView()

            case .once:
                DatePicker(
                    "Data",
                    selection: $selectedDate,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .datePickerStyle(.compact)
                .environment(\.locale, Locale(identifier: "pt_BR"))
                .listRowBackground(panel)
                .transition(.opacity.combined(with: .move(edge: .top)))

            case .weekly:
                weekdaySelector
                    .listRowInsets(
                        EdgeInsets(top: 4, leading: 8, bottom: 6, trailing: 8)
                    )
                    .listRowBackground(panel)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        } footer: {
            if scheduleMode == .weekly && editor.repeatDays.isEmpty {
                Text("Escolha pelo menos um dia da semana.")
            }
        }
    }

    private var weekdaySelector: some View {
        HStack(spacing: 4) {
            ForEach(weekdayValues.indices, id: \.self) { index in
                let day = weekdayValues[index]
                let isSelected = editor.repeatDays.contains(day)

                Button {
                    if isSelected {
                        editor.repeatDays.remove(day)
                    } else {
                        editor.repeatDays.insert(day)
                    }
                } label: {
                    Text(weekdays[index])
                        .font(AppFont.subheadline.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.black : Color.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background {
                            Circle()
                                .fill(
                                    isSelected
                                        ? Color.accentColor
                                        : Color(uiColor: .systemGray3)
                                )
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(weekdayNames[index])
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    // MARK: - Form labels

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(AppFont.subheadline.weight(.semibold))
            .foregroundStyle(Color(uiColor: .secondaryLabel))
            .textCase(nil)
            .listRowInsets(
                EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
            )
    }

    /// The rule that the title breaks, or the character count while it's valid.
    private var titleFooter: some View {
        HStack(alignment: .firstTextBaseline) {
            if let titleMessage {
                Text(titleMessage)
                    .foregroundStyle(.red)
            }

            Spacer(minLength: 8)

            Text("\(editor.title.count)/\(TaskTitleValidator.maxLength)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    private func errorRow(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(.red)
            .listRowBackground(Color.clear)
    }

    // MARK: - Delete and save

    private func deleteSection(
        _ onDelete: @escaping () async throws -> Bool
    ) -> some View {
        Section {
            Button("Deletar Tarefa", role: .destructive) {
                confirmDelete = true
            }
            .frame(maxWidth: .infinity)
            .confirmationDialog(
                "Deletar esta tarefa?",
                isPresented: $confirmDelete,
                titleVisibility: .visible
            ) {
                Button("Deletar", role: .destructive) {
                    guard !isDeleting, !editor.isSaving else { return }

                    isDeleting = true
                    deleteError = nil

                    Task {
                        defer { isDeleting = false }

                        do {
                            let deleted = try await onDelete()

                            if !deleted {
                                deleteError = """
                                A exclusão está indisponível. Confira se você criou \
                                esta tarefa e se outra alteração está em andamento.
                                """
                            }
                        } catch is CancellationError {
                            return
                        } catch {
                            deleteError = error.leafMessage
                        }
                    }
                }

                Button("Cancelar", role: .cancel) {}
            }
        }
    }

    private func saveTask() {
        guard canConfirm else { return }

        switch scheduleMode {
        case .unscheduled:
            editor.scheduledDate = nil
            editor.repeatDays.removeAll()

        case .once:
            editor.scheduledDate = selectedDate
            editor.repeatDays.removeAll()

        case .weekly:
            editor.scheduledDate = nil
        }

        Task {
            guard await editor.save() else { return }

            if let createdTask = editor.createdTask {
                onCreated(createdTask)
            }

            onSaved()
            dismiss()
        }
    }
}

/// The toolbar used when creating or editing a task.
struct SheetsToolbar: ToolbarContent {
    /// Called when the user confirms.
    let onConfirm: () -> Void
    /// Called when the user closes the sheet.
    let onClose: () -> Void
    /// The title of the toolbar.
    let title: String
    /// Whether the confirm button is disabled.
    var isConfirmDisabled: Bool = false
    var isSaving = false

    /// The close and confirm buttons.
    var body: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(role: .close, action: onClose)
                .disabled(isSaving)
        }

        ToolbarItem(placement: .principal) {
            Text(title)
                .font(.headline)
        }

        ToolbarItem(placement: .confirmationAction) {
            if isSaving {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Salvando tarefa")
            } else {
                Button(role: .confirm) {
                    onConfirm()
                }
                .buttonStyle(.glassProminent)
                .tint(Color("AccentColor"))
                .disabled(isConfirmDisabled)
                .accessibilityLabel("Salvar tarefa")
            }
        }
    }
}

#Preview {
    SheetAddTask()
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Tasks/View/TaskView.swift\ ⁠
⁠ swift
import CloudKit
import Combine
import SwiftUI

/// The "Tarefas" tab, where the user lists, creates, edits and completes tasks.
///
/// The content is provided by ``HouseholdTasksScreen`` in the ``HouseholdTasksMode/tasks`` mode.
struct TaskView: View {
    /// The task list.
    var body: some View {
        HouseholdTasksScreen(mode: .tasks)
    }
}

/// How ``HouseholdTasksScreen`` presents the household tasks.
enum HouseholdTasksMode {
    /// Pending tasks of a day chosen in a week picker, shown as a list of cards.
    case home
    /// Pending or completed tasks of today, shown as a grid, with a filter by resident
    /// and a button to add tasks.
    case tasks
}

/// Loads the household and shows its tasks.
///
/// While the household is loading, the screen shows a progress indicator. If
/// the household cannot be loaded or is not set up yet, it shows the reason and
/// a button to try again. It also retries when
/// ``Foundation/Notification/Name/householdDatabaseDidChange`` is posted.
struct HouseholdTasksScreen: View {
    
    /// The household of the signed-in account, if setup is complete.
    @Environment(\.leafHousehold) private var leafHousehold
    
    /// How the tasks are presented.
    let mode: HouseholdTasksMode

    /// Creates the screen in the given mode.
    init(mode: HouseholdTasksMode) {
        self.mode = mode
    }

    private let repository = CloudKitTaskRepository()
    private let householdRepository = CloudKitHouseholdRepository()

    @State private var session: TaskListSession?
    @State private var setupError: String?
    @State private var setupID = UUID()

    /// The content that matches the household loading state.
    var body: some View {
        ZStack {
            Color.appBg
                .ignoresSafeArea()

            Group {
                if let session {
                    TaskListContent(session: session,repository: CloudKitTaskRepository(readContext: session.context),mode: mode)
                } else if let setupError {
                    ContentUnavailableView {
                        Label("Tarefas indisponíveis", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(setupError)
                    } actions: {
                        Button("Tentar novamente") {
                            setupID = UUID()
                        }
                    }
                } else {
                    ProgressView("Carregando residência…")
                }
            }
            .task(id: setupID) {
                await loadSession()
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .householdDatabaseDidChange)
            ) { _ in
                if session == nil {
                    setupID = UUID()
                }
            }
        }
    }

    /// Resolves the household context, the household time zone and the current account.
    @MainActor
    private func loadSession() async {
        setupError = nil

        do {
            if let result = leafHousehold {
                session = TaskListSession(
                    context: result.context,
                    householdID: result.household.id,
                    accountID: try await CKContainer.default().userRecordID(),
                    timeZone: try result.household.timeZone
                )
                return
            }
            
            let context = try await repository.householdContext()

            guard let household = try await householdRepository.fetchHousehold(
                in: context
            ) else {
                try Task.checkCancellation()
                setupError = "Conclua a configuração da residência para ver as tarefas."
                return
            }

            let accountID = try await CKContainer.default().userRecordID()
            let timeZone = try household.timeZone
            try Task.checkCancellation()

            session = TaskListSession(
                context: context,
                householdID: household.id,
                accountID: accountID,
                timeZone: timeZone
            )
        } catch {
            guard !Task.isCancelled else { return }
            setupError = error.leafMessage
        }
    }
}

/// What the task list needs once the household is known.
private struct TaskListSession {
    /// The database and zone of the household.
    let context: HouseholdContext
    /// The record ID of the household.
    let householdID: CKRecord.ID
    /// The signed-in account.
    let accountID: CKRecord.ID
    /// The household time zone.
    let timeZone: TimeZone
}

/// The task list of a loaded household.
private struct TaskListContent: View {
    /// The loaded household session.
    let session: TaskListSession
    /// The repository that reads and changes tasks.
    let repository: any TaskRepositoryProtocol
    /// Whether the list is the Home or the Tasks tab.
    let mode: HouseholdTasksMode

    @State private var model: TaskViewModel
    @State private var residents: [ResidentProfile] = []
    @State private var residentsError: String?
    @State private var selectedSection: SegmentedControl.TaskSection = .toDo
    @State private var selectedCard: TaskCardData?
    @State private var showAddTask = false
    @State private var showEditTask = false
    @State private var refreshID = UUID()
    @State private var homeDay = Date.now

    private let residentRepository = CloudKitResidentRepository()

    /// Creates the list for a session.
    init(session: TaskListSession, repository: any TaskRepositoryProtocol, mode: HouseholdTasksMode) {
        self.session = session
        self.repository = repository
        self.mode = mode

        _model = State(initialValue: TaskViewModel(
            repository: repository,
            currentAccountID: session.accountID,
            timeZone: session.timeZone,
            showsAllTasks: mode == .tasks,
            pendingOnly: mode == .home
        ))
    }

    /// The task records to show for the current mode and section.
    private var records: [CKRecord] {
        if mode == .home {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = session.timeZone

            guard calendar.isDate(homeDay, inSameDayAs: model.selectedDay) else {
                return []
            }

            return model.pendingTasks
        }

        switch selectedSection {
        case .toDo:
            return model.visiblePendingTasks
        case .completed:
            return model.visibleCompletedTasks
        }
    }

    /// "Tarefas de hoje" for today, and "Tarefas do dia" for any other day.
    private var homeSectionTitle: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = session.timeZone

        return calendar.isDateInToday(homeDay)
            ? "Tarefas de hoje"
            : "Tarefas do dia"
    }

    private var emptyTitle: String {
        if mode == .home {
            return "Nenhuma tarefa prevista"
        }

        if let selectedResident = model.selectedResident {
            let isCurrentResident = selectedResident.accountRecordName == session.accountID.recordName
            let targetName = isCurrentResident ? "você" : selectedResident.name
            return selectedSection == .toDo
                ? "Nenhuma tarefa a fazer para \(targetName)"
                : "Nenhuma tarefa concluída por \(targetName)"
        }

        return selectedSection == .toDo
            ? "Nenhuma tarefa a fazer"
            : "Nenhuma tarefa concluída"
    }

    private var emptyMessage: String {
        if mode == .home {
            return "Não há tarefas pendentes neste dia para ver por aqui."
        }

        if model.selectedResident != nil {
            return "Toque novamente no avatar para limpar o filtro ou mude de aba."
        }

        return selectedSection == .toDo
            ? "Adicione uma nova tarefa primeiro para organizar a casa."
            : "As tarefas concluídas aparecerão aqui assim que forem finalizadas."
    }

    /// Restarts the task load when the selected day or the refresh revision changes.
    private struct TaskLoadID: Hashable {
        /// The day being shown, or `nil` outside the Home tab.
        let day: Date?
        /// Changes to force a reload.
        let revision: UUID
    }

    private var taskLoadID: TaskLoadID {
        TaskLoadID(
            day: mode == .home ? homeDay : nil,
            revision: refreshID
        )
    }

    /// The task list, the filters and the sheets.
    var body: some View {
        NavigationStack {
            ZStack {
                Color.appBg
                    .ignoresSafeArea()

                VStack(spacing: 16) {
                    if mode == .home {
                        VStack(alignment: .leading, spacing: 16) {
                            HomeWeekPicker(
                                selectedDay: homeDay,
                                timeZone: session.timeZone,
                                onSelect: { homeDay = $0 }
                            )

                            Text(homeSectionTitle)
                                .font(.title2.bold())
                        }
                        .padding(.horizontal)
                    } else {
                        if !residents.isEmpty {
                            residentFilter
                                .padding(.top)
                        }

                        SegmentedControl(selection: $selectedSection)
                            .padding(.horizontal)
                    }

                    if let error = model.loadError {
                        Text("Falha ao atualizar as tarefas: \(error.leafMessage)")
                            .foregroundStyle(.secondary)

                        Button("Tentar novamente") {
                            model.invalidateDayCache()
                            refreshID = UUID()
                        }
                    }

                    if model.failureCount > 0 {
                        Text("Alguns registros não foram carregados.")
                            .foregroundStyle(.secondary)
                    }

                    if let residentsError {
                        Text("Falha ao carregar os moradores: \(residentsError)")
                            .foregroundStyle(.secondary)
                    }

                    if model.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                            .accessibilityLabel("Atualizando tarefas")
                    } else if records.isEmpty && model.loadError == nil
                                && model.failureCount == 0 {
                        VStack(spacing: 10) {
                            Image(systemName: "app.slash")
                                .font(.system(size: 48, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)

                            Text(emptyTitle)
                                .font(.custom("Grandstander-Bold", size: 20))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)

                            Text(emptyMessage)
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 270)

                            if mode == .tasks && selectedSection == .toDo {
                                Button("Adicionar tarefa") {
                                    showAddTask = true
                                }
                                .buttonStyle(.borderedProminent)
                                .padding(.top, 6)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .padding(.horizontal, 24)
                    }

                    ScrollView(showsIndicators: false) {
                        if mode == .home {
                            LazyVStack(spacing: 12) {
                                ForEach(records.map(makeCard)) { card in
                                    Button {
                                        selectedCard = card
                                    } label: {
                                        HomeTaskCard(task: card)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                            .padding(.vertical, 8)
                        } else {
                            TaskGrid(
                                tasks: records.map(makeCard),
                                onTaskTap: { selectedCard = $0 }
                            )
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                        }
                    }
                }
                .navigationTitle(mode == .home ? "Leaf" : "Tarefas")
                .toolbarTitleDisplayMode(.inlineLarge)
                .toolbar {
                    if mode == .tasks {
                        AppToolbar(
                            onNotificacoes: {},
                            onAdicionar: { showAddTask = true }
                        )
                    }
                }
                .sheet(isPresented: $showAddTask) {
                    SheetAddTask(
                        repository: repository,
                        onCreated: { record in
                            selectedSection = .toDo

                            if let selected = model.selectedResident,
                               selected.accountRecordName != session.accountID.recordName {
                                model.selectedResident = nil
                            }

                            model.didCreateTask(record)
                            refreshID = UUID()
                        }
                    )
                    .environment(\.timeZone, session.timeZone)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                }
                .sheet(item: $selectedCard, onDismiss: { showEditTask = false }) { card in
                    if let task = (model.pendingTasks + model.completedTasks)
                        .first(where: { $0.recordID == card.id }) {
                        detail(for: task)
                    } else {
                        ContentUnavailableView(
                            "Tarefa indisponível",
                            systemImage: "checklist",
                            description: Text("A lista da residência foi atualizada.")
                        )
                    }
                }
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .householdDatabaseDidChange)
        ) { _ in
            model.invalidateDayCache()
            refreshID = UUID()
        }
        .task(id: taskLoadID) {
            let day = mode == .home ? homeDay : Date.now
            await model.selectDay(day)
        }
        .task(id: refreshID) {
            await loadResidents()
        }
    }

    /// Filters tasks by resident. Tapping the selected resident clears the filter.
    private var residentFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(residents) { resident in
                    let isSelected = model.selectedResident?.id == resident.id
                    let isCurrentResident = resident.accountRecordName == session.accountID.recordName
                    let displayName = isCurrentResident ? "Você" : resident.name

                    Button {
                        model.selectedResident = isSelected ? nil : resident
                    } label: {
                        VStack(spacing: 6) {
                            Image(resident.face.assetName)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 52, height: 52)
                                .padding(4)
                                .overlay {
                                    if isSelected {
                                        Circle()
                                            .strokeBorder(Color.accentColor, lineWidth: 2)
                                    }
                                }
                                .accessibilityHidden(true)

                            Text(displayName)
                                .font(.caption.weight(isSelected ? .bold : .medium))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(width: 64)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    /// The detail sheet of a task, which can open the edit sheet.
    private func detail(for task: CKRecord) -> some View {
        let card = makeCard(task)
        let canManage = model.canManage(task)

        return SheetTaskDetail(
            task: card,
            canManage: canManage,
            isBusy: model.busyTaskIDs.contains(task.recordID),
            errorMessage: model.mutationError?.leafMessage,
            onEdit: { showEditTask = true },
            onComplete: {
                Task {
                    _ = await model.complete(task) {
                        selectedCard = nil

                        if mode == .tasks {
                            selectedSection = .completed
                        }
                    }
                }
            }
        )
        .sheet(isPresented: $showEditTask) {
            SheetEditTask(
                repository: repository,
                task: task,
                onSaved: {
                    showEditTask = false
                    selectedCard = nil
                    model.invalidateDayCache()
                    refreshID = UUID()
                },
                onDelete: {
                    let deleted = try await model.deleteIfAllowed(task)

                    if deleted {
                        showEditTask = false
                        selectedCard = nil
                    }

                    return deleted
                }
            )
            .environment(\.timeZone, session.timeZone)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    /// Converts a task record into the values shown on a card.
    ///
    /// The card uses the name, avatar and color of the resident who created the task.
    private func makeCard(_ record: CKRecord) -> TaskCardData {
        let author = HouseholdTaskIdentity.authorAccountName(
            of: record,
            currentAccountID: session.accountID
        )
        let resident = residents.first { $0.accountRecordName == author }

        let dateStyle = Date.FormatStyle()
            .day()
            .month(.abbreviated)
            .year()
            .locale(Locale(identifier: "pt_BR"))

        var householdDateStyle = dateStyle
        householdDateStyle.timeZone = session.timeZone
        
        let dateLabel: String

        if mode == .home {
            dateLabel = model.selectedDay.formatted(householdDateStyle)
        } else if let scheduledDate = record["scheduledDate"] as? Date {
            dateLabel = scheduledDate.formatted(householdDateStyle)
        } else {
            let repeatDays = record["repeatDays"] as? [String] ?? []
            dateLabel = repeatDays.isEmpty ? "Sem agendamento" : "Semanal"
        }

        return TaskCardData(
                    id: record.recordID,
                    title: record["title"] as? String ?? "Tarefa",
                    date: dateLabel,
                    icon: record["iconKey"] as? String ?? TaskIconChoice.general.rawValue,
                    memberName: resident?.name ?? "Morador",
                    memberAvatar: resident?.avatar ?? "Avatar1",
                    memberColor: resident?.color ?? "postItBlue",
                    isCompleted: model.completedTasks.contains {
                        $0.recordID == record.recordID
                    }
        )
    }

    /// Loads the residents of the household, sorted by name.
    @MainActor
    private func loadResidents() async {
        do {
            let result = try await residentRepository.fetchAllResidents(
                householdID: session.householdID,
                in: session.context
            )
            try Task.checkCancellation()

            residents = result.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }

            if let selected = model.selectedResident {
                model.selectedResident = residents.first { $0.id == selected.id }
            }

            residentsError = nil
        } catch {
            guard !Task.isCancelled else { return }
            residentsError = error.leafMessage
        }
    }
}

#Preview {
    TaskView()
}

#Preview("Empty State - Tasks") {
    ZStack {
        Color.appBg
            .ignoresSafeArea()

        VStack(spacing: 10) {
            Image(systemName: "app.slash")
                .font(.system(size: 48, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text("Nenhuma tarefa a fazer")
                .font(.custom("Grandstander-Bold", size: 20))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)

            Text("Adicione uma nova tarefa primeiro para organizar a casa.")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 270)

            Button("Adicionar tarefa") {}
                .buttonStyle(.borderedProminent)
                .padding(.top, 6)
        }
        .padding(.vertical, 24)
        .padding(.horizontal, 24)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/ViewModel/MembersViewModel.swift\ ⁠
⁠ swift
//
//  MembersViewModel.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import CloudKit
import Foundation
import Observation

/// The household members shown on the management screen, and the admin-only
/// "remove members" mode.
///
/// Only the administrator can enter the removal mode. The administrator can
/// never be removed, so the removal marker is not offered for them.
@MainActor
@Observable
final class MembersViewModel {

    /// The household members: the current user first, then the others by name.
    private(set) var members: [ResidentProfile] = []
    /// Whether the members are loading.
    private(set) var isLoading = false
    /// The error of the last load, if it failed.
    private(set) var loadError: (any Error)?
    /// The error of the last removal, if it failed.
    private(set) var removalError: (any Error)?

    /// Whether the removal mode is on (the red markers are visible).
    private(set) var isRemovalModeActive = false

    /// The member currently being removed, while the request is running.
    private(set) var removingMemberID: CKRecord.ID?

    /// The member the confirmation alert is asking about.
    private(set) var memberPendingRemoval: ResidentProfile?
    
    private(set) var isDeletingHousehold = false

    /// The current user's resident profile. Updated after the profile is edited.
    private(set) var currentResident: ResidentProfile

    /// Whether a profile change is being saved.
    private(set) var isSavingProfile = false

    /// Whether the current user is the administrator of a household they own.
    /// Same rule as `AddMembersViewModel.canInvite`.
    let canManageMembers: Bool

    private let household: HouseholdInfo
    private let context: HouseholdContext
    private let residents: any ResidentRepositoryProtocol
    private let households: any HouseholdRepositoryProtocol
    private var latestLoadID: UUID?

    @MainActor
    /// Creates the view model for a management session.
    ///
    /// - Parameters:
    ///   - session: The loaded household session.
    ///   - residents: The resident repository. Defaults to ``CloudKitResidentRepository``.
    ///   - households: The household repository. Defaults to ``CloudKitHouseholdRepository``.
    init(
        session: ManagementSession,
        residents: (any ResidentRepositoryProtocol)? = nil,
        households: (any HouseholdRepositoryProtocol)? = nil
    ) {
        self.household = session.household
        self.context = session.context
        self.currentResident = session.currentResident
        self.residents = residents ?? CloudKitResidentRepository()
        self.households = households ?? CloudKitHouseholdRepository()
        self.canManageMembers = session.context.database.databaseScope == .private
            && session.context.zoneID == session.household.id.zoneID
            && session.currentResident.householdID == session.household.id
            && session.currentResident.id == session.household.adminResidentID
    }

    // MARK: - Reading

    /// The name to display: "Você" for the current user.
    func displayName(for member: ResidentProfile) -> String {
        isCurrent(member) ? "Você" : member.name
    }

    /// Whether `member` is the current user.
    func isCurrent(_ member: ResidentProfile) -> Bool {
        member.id == currentResident.id
    }

    /// Whether the removal marker is offered for `member`.
    func canRemove(_ member: ResidentProfile) -> Bool {
        canManageMembers && member.id != household.adminResidentID
    }

    /// Loads every member of the household.
    ///
    /// The current user is always in the list, even when the query has not caught
    /// up with a recent save yet.
    func load() async {
        let loadID = UUID()
        latestLoadID = loadID
        isLoading = true
        loadError = nil

        do {
            var loaded = try await residents.fetchAllResidents(
                householdID: household.id,
                in: context
            )

            guard latestLoadID == loadID else { return }

            // A query can lag behind a write. The current user always exists.
            if !loaded.contains(where: { $0.id == currentResident.id }) {
                loaded.append(currentResident)
            }

            members = sorted(loaded)
        } catch {
            if latestLoadID == loadID && !Task.isCancelled {
                loadError = error
            }
        }

        if latestLoadID == loadID {
            isLoading = false
        }
    }

    // MARK: - Removal

    /// Turns the removal markers on. Does nothing for non-administrators.
    func startRemovalMode() {
        guard canManageMembers, members.contains(where: canRemove) else { return }

        removalError = nil
        isRemovalModeActive = true
    }

    /// Turns the removal markers off.
    func finishRemovalMode() {
        isRemovalModeActive = false
        memberPendingRemoval = nil
    }

    /// Opens the confirmation for `member`. Only works in the removal mode.
    func requestRemoval(of member: ResidentProfile) {
        guard isRemovalModeActive, canRemove(member), removingMemberID == nil else { return }

        memberPendingRemoval = member
    }

    /// Closes the removal confirmation without removing anyone.
    func cancelRemoval() {
        memberPendingRemoval = nil
    }

    /// Removes `member` from the household after the user confirmed.
    ///
    /// The member is passed in, instead of read from `memberPendingRemoval`,
    /// because the alert clears the pending member as it closes.
    func confirmRemoval(_ member: ResidentProfile) async {
        guard canRemove(member), removingMemberID == nil else { return }

        memberPendingRemoval = nil
        removingMemberID = member.id
        removalError = nil

        do {
            try await households.removeResident(member, from: household, in: context)
            members.removeAll { $0.id == member.id }

            if !members.contains(where: canRemove) {
                isRemovalModeActive = false
            }
        } catch {
            removalError = error
        }

        removingMemberID = nil
    }

    /// Clears ``removalError`` after it was shown.
    func clearRemovalError() {
        removalError = nil
    }

    // MARK: - Helpers

    /// The current user first, then the others by name.
    private func sorted(_ residents: [ResidentProfile]) -> [ResidentProfile] {
        residents.sorted { lhs, rhs in
            if isCurrent(lhs) != isCurrent(rhs) {
                return isCurrent(lhs)
            }

            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }

            return lhs.id.recordName < rhs.id.recordName
        }
    }
    
    // MARK: - Profile

    /// Saves a new name and avatar for the current user.
    ///
    /// The post-it color follows the avatar (see ``Face/postItColor``). The
    /// profile is stored in the household zone, so every member sees the change
    /// the next time they load the residents.
    ///
    /// - Parameters:
    ///   - name: The new name. Surrounding whitespace is removed.
    ///   - face: The chosen avatar.
    /// - Throws: `.missingRequiredName` for a blank name, or the repository error.
    func updateProfile(name: String, face: Face) async throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw HouseholdRepositoryError.missingRequiredName
        }

        guard !isSavingProfile else { throw CancellationError() }

        isSavingProfile = true
        defer { isSavingProfile = false }

        let draft = ResidentDraft(
            name: trimmedName,
            color: face.postItColor,
            avatar: face.assetName
        )
        let updated = try await residents.updateCurrentResident(draft: draft, in: context)

        currentResident = updated

        var updatedMembers = members.filter { $0.id != updated.id }
        updatedMembers.append(updated)
        members = sorted(updatedMembers)
    }

    // MARK: - Household

    /// Deletes the household for everyone. Only the administrator can do it.
    ///
    /// - Throws: ``HouseholdRepositoryError/notHouseholdAdmin`` for anyone else, or the repository error.
    func deleteHousehold() async throws {
        guard canManageMembers else {
            throw HouseholdRepositoryError.notHouseholdAdmin
        }

        guard !isDeletingHousehold else { throw CancellationError() }

        isDeletingHousehold = true
        defer { isDeletingHousehold = false }

        try await households.deleteHousehold(household, in: context)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/ViewModel/ManagementReportViewModel.swift\ ⁠
⁠ swift
//
//  ManagementReportViewModel.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import CloudKit
import Foundation
import Observation

/// The task progress of one resident during the week.
struct ResidentWeeklyProgress: Identifiable {
    /// The resident.
    let resident: ResidentProfile
    /// The tasks the resident created that week, and how many were completed.
    let progress: TaskProgress

    /// The record ID of the resident.
    var id: CKRecord.ID {
        resident.id
    }
}

/// Loads the weekly report of the household for the management screen.
@MainActor
@Observable
final class ManagementReportViewModel {
    /// A day within the week being reported.
    private(set) var selectedDay: Date
    /// The report of the selected week, or `nil` before it loads.
    private(set) var report: HouseholdWeeklyReport?
    /// The residents to include in ``residentProgress``.
    private(set) var residents: [ResidentProfile] = []
    /// Whether the report is loading.
    private(set) var isLoading = false
    /// The error of the last load, if it failed.
    private(set) var loadError: (any Error)?

    private let repository: any TaskRepositoryProtocol
    private let currentAccountID: CKRecord.ID
    private let timeZone: TimeZone
    private var latestLoadID: UUID?
    private var completionCounts: [CKRecord.ID: Int]?

    /// Creates a view model for a household.
    ///
    /// - Parameters:
    ///   - repository: The repository that reads tasks.
    ///   - currentAccountID: The current iCloud account.
    ///   - timeZone: The household time zone.
    ///   - selectedDay: A day within the week to report first.
    init(
        repository: any TaskRepositoryProtocol,
        currentAccountID: CKRecord.ID,
        timeZone: TimeZone,
        selectedDay: Date = .now
    ) {
        self.repository = repository
        self.currentAccountID = currentAccountID
        self.timeZone = timeZone
        self.selectedDay = selectedDay
    }

    /// The progress of each day of the week.
    var dailyProgress: [DailyTaskProgress] {
        report?.days ?? []
    }
    
    /// Who completed the tasks of the week, or `nil` if it could not be loaded.
    var collaboration: CollaborationSummary? {
        completionCounts.map { CollaborationLinker.link(residents: residents, counts: $0) }
    }


    /// The progress of each resident. A resident without tasks has zero progress.
    var residentProgress: [ResidentWeeklyProgress] {
        guard let report else { return [] }

        return residents.map { resident in
            ResidentWeeklyProgress(
                resident: resident,
                progress: report.byAccountName[resident.accountRecordName]
                    ?? TaskProgress()
            )
        }
    }

    /// The number of records that failed to load in the report.
    var failureCount: Int {
        report?.failureCount ?? 0
    }

    /// Replaces the residents listed in ``residentProgress``.
    func updateResidents(_ residents: [ResidentProfile]) {
        self.residents = residents
    }

    /// Loads the report of the week that contains a day.
    ///
    /// The current report is cleared first when the week changes. When loads
    /// overlap, only the latest one updates the state.
    func loadWeek(containing day: Date) async {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone

        if !calendar.isDate(day, equalTo: selectedDay, toGranularity: .weekOfYear) {
            report = nil
            completionCounts = nil
        }

        selectedDay = day
        let loadID = UUID()
        latestLoadID = loadID
        isLoading = true
        loadError = nil

        do {
            let result = try await repository.weeklyReport(
                containing: day,
                timeZone: timeZone,
                currentAccountID: currentAccountID
            )

            guard latestLoadID == loadID else { return }
            var counts: [CKRecord.ID: Int]?
            if let week = calendar.dateInterval(of: .weekOfYear, for: day) {
                // Se falhar, só a rosca some; o resto do relatório continua.
                let raw = try? await repository.completionCounts(during: week)
                // O CloudKit identifica o usuário atual por um nome padrão.
                counts = raw.map { raw in
                    raw.reduce(into: [:]) { merged, entry in
                        let id = entry.key.recordName == CKCurrentUserDefaultName ? currentAccountID : entry.key
                        merged[id, default: 0] += entry.value
                    }
                }
            }

            guard latestLoadID == loadID else { return }
            try Task.checkCancellation()
            report = result
            completionCounts = counts        } catch {
            if latestLoadID == loadID && !Task.isCancelled {
                loadError = error
            }
        }
        
        if latestLoadID == loadID {
            isLoading = false
        }
    }

    /// Loads the report of the selected week again.
    func reload() async {
        await loadWeek(containing: selectedDay)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/ViewModel/ManagementSession.swift\ ⁠
⁠ swift
//
//  ManagementSession.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import CloudKit
import Foundation

/// What the management screen needs once the household is fully set up.
struct ManagementSession {
    /// The database and zone of the household.
    let context: HouseholdContext
    /// The household record.
    let household: HouseholdInfo
    /// The current user's resident profile.
    let currentResident: ResidentProfile
    /// The iCloud account of the current user, in the form the task view models expect.
    let currentAccountID: CKRecord.ID
    /// The household time zone, shared by every resident.
    let timeZone: TimeZone
}

/// Where loading the management session stands.
enum ManagementSessionState {
    /// The session is loading.
    case loading
    /// The session is ready to be shown.
    case ready(ManagementSession)
    /// The household or the profile is not finished. Nothing is lost; setup
    /// can be resumed once the missing data exists.
    case incomplete(HouseholdSetupStatus)
    /// Loading failed. The screen can retry.
    case failed(any Error)
}

extension ManagementSession {

    /// Resumes household setup and, when it is complete, builds the session.
    ///
    /// Safe to call every time the screen appears: setup only creates what is
    /// missing.
    ///
    /// - Returns: `.ready` or `.incomplete`.
    /// - Throws: A repository or CloudKit error. The caller shows it and can retry.
    static func load(
        coordinator: HouseholdSetupCoordinator = .shared,
        container: CKContainer = .default()
    ) async throws -> ManagementSessionState {
        let status = try await coordinator.resume()

        guard case .completed(let result) = status else {
            return .incomplete(status)
        }

        let accountID = try await container.userRecordID()
        let timeZone = try result.household.timeZone

        return .ready(
            ManagementSession(
                context: result.context,
                household: result.household,
                currentResident: result.resident,
                currentAccountID: accountID,
                timeZone: timeZone
            )
        )
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/ViewModel/WeeklyChartViewModel.swift\ ⁠
⁠ swift
//
//  WeeklyChartViewModel.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI
import Observation

/// Prepares the daily progress of the week for the bar chart: selection,
/// axis limit and the bars' entrance animation.
///
/// It receives real data from `ManagementReportViewModel.dailyProgress`.
@MainActor
@Observable
final class WeeklyChartViewModel {

    /// The bars of the week, one per day.
    private(set) var bars: [WeeklyTaskBar] = []
    /// The date under the user's finger on the chart, or `nil` when nothing is selected.
    var rawSelectedDate: Date?

    /// The household time zone.
    let timeZone: TimeZone
    /// ISO 8601 calendar in the household time zone. The chart uses it too.
    let calendar: Calendar
    private var animationTask: Task<Void, Never>?

    /// Creates a view model for the given household time zone.
    init(timeZone: TimeZone) {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone

        self.timeZone = timeZone
        self.calendar = calendar
    }

    // MARK: - Derived values

    /// The bar of the selected day, if any.
    var selectedBar: WeeklyTaskBar? {
        guard let rawSelectedDate else { return nil }

        return bars.first { calendar.isDate(rawSelectedDate, inSameDayAs: $0.day) }
    }

    /// Top of the Y axis: the highest daily total rounded up to a multiple of 3 (at least 3).
    var yMax: Int {
        let highest = bars.map(\.total).max() ?? 0
        return max(3, Int((Double(highest) / 3).rounded(.up)) * 3)
    }

    /// The values marked on the Y axis, in steps of 3.
    var yAxisValues: [Int] {
        Array(stride(from: 0, through: yMax, by: 3))
    }

    /// Whether any day of the week has tasks.
    var hasTasks: Bool {
        bars.contains { $0.total > 0 }
    }

    /// Whether the week is loaded and has no tasks on any day.
    ///
    /// It is `false` before the first load (no bars yet), so the screen does not flash
    /// the empty message while the report is still loading.
    var isEmptyWeek: Bool {
        !bars.isEmpty && !hasTasks
    }

    // MARK: - Updating

    /// Replaces the bars with a new week.
    ///
    /// Days that were already on screen keep their animated state, so a reload
    /// with the same days does not make every bar fall to zero and rise again.
    func update(with days: [DailyTaskProgress]) {
        let alreadyAnimated = Set(bars.filter(\.isAnimated).map(\.day))

        bars = days.map { day in
            WeeklyTaskBar(
                day: day.day,
                total: day.progress.total,
                completed: day.progress.completed,
                isAnimated: alreadyAnimated.contains(day.day)
            )
        }

        rawSelectedDate = nil
        animateBars()
    }

    // MARK: - Animation

    /// Raises the bars that are not animated yet, one after another, 50 milliseconds apart.
    private func animateBars() {
        animationTask?.cancel()

        animationTask = Task { [weak self] in
            guard let self else { return }

            for index in bars.indices where !bars[index].isAnimated {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, index < bars.count else { return }

                withAnimation(.smooth) {
                    bars[index].isAnimated = true
                }
            }
        }
    }
}
//
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/ViewModel/WeeklyTaskBar.swift\ ⁠
⁠ swift
//
//  WeeklyTaskBar.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation

/// One day of the weekly chart: how many tasks the household had and how many were completed.
struct WeeklyTaskBar: Identifiable, Equatable {
    /// The start of the day in the household time zone.
    let day: Date
    /// The number of tasks of the day.
    let total: Int
    /// The number of tasks completed that day.
    let completed: Int
    /// Drives the entrance animation. The bar is drawn at zero until it is true.
    var isAnimated = false

    /// The day, which identifies the bar.
    var id: Date { day }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/WeeklySelectionTooltip.swift\ ⁠
⁠ swift
//
//  WeeklySelectionTooltip.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI

/// The bubble shown above the selected day of the weekly chart.
struct WeeklySelectionTooltip: View {
    /// The number of completed tasks of the selected day.
    let completed: Int
    /// The number of tasks of the selected day.
    let total: Int
    /// The background color of the bubble.
    let color: Color

    /// The completed count and the total.
    var body: some View {
        VStack(spacing: 2) {
            Text("\(completed)/\(total)")
                .font(AppFont.title3.bold())
            Text("concluídas")
                .font(AppFont.caption1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.gradient))
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/InviteMembersButton.swift\ ⁠
⁠ swift
//
//  InviteMembersButton.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import SwiftUI
import CloudKit

/// A "Convidar" button that prepares the household share and presents the sharing sheet.
struct InviteMembersButton: View {
    
    /// The repository that prepares the household share.
    let repository: any TaskRepositoryProtocol
    
    @State private var shareToPresent: CKShare? = nil
    @State private var invitationError: String?
    
    /// The "Convidar" button and the sharing sheet.
    var body: some View {
        Button("Convidar") {
            Task {
                do {
                    shareToPresent = try await repository.prepareHouseholdShare()
                } catch {
                    invitationError = error.leafMessage
                }
            }
        }
        .sheet(isPresented: Binding(get: { shareToPresent != nil },
            set: { isPresented in
                if !isPresented {
                    shareToPresent = nil
                }
        })) {
            if let share = shareToPresent {
                HouseholdSharingView(share: share)
            }
        }
        .alert(
            "Não foi possível abrir o convite.",
            isPresented: Binding(
                get: { invitationError != nil },
                set: { if !$0 { invitationError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(invitationError ?? "")
        }
    }
}

#Preview {
    InviteMembersButton(repository: CloudKitTaskRepository())
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/CollaborationDonutChart.swift\ ⁠
⁠ swift
//
//  CollaborationDonutChart.swift
//  Leaf
//
//  Created by Lucas on 21/12/26.
//

import SwiftUI
import Charts
import CloudKit

/// Card "Quem concluiu": how the week's completions are split between residents.
struct CollaborationDonutChart: View {
    let summary: CollaborationSummary
    let currentResidentID: ResidentProfile.ID

    @State private var selectedValue: Int?

    private struct Slice: Identifiable {
        let id: String
        let name: String
        let color: Color
        let count: Int
    }

    private var slices: [Slice] {
        var result = summary.contributions.map { item in
            Slice(
                id: item.id.recordName,
                name: item.id == currentResidentID ? "Você" : item.resident.name,
                color: Color(item.resident.color),
                count: item.completionCount
            )
        }
        if summary.unmatchedTotal > 0 {
            result.append(Slice(id: "unmatched", name: "Sem perfil", color: .gray, count: summary.unmatchedTotal))
        }
        return result
    }

    private var total: Int {
        slices.reduce(0) { $0 + $1.count }
    }

    /// The slice under the finger. The chart reports a position in the running sum.
    private var selected: Slice? {
        guard let selectedValue else { return nil }
        var sum = 0
        return slices.first { slice in
            sum += slice.count
            return slice.count > 0 && selectedValue <= sum
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Quem concluiu essa semana")
                .font(AppFont.bodyEmphasized)

            if total == 0 {
                Text("Nenhuma tarefa concluída nesta semana.")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                chart
                ForEach(slices) { slice in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(slice.color)
                            .frame(width: 10, height: 10)
                        Text(slice.name)
                        Spacer()
                        Text("\(slice.count)")
                            .foregroundStyle(.secondary)
                    }
                    .font(AppFont.subheadline)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    private var chart: some View {
        Chart(slices) { slice in
            SectorMark(
                angle: .value("Concluídas", slice.count),
                innerRadius: .ratio(0.65),
                angularInset: 1.5
            )
            .cornerRadius(4)
            .foregroundStyle(slice.color)
            .opacity(selected == nil || selected?.id == slice.id ? 1 : 0.4)
            .accessibilityLabel(slice.name)
            .accessibilityValue("\(slice.count) concluídas")
        }
        .chartAngleSelection(value: $selectedValue)
        .chartBackground { _ in
            VStack(spacing: 2) {
                Text("\(selected?.count ?? total)")
                    .font(AppFont.title2Emphasized)
                Text(selected?.name ?? "concluídas")
                    .font(AppFont.caption1)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(height: 220)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/MemberAvatarView.swift\ ⁠
⁠ swift
//
//  MemberAvatarView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI

/// A member's avatar with the name below it.
///
/// In the removal mode a red minus marker appears on the avatar; tapping the
/// avatar asks to remove that member. Outside the removal mode the avatar is
/// plain content, not a button, so it keeps its full color instead of looking disabled.
/// The current user's avatar is the exception: it is a button that edits the profile.
struct MemberAvatarView: View {
    /// The name shown below the avatar.
    let name: String
    /// The avatar asset name.
    let avatar: String
    /// Whether the red removal marker is shown. The avatar can be tapped only when it is.
    let showsRemovalMarker: Bool
    /// Whether the member is being removed. Dims the avatar and shows a progress indicator.
    let isRemoving: Bool
    /// Called when the user taps the avatar to remove the member.
    let onRemove: () -> Void
    /// Called when the user taps the avatar outside the removal mode.
    /// Pass `nil` for an avatar that is only content. Used to edit "Você".
    var onSelect: (() -> Void)? = nil

    /// The avatar and the name, as a button when it can be tapped.
    var body: some View {
        if showsRemovalMarker {
            // A disabled Button is dimmed by the system, so the avatar is a Button
            // only when it can actually be tapped. While removing, taps are ignored.
            Button(action: onRemove) {
                content
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!isRemoving)
            .accessibilityLabel(name)
            .accessibilityHint("Remover membro")
        } else if let onSelect {
            Button(action: onSelect) {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            .accessibilityHint("Editar perfil")
        } else {
            content
                .accessibilityElement(children: .combine)
        }
    }

    private var content: some View {
        VStack(spacing: 6) {
            avatarImage
                .overlay(alignment: .topTrailing) {
                    if showsRemovalMarker {
                        removalMarker
                    }
                }

            Text(name)
                .font(AppFont.footnote)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(width: 64)
        }
    }

    private var avatarImage: some View {
        Image(avatar)
            .resizable()
            .scaledToFit()
            .frame(width: 64, height: 64)
            .clipShape(.circle)
            .opacity(isRemoving ? 0.4 : 1)
            .overlay {
                if isRemoving {
                    ProgressView()
                }
            }
    }

    private var removalMarker: some View {
        Image(systemName: "minus.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, .red)
            .font(.system(size: 22))
            .offset(x: 4, y: -4)
    }
}

// MARK: - Previews

#Preview("Estados do avatar") {
    VStack(alignment: .leading, spacing: 24) {
        previewRow(
            title: "Normal (deve ter a cor cheia)",
            showsRemovalMarker: false,
            isRemoving: false
        )
        previewRow(
            title: "Modo de remoção",
            showsRemovalMarker: true,
            isRemoving: false
        )
        previewRow(
            title: "Removendo",
            showsRemovalMarker: true,
            isRemoving: true
        )
    }
    .padding()
}

#Preview("Estados do avatar (escuro)") {
    VStack(alignment: .leading, spacing: 24) {
        previewRow(
            title: "Normal",
            showsRemovalMarker: false,
            isRemoving: false
        )
        previewRow(
            title: "Modo de remoção",
            showsRemovalMarker: true,
            isRemoving: false
        )
    }
    .padding()
    .preferredColorScheme(.dark)
}

private func previewRow(
    title: String,
    showsRemovalMarker: Bool,
    isRemoving: Bool
) -> some View {
    VStack(alignment: .leading, spacing: 8) {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)

        HStack(spacing: 16) {
            MemberAvatarView(
                name: "Ana",
                avatar: "Avatar1",
                showsRemovalMarker: showsRemovalMarker,
                isRemoving: isRemoving,
                onRemove: {}
            )
            MemberAvatarView(
                name: "Bruno",
                avatar: "Avatar2",
                showsRemovalMarker: showsRemovalMarker,
                isRemoving: false,
                onRemove: {}
            )
            MemberAvatarView(
                name: "Carla",
                avatar: "Avatar3",
                showsRemovalMarker: showsRemovalMarker,
                isRemoving: false,
                onRemove: {}
            )
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/WeeklyTasksBarChart.swift\ ⁠
⁠ swift
//
//  WeeklyTasksBarChart.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI
import Charts

/// Total tasks (light bar) and completed tasks (solid bar) for each day of the week.
struct WeeklyTasksBarChart: View {
    /// The bars, the selection and the axes of the chart.
    let viewModel: WeeklyChartViewModel
    /// The color of the bars.
    let color: Color

    /// The chart with a pair of bars for each day.
    var body: some View {
        @Bindable var viewModel = viewModel

        Chart {
            if let selected = viewModel.selectedBar {
                RuleMark(x: .value("Dia selecionado", selected.day, unit: .day))
                    .foregroundStyle(.secondary.opacity(0.3))
                    .annotation(
                        position: .top,
                        overflowResolution: .init(x: .fit(to: .chart), y: .disabled)
                    ) {
                        WeeklySelectionTooltip(
                            completed: selected.completed,
                            total: selected.total,
                            color: color
                        )
                    }
            }

            ForEach(viewModel.bars) { bar in
                BarMark(
                    x: .value("Dia", bar.day, unit: .day),
                    y: .value("Total de tarefas", bar.isAnimated ? bar.total : 0),
                    stacking: .unstacked
                )
                .foregroundStyle(color.opacity(0.25))
                .opacity(opacity(for: bar))

                BarMark(
                    x: .value("Dia", bar.day, unit: .day),
                    y: .value("Tarefas concluídas", bar.isAnimated ? bar.completed : 0),
                    stacking: .unstacked
                )
                .foregroundStyle(color)
                .opacity(opacity(for: bar))
            }
        }
        .chartYScale(domain: 0...viewModel.yMax)
        .chartXSelection(value: $viewModel.rawSelectedDate.animation(.easeInOut))
        .chartXAxis {
            AxisMarks(values: .stride(by: .day)) { value in
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(weekdayLabel(for: date))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(values: viewModel.yAxisValues) {
                AxisValueLabel()
                AxisGridLine()
            }
        }
        .environment(\.calendar, viewModel.calendar)
        .environment(\.timeZone, viewModel.timeZone)
        .frame(height: 220)
    }

    /// The opacity of a bar: hidden until animated, and dimmed when another day is selected.
    private func opacity(for bar: WeeklyTaskBar) -> Double {
        guard bar.isAnimated else { return 0 }
        guard viewModel.rawSelectedDate != nil else { return 1 }
        return bar.id == viewModel.selectedBar?.id ? 1 : 0.4
    }

    /// "seg", "ter"... without the trailing dot of the abbreviated style.
    private func weekdayLabel(for date: Date) -> String {
        var style = Date.FormatStyle(
            locale: Locale(identifier: "pt_BR"),
            calendar: viewModel.calendar,
            timeZone: viewModel.timeZone
        )
        style = style.weekday(.abbreviated)

        return date.formatted(style).replacingOccurrences(of: ".", with: "")
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/WeeklyTasksCard.swift\ ⁠
⁠ swift
//
//  WeeklyTasksCard.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI

/// Card "Tarefas concluídas essa semana".
///
/// When the week is loaded but has no tasks, the card shows a message instead of an
/// empty chart.
struct WeeklyTasksCard: View {
    /// The data of the chart.
    let chart: WeeklyChartViewModel
    /// The color of the chart and its legend.
    let color: Color

    /// The height of the chart. The empty message uses the same height, so the card
    /// does not change size when the first task is created.
    private let chartHeight: CGFloat = 220

    /// The title, the legend and the chart.
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tarefas concluídas essa semana")
                .font(AppFont.bodyEmphasized)

            if chart.isEmptyWeek {
                emptyState
            } else {
                HStack(spacing: 16) {
                    legend(color: color.opacity(0.25), title: "Total de tarefas")
                    legend(color: color, title: "Tarefas concluídas")
                }

                WeeklyTasksBarChart(viewModel: chart, color: color)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    /// The message shown when the week has no tasks.
    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 36))
                .foregroundStyle(color.opacity(0.6))
                .accessibilityHidden(true)

            Text("Nenhuma tarefa nesta semana")
                .font(AppFont.bodyEmphasized)
                .multilineTextAlignment(.center)

            Text("Quando houver tarefas, o andamento da semana aparece aqui.")
                .font(AppFont.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: chartHeight)
        .accessibilityElement(children: .combine)
    }

    /// One legend item: a colored dot and a title.
    private func legend(color: Color, title: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
            Text(title)
                .font(AppFont.caption1)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Previews

/// A chart view model with one bar per day of a week and the given daily totals.
@MainActor
private func previewChart(totals: [Int], completed: [Int]) -> WeeklyChartViewModel {
    let timeZone = TimeZone.current
    let chart = WeeklyChartViewModel(timeZone: timeZone)

    var calendar = Calendar(identifier: .iso8601)
    calendar.timeZone = timeZone
    let weekStart = calendar.dateInterval(of: .weekOfYear, for: .now)?.start ?? .now

    let days = totals.indices.map { offset in
        DailyTaskProgress(
            day: calendar.date(byAdding: .day, value: offset, to: weekStart) ?? weekStart,
            progress: TaskProgress(total: totals[offset], completed: completed[offset])
        )
    }
    chart.update(with: days)
    return chart
}

#Preview("Semana vazia") {
    WeeklyTasksCard(
        chart: previewChart(totals: [0, 0, 0, 0, 0, 0, 0], completed: [0, 0, 0, 0, 0, 0, 0]),
        color: .green
    )
    .padding()
}

#Preview("Semana vazia (escuro)") {
    WeeklyTasksCard(
        chart: previewChart(totals: [0, 0, 0, 0, 0, 0, 0], completed: [0, 0, 0, 0, 0, 0, 0]),
        color: .green
    )
    .padding()
    .preferredColorScheme(.dark)
}

#Preview("Semana com tarefas") {
    WeeklyTasksCard(
        chart: previewChart(totals: [2, 3, 1, 4, 0, 2, 1], completed: [1, 3, 0, 2, 0, 1, 1]),
        color: .green
    )
    .padding()
}

#Preview("Carregando (sem barras ainda)") {
    WeeklyTasksCard(
        chart: WeeklyChartViewModel(timeZone: .current),
        color: .green
    )
    .padding()
}
//
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/HouseholdSharingView.swift\ ⁠
⁠ swift
//
//  HouseholdSharingView.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation
import SwiftUI
import UIKit
import CloudKit

/// The system sharing sheet for the household share.
///
/// Participants can be given read-write access, and the share is private, so
/// only the invited people can join.
struct HouseholdSharingView: UIViewControllerRepresentable {
    /// The share of the household zone.
    let share: CKShare
    
    /// Creates a `UICloudSharingController` for the share in the default container.
    func makeUIViewController(context: Context) -> some UICloudSharingController {
        let controller = UICloudSharingController(share: share, container: CKContainer.default())
        
        controller.availablePermissions = [.allowPrivate, .allowReadWrite]
        
        return controller
    }
    
    /// Does nothing: the sharing controller does not change after it is created.
    func updateUIViewController(_ uiViewController: UIViewControllerType, context: Context) {}
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/DateExtension.swift\ ⁠
⁠ swift
//
//  DateExtension.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import Foundation

/// Convenience helpers for building dates.
extension Date {
    /// Creates the date at the start of a day, in the current calendar.
    ///
    /// - Parameters:
    ///   - year: The year.
    ///   - month: The month, from 1 to 12.
    ///   - day: The day of the month.
    /// - Returns: The start of the day.
    ///
    /// - Important: Stops the app if the components do not form a valid date.
    static func from(year: Int, month: Int, day: Int) -> Date {
        let components = DateComponents(year: year, month: month, day: day)
        return Calendar.current.date(from: components)!
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/MemberProgressCard.swift\ ⁠
⁠ swift
//
//  MemberProgressCard.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI

/// Card "Tarefas por membro": one colored progress bar per resident.
struct MemberProgressCard: View {
    /// The progress of each resident.
    let progress: [ResidentWeeklyProgress]
    /// The current user, whose row is labeled "Você".
    let currentResidentID: ResidentProfile.ID

    /// The title and one progress row for each member.
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tarefas por membro")
                .font(AppFont.bodyEmphasized)

            ForEach(progress) { item in
                row(for: item)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }
    
    /// One row: the name, the completed and total counts, and a progress bar.
    private func row(for item: ResidentWeeklyProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.resident.id == currentResidentID ? "Você" : item.resident.name)
                    .font(AppFont.subheadline)
                Spacer()
                Text("\(item.progress.completed)/\(item.progress.total)")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            }

            ProgressView(
                value: Double(item.progress.completed),
                total: Double(max(item.progress.total, 1))
            )
            .tint(Color(item.resident.color))
        }
        .accessibilityElement(children: .combine)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/Components/MembersSectionView.swift\ ⁠
⁠ swift
//
//  MembersSectionView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import SwiftUI

/// "Membros": the household avatars and, for the administrator, the "…" menu.
struct MembersSectionView: View {
    /// The members and the removal mode.
    let viewModel: MembersViewModel
    /// Called when the administrator chooses to add members.
    let onAddMembers: () -> Void
    /// Called when the user chooses to edit their profile, from the menu or from "Você".
    let onEditProfile: () -> Void
    
    @State private var showsDeleteConfirmation = false
    @State private var deleteError: String?

    /// The header, the removal hint and the row of avatars.
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            
            if let error = viewModel.loadError {
                Text("Não foi possível carregar os moradores: \(error.leafMessage)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if viewModel.isRemovalModeActive {
                removalBanner
            }

            ScrollView(.horizontal) {
                HStack(spacing: 16) {
                    ForEach(viewModel.members) { member in
                        MemberAvatarView(
                            name: viewModel.displayName(for: member),
                            avatar: member.avatar,
                            showsRemovalMarker: viewModel.isRemovalModeActive
                                && viewModel.canRemove(member),
                            isRemoving: viewModel.removingMemberID == member.id,
                            onRemove: { viewModel.requestRemoval(of: member) },
                            onSelect: viewModel.isCurrent(member) ? onEditProfile : nil
                        )
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
        }
        .disabled(viewModel.isDeletingHousehold)
        .confirmationDialog(
            "Excluir esta casa?",
            isPresented: $showsDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Excluir casa para todos", role: .destructive) {
                Task {
                    do {
                        try await viewModel.deleteHousehold()
                        NotificationCenter.default.post(
                            name: .householdWasDeleted,
                            object: nil
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        deleteError = error.leafMessage
                    }
                }
            }

            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Todos os moradores perderão o acesso. As tarefas, o histórico e os perfis desta casa serão apagados permanentemente.")
        }
        .alert(
            "Não foi possível excluir a casa",
            isPresented: Binding(
                get: { deleteError != nil },
                set: { if !$0 { deleteError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Membros")
                    .font(AppFont.title2Emphasized)
                Text("Quem mora na sua residência atual.")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            menu
        }
    }
    
    /// The "…" menu. Everyone can edit their profile; the administrator also
    /// adds and removes members and deletes the household.
    private var menu: some View {
        Menu {
            Button("Editar perfil", systemImage: "pencil", action: onEditProfile)

            if viewModel.canManageMembers {
                Button("Adicionar membros", systemImage: "plus", action: onAddMembers)

                Button("Remover membros", systemImage: "trash", role: .destructive) {
                    viewModel.startRemovalMode()
                }

                Divider()

                Button("Excluir casa", systemImage: "house.slash", role: .destructive) {
                    showsDeleteConfirmation = true
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title2)
                .accessibilityLabel("Opções")
        }
        .frame(width: 44, height: 44)
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive())
    }
    
    /// The hint shown during the removal mode, with a button to end it.
    private var removalBanner: some View {
        HStack {
            Text("Toque em um membro para removê-lo.")
                .font(AppFont.footnote)
                .foregroundStyle(.secondary)

            Spacer()

            Button("OK") {
                viewModel.finishRemovalMode()
            }
            .font(AppFont.footnote.weight(.bold))
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/View/EditProfileView.swift\ ⁠
⁠ swift
//
//  EditProfileView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 10/12/26.
//

import SwiftUI

/// The screen where a resident changes their name and avatar.
///
/// Opened from the "Editar perfil" menu item or by tapping "Você" on the
/// management screen. It reuses ``ProfileFormView``, the same form as the
/// onboarding profile screen.
///
/// Saving writes the resident record in the household zone, so every member
/// sees the new name and avatar. The post-it color follows the avatar.
struct EditProfileView: View {

    /// The members view model that saves the profile.
    let members: MembersViewModel

    @Environment(\.dismiss) private var dismiss

    /// The last profile name saved on this device (also used by onboarding).
    @AppStorage("userProfileName") private var savedName = ""
    /// The raw value of the last avatar saved on this device.
    @AppStorage("userProfileAvatar") private var savedAvatar = Face.avatar1.rawValue

    @State private var name: String
    @State private var face: Face
    @State private var errorMessage: String?

    /// Creates the screen filled with the current profile.
    init(members: MembersViewModel) {
        self.members = members
        _name = State(initialValue: members.currentResident.name)
        _face = State(initialValue: members.currentResident.face)
    }

    /// The profile form with a cancel button and an error alert.
    var body: some View {
        NavigationStack {
            ProfileFormView(
                title: "Edite o seu perfil",
                subtitle: "Escolha um nome e um Leafmoji para você.",
                buttonTitle: "Salvar",
                isBusy: members.isSavingProfile,
                name: $name,
                face: $face,
                onSubmit: save
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") {
                        dismiss()
                    }
                    .disabled(members.isSavingProfile)
                }
            }
            .alert(
                "Não foi possível salvar o perfil",
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
        .interactiveDismissDisabled(members.isSavingProfile)
    }

    /// Saves the profile, tells the other screens and closes.
    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = members.currentResident

        // Nothing changed: no need to write to CloudKit.
        guard trimmedName != current.name || face != current.face else {
            dismiss()
            return
        }

        Task {
            do {
                try await members.updateProfile(name: trimmedName, face: face)

                savedName = trimmedName
                savedAvatar = face.rawValue

                // Home and Tasks reload the residents when this is posted.
                NotificationCenter.default.post(name: .householdDatabaseDidChange, object: nil)
                dismiss()
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.leafMessage
            }
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Management/View/ManagementView.swift\ ⁠
⁠ swift
//
//  ManagementView.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import SwiftUI
import CloudKit

/// "Gestão" tab. Loads the household session, then shows members and reports.
struct ManagementView: View {
    
    /// The household of the signed-in account, if setup is complete.
    @Environment(\.leafHousehold) private var leafHousehold
    
    /// Whether the management tab is the visible one. The data loads only then.
    let isSelected: Bool

    /// Where loading the household session stands.
    @State private var state: ManagementSessionState = .loading

    /// The content that matches the state of the session.
    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color("appBg"))
                .navigationTitle("Gestão")
                .toolbarTitleDisplayMode(.inlineLarge)
        }
        .task(id: isSelected) {
            guard isSelected else { return }
            await loadSession()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView()
                .accessibilityLabel("Carregando gestão")
                .padding(.top, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        case .ready(let session):
            ManagementContentView(session: session, isSelected: isSelected)

        case .incomplete:
            message(
                "Sua residência ainda não está pronta.",
                detail: "Conclua a configuração do perfil e da residência para ver a gestão."
            )

        case .failed(let error):
            message(
                "Não foi possível carregar a gestão.",
                detail: error.leafMessage
            )
        }
    }

    /// A message with a button that retries loading the session.
    private func message(_ title: String, detail: String) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: "house")
        } description: {
            Text(detail)
        } actions: {
            Button("Tentar novamente") {
                Task { await loadSession() }
            }
        }
    }

    /// Loads the household session, unless one is already shown.
    private func loadSession() async {
        // Keep a ready session on screen while it is refreshed in the background.
        if case .ready = state { return }

        state = .loading

        do {
            if let result = leafHousehold {
                state = .ready(
                    ManagementSession(
                        context: result.context,
                        household: result.household,
                        currentResident: result.resident,
                        currentAccountID: try await CKContainer.default().userRecordID(),
                        timeZone: try result.household.timeZone
                    )
                )
            } else {
                state = try await ManagementSession.load()
            }
        } catch {
            guard !Task.isCancelled else { return }
            state = .failed(error)
        }
    }
}

/// The management screen once the household session exists.
private struct ManagementContentView: View {

    /// The loaded household session.
    let session: ManagementSession
    /// Whether the management tab is the visible one. The data reloads only then.
    let isSelected: Bool

    /// The household members and the removal mode.
    @State private var members: MembersViewModel
    /// The weekly report of the household.
    @State private var report: ManagementReportViewModel
    /// The data of the weekly bar chart.
    @State private var chart: WeeklyChartViewModel
    /// The invitation of new members.
    @State private var invitation: AddMembersViewModel
    @State private var showsRemovalError = false
    @State private var showsEditProfile = false
    @State private var refreshID = UUID()

    /// Creates the screen for a loaded session.
    init(session: ManagementSession, isSelected: Bool) {
        let taskRepository = CloudKitTaskRepository(readContext: session.context)

        self.session = session
        self.isSelected = isSelected
        _members = State(initialValue: MembersViewModel(session: session))
        _report = State(
            initialValue: ManagementReportViewModel(
                repository: taskRepository,
                currentAccountID: session.currentAccountID,
                timeZone: session.timeZone
            )
        )
        _chart = State(initialValue: WeeklyChartViewModel(timeZone: session.timeZone))
        _invitation = State(
            initialValue: AddMembersViewModel(
                repository: taskRepository,
                context: session.context,
                household: session.household,
                currentResident: session.currentResident
            )
        )
    }

    /// The members, the reports and the sheets and alerts of the screen.
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                MembersSectionView(
                    viewModel: members,
                    onAddMembers: {
                        Task { await invitation.prepareInvitation() }
                    },
                    onEditProfile: {
                        showsEditProfile = true
                    }
                )
                .sheet(isPresented: $showsEditProfile) {
                    EditProfileView(members: members)
                }

                if let summary = report.collaboration {
                    CollaborationDonutChart(
                        summary: summary,
                        currentResidentID: session.currentResident.id
                    )
                }
            }
            .padding()
        }
        .scrollIndicators(.hidden)
        .refreshable {
            await reloadAll()
        }
        .task(id: isSelected ? refreshID : nil) {
            guard isSelected else { return }
            await reloadAll()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .householdDatabaseDidChange)
        ) { _ in
            guard isSelected else { return }
            refreshID = UUID()
        }
        .onChange(of: members.members) { _, newMembers in
            report.updateResidents(newMembers)
        }
        .onChange(of: members.removalError == nil) { _, noError in
            showsRemovalError = !noError
        }
        .sheet(isPresented: shareBinding) {
            if let share = invitation.shareToPresent {
                HouseholdSharingView(share: share)
            }
        }
        .alert(
            memberAlertTitle,
            isPresented: confirmationBinding,
            presenting: members.memberPendingRemoval
        ) { member in
            Button("Cancelar", role: .cancel) {
                members.cancelRemoval()
            }
            Button("Remover", role: .destructive) {
                Task { await members.confirmRemoval(member) }
            }
        } message: { _ in
            Text("Ele perderá o acesso à residência. As tarefas dele continuam registradas.")
        }
        .alert(
            "Não foi possível remover o membro.",
            isPresented: $showsRemovalError
        ) {
            Button("OK") {
                members.clearRemovalError()
            }
        } message: {
            if let error = members.removalError {
                Text(error.leafMessage)
            }
        }
        .alert(
            "Não foi possível abrir o convite.",
            isPresented: invitationErrorBinding
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            if let error = invitation.invitationError {
                Text(error.leafMessage)
            }
        }
    }

    // MARK: - Reports

    /// The weekly chart and the progress of each member.
    private var reportsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Relatórios")
                    .font(AppFont.title2Emphasized)

                Text("Acompanhe o andamento das tarefas na residência.")
                    .font(AppFont.subheadline)
                    .foregroundStyle(.secondary)
            }

            if let error = report.loadError {
                Text("Não foi possível atualizar o relatório: \(error.leafMessage)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if report.report != nil {
                WeeklyTasksCard(
                    chart: chart,
                    color: Color(members.currentResident.color)
                )

                MemberProgressCard(
                    progress: report.residentProgress,
                    currentResidentID: session.currentResident.id
                )
            } else if report.loadError == nil {
                ProgressView()
                    .accessibilityLabel("Carregando relatório")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
        }
    }


    @MainActor
    private func reloadAll() async {
        async let membersLoad: Void = members.load()
        async let reportLoad: Void = report.loadWeek(containing: .now)

        _ = await (membersLoad, reportLoad)

        guard !Task.isCancelled else { return }

        report.updateResidents(members.members)

        if report.loadError == nil {
            chart.update(with: report.dailyProgress)
        }
    }


    private var memberAlertTitle: String {
        guard let member = members.memberPendingRemoval else { return "Remover membro?" }
        return "Remover \(member.name)?"
    }

    private var confirmationBinding: Binding<Bool> {
        Binding(
            get: { members.memberPendingRemoval != nil },
            set: { isPresented in
                if !isPresented { members.cancelRemoval() }
            }
        )
    }

    private var shareBinding: Binding<Bool> {
        Binding(
            get: { invitation.shareToPresent != nil },
            set: { isPresented in
                if !isPresented { invitation.dismissInvitation() }
            }
        )
    }

    private var invitationErrorBinding: Binding<Bool> {
        Binding(
            get: { invitation.invitationError != nil },
            set: { isPresented in
                if !isPresented {
                    invitation.clearInvitationError()
                }
            }
        )
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/AdminDashboard/ViewModel/AddMembersViewModel.swift\ ⁠
⁠ swift
//
//  Addmembers.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import CloudKit
import Foundation
import Observation

/// Prepares the household share so the administrator can invite members.
@MainActor
@Observable
final class AddMembersViewModel {
    /// The share to present in ``HouseholdSharingView``, or `nil` while no invitation is open.
    private(set) var shareToPresent: CKShare?
    /// Whether the share is being prepared.
    private(set) var isPreparing = false
    /// The error of the last attempt to prepare the share, if it failed.
    private(set) var invitationError: (any Error)?

    /// Whether the current user can invite members.
    ///
    /// Only the administrator of a household they own, reached through the
    /// private database, can invite members.
    let canInvite: Bool

    private let repository: any TaskRepositoryProtocol
    
    /// Creates a view model for the given household and resident.
    init(
        repository: any TaskRepositoryProtocol,
        context: HouseholdContext,
        household: HouseholdInfo,
        currentResident: ResidentProfile
    ) {
        self.repository = repository
        self.canInvite = context.database.databaseScope == .private
            && context.zoneID == household.id.zoneID
            && currentResident.householdID == household.id
            && currentResident.id == household.adminResidentID
    }

    /// Fetches or creates the household share and stores it in ``shareToPresent``.
    ///
    /// Does nothing if the user cannot invite or a share is already being prepared.
    func prepareInvitation() async {
        guard canInvite, !isPreparing else { return }

        isPreparing = true
        invitationError = nil

        do {
            shareToPresent = try await repository.prepareHouseholdShare()
        } catch {
            shareToPresent = nil
            invitationError = error
            isPreparing = false
        }
        
        isPreparing = false
    }
    /// Closes the invitation.
    func dismissInvitation() {
        shareToPresent = nil
    }
    
    /// Clears the invitation error after it was shown.
    func clearInvitationError() {
        invitationError = nil
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/AdminDashboard/Components/ButtonAddMembers.swift\ ⁠
⁠ swift
//
//  ButtonAddMembers.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI
/// A circular plus button with a title below it, used to invite members.
struct ButtonAddMembers: View {
    /// The title shown below the button.
    var title: String = "Adicionar"
    /// Called when the user taps the button.
    let action: () -> Void

    /// The button to add members.
    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Circle()
                    .fill(Color("bottomColor"))
                    .frame(width: 49, height: 49)
                    .overlay {
                        Image(systemName: "plus")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(Color("AccentColor"))
                    }

                Text(title)
                    .font(.system(size: 13, weight: .heavy, design: .rounded))           .foregroundStyle(.primary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    ButtonAddMembers(action: {})
        .padding()
}


//
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/AdminDashboard/View/AddMembersView.swift\ ⁠
⁠ swift
//
//  AddMembersView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import CloudKit
import SwiftUI
import Combine

/// The last onboarding screen, where the user can invite the people they live with.
///
/// Shows the user's avatar and a button that opens the system sharing sheet
/// for the household.
struct AddMembersView: View {

    /// The repository that prepares the household share.
    let repository: any TaskRepositoryProtocol
    /// The name entered on the profile screen.
    let creatorName: String
    /// The avatar chosen on the profile screen.
    let creatorFace: Face
    /// The onboarding draft, used when the name or the avatar was not passed in.
    let draftStore: any OnboardingDraftStoring
    /// Called when the user finishes onboarding.
    let onFinish: () -> Void
    /// Loads the residents that joined, other than the current user.
    let loadOtherResidents: () async throws -> [ResidentProfile]
    
    @Environment(\.scenePhase) private var scenePhase
    
    @State private var otherResidents: [ResidentProfile] = []
    @State private var membersLoadError: String?
    @State private var membersRefreshID = UUID()
    @State private var shareToPresent: CKShare?
    @State private var isPreparingInvite = false
    @State private var inviteError: String?

    /// Creates the screen.
    ///
    /// - Parameters:
    ///   - repository: The repository that prepares the household share.
    ///   - creatorName: The name entered on the profile screen.
    ///   - creatorFace: The avatar chosen on the profile screen.
    ///   - draftStore: The onboarding draft.
    ///   - onFinish: Called when the user finishes onboarding.
    init(
        repository: any TaskRepositoryProtocol,
        creatorName: String,
        creatorFace: Face,
        draftStore: any OnboardingDraftStoring = UserDefaultsOnboardingDraftStore(),
        loadOtherResidents: @escaping () async throws -> [ResidentProfile],
        onFinish: @escaping () -> Void
    ) {
        self.repository = repository
        self.creatorName = creatorName
        self.creatorFace = creatorFace
        self.draftStore = draftStore
        self.loadOtherResidents = loadOtherResidents
        self.onFinish = onFinish
    }

    /// The name to show: ``creatorName``, then the draft name, then "Você".
    private var resolvedName: String {
        let trimmed = creatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let draftName = draftStore.load()?.profileName, !draftName.isEmpty {
            return draftName
        }
        return "Você"
    }
    
    private func memberItem(name: String, face: Face) -> some View {
        VStack(spacing: 8) {
            Image(face.assetName)
                .resizable()
                .scaledToFit()
                .frame(width: 49, height: 49)
                .accessibilityHidden(true)

            Text(name)
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: 72)
    }

    /// The members list, the invite button and the finish button.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Adicione Membros")
                    .font(.custom("Grandstander-ExtraBold", size: 30))
                    .foregroundStyle(.primary)

                Text("Convide as pessoas que moram com você")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 12) {
                        memberItem(name: resolvedName, face: creatorFace)

                        ForEach(otherResidents) { resident in
                            memberItem(name: resident.name, face: resident.face)
                        }

                        ZStack {
                            ButtonAddMembers {
                                Task {
                                    await inviteMember()
                                }
                            }
                            .disabled(isPreparingInvite)
                            .opacity(isPreparingInvite ? 0.5 : 1)

                            if isPreparingInvite {
                                ProgressView()
                                    .tint(Color("AccentColor"))
                                    .offset(y: -11)
                            }
                        }
                        .frame(width: 72)
                    }
                .padding(.top, 40)
            }
            
            if let membersLoadError {
                Text(membersLoadError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            
            Spacer()
            
            ComponentButton(textButton: "Registrar tarefas") {
                onFinish()
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 20)
        .background(Color("appBg"))
        .sheet(isPresented: Binding(
            get: { shareToPresent != nil },
            set: { if !$0 { shareToPresent = nil } }
        )) {
            if let share = shareToPresent {
                HouseholdSharingView(share: share)
            }
        }
        .alert("Não foi possível gerar o convite", isPresented: Binding(
            get: { inviteError != nil },
            set: { if !$0 { inviteError = nil } }
        )) {
            Button("OK", role: .cancel) { inviteError = nil }
        } message: {
            Text(inviteError ?? "")
        }
        .task(id: membersRefreshID) {
            guard scenePhase == .active else { return }

            while !Task.isCancelled {
                do {
                    let profiles = try await loadOtherResidents()
                    try Task.checkCancellation()

                    otherResidents = profiles
                    membersLoadError = nil
                } catch {
                    guard !Task.isCancelled else { return }

                    membersLoadError = "Falha ao carregar os moradores: \(error.leafMessage)"
                }

                do {
                    try await Task.sleep(for: .seconds(15))
                } catch {
                    return
                }
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .householdDatabaseDidChange)
        ) { _ in
            if scenePhase == .active {
                membersRefreshID = UUID()
            }
        }
        .onChange(of: scenePhase) { _, _ in
            membersRefreshID = UUID()
        }
    }
    /// Prepares the household share and presents it, or shows an alert if it fails.
    private func inviteMember() async {
        guard !isPreparingInvite else { return }
        isPreparingInvite = true
        defer { isPreparingInvite = false }

        do {
            shareToPresent = try await repository.prepareHouseholdShare()
        } catch {
            inviteError = error.leafMessage
        }
    }
}

#Preview {
    AddMembersView(
        repository: CloudKitTaskRepository(),
        creatorName: "Isabella",
        creatorFace: .avatar1,
        loadOtherResidents: { [] },
        onFinish: {},
    )
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/ViewModel/HouseholdContextResolver.swift\ ⁠
⁠ swift
//
//  HouseholdContextResolver.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation
import CloudKit

/// Finds which database and zone hold the current account's household.
protocol HouseholdContextResolving: Sendable {

    /// The household context, or `nil` if the account has no household zone yet.
    ///
    /// A zone shared with the account (participant) takes precedence over an
    /// owned zone, matching the one-household-per-account rule.
    func currentContext() async throws -> HouseholdContext?
}

/// Looks for the zone named `"Household"` in the shared and then the private database.
///
/// This repeats the lookup that `CloudKitTaskRepository` keeps private
/// (`findHouseholdZoneID(in:)` and `resolveHousehold()`), so this branch does
/// not touch the tasks file. After integration both can share one lookup; see
/// `Docs/HouseholdIntegration.md`.
struct CloudKitHouseholdContextResolver: HouseholdContextResolving {

    /// The name of the household zone.
    static let zoneName = "Household"

    private let container: CKContainer

    /// Creates a resolver for the given CloudKit container.
    init(container: CKContainer = .default()) {
        self.container = container
    }

    /// The household context of the signed-in account, or `nil` if it has no household zone.
    func currentContext() async throws -> HouseholdContext? {
        try await CloudKitSupport.performCloudKitOperation {
            let sharedDatabase = container.sharedCloudDatabase
            let privateDatabase = container.privateCloudDatabase

            async let ownedZoneID = Self.householdZoneID(in: privateDatabase)

            if let zoneID = try await Self.householdZoneID(in: sharedDatabase) {
                return HouseholdContext(database: sharedDatabase, zoneID: zoneID)
            }

            if let zoneID = try await ownedZoneID {
                return HouseholdContext(database: privateDatabase, zoneID: zoneID)
            }

            return nil
        }
    }

    /// Returns the ID of the household zone in a database, or `nil` if it has none.
    private static func householdZoneID(in database: CKDatabase) async throws -> CKRecordZone.ID? {
        let zones = try await database.allRecordZones()
        return zones.first { $0.zoneID.zoneName == zoneName }?.zoneID
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/ViewModel/HouseholdInvitationInbox.swift\ ⁠
⁠ swift
//
//  HouseholdInvitationInbox.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import Foundation
import CloudKit

/// Holds the household invitation that the app received, until it is accepted or dismissed.
@MainActor
@Observable
final class HouseholdInvitationInbox {
    /// The inbox shared by the whole app.
    static let shared = HouseholdInvitationInbox()

    /// An invitation that is waiting for the user.
    struct Invitation: Identifiable {
        /// Identifies this invitation, so a new one with the same share can be told apart.
        let id = UUID()
        /// The metadata of the share, needed to accept it.
        let metadata: CKShare.Metadata
    }

    private(set) var pending: Invitation?

    /// Stores an invitation. The same share received twice is kept once.
    func receive(_ metadata: CKShare.Metadata) {
        if pending?.metadata.share.recordID == metadata.share.recordID {
            return
        }

        pending = Invitation(metadata: metadata)
    }

    /// Removes the invitation with this ID. Another invitation that arrived meanwhile stays.
    func clear(id: UUID) {
        if pending?.id == id {
            pending = nil
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/ViewModel/HouseholdSetupCoordinator.swift\ ⁠
⁠ swift
//
//  HouseholdSetupCoordinator.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation
import CloudKit

/// Whether the current account owns the household or joined one through a share.
enum HouseholdRole: Equatable, Sendable {
    /// The account owns the household zone, in its private database.
    case owner
    /// The account joined the household through a share, in its shared database.
    case participant
}

/// A piece of information that setup still needs from the user.
enum SetupInput: Hashable, Sendable {
    /// The resident's name, color and avatar.
    case profile
    /// The household name (owner only).
    case householdName
}

/// Everything that exists once setup is finished.
struct HouseholdSetupResult: Equatable, Sendable {
    /// Whether the account owns the household or joined it.
    let role: HouseholdRole
    /// The database and zone of the household.
    let context: HouseholdContext
    /// The household record.
    let household: HouseholdInfo
    /// The current account's resident profile.
    let resident: ResidentProfile
}

/// Where household setup stands after a call to `resume()`.
enum HouseholdSetupStatus: Equatable, Sendable {

    /// The account has no household zone. The owner flow starts with
    /// `CloudKitTaskRepository.createHousehold()`.
    case noHousehold

    /// The zone exists, but data from the user is missing. Whatever is already
    /// saved is kept; fill in the draft and call `resume()` again.
    case needsInput(Set<SetupInput>, role: HouseholdRole)

    /// A participant joined, but the owner has not created the household
    /// record yet. The participation is kept; call `resume()` again later
    /// (for example when a household change notification arrives).
    case waitingForOwner(context: HouseholdContext)

    /// The household record and the account's resident both exist.
    case completed(HouseholdSetupResult)
}

/// Completes household and resident setup for both entry flows.
///
/// ## Owner
/// After `createHousehold()` created the zone: the household record is created
/// with the owner's resident as administrator, then the owner's resident.
///
/// ## Participant
/// After the invitation was accepted: the household record is read from the
/// shared zone and the participant's own resident is created there.
///
/// ## Resuming
/// `resume()` ignores what earlier calls returned. It reads what exists in
/// CloudKit and creates only what is missing, so it is safe to call after any
/// of these: `createHousehold()` (even when the zone already existed),
/// `acceptHouseholdInvitation(_:)` (even when it returned early because the
/// invitation was already accepted), app launch, and a change notification.
/// Calls are serialized by the actor, and the record IDs are deterministic, so
/// overlapping attempts converge on the same records.
actor HouseholdSetupCoordinator {

    private let contextResolver: any HouseholdContextResolving
    private let households: any HouseholdRepositoryProtocol
    private let residents: any ResidentRepositoryProtocol
    private let draftStore: any OnboardingDraftStoring

    /// Creates a coordinator with the given dependencies.
    ///
    /// Use ``live(container:draftStore:)`` or ``shared`` in the app. Tests can
    /// inject their own implementations.
    init(
        contextResolver: any HouseholdContextResolving,
        households: any HouseholdRepositoryProtocol,
        residents: any ResidentRepositoryProtocol,
        draftStore: any OnboardingDraftStoring
    ) {
        self.contextResolver = contextResolver
        self.households = households
        self.residents = residents
        self.draftStore = draftStore
    }

    /// A coordinator wired to the CloudKit implementations.
    static func live(
        container: CKContainer = .default(),
        draftStore: any OnboardingDraftStoring = UserDefaultsOnboardingDraftStore()
    ) -> HouseholdSetupCoordinator {
        let residentRepository = CloudKitResidentRepository(container: container)

        return HouseholdSetupCoordinator(
            contextResolver: CloudKitHouseholdContextResolver(container: container),
            households: CloudKitHouseholdRepository(residentRepository: residentRepository),
            residents: residentRepository,
            draftStore: draftStore
        )
    }

    /// The default coordinator for the app.
    static let shared = HouseholdSetupCoordinator.live()

    // MARK: - Draft

    /// The draft saved on this device, if any.
    func currentDraft() -> OnboardingDraft? {
        draftStore.load()
    }

    /// Saves what the user has filled in so far. Does not touch CloudKit.
    func saveDraft(_ draft: OnboardingDraft) {
        draftStore.save(draft)
    }

    // MARK: - Resume

    /// Creates whatever is missing and reports where setup stands.
    ///
    /// The saved draft is deleted only when the result is `.completed`.
    ///
    /// - Throws: `HouseholdRepositoryError` for CloudKit failures such as
    ///   `.networkUnavailable` or `.permissionFailure`. Nothing already saved
    ///   is lost, so the call can simply be repeated.
    func resume() async throws -> HouseholdSetupStatus {
        guard let context = try await contextResolver.currentContext() else {
            return .noHousehold
        }

        let draft = draftStore.load()

        let status: HouseholdSetupStatus
        if context.database.databaseScope == .shared {
            status = try await resumeAsParticipant(in: context, draft: draft)
        } else {
            status = try await resumeAsOwner(in: context, draft: draft)
        }

        if case .completed = status {
            draftStore.clear()
        }

        return status
    }

    // MARK: - Owner

    /// Creates the household record and the owner's resident when they are missing.
    ///
    /// The household is created first, so it can name the owner's resident as its administrator.
    private func resumeAsOwner(
        in context: HouseholdContext,
        draft: OnboardingDraft?
    ) async throws -> HouseholdSetupStatus {
        async let residentRead = residents.fetchCurrentResident(in: context)
        async let houseRead = households.fetchHousehold(in: context)

        let (existingResident, existingHousehold) = try await (
            residentRead,
            houseRead
        )

        let householdName = Self.cleaned(draft?.householdName)

        var missing = Set<SetupInput>()
        if existingHousehold == nil && householdName == nil {
            missing.insert(.householdName)
        }
        if existingResident == nil && draft?.resident.isComplete != true {
            missing.insert(.profile)
        }
        guard missing.isEmpty else {
            return .needsInput(missing, role: .owner)
        }

        let household: HouseholdInfo
        if let existingHousehold {
            household = existingHousehold
        } else if let householdName {
            let adminResidentID = try await residents.currentResidentRecordID(in: context)
            let timeZone = draft.flatMap { TimeZone(identifier: $0.timeZoneIdentifier) } ?? .current

            household = try await households.getOrCreateHousehold(
                name: householdName,
                timeZone: timeZone,
                adminResidentID: adminResidentID,
                in: context
            )
        } else {
            return .needsInput([.householdName], role: .owner)
        }

        let resident: ResidentProfile
        if let existingResident {
            resident = existingResident
        } else if let residentDraft = draft?.resident, residentDraft.isComplete {
            resident = try await residents.getOrCreateCurrentResident(
                draft: residentDraft,
                householdID: household.id,
                in: context
            )
        } else {
            return .needsInput([.profile], role: .owner)
        }

        return .completed(
            HouseholdSetupResult(
                role: .owner,
                context: context,
                household: household,
                resident: resident
            )
        )
    }

    // MARK: - Participant

    /// Creates the participant's resident once the owner has created the household record.
    private func resumeAsParticipant(
        in context: HouseholdContext,
        draft: OnboardingDraft?
    ) async throws -> HouseholdSetupStatus {
        guard let household = try await households.fetchHousehold(in: context) else {
            return .waitingForOwner(context: context)
        }

        let resident: ResidentProfile
        if let existingResident = try await residents.fetchCurrentResident(in: context) {
            resident = existingResident
        } else if let residentDraft = draft?.resident, residentDraft.isComplete {
            resident = try await residents.getOrCreateCurrentResident(
                draft: residentDraft,
                householdID: household.id,
                in: context
            )
        } else {
            return .needsInput([.profile], role: .participant)
        }

        return .completed(
            HouseholdSetupResult(
                role: .participant,
                context: context,
                household: household,
                resident: resident
            )
        )
    }

    // MARK: - Helpers

    /// Returns the trimmed value, or `nil` if it is `nil` or blank.
    private static func cleaned(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }

        return trimmed
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/ViewModel/OnboardingDraft.swift\ ⁠
⁠ swift
//
//  OnboardingDraft.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Foundation

/// Data typed during onboarding, kept on the device until it can be saved.
///
/// The profile can be filled in before the app knows which database and zone
/// it belongs to (a resident may open an invitation before finishing their
/// profile). A draft is not a saved record: only `HouseholdSetupCoordinator`
/// turns it into CloudKit records, and it clears the draft once both exist.
struct OnboardingDraft: Codable, Equatable, Sendable {
    /// The resident's own profile fields.
    var resident: ResidentDraft

    /// The household name. Only the owner needs it, and only while the
    /// household record does not exist yet.
    var householdName: String?

    /// Identifier of the household time zone, captured when the draft is made
    /// so that a later retry does not depend on where the phone is then.
    var timeZoneIdentifier: String

    /// Creates a draft.
    ///
    /// - Parameters:
    ///   - resident: The profile fields typed so far.
    ///   - householdName: The household name, if the user is the owner.
    ///   - timeZoneIdentifier: The household time zone. Defaults to the device time zone.
    init(
        resident: ResidentDraft = ResidentDraft(name: nil, color: nil, avatar: nil),
        householdName: String? = nil,
        timeZoneIdentifier: String = TimeZone.current.identifier
    ) {
        self.resident = resident
        self.householdName = householdName
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    /// The profile name, as typed by the user.
    ///
    /// Reading returns an empty string when there is no name. Setting trims
    /// the value, and stores `nil` in the resident draft when it is blank.
    var profileName: String {
        get { resident.name ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            resident.name = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// The avatar chosen on the profile screen.
    ///
    /// Reading returns ``Face/avatar1`` when no valid avatar is stored.
    /// Writing also sets ``ResidentDraft/color`` to the avatar's post-it color.
    var profileFace: Face {
        get {
            guard let avatar = resident.avatar, let face = Face(rawValue: avatar) else {
                return .avatar1
            }
            return face
        }
        set {
            resident.avatar = newValue.assetName
            // The color always follows the avatar, so the two cannot disagree.
            resident.color = newValue.postItColor
        }
    }
}

extension ResidentDraft {

    /// Whether name, color and avatar are all present and not blank.
    ///
    /// The same rule the repository applies before creating a profile. The UI
    /// can use it to enable a "continue" button.
    var isComplete: Bool {
        [name, color, avatar].allSatisfy { value in
            guard let value else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// Keeps a single onboarding draft between launches.
protocol OnboardingDraftStoring: Sendable {

    /// The stored draft, or `nil` if there is none or it cannot be read.
    func load() -> OnboardingDraft?

    /// Replaces the stored draft.
    func save(_ draft: OnboardingDraft)

    /// Removes the stored draft.
    func clear()
}

/// Stores the draft as JSON in `UserDefaults`.
///
/// Holds a name, a color key and an avatar key, so nothing sensitive is kept.
struct UserDefaultsOnboardingDraftStore: OnboardingDraftStoring {

    /// The defaults suite, or `nil` for the standard defaults.
    private let suiteName: String?
    /// The key under which the draft is stored.
    private let key: String

    /// - Parameters:
    ///   - suiteName: A defaults suite. `nil` uses the standard defaults.
    ///     Tests pass a unique suite.
    ///   - key: The defaults key.
    init(suiteName: String? = nil, key: String = "leaf.onboardingDraft") {
        self.suiteName = suiteName
        self.key = key
    }

    /// The defaults that store the draft.
    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    /// The stored draft, or `nil` if there is none or it cannot be read.
    func load() -> OnboardingDraft? {
        guard let data = defaults.data(forKey: key) else {
            return nil
        }

        return try? JSONDecoder().decode(OnboardingDraft.self, from: data)
    }

    /// Replaces the stored draft.
    func save(_ draft: OnboardingDraft) {
        guard let data = try? JSONEncoder().encode(draft) else {
            return
        }

        defaults.set(data, forKey: key)
    }

    /// Removes the stored draft.
    func clear() {
        defaults.removeObject(forKey: key)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/ViewModel/OnBoardingKeyframe.swift\ ⁠
⁠ swift
//
//  OnBoardingKeyframe.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//


import SwiftUI
import Observation

/// The animated values of one frame of the onboarding animation.
@Animatable
struct OnBoardingKeyframe: Sendable {
    /// The shape morph, from `0` (triangle) to `1` (circle).
    var shapeProgress: CGFloat = 0
    /// Which item is highlighted. The integer part is the index of the highlighted item.
    var itemProgress: CGFloat = 0
    /// The rotation of the whole group, in degrees.
    var rotation: CGFloat = 0
}

/// The geometry of one item in a frame of the onboarding animation.
struct ItemMetrics {
    /// The angle of the item around the center, in degrees.
    let angle: CGFloat
    /// The shape morph of the item.
    let shapeProgress: CGFloat
    /// How far the item is from being highlighted: `0` when highlighted, `1` otherwise.
    let indexProgress: CGFloat
    /// An extra vertical offset that spreads the items apart.
    let adjustmentOffset: CGFloat
    /// The horizontal stretch applied while the shape morphs.
    let stretchProgress: CGFloat
    /// The width and height of the item.
    let itemSize: CGFloat
    /// Whether the item is drawn above the others.
    let isElevated: Bool
}

/// Holds the items and computes the keyframes of ``OnBoardingView``.
@Observable
@MainActor
final class OnBoardingViewModel {
    /// Changing this value plays the animation.
    var trigger: Bool = false
    /// The items to animate.
    let items: [OnBoardingItem]
    
    /// Creates a view model for the given items.
    init(items: [OnBoardingItem], trigger: Bool = false) {
        self.items = items
        self.trigger = trigger
    }
    
    /// Plays the animation once.
    func toggleTrigger() {
        trigger.toggle()
    }
    
    /// Computes the geometry of an item in a frame.
    ///
    /// - Parameters:
    ///   - item: The item to draw.
    ///   - frame: The current keyframe values.
    /// - Returns: The angle, size, offsets and progress values of the item.
    func metrics(for item: OnBoardingItem, frame: OnBoardingKeyframe) -> ItemMetrics {
        let index = items.firstIndex(where: { $0.id == item.id }) ?? 0
        let count = max(items.count, 1)
        let angle = (360 / CGFloat(count)) * CGFloat(index)
        
        let shapeProgress = frame.shapeProgress
        let indexProgress = 1 - max(1 - abs(frame.itemProgress - CGFloat(index + 1)), 0)
        
        let adjustmentSize: CGFloat = (CGFloat(-index) * 5) * shapeProgress * indexProgress
        // Tweak this value to change how far the items spread apart.
        let adjustmentOffset: CGFloat = (CGFloat(index) * (index % 2 == 0 ? 5 : -5)) * shapeProgress * indexProgress
        let stretchProgress: CGFloat = shapeProgress > 0.5 ? (1 - shapeProgress) : shapeProgress
        let itemSize: CGFloat = 100 - (40 * shapeProgress * indexProgress) + adjustmentSize
        let isElevated = Int(frame.itemProgress) == index
        
        return ItemMetrics(
            angle: angle,
            shapeProgress: shapeProgress,
            indexProgress: indexProgress,
            adjustmentOffset: adjustmentOffset,
            stretchProgress: stretchProgress,
            itemSize: itemSize,
            isElevated: isElevated
        )
    }
    
    /// The keyframes of the items: morph into circles, highlight each item in turn, then morph back.
    @KeyframesBuilder<OnBoardingKeyframe>
    func itemKeyframes() -> some Keyframes<OnBoardingKeyframe> {
        KeyframeTrack {
            MoveKeyframe(OnBoardingKeyframe())
            
            SpringKeyframe(
                OnBoardingKeyframe(shapeProgress: 1, rotation: 360),
                duration: 1.2,
                spring: Spring(duration: 1.2, bounce: 0)
            )
            
            for index in 1...8 {
                SpringKeyframe(
                    OnBoardingKeyframe(shapeProgress: 1, itemProgress: CGFloat(index), rotation: 360),
                    duration: index == 8 ? 0.25 : 0.6,
                    spring: Spring(duration: 0.45, bounce: 0)
                )
            }
            
            SpringKeyframe(
                OnBoardingKeyframe(shapeProgress: 0, itemProgress: 8, rotation: 720),
                duration: 1.2,
                spring: Spring(duration: 0.8, bounce: 0)
            )
        }
    }
    
    /// The keyframes of the main rotation: one full turn in six seconds.
    @KeyframesBuilder<CGFloat>
    func mainRotationKeyframes() -> some Keyframes<CGFloat> {
        KeyframeTrack {
            MoveKeyframe(0)
            LinearKeyframe(360, duration: 6)
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/Components/TriangleToCircle.swift\ ⁠
⁠ swift
//
//  TriangleToCircle.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//


import SwiftUI

/// A shape that morphs from a triangle with rounded corners into a circle.
@Animatable
struct TriangleToCircle: Shape {
    /// The morph progress, from `0` (triangle) to `1` (circle). Values outside that range are clamped.
    var progress: CGFloat
    /// The corner radius of the triangle when `progress` is `0`.
    @AnimatableIgnored var cornerRadius: CGFloat = 30

    /// The shape between a triangle and a circle for the current `progress`.
    nonisolated func path(in rect: CGRect) -> Path {
        let p = max(0, min(1, progress))
        let shortestSide = min(rect.width, rect.height)
        let initialRadius = min(cornerRadius, shortestSide / 4)
        let currentRadius = initialRadius + (shortestSide / 2 - initialRadius) * p

        // Centers of the 3 corners of the initial triangle (clockwise on screen).
        let baseCenters = [
            CGPoint(x: rect.minX + initialRadius, y: rect.minY + initialRadius),
            CGPoint(x: rect.maxX - initialRadius, y: rect.minY + initialRadius),
            CGPoint(x: rect.midX, y: rect.maxY - initialRadius)
        ]
        let middle = CGPoint(x: rect.midX, y: rect.midY)

        // The centers move toward the middle. At p = 1 they meet at one point, which draws a circle.
        let centers = baseCenters.map { c in
            CGPoint(
                x: middle.x + (c.x - middle.x) * (1 - p),
                y: middle.y + (c.y - middle.y) * (1 - p)
            )
        }

        var path = Path()
        let steps = 40
        var isFirst = true

        for index in 0..<3 {
            let previous = baseCenters[(index + 2) % 3]
            let current = baseCenters[index]
            let next = baseCenters[(index + 1) % 3]

            // Angles of the outward normals of the incoming and outgoing edges.
            let startAngle = atan2(current.y - previous.y, current.x - previous.x) - .pi / 2
            var endAngle = atan2(next.y - current.y, next.x - current.x) - .pi / 2
            while endAngle < startAngle { endAngle += 2 * .pi }

            let center = centers[index]
            for i in 0...steps {
                let t = CGFloat(i) / CGFloat(steps)
                let angle = startAngle + (endAngle - startAngle) * t
                let point = CGPoint(
                    x: center.x + currentRadius * cos(angle),
                    y: center.y + currentRadius * sin(angle)
                )
                if isFirst {
                    path.move(to: point)
                    isFirst = false
                } else {
                    path.addLine(to: point)
                }
            }
        }

        path.closeSubpath()
        return path
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/Components/OnboardingItem.swift\ ⁠
⁠ swift
//
//  OnBoardingItem.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//


import SwiftUI

/// One shape of the onboarding animation.
struct OnBoardingItem: Identifiable, Sendable {
    /// A unique identifier for the item.
    var id: String = UUID().uuidString
    /// The name of the image asset drawn on the shape.
    var symbol: String
    /// The color of the image.
    var tint: Color = .black
    /// The fill color of the shape.
    var background: Color
}

/// Builds the list of items of ``OnBoardingView``.
///
/// The animation is designed for exactly seven items, so any other number of
/// items is a compile-time error.
@resultBuilder
struct OnBoardingBuilder {
    /// Combines exactly seven items.
    static func buildBlock(
        _ i0: OnBoardingItem,
        _ i1: OnBoardingItem,
        _ i2: OnBoardingItem,
        _ i3: OnBoardingItem,
        _ i4: OnBoardingItem,
        _ i5: OnBoardingItem,
        _ i6: OnBoardingItem
    ) -> [OnBoardingItem] {
        [i0, i1, i2, i3, i4, i5, i6]
    }

    /// Rejects any number of items other than seven.
    @available(*, unavailable, message: "Exactly 7 items are required")
    static func buildBlock(_ items: OnBoardingItem...) -> [OnBoardingItem] {
        items
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/View/OnboardingFlowView.swift\ ⁠
⁠ swift
import CloudKit
import Combine
import SwiftUI

private enum OnboardingRoute: Hashable {
    /// The introduction of the tasks, the first step.
    case tasksIntro
    /// The introduction of the results.
    case resultsIntro
    /// The profile screen of the person who creates the household.
    case ownerProfile
    /// The profile screen of a person who joined by invitation.
    case participantProfile
    /// The screen to add members.
    case addMembers
}

private enum OnboardingEntry {
    /// Checking whether the account already has a household.
    case loading
    /// The user starts the household: the welcome screen comes first.
    case host
    /// The user was invited. Shows who invited them (name and avatar) and asks for a profile.
    case guest(name: String, face: Face)
    /// The invitation was accepted, but the household or the inviter's profile is not ready yet.
    case waiting
    /// Checking failed. Carries the message to show.
    case failed(String)
}

/// The onboarding flow: introduction, profile and members.
///
/// Checks the account first, because someone who joined by invitation skips the household creation.
struct OnboardingFlowView: View {
    /// Called when onboarding finishes, with the tab to open and the household.
    let onFinish: (MainTab, HouseholdSetupResult) -> Void
    
    @State private var entry: OnboardingEntry = .loading
    @State private var path: [OnboardingRoute] = []
    @State private var setupResult: HouseholdSetupResult?
    @State private var isSubmitting = false
    @State private var submissionError: String?
    @State private var refreshID = UUID()
    
    private let tasks = CloudKitTaskRepository()
    private let households = CloudKitHouseholdRepository()
    private let residents = CloudKitResidentRepository()
    private let resolver = CloudKitHouseholdContextResolver()
    private let draftStore = UserDefaultsOnboardingDraftStore()
    private let coordinator = HouseholdSetupCoordinator.shared
    
    /// The screen that matches where the user is in onboarding.
    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                Color.appBg
                    .ignoresSafeArea()
                
                entryView
                    .navigationDestination(for: OnboardingRoute.self) { route in
                        switch route {
                        case .tasksIntro:
                            OnboardingAnimation {
                                path.append(.resultsIntro)
                            }
                            
                        case .resultsIntro:
                            ResultsOnboardingIntro(onResults: {
                                path.append(.ownerProfile)
                            })
                        case .ownerProfile:
                            profile(for: .owner)
                            
                        case .participantProfile:
                            profile(for: .participant)
                            
                        case .addMembers:
                            if let result = setupResult {
                                AddMembersView(
                                    repository: tasks,
                                    creatorName: result.resident.name,
                                    creatorFace: result.resident.face,
                                    draftStore: draftStore,
                                    loadOtherResidents: {
                                        let profiles = try await residents.fetchAllResidents(
                                            householdID: result.household.id,
                                            in: result.context
                                        )
                                        
                                        return profiles
                                            .filter { $0.id != result.resident.id }
                                            .sorted {
                                                $0.name.localizedCaseInsensitiveCompare($1.name)
                                                == .orderedAscending
                                            }
                                    },
                                    onFinish: { onFinish(.tasks, result) }
                                )
                            }
                        }
                    }
            }
        }
        .task(id: refreshID) {
            await restore()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .householdDatabaseDidChange)
        ) { _ in
            if case .waiting = entry {
                refreshID = UUID()
            }
        }
        .alert(
            "Não foi possível salvar o perfil",
            isPresented: Binding(
                get: { submissionError != nil },
                set: { if !$0 { submissionError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(submissionError ?? "")
        }
    }
    
    @ViewBuilder
    private var entryView: some View {
        switch entry {
        case .loading:
            ProgressView("Verificando residência…")
            
        case .host:
            WelcomeView {
                path.append(.tasksIntro)
            }
            
        case .guest(let name, let face):
            VStack(spacing: 24) {
                Spacer()
                
                Text("\(name) te convidou para a sua residência")
                    .font(AppFont.largeTitle)
                    .multilineTextAlignment(.center)
                
                ProfilePhoto(imageName: face.assetName)
                
                Text(name)
                    .font(.headline)
                
                Spacer()
                
                ComponentButton(textButton: "Crie seu perfil") {
                    path.append(.participantProfile)
                }
            }
            .padding()
            
        case .waiting:
            ContentUnavailableView {
                Label("Aguardando a residência", systemImage: "house")
            } description: {
                Text("Seu convite foi aceito. A casa ou o perfil de quem convidou ainda não está disponível.")
            } actions: {
                Button("Verificar novamente") {
                    refreshID = UUID()
                }
            }
            
        case .failed(let message):
            ContentUnavailableView {
                Label("Não foi possível abrir a residência", systemImage: "house")
            } description: {
                Text(message)
            } actions: {
                Button("Tentar novamente") {
                    refreshID = UUID()
                }
            }
        }
    }
    
    private func profile(for role: HouseholdRole) -> some View {
        CreateProfileView(
            draftStore: draftStore,
            continueTitle: role == .owner
            ? "Adicionar membros"
            : "Entrar na residência"
        ) { _, _ in
            guard !isSubmitting else { return }
            isSubmitting = true
            
            Task {
                await submitProfile(for: role)
            }
        }
        .disabled(isSubmitting)
        .navigationBarBackButtonHidden(isSubmitting)
        .overlay {
            if isSubmitting {
                ProgressView("Salvando perfil…")
                    .padding()
                    .background(.regularMaterial, in: .rect(cornerRadius: 12))
            }
        }
    }
    
    @MainActor
    private func restore() async {
        do {
            guard let context = try await resolver.currentContext() else {
                try Task.checkCancellation()
                entry = .host
                return
            }
            
            async let houseRead = households.fetchHousehold(in: context)
            async let residentRead = residents.fetchCurrentResident(in: context)

            let (household, resident) = try await (houseRead, residentRead)
            try Task.checkCancellation()
            
            if let household, let resident, resident.householdID == household.id {
                onFinish(
                    .home,
                    HouseholdSetupResult(
                        role: context.database.databaseScope == .private
                            ? .owner
                            : .participant,
                        context: context,
                        household: household,
                        resident: resident
                    )
                )
                return
            }
            
            if context.database.databaseScope == .private {
                // O host já iniciou a configuração e pode retomá-la no perfil.
                entry = .host
                path = [.tasksIntro, .resultsIntro, .ownerProfile]
                return
            }
            
            guard let household else {
                entry = .waiting
                return
            }
            
            // O ID do administrador aponta para o perfil Leaf de quem convidou.
            let admin: CKRecord
            do {
                admin = try await context.database.record(
                    for: household.adminResidentID
                )
            } catch let error as CKError where error.code == .unknownItem {
                try Task.checkCancellation()
                entry = .waiting
                return
            }
            
            try Task.checkCancellation()
            
            guard let name = admin["name"] as? String,
                  let avatar = admin["avatar"] as? String,
                  let face = Face(rawValue: avatar) else {
                entry = .failed("O perfil de quem convidou está incompleto.")
                return
            }
            
            entry = .guest(name: name, face: face)
        } catch {
            guard !Task.isCancelled else { return }
            entry = .failed(error.leafMessage)
        }
    }
    
    @MainActor
    private func submitProfile(for role: HouseholdRole) async {
        defer { isSubmitting = false }
        
        do {
            guard var draft = draftStore.load(), draft.resident.isComplete else {
                submissionError = "Preencha o nome e escolha uma carinha."
                return
            }
            
            if role == .owner {
                let name = draft.householdName?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                
                if name.isEmpty {
                    draft.householdName = "Minha residência"
                    draftStore.save(draft)
                }
                
                try await tasks.createHousehold()
            }
            
            let status = try await coordinator.resume()
            try Task.checkCancellation()
            
            switch status {
            case .completed(let result):
                guard result.role == role else {
                    path = []
                    refreshID = UUID()
                    return
                }
                
                if result.role == .owner {
                    // Se voltou de "Adicione Membros" e editou o perfil,
                    // resume() recupera o residente que já existe.
                    var profile = result.resident
                    
                    if profile.name != draft.resident.name ||
                        profile.avatar != draft.resident.avatar ||
                        profile.color != draft.resident.color {
                        profile = try await residents.updateCurrentResident(
                            draft: draft.resident,
                            in: result.context
                        )
                    }
                    
                    setupResult = HouseholdSetupResult(
                        role: result.role,
                        context: result.context,
                        household: result.household,
                        resident: profile
                    )
                    path.append(.addMembers)
                } else {
                    onFinish(.tasks, result)
                }
                
            case .waitingForOwner:
                path = []
                entry = .waiting
                
            case .needsInput:
                submissionError = "Ainda faltam dados para concluir o perfil ou a residência."
                
            case .noHousehold:
                submissionError = "A residência não está disponível nesta conta do iCloud."
            }
        } catch {
            guard !Task.isCancelled else { return }
            submissionError = error.leafMessage
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/View/ResultsOnboardingIntro.swift\ ⁠
⁠ swift
//
//  ResultsOnboardingIntro.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 08/12/26.
//

import SwiftUI

/// The introduction of the results, the second onboarding step.
struct ResultsOnboardingIntro: View {
    
    /// Called when the user continues.
    let onResults: () -> Void
    
    /// The text and the continue button.
    var body: some View {
        ZStack {
            Color.appBg
                .ignoresSafeArea()
            
            VStack(spacing: 24) {
                Spacer()

                Text("Visualize seu resultado")
                    .font(AppFont.largeTitle)

                Spacer()

                Image("ChartImage")
                    .resizable()
                    .scaledToFit()
                    .accessibilityHidden(true)

                Spacer()

                Text("Veja as tarefas concluídas e quais ainda precisam ser feitas.")
                    .font(AppFont.title2)

                Spacer()

                ComponentButton(textButton: "Comece a usar") {
                    onResults()
                }
            }
            .multilineTextAlignment(.center)
            .padding()
        }
    }
}

#Preview {
    ResultsOnboardingIntro(onResults: {})
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/View/OnboardingAnimation.swift\ ⁠
⁠ swift
//
//  Onboarding2.swift
//  Leaf
//
//  Created by Sarah Freitas on 08/12/26.
//

import SwiftUI

/// The second onboarding screen, which presents task creation with a looping animation.
struct OnboardingAnimation: View {
    
    /// Called when the user taps the button to continue to profile creation.
    let onCreateProfile: () -> Void
    
    /// Toggled to replay the animation, every 7.2 seconds while the screen is visible.
    @State private var trigger = false
    
    /// The animated post-its.
    var body: some View {
        ZStack {
            Color.appBg
                .ignoresSafeArea()
            
            VStack {
                
                Spacer()
                
                Text("Crie Tarefas")
                    .font(AppFont.largeTitle)
                    .multilineTextAlignment(.center)
                    .padding(.top)
                
                VStack(spacing: 24) {
                    
                    Spacer()
                    
                    OnBoardingView(trigger: $trigger) {
                        OnBoardingItem(symbol: "Pet", background: Color("postItPink"))
                        OnBoardingItem(symbol: "Cleaning", background: Color("postItBlue"))
                        OnBoardingItem(symbol: "Dishes", background: Color("postItYellow"))
                        OnBoardingItem(symbol: "Plants", background: Color("postItGreen"))
                        OnBoardingItem(symbol: "Market", background: Color("AccentColor"))
                        OnBoardingItem(symbol: "Pet", background: Color("postItPurple"))
                        OnBoardingItem(symbol: "Cooking", background: Color("postItOrange"))
                    }
                    
                    Spacer()
                    
                    Text("Atribua \(Text("responsáveis").foregroundStyle(.accent).bold()) e\ne organize as demandas")
                        .font(AppFont.title2)
                        .multilineTextAlignment(.center)
                    
                    Spacer()
                    
                    ComponentButton(textButton: "Continuar") {
                        onCreateProfile()
                    }
                }
                .padding()
                .task {
                    try? await Task.sleep(for: .milliseconds(150))
                    trigger.toggle()
                    
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(7.2))
                        trigger.toggle()
                    }
                }
            }
        }
    }
}
#Preview {
    OnboardingAnimation(onCreateProfile: {})
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/Onboarding/View/OnboardingView.swift\ ⁠
⁠ swift
//
//  OnBoardingView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI

/// A keyframe animation of seven items that turn from triangles into circles and rotate around a center.
///
/// Declare the items with ``OnBoardingBuilder``, which requires exactly seven:
///
/// ```swift
/// OnBoardingView(trigger: $trigger) {
///     OnBoardingItem(symbol: "Pet", background: .pink)
///     // Six more items.
/// }
/// ```
struct OnBoardingView: View {
    /// Toggle to play the animation once.
    @Binding var trigger: Bool
    @State private var viewModel: OnBoardingViewModel
    private let autoStart: Bool
    private let loop: Bool
    private let loopInterval: Duration

    /// Creates the animation.
    ///
    /// - Parameters:
    ///   - trigger: A binding that plays the animation each time its value changes.
    ///   - autoStart: Whether the animation starts on its own when the view appears.
    ///   - loop: Whether the animation repeats after `loopInterval`. Only applies with `autoStart`.
    ///   - loopInterval: The time between two plays of the animation.
    ///   - items: The seven items to animate.
    init(
        trigger: Binding<Bool> = .constant(false),
        autoStart: Bool = true,
        loop: Bool = true,
        loopInterval: Duration = .seconds(7.2),
        @OnBoardingBuilder items: () -> [OnBoardingItem]
    ) {
        self._trigger = trigger
        self.autoStart = autoStart
        self.loop = loop
        self.loopInterval = loopInterval
        _viewModel = State(
            initialValue: OnBoardingViewModel(
                items: items(),
                trigger: trigger.wrappedValue
            )
        )
    }

    /// The animation and the text.
    var body: some View {
        KeyframeAnimator(initialValue: CGFloat.zero, trigger: viewModel.trigger) { mainRotation in
            KeyframeAnimator(initialValue: OnBoardingKeyframe(), trigger: viewModel.trigger) { frame in
                animationView(frame: frame, mainRotation: mainRotation)
            } keyframes: { _ in
                viewModel.itemKeyframes()
            }
        } keyframes: { _ in
            viewModel.mainRotationKeyframes()
        }
        .frame(width: 300, height: 300)
        .task(id: autoStart) {
            guard autoStart else { return }

            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            viewModel.trigger.toggle()
            trigger = viewModel.trigger

            guard loop else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: loopInterval)
                guard !Task.isCancelled else { return }
                viewModel.trigger.toggle()
                trigger = viewModel.trigger
            }
        }
        .onChange(of: trigger) { _, newValue in
            viewModel.trigger = newValue
        }
    }

    @ViewBuilder
    /// Draws every item for the current frame, rotated by the main rotation.
    private func animationView(frame: OnBoardingKeyframe, mainRotation: CGFloat) -> some View {
        ZStack {
            ForEach(viewModel.items) { item in
                itemView(mainRotation: mainRotation, item: item, frame: frame)
            }
        }
        .compositingGroup()
        .rotationEffect(.degrees(mainRotation))
    }

    @ViewBuilder
    /// Draws one item: its shape, its icon, and the transforms computed by ``OnBoardingViewModel/metrics(for:frame:)``.
    private func itemView(
        mainRotation: CGFloat,
        item: OnBoardingItem,
        frame: OnBoardingKeyframe
    ) -> some View {
        let metrics = viewModel.metrics(for: item, frame: frame)

        TriangleToCircle(progress: metrics.shapeProgress)
            .fill(item.background)
            .frame(width: metrics.itemSize, height: metrics.itemSize)
            .scaleEffect(x: 1 + (2 * metrics.stretchProgress))
            .overlay(alignment: .bottom) {
                Image(item.symbol)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .foregroundStyle(item.tint)
                    .rotationEffect(.degrees(-mainRotation))
                    .scaleEffect(min(metrics.itemSize / 50, 1))
                    .scaleEffect(1 + (1 - metrics.indexProgress))
                    .rotationEffect(.degrees(-metrics.angle))
                    .offset(y: -12 * (1 - metrics.shapeProgress))
                    .visualEffect { content, proxy in
                        let offset = -(metrics.itemSize - proxy.size.height) / 2
                        return content
                            .offset(y: offset * metrics.shapeProgress)
                    }
            }
            .compositingGroup()
            .offset(y: -90 * metrics.indexProgress)
            .rotationEffect(.degrees(metrics.angle))
            .offset(y: metrics.adjustmentOffset)
            .rotationEffect(.degrees(frame.rotation))
            .zIndex(metrics.isElevated ? 1000 : 1)
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/CreateProfile/Components/Face.swift\ ⁠
⁠ swift
//
//  Face.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import Foundation

/// The avatar illustrations a resident can choose.
///
/// The raw value is the name of the image asset and is the value stored in
/// ``ResidentProfile/avatar``.
enum Face: String, CaseIterable, Identifiable {
    /// Avatar 1, with the yellow post-it color.
    case avatar1 = "Avatar1"
    /// Avatar 2, with the purple post-it color.
    case avatar2 = "Avatar2"
    /// Avatar 3, with the green post-it color.
    case avatar3 = "Avatar3"
    /// Avatar 4, with the blue post-it color.
    case avatar4 = "Avatar4"
    /// Avatar 5, with the pink post-it color.
    case avatar5 = "Avatar5"
    /// Avatar 6, with the orange post-it color.
    case avatar6 = "Avatar6"
    /// Avatar 7, with the yellow post-it color.
    case avatar7 = "Avatar7"
    /// Avatar 8, with the purple post-it color.
    case avatar8 = "Avatar8"
    /// Avatar 9, with the green post-it color.
    case avatar9 = "Avatar9"
    /// Avatar 10, with the blue post-it color.
    case avatar10 = "Avatar10"
    /// Avatar 11, with the pink post-it color.
    case avatar11 = "Avatar11"
    /// Avatar 12, with the orange post-it color.
    case avatar12 = "Avatar12"
    /// Avatar 13, with the yellow post-it color.
    case avatar13 = "Avatar13"
    /// Avatar 14, with the purple post-it color.
    case avatar14 = "Avatar14"
    /// Avatar 15, with the green post-it color.
    case avatar15 = "Avatar15"
    /// Avatar 16, with the blue post-it color.
    case avatar16 = "Avatar16"
    /// Avatar 17, with the pink post-it color.
    case avatar17 = "Avatar17"
    /// Avatar 18, with the orange post-it color.
    case avatar18 = "Avatar18"
    /// Avatar 19, with the yellow post-it color.
    case avatar19 = "Avatar19"
    /// Avatar 20, with the purple post-it color.
    case avatar20 = "Avatar20"
    /// Avatar 21, with the green post-it color.
    case avatar21 = "Avatar21"
    /// Avatar 22, with the blue post-it color.
    case avatar22 = "Avatar22"
    /// Avatar 23, with the pink post-it color.
    case avatar23 = "Avatar23"
    /// Avatar 24, with the orange post-it color.
    case avatar24 = "Avatar24"
    /// Avatar 25, with the yellow post-it color.
    case avatar25 = "Avatar25"
    /// Avatar 26, with the purple post-it color.
    case avatar26 = "Avatar26"
    /// Avatar 27, with the green post-it color.
    case avatar27 = "Avatar27"
    /// Avatar 28, with the blue post-it color.
    case avatar28 = "Avatar28"
    /// Avatar 29, with the pink post-it color.
    case avatar29 = "Avatar29"
    /// Avatar 30, with the orange post-it color.
    case avatar30 = "Avatar30"

    /// The raw value, which identifies the avatar.
    var id: String { rawValue }
    /// The name of the image asset of the avatar.
    ///
    /// This is the Leafmoji, used on regular screens (profile, members, filters).
    var assetName: String { rawValue }

    /// The name of the post-it version of the avatar (the `PostItFaces` assets).
    ///
    /// Use it for the avatar drawn inside a post-it, such as the task cards. Avatar N
    /// matches PostItFaces N. The first asset is named `PostItFace 1` (singular);
    /// if you rename it to `PostItFaces 1` in the asset catalog, drop the special case.
    var postItAssetName: String {
        let number = (Face.allCases.firstIndex(of: self) ?? 0) + 1
        return number == 1 ? "PostItFace 1" : "PostItFaces \(number)"
    }

    /// The post-it asset name for a stored avatar value (for example `"Avatar5"`).
    ///
    /// Unknown values fall back to Avatar1, like ``ResidentProfile/face``.
    static func postItAssetName(forAvatar avatar: String) -> String {
        (Face(rawValue: avatar) ?? .avatar1).postItAssetName
    }

    /// The post-it color asset that matches the avatar's fixed color.
    ///
    /// This is the value stored in ``ResidentProfile/color``. The task cards on
    /// Home and Tasks read it, so a resident's tasks show the same color as
    /// their avatar.
    ///
    /// The avatars repeat six colors in this order: Avatar1 is yellow, Avatar2
    /// purple, Avatar3 green, Avatar4 blue, Avatar5 pink and Avatar6 orange,
    /// then Avatar7 is yellow again, and so on. If an avatar is added or
    /// recolored in the assets, update this table.
    var postItColor: String {
        let colors = [
            "postItYellow",
            "postItPurple",
            "postItGreen",
            "postItBlue",
            "postItPink",
            "postItOrange"
        ]

        let position = Face.allCases.firstIndex(of: self) ?? 0
        return colors[position % colors.count]
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/CreateProfile/Components/ProfilePhoto.swift\ ⁠
⁠ swift
//
//  ProfilePhoto.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//


import SwiftUI

/// A large preview of the chosen avatar on a circular background.
struct ProfilePhoto: View {
    @Environment(\.colorScheme) private var colorScheme

    /// The name of the avatar image asset.
    var imageName: String = "Avatar1"

    private var avatarBackground: Color {
        colorScheme == .dark ? Color.gray.opacity(0.35) : Color.gray.opacity(0.15)
    }

    /// The avatar on a circle.
    var body: some View {
        ZStack {
            Circle()
                .fill(avatarBackground)
                .frame(width: 280, height: 280)

            Image(imageName)
                .resizable()
                .scaledToFit()
                .frame(width: 200, height: 200)
        }
    }
}

#Preview {
    ProfilePhoto()
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/CreateProfile/Components/FaceOptions.swift\ ⁠
⁠ swift
//
//  FaceOptions.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI

/// A paged grid of avatars, with page indicators, for choosing a ``Face``.
///
/// Each page shows ten avatars in two rows of five.
struct FaceOptions: View {
    @Environment(\.colorScheme) private var colorScheme
    /// The selected avatar.
    @Binding var selectedFace: Face
    @State private var currentPage: Int? = 0

    /// Five columns. The small gap lets each avatar fill almost the whole cell, which
    /// matches the size of the avatars in the prototype.
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 5)
    private let facesPerPage = 10

    /// All avatars, split into pages.
    private var pages: [[Face]] {
        stride(from: 0, to: Face.allCases.count, by: facesPerPage).map {
            Array(Face.allCases[$0..<min($0 + facesPerPage, Face.allCases.count)])
        }
    }

    /// The pages of avatars and the page indicators.
    var body: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(pages.indices, id: \.self) { index in
                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(pages[index]) { face in
                                faceButton(face)
                            }
                        }
                        // Room for the selection outline, which extends past the avatar,
                        // so the scroll view does not clip it.
                        .padding(4)
                        .containerRelativeFrame(.horizontal)
                        .id(index)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $currentPage)
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)

            if pages.count > 1 {
                pageDots
            }
        }
    }

    /// A button that selects an avatar and outlines it when selected.
    ///
    /// The avatar fills the whole cell (no inner padding) and the outline is drawn a few
    /// points outside it, as in the prototype.
    private func faceButton(_ face: Face) -> some View {
        let isSelected = selectedFace == face

        return Button {
            selectedFace = face
        } label: {
            Image(face.assetName)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color("AccentColor"), lineWidth: 2)
                            .padding(-3)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .animation(.easeInOut(duration: 0.2), value: selectedFace)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(face.assetName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The page indicators, highlighting the visible page.
    private var pageDots: some View {
        HStack(spacing: 6) {
            ForEach(pages.indices, id: \.self) { index in
                Circle()
                    .fill(
                        index == (currentPage ?? 0)
                            ? Color("AccentColor")
                            : (colorScheme == .dark ? Color.gray.opacity(0.35) : Color.gray.opacity(0.15))
                    )
                    .frame(width: 8, height: 8)
                    .animation(.easeInOut(duration: 0.2), value: currentPage)
            }
        }
    }
}

#Preview("Como no protótipo") {
    // Avatar 3 selected and 16 pt of horizontal margin, like the profile screen.
    FaceOptions(selectedFace: .constant(.avatar3))
        .padding(.horizontal, 16)
}

#Preview("Escuro") {
    FaceOptions(selectedFace: .constant(.avatar3))
        .padding(.horizontal, 16)
        .preferredColorScheme(.dark)
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/CreateProfile/View/CreateProfileView.swift\ ⁠
⁠ swift
//
//  CreateProfileView.swift
//  Leaf
//
//  Created by Isabella Avelina on 06/12/26.
//

import SwiftUI

/// The onboarding screen where the user chooses a name and an avatar.
///
/// The profile is saved in the onboarding draft and in `AppStorage`. When the
/// screen appears, it restores a profile typed earlier.
struct CreateProfileView: View {
    
    /// The title of the button that continues to the next step.
    let continueTitle: String

    /// Called with the trimmed name and the chosen avatar when the user continues.
    let onAddMembers: (_ name: String, _ face: Face) -> Void
    private let draftStore: any OnboardingDraftStoring
    
    /// The last profile name saved on this device.
    @AppStorage("userProfileName") private var savedName = ""
    /// The raw value of the last avatar saved on this device.
    @AppStorage("userProfileAvatar") private var savedAvatar = Face.avatar1.rawValue

    @State private var selectedFace: Face = .avatar1
    @State private var name = ""

    /// Creates the profile screen.
    ///
    /// - Parameters:
    ///   - draftStore: Where the profile is kept until the household exists.
    ///   - onAddMembers: Called when the user continues to the next step.
    init(
        draftStore: any OnboardingDraftStoring = UserDefaultsOnboardingDraftStore(),
        continueTitle: String = "Adicionar membros",
        onAddMembers: @escaping (_ name: String, _ face: Face) -> Void
    ) {
        self.draftStore = draftStore
        self.continueTitle = continueTitle
        self.onAddMembers = onAddMembers
    }

    /// The name to save: trimmed, with single spaces between words.
    private var trimmedName: String {
        ResidentNameValidator.normalized(name)
    }

    /// The reason why the name can't be saved, or `nil` if it is valid.
    ///
    /// The continue button is disabled while there is an issue. See ``ResidentNameValidator``.
    private var nameIssue: TextValidationIssue? {
        ResidentNameValidator.issue(in: name)
    }

    /// The profile form.
    var body: some View {

        VStack(alignment: .leading, spacing: 0) {

            VStack(alignment: .leading, spacing: 8) {

                Text("Faça seu perfil")
                    .font(.custom("Grandstander-ExtraBold", size: 30))
                    .foregroundStyle(.primary)

                Text("Escolha um nome e um Leafmoji para você.")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
            .background(Color("appBg"))
            .zIndex(1)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {

                    ProfilePhoto(imageName: selectedFace.assetName)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 16)

                    VStack(alignment: .leading, spacing: 20) {

                        Text("Escolha um Leafmoji")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.primary)

                        FaceOptions(selectedFace: $selectedFace)
                    }
                    .padding(.top, 38)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Nome")
                            .font(.custom("RedondPro-Bold", size: 16))
                            .foregroundStyle(.primary)

                        TextField(
                            "",
                            text: $name,
                            prompt: Text("Seu nome")
                                .font(.custom("RedondPro-Regular", size: 15))
                                .foregroundStyle(Color.gray.opacity(0.6))
                        )
                        .font(.custom("RedondPro-Regular", size: 15))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16)
                        .frame(height: 52)
                        .background(Color("BgLabel"))
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .onChange(of: name) { _, newValue in
                            let clean = ResidentNameValidator.sanitize(newValue)
                            if clean != newValue {
                                name = clean
                            }
                        }

                        HStack(alignment: .firstTextBaseline) {
                            if !name.isEmpty, let nameIssue {
                                Text(nameIssue.message)
                                    .foregroundStyle(.red)
                            }

                            Spacer(minLength: 8)

                            Text("\(name.count)/\(ResidentNameValidator.maxLength)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .font(.custom("RedondPro-Regular", size: 13))
                        .padding(.horizontal, 4)
                        .accessibilityElement(children: .combine)
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 20)
                }
            }
            .clipped()
            .scrollDismissesKeyboard(.interactively)

            ComponentButton(
                textButton: continueTitle
            ) {
                saveProfileAndContinue()
            }
            .disabled(nameIssue != nil)
            .opacity(nameIssue != nil ? 0.5 : 1.0)
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
            .background(Color("appBg"))
            .zIndex(1)

        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 20)
        .background(Color("appBg"))
        .onAppear {
            loadInitialProfile()
        }
    }

    /// Fills the form from the draft, or from `AppStorage` when the draft has no value.
    private func loadInitialProfile() {
        if let draft = draftStore.load() {
            if !draft.profileName.isEmpty {
                name = draft.profileName
            } else if !savedName.isEmpty {
                name = savedName
            }

            if draft.resident.avatar != nil {
                selectedFace = draft.profileFace
            } else if let existingFace = Face(rawValue: savedAvatar) {
                selectedFace = existingFace
            }
        } else {
            if !savedName.isEmpty {
                name = savedName
            }
            if let existingFace = Face(rawValue: savedAvatar) {
                selectedFace = existingFace
            }
        }
    }

    /// Saves the profile and calls ``onAddMembers``.
    ///
    /// Does nothing while the name breaks a rule of ``ResidentNameValidator``.
    private func saveProfileAndContinue() {
        guard nameIssue == nil else { return }

        savedName = trimmedName
        savedAvatar = selectedFace.rawValue

        var draft = draftStore.load() ?? OnboardingDraft()
        draft.profileName = trimmedName
        // Also sets the resident color from the avatar (see `Face.postItColor`).
        draft.profileFace = selectedFace

        draftStore.save(draft)
        onAddMembers(trimmedName, selectedFace)
    }
}

#Preview {
    CreateProfileView { _, _ in }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Features/CreateProfile/View/ProfileFormView.swift\ ⁠
⁠ swift
//
//  ProfileFormView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 10/12/26.
//

import SwiftUI

/// The profile form: title, avatar preview, avatar options, name field and button.
///
/// Shared by ``CreateProfileView`` (onboarding) and ``EditProfileView`` (edit
/// the profile later), so both screens look the same. It only shows the values
/// it receives; saving is up to the screen that uses it.
struct ProfileFormView: View {

    /// The large title.
    let title: String
    /// The line below the title.
    let subtitle: String
    /// The title of the button at the bottom.
    let buttonTitle: String
    /// Disables the button, for example while the profile is being saved.
    var isBusy = false
    /// The name being typed.
    @Binding var name: String
    /// The chosen avatar.
    @Binding var face: Face
    /// Called when the user taps the button with a non-empty name.
    let onSubmit: () -> Void

    /// The typed name without surrounding whitespace.
    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSubmitDisabled: Bool {
        trimmedName.isEmpty || isBusy
    }

    /// The title, the avatar, the name field and the button.
    var body: some View {

        VStack(alignment: .leading, spacing: 0) {

            VStack(alignment: .leading, spacing: 8) {

                Text(title)
                    .font(.custom("Grandstander-ExtraBold", size: 30))
                    .foregroundStyle(.primary)

                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
            .background(Color("appBg"))
            .zIndex(1)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {

                    ProfilePhoto(imageName: face.assetName)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 16)

                    VStack(alignment: .leading, spacing: 20) {

                        Text("Escolha um Leafmoji")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.primary)

                        FaceOptions(selectedFace: $face)
                    }
                    .padding(.top, 38)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Nome")
                            .font(.custom("RedondPro-Bold", size: 16))
                            .foregroundStyle(.primary)

                        TextField(
                            "",
                            text: $name,
                            prompt: Text("Seu nome")
                                .font(.custom("RedondPro-Regular", size: 15))
                                .foregroundStyle(Color.gray.opacity(0.6))
                        )
                        .font(.custom("RedondPro-Regular", size: 15))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16)
                        .frame(height: 52)
                        .background(Color("BgLabel"))
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                    }
                    .padding(.top, 12)
                    .padding(.bottom, 20)
                }
            }
            .clipped()
            .scrollDismissesKeyboard(.interactively)

            ComponentButton(textButton: buttonTitle) {
                guard !trimmedName.isEmpty else { return }
                onSubmit()
            }
            .disabled(isSubmitDisabled)
            .opacity(isSubmitDisabled ? 0.5 : 1.0)
            .frame(maxWidth: .infinity)
            .padding(.top, 12)
            .background(Color("appBg"))
            .zIndex(1)

        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 20)
        .background(Color("appBg"))
    }
}

#Preview {
    @Previewable @State var name = "Mirella"
    @Previewable @State var face = Face.avatar3

    ProfileFormView(
        title: "Edite o seu perfil",
        subtitle: "Escolha um nome e um Leafmoji para você.",
        buttonTitle: "Salvar",
        name: $name,
        face: $face,
        onSubmit: {}
    )
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/Extensions/Notification+Household.swift\ ⁠
⁠ swift
//
//  Notification+Household.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 03/12/26.
//

import Foundation

/// Notifications posted by Leaf to coordinate household data refreshes.
extension Notification.Name {
    /// Posted when the household data in CloudKit may have changed.
    ///
    /// ``AppDelegate`` posts it when a household database subscription delivers a
    /// remote notification, and ``SceneDelegate`` posts it after accepting a
    /// household invitation. Screens that show household data observe it to reload.
    static let householdDatabaseDidChange = Notification.Name("householdDatabaseDidChange")
    
    /// Posted after the household was deleted, so the app returns to onboarding.
    static let householdWasDeleted = Notification.Name("householdWasDeleted")
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/WelcomeView.swift\ ⁠
⁠ swift
//
//  ContentView.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI

/// The welcome screen that leads to onboarding.
struct WelcomeView: View {
    
    /// Called when the user taps the button to start onboarding.
    let onOnboarding2: () -> Void
    
    /// The welcome text and the start button.
    var body: some View {
        ZStack {
            Color.appBg
                .ignoresSafeArea()
            
            VStack {
                Spacer()
                
                Text("Bem vindo(a)\nao Leaf")
                    .font(AppFont.largeTitle)
                    .multilineTextAlignment(.center)
                
                Spacer()
                
                Image ("AntLeaf")
                
                Spacer()
                
                Text("Dividir \(Text("tarefas").foregroundStyle(.accent).bold()) as\ntorna mais leves!")
                    .font(AppFont.title2)
                    .multilineTextAlignment(.center)
                
                Spacer()
                
                ComponentButton(textButton: "O que o app faz?") {
                    onOnboarding2()
                }
            }
            .padding()
        }
    }
}

#Preview {
    WelcomeView(onOnboarding2: {})
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/LeafApp.swift\ ⁠
⁠ swift
//
//  LeafApp.swift
//  Leaf
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import SwiftUI
import CloudKit

@main
struct LeafApp: App {
    
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            AppRootView()
                .task {
                    let container = CKContainer.default()
                    print("Bundle:", Bundle.main.bundleIdentifier ?? "-")
                    print("Container:", container.containerIdentifier ?? "-")
                    do {
                        print("Status:", try await container.accountStatus().rawValue) // 1 = ok
                        print("User:", try await container.userRecordID().recordName)
                    } catch {
                        print("Erro:", error)
                    }
                }
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./Leaf/AppRootView.swift\ ⁠
⁠ swift
//
//  AppRootView.swift
//  Leaf
//
//  Created by João Cláudio dos Santos Souza on 07/12/26.
//

import CloudKit
import SwiftUI

extension EnvironmentValues {
    /// The household setup result of the signed-in account, once onboarding is complete.
    ///
    /// Views read it with `@Environment(\.leafHousehold)` to get the household, the resident and the CloudKit context.
    @Entry var leafHousehold: HouseholdSetupResult? = nil
}

/// The root of the app.
///
/// Shows onboarding until the household is set up, then the main tabs. It also accepts household invitations received through the share link.
struct AppRootView: View {
    
    @State private var inbox = HouseholdInvitationInbox.shared
    @State private var selectedTab: MainTab = .home
    @State private var household: HouseholdSetupResult?
    @State private var flowID = UUID()
    
    @State private var invitationError: String?
    @State private var retryID = UUID()
    @Environment(\.scenePhase) private var scenePhase
    
    private let repository = CloudKitTaskRepository()
    
    private var showsMain: Bool {
        household != nil
    }
    
    private struct AcceptanceID: Hashable {
        /// The invitation being accepted, or `nil` when there is none.
        let invitationID: UUID?
        /// Changes on each retry so the acceptance task restarts.
        let retryID: UUID
    }
    
    /// The onboarding flow, the invitation states or the main tabs.
    var body: some View {
        Group {
            if inbox.pending != nil {
                if let invitationError {
                    ContentUnavailableView {
                        Label("Não foi possível entrar na residência",
                              systemImage: "person.2.slash")
                    } description: {
                        Text(invitationError)
                    } actions: {
                        Button("Tentar novamente") {
                            self.invitationError = nil
                            retryID = UUID()
                        }
                        
                        Button("Voltar", role: .cancel) {
                            if let invitation = inbox.pending {
                                inbox.clear(id: invitation.id)
                            }
                            self.invitationError = nil
                        }
                    }
                } else {
                    ProgressView("Aceitando convite…")
                }
            } else if let household {
                MainTabView(selectedTab: $selectedTab)
                    .environment(\.leafHousehold, household)
            } else {
                OnboardingFlowView { tab, result in
                    selectedTab = tab
                    household = result
                }
                .id(flowID)
            }
        }
        .task(id: AcceptanceID(
            invitationID: inbox.pending?.id,
            retryID: retryID
        )) {
            guard let invitation = inbox.pending else { return }
            await accept(invitation)
        }
        .task(id: showsMain) {
            guard showsMain else { return }
            await NotificationPermission.requestIfNeeded()
            await TaskNotificationService.shared.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && showsMain {
                TaskNotificationService.shared.refreshInBackground()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            retryID = UUID()
            invitationError = nil
            selectedTab = .home
            household = nil
            flowID = UUID()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .householdWasDeleted)
        ) { _ in
            selectedTab = .home
            household = nil
            flowID = UUID()
        }
    }
    
    @MainActor
    private func accept(_ invitation: HouseholdInvitationInbox.Invitation) async {
        invitationError = nil
        
        do {
            try await repository.acceptHouseholdInvitation(invitation.metadata)
            try Task.checkCancellation()
            
            guard inbox.pending?.id == invitation.id else { return }
            
            household = nil
            flowID = UUID()
            inbox.clear(id: invitation.id)
            
            NotificationCenter.default.post(
                name: .householdDatabaseDidChange,
                object: nil
            )
        } catch {
            guard !Task.isCancelled, inbox.pending?.id == invitation.id else {
                return
            }

            invitationError = error.leafMessage
        }
    }
}

#Preview {
    AppRootView()
}
 ⁠

---

### Arquivo: \⁠ ./ChartsTests/ChartsTests.swift\ ⁠
⁠ swift
//
//  ChartsTests.swift
//  ChartsTests
//
//  Created by Tais Akemi Kawaguti on 26/11/26.
//

import Testing

struct ChartsTests {

    @Test func example() async throws {
        // Write your test here and use APIs like `#expect(...)` to check expected conditions.
        // Swift Testing Documentation
        // https://developer.apple.com/documentation/testing
    }

}
 ⁠

---

### Arquivo: \⁠ ./LeafUITests/LeafUITests.swift\ ⁠
⁠ swift
//
//  LeafUITests.swift
//  LeafUITests
//
//  Created by Tais Akemi Kawaguti on 02/12/26.
//

import XCTest

final class LeafUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testExample() throws {
        // UI tests must launch the application that they test.
        let app = XCUIApplication()
        app.launch()

        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // XCUIAutomation Documentation
        // https://developer.apple.com/documentation/xcuiautomation
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/HouseholdSetupCoordinatorTests.swift\ ⁠
⁠ swift
//
//  HouseholdSetupCoordinatorTests.swift
//  LeafTests
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Testing
import CloudKit
import Foundation
@testable import Leaf

// MARK: - Fakes

/// Behaves like `CloudKitHouseholdRepository`: creating twice keeps the first record.
@MainActor
private final class FakeHouseholdRepository: HouseholdRepositoryProtocol {
    
    func removeResident(_ resident: Leaf.ResidentProfile, from household: Leaf.HouseholdInfo, in context: Leaf.HouseholdContext) async throws {
    }
    
    private(set) var stored: HouseholdInfo?
    private(set) var createCalls = 0
    private(set) var lastAdminResidentID: CKRecord.ID?

    init(stored: HouseholdInfo? = nil) {
        self.stored = stored
    }

    func fetchHousehold(in context: HouseholdContext) async throws -> HouseholdInfo? {
        stored
    }

    func getOrCreateHousehold(
        name: String,
        timeZone: TimeZone,
        adminResidentID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> HouseholdInfo {
        if let stored {
            return stored
        }

        createCalls += 1
        lastAdminResidentID = adminResidentID

        let info = HouseholdInfo(
            id: CKRecord.ID(recordName: "household", zoneID: context.zoneID),
            name: name,
            createdAt: Date(),
            adminResidentID: adminResidentID,
            timeZoneIdentifier: timeZone.identifier
        )
        stored = info
        return info
    }
    
    func deleteHousehold(
        _ household: HouseholdInfo,
        in context: HouseholdContext
    ) async throws {
        guard stored?.id == household.id, household.id.zoneID == context.zoneID else {
            throw HouseholdRepositoryError.recordNotFound(household.id)
        }

        stored = nil
    }
}

/// Behaves like `CloudKitResidentRepository` for a single account.
@MainActor
private final class FakeResidentRepository: ResidentRepositoryProtocol {
    let accountRecordName: String
    private(set) var stored: ResidentProfile?
    private(set) var createCalls = 0

    init(accountRecordName: String, stored: ResidentProfile? = nil) {
        self.accountRecordName = accountRecordName
        self.stored = stored
    }

    func currentResidentRecordID(in context: HouseholdContext) async throws -> CKRecord.ID {
        CKRecord.ID(recordName: "resident-\(accountRecordName)", zoneID: context.zoneID)
    }

    func getOrCreateCurrentResident(
        draft: ResidentDraft,
        householdID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> ResidentProfile {
        if let stored {
            return stored
        }

        guard draft.isComplete,
              let name = draft.name,
              let color = draft.color,
              let avatar = draft.avatar else {
            throw HouseholdRepositoryError.missingRequiredProfileFields
        }

        createCalls += 1

        let profile = ResidentProfile(
            id: CKRecord.ID(recordName: "resident-\(accountRecordName)", zoneID: context.zoneID),
            name: name,
            color: color,
            avatar: avatar,
            accountRecordName: accountRecordName,
            householdID: householdID
        )
        stored = profile
        return profile
    }

    func fetchCurrentResident(in context: HouseholdContext) async throws -> ResidentProfile? {
        stored
    }

    func updateCurrentResident(
        draft: ResidentDraft,
        in context: HouseholdContext
    ) async throws -> ResidentProfile {
        let recordID = try await currentResidentRecordID(in: context)
        throw HouseholdRepositoryError.recordNotFound(recordID)
    }

    func fetchResidents(
        householdID: CKRecord.ID,
        cursor: CKQueryOperation.Cursor?,
        limit: Int?,
        in context: HouseholdContext
    ) async throws -> ResidentPage {
        ResidentPage(residents: stored.map { [$0] } ?? [], nextCursor: nil)
    }
}

private struct FakeContextResolver: HouseholdContextResolving {
    let context: HouseholdContext?

    func currentContext() async throws -> HouseholdContext? {
        context
    }
}

// MARK: - Tests

@MainActor
@Suite("Household setup coordinator")
struct HouseholdSetupCoordinatorTests {

    private let zoneID = CKRecordZone.ID(zoneName: "Household", ownerName: CKCurrentUserDefaultName)

    private var ownerContext: HouseholdContext {
        HouseholdContext(database: CKContainer.default().privateCloudDatabase, zoneID: zoneID)
    }

    private var participantContext: HouseholdContext {
        HouseholdContext(
            database: CKContainer.default().sharedCloudDatabase,
            zoneID: CKRecordZone.ID(zoneName: "Household", ownerName: "owner-account")
        )
    }

    private let completeDraft = OnboardingDraft(
        resident: ResidentDraft(name: "Ana", color: "green", avatar: "Avatar1"),
        householdName: "Casa da Ana",
        timeZoneIdentifier: "America/Sao_Paulo"
    )

    private func makeStore() -> UserDefaultsOnboardingDraftStore {
        UserDefaultsOnboardingDraftStore(suiteName: "leaf.tests.\(UUID().uuidString)")
    }

    private func makeCoordinator(
        context: HouseholdContext?,
        households: FakeHouseholdRepository,
        residents: FakeResidentRepository,
        store: UserDefaultsOnboardingDraftStore
    ) -> HouseholdSetupCoordinator {
        HouseholdSetupCoordinator(
            contextResolver: FakeContextResolver(context: context),
            households: households,
            residents: residents,
            draftStore: store
        )
    }

    // MARK: Owner

    @Test("Without a household zone there is nothing to set up")
    func noZone() async throws {
        let coordinator = makeCoordinator(
            context: nil,
            households: FakeHouseholdRepository(),
            residents: FakeResidentRepository(accountRecordName: "account-ana"),
            store: makeStore()
        )

        #expect(try await coordinator.resume() == .noHousehold)
    }

    @Test("The owner gets a household whose administrator is the owner's resident")
    func ownerCompletesSetup() async throws {
        let households = FakeHouseholdRepository()
        let residents = FakeResidentRepository(accountRecordName: "account-ana")
        let store = makeStore()
        store.save(completeDraft)
        let coordinator = makeCoordinator(
            context: ownerContext, households: households, residents: residents, store: store
        )

        let status = try await coordinator.resume()

        guard case .completed(let result) = status else {
            Issue.record("Expected a completed setup, got \(status)")
            return
        }
        #expect(result.role == .owner)
        #expect(result.household.name == "Casa da Ana")
        #expect(result.household.timeZoneIdentifier == "America/Sao_Paulo")
        #expect(result.household.adminResidentID == result.resident.id)
        #expect(result.resident.householdID == result.household.id)
        #expect(store.load() == nil)
    }

    @Test("Repeating the setup keeps one household and one resident")
    func ownerRepeatIsIdempotent() async throws {
        let households = FakeHouseholdRepository()
        let residents = FakeResidentRepository(accountRecordName: "account-ana")
        let store = makeStore()
        store.save(completeDraft)
        let coordinator = makeCoordinator(
            context: ownerContext, households: households, residents: residents, store: store
        )

        _ = try await coordinator.resume()
        store.save(completeDraft)
        let second = try await coordinator.resume()

        #expect(households.createCalls == 1)
        #expect(residents.createCalls == 1)
        guard case .completed = second else {
            Issue.record("Expected a completed setup, got \(second)")
            return
        }
    }

    @Test("A zone without household and without draft asks for the profile and the household name")
    func ownerNeedsInput() async throws {
        let households = FakeHouseholdRepository()
        let residents = FakeResidentRepository(accountRecordName: "account-ana")
        let coordinator = makeCoordinator(
            context: ownerContext, households: households, residents: residents, store: makeStore()
        )

        let status = try await coordinator.resume()

        #expect(status == .needsInput([.profile, .householdName], role: .owner))
        #expect(households.createCalls == 0)
        #expect(residents.createCalls == 0)
    }

    @Test("A retry after a failed first attempt creates only the missing resident")
    func ownerRecoversWhenOnlyHouseholdExists() async throws {
        let adminID = CKRecord.ID(recordName: "resident-account-ana", zoneID: zoneID)
        let existingHousehold = HouseholdInfo(
            id: CKRecord.ID(recordName: "household", zoneID: zoneID),
            name: "Casa da Ana",
            createdAt: Date(),
            adminResidentID: adminID,
            timeZoneIdentifier: "America/Sao_Paulo"
        )
        let households = FakeHouseholdRepository(stored: existingHousehold)
        let residents = FakeResidentRepository(accountRecordName: "account-ana")
        let store = makeStore()
        store.save(completeDraft)
        let coordinator = makeCoordinator(
            context: ownerContext, households: households, residents: residents, store: store
        )

        let status = try await coordinator.resume()

        guard case .completed(let result) = status else {
            Issue.record("Expected a completed setup, got \(status)")
            return
        }
        #expect(result.household == existingHousehold)
        #expect(households.createCalls == 0)
        #expect(residents.createCalls == 1)
    }

    @Test("A retry creates only the household when the resident already exists")
    func ownerRecoversWhenOnlyResidentExists() async throws {
        let existingResident = ResidentProfile(
            id: CKRecord.ID(recordName: "resident-account-ana", zoneID: zoneID),
            name: "Ana",
            color: "green",
            avatar: "Avatar1",
            accountRecordName: "account-ana",
            householdID: CKRecord.ID(recordName: "household", zoneID: zoneID)
        )
        let households = FakeHouseholdRepository()
        let residents = FakeResidentRepository(accountRecordName: "account-ana", stored: existingResident)
        let store = makeStore()
        store.save(OnboardingDraft(householdName: "Casa da Ana", timeZoneIdentifier: "America/Sao_Paulo"))
        let coordinator = makeCoordinator(
            context: ownerContext, households: households, residents: residents, store: store
        )

        let status = try await coordinator.resume()

        guard case .completed(let result) = status else {
            Issue.record("Expected a completed setup, got \(status)")
            return
        }
        #expect(result.resident == existingResident)
        #expect(households.createCalls == 1)
        #expect(residents.createCalls == 0)
    }

    // MARK: Participant

    @Test("Opening the invitation before filling the profile keeps the participation and asks for the profile")
    func participantNeedsProfile() async throws {
        let household = HouseholdInfo(
            id: CKRecord.ID(recordName: "household", zoneID: participantContext.zoneID),
            name: "Casa da Ana",
            createdAt: Date(),
            adminResidentID: CKRecord.ID(recordName: "resident-account-ana", zoneID: participantContext.zoneID),
            timeZoneIdentifier: "America/Sao_Paulo"
        )
        let households = FakeHouseholdRepository(stored: household)
        let residents = FakeResidentRepository(accountRecordName: "account-bruno")
        let store = makeStore()
        let coordinator = makeCoordinator(
            context: participantContext, households: households, residents: residents, store: store
        )

        let first = try await coordinator.resume()
        #expect(first == .needsInput([.profile], role: .participant))
        #expect(residents.createCalls == 0)

        await coordinator.saveDraft(
            OnboardingDraft(resident: ResidentDraft(name: "Bruno", color: "blue", avatar: "Avatar2"))
        )
        let second = try await coordinator.resume()

        guard case .completed(let result) = second else {
            Issue.record("Expected a completed setup, got \(second)")
            return
        }
        #expect(result.role == .participant)
        #expect(result.resident.name == "Bruno")
        #expect(result.resident.accountRecordName == "account-bruno")
        #expect(result.resident.householdID == household.id)
        #expect(households.createCalls == 0)
    }

    @Test("A participant never creates the household")
    func participantWaitsForOwner() async throws {
        let households = FakeHouseholdRepository()
        let residents = FakeResidentRepository(accountRecordName: "account-bruno")
        let store = makeStore()
        store.save(OnboardingDraft(resident: ResidentDraft(name: "Bruno", color: "blue", avatar: "Avatar2")))
        let context = participantContext
        let coordinator = makeCoordinator(
            context: context, households: households, residents: residents, store: store
        )

        let status = try await coordinator.resume()

        #expect(status == .waitingForOwner(context: context))
        #expect(households.createCalls == 0)
        #expect(residents.createCalls == 0)
        #expect(store.load() != nil)
    }

    @Test("A participant with an existing profile recovers it from an empty draft")
    func participantRecoversExistingProfile() async throws {
        let zone = participantContext.zoneID
        let household = HouseholdInfo(
            id: CKRecord.ID(recordName: "household", zoneID: zone),
            name: "Casa da Ana",
            createdAt: Date(),
            adminResidentID: CKRecord.ID(recordName: "resident-account-ana", zoneID: zone),
            timeZoneIdentifier: "America/Sao_Paulo"
        )
        let existing = ResidentProfile(
            id: CKRecord.ID(recordName: "resident-account-bruno", zoneID: zone),
            name: "Bruno",
            color: "blue",
            avatar: "Avatar2",
            accountRecordName: "account-bruno",
            householdID: household.id
        )
        let coordinator = makeCoordinator(
            context: participantContext,
            households: FakeHouseholdRepository(stored: household),
            residents: FakeResidentRepository(accountRecordName: "account-bruno", stored: existing),
            store: makeStore()
        )

        let status = try await coordinator.resume()

        guard case .completed(let result) = status else {
            Issue.record("Expected a completed setup, got \(status)")
            return
        }
        #expect(result.resident == existing)
    }
}

@MainActor
@Suite("Onboarding draft")
struct OnboardingDraftTests {

    @Test("A saved draft is read back unchanged and can be cleared")
    func roundTrip() {
        let store = UserDefaultsOnboardingDraftStore(suiteName: "leaf.tests.\(UUID().uuidString)")
        let draft = OnboardingDraft(
            resident: ResidentDraft(name: "Ana", color: "green", avatar: "Avatar3"),
            householdName: "Casa",
            timeZoneIdentifier: "America/Sao_Paulo"
        )

        store.save(draft)
        #expect(store.load() == draft)

        store.clear()
        #expect(store.load() == nil)
    }

    @Test("A profile draft is complete only with name, color and avatar")
    func completeness() {
        #expect(ResidentDraft(name: "Ana", color: "green", avatar: "Avatar1").isComplete)
        #expect(!ResidentDraft(name: "  ", color: "green", avatar: "Avatar1").isComplete)
        #expect(!ResidentDraft(name: "Ana", color: nil, avatar: "Avatar1").isComplete)
        #expect(!ResidentDraft(name: "Ana", color: "green", avatar: "").isComplete)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/MembersViewModelTests.swift\ ⁠
⁠ swift
//
//  MembersViewModelTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//

import CloudKit
import Foundation
import Testing
@testable import Leaf

private final class FakeResidentRepository: ResidentRepositoryProtocol, @unchecked Sendable {
    var residentsToReturn: [ResidentProfile] = []
    var currentResident: ResidentProfile?
    var shouldThrowOnFetch = false

    func currentResidentRecordID(
        in context: HouseholdContext
    ) async throws -> CKRecord.ID {
        CKRecord.ID(recordName: "resident-test", zoneID: context.zoneID)
    }

    func getOrCreateCurrentResident(
        draft: ResidentDraft,
        householdID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> ResidentProfile {
        if let existing = currentResident {
            return existing
        }
        let created = ResidentProfile(
            id: CKRecord.ID(recordName: "resident-created", zoneID: context.zoneID),
            name: draft.name ?? "Residente",
            color: draft.color ?? "postItGreen",
            avatar: draft.avatar ?? Face.avatar1.assetName,
            accountRecordName: "_test_account",
            householdID: householdID
        )
        currentResident = created
        residentsToReturn.append(created)
        return created
    }

    func fetchCurrentResident(
        in context: HouseholdContext
    ) async throws -> ResidentProfile? {
        if shouldThrowOnFetch {
            throw URLError(.notConnectedToInternet)
        }
        return currentResident
    }

    func updateCurrentResident(
        draft: ResidentDraft,
        in context: HouseholdContext
    ) async throws -> ResidentProfile {
        guard var existing = currentResident else {
            throw URLError(.resourceUnavailable)
        }
        if let name = draft.name {
            existing = ResidentProfile(
                id: existing.id,
                name: name,
                color: draft.color ?? existing.color,
                avatar: draft.avatar ?? existing.avatar,
                accountRecordName: existing.accountRecordName,
                householdID: existing.householdID
            )
        }
        currentResident = existing
        return existing
    }

    func fetchResidents(
        householdID: CKRecord.ID,
        cursor: CKQueryOperation.Cursor?,
        limit: Int?,
        in context: HouseholdContext
    ) async throws -> ResidentPage {
        if shouldThrowOnFetch {
            throw URLError(.notConnectedToInternet)
        }
        return ResidentPage(residents: residentsToReturn, nextCursor: nil)
    }
}

// MARK: - Edit profile

@MainActor
private final class StubHouseholdRepository: HouseholdRepositoryProtocol {
    func fetchHousehold(in context: HouseholdContext) async throws -> HouseholdInfo? { nil }

    func getOrCreateHousehold(
        name: String,
        timeZone: TimeZone,
        adminResidentID: CKRecord.ID,
        in context: HouseholdContext
    ) async throws -> HouseholdInfo {
        throw URLError(.unsupportedURL)
    }

    func removeResident(
        _ resident: ResidentProfile,
        from household: HouseholdInfo,
        in context: HouseholdContext
    ) async throws {}

    func deleteHousehold(_ household: HouseholdInfo, in context: HouseholdContext) async throws {}
}

@MainActor
@Suite("Edit profile")
struct EditProfileTests {

    private let zoneID = CKRecordZone.ID(zoneName: "Household", ownerName: CKCurrentUserDefaultName)

    private func makeSession(current: ResidentProfile) -> ManagementSession {
        let context = HouseholdContext(
            database: CKContainer.default().privateCloudDatabase,
            zoneID: zoneID
        )
        let household = HouseholdInfo(
            id: CKRecord.ID(recordName: "household", zoneID: zoneID),
            name: "Casa",
            createdAt: Date(),
            adminResidentID: current.id,
            timeZoneIdentifier: "America/Sao_Paulo"
        )
        return ManagementSession(
            context: context,
            household: household,
            currentResident: current,
            currentAccountID: CKRecord.ID(recordName: "account"),
            timeZone: TimeZone(identifier: "America/Sao_Paulo") ?? .current
        )
    }

    private func makeCurrent() -> ResidentProfile {
        ResidentProfile(
            id: CKRecord.ID(recordName: "resident-test", zoneID: zoneID),
            name: "Ana",
            color: Face.avatar1.postItColor,
            avatar: Face.avatar1.assetName,
            accountRecordName: "account",
            householdID: CKRecord.ID(recordName: "household", zoneID: zoneID)
        )
    }

    @Test("updating the profile changes name, avatar and the matching color")
    func updateProfileChangesNameAvatarAndColor() async throws {
        let current = makeCurrent()
        let residents = FakeResidentRepository()
        residents.currentResident = current
        residents.residentsToReturn = [current]

        let viewModel = MembersViewModel(
            session: makeSession(current: current),
            residents: residents,
            households: StubHouseholdRepository()
        )
        await viewModel.load()

        try await viewModel.updateProfile(name: "  Ana Paula  ", face: .avatar4)

        #expect(viewModel.currentResident.name == "Ana Paula")
        #expect(viewModel.currentResident.avatar == "Avatar4")
        #expect(viewModel.currentResident.color == "postItBlue")
        #expect(viewModel.members.map(\.name) == ["Ana Paula"])
    }

    @Test("a blank name is rejected and nothing changes")
    func blankNameIsRejected() async {
        let current = makeCurrent()
        let residents = FakeResidentRepository()
        residents.currentResident = current

        let viewModel = MembersViewModel(
            session: makeSession(current: current),
            residents: residents,
            households: StubHouseholdRepository()
        )

        await #expect(throws: HouseholdRepositoryError.self) {
            try await viewModel.updateProfile(name: "   ", face: .avatar2)
        }
        #expect(viewModel.currentResident.name == "Ana")
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/ WeeklyChartViewModelTests.swift\ ⁠
⁠ swift
//
//  WeeklyChartEmptyStateTests.swift
//  LeafTests
//
//  Created by Isabella Avelina on 08/12/26.
//

// MARK: - Resumo dos testes
// O que cada teste faz:
// - notEmptyBeforeFirstLoad: antes de carregar (sem barras) a semana NÃO é vazia,
//   para o aviso não piscar durante o carregamento.
// - loadedWeekWithoutTasksIsEmpty: semana carregada com todos os totais em 0 é vazia.
// - loadedWeekWithTasksIsNotEmpty: semana com ao menos uma tarefa não é vazia.
// - weekBecomesNotEmptyAfterUpdate: ao recarregar com tarefas, deixa de ser vazia.

import Foundation
import Testing
@testable import Leaf

@Suite("Weekly chart empty state")
@MainActor
struct WeeklyChartEmptyStateTests {

    private let timeZone = TimeZone(identifier: "America/Sao_Paulo")!

    private func days(totals: [Int]) -> [DailyTaskProgress] {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        let start = calendar.date(from: DateComponents(year: 2026, month: 12, day: 7))!

        return totals.enumerated().map { offset, total in
            DailyTaskProgress(
                day: calendar.date(byAdding: .day, value: offset, to: start)!,
                progress: TaskProgress(total: total, completed: 0)
            )
        }
    }

    @Test("Antes de carregar, a semana não é considerada vazia")
    func notEmptyBeforeFirstLoad() {
        let chart = WeeklyChartViewModel(timeZone: timeZone)

        #expect(chart.isEmptyWeek == false)
    }

    @Test("Semana carregada sem tarefas é vazia")
    func loadedWeekWithoutTasksIsEmpty() {
        let chart = WeeklyChartViewModel(timeZone: timeZone)

        chart.update(with: days(totals: [0, 0, 0, 0, 0, 0, 0]))

        #expect(chart.isEmptyWeek)
    }

    @Test("Semana com tarefas não é vazia")
    func loadedWeekWithTasksIsNotEmpty() {
        let chart = WeeklyChartViewModel(timeZone: timeZone)

        chart.update(with: days(totals: [0, 0, 2, 0, 0, 0, 0]))

        #expect(chart.isEmptyWeek == false)
    }

    @Test("Ao recarregar com tarefas, a semana deixa de ser vazia")
    func weekBecomesNotEmptyAfterUpdate() {
        let chart = WeeklyChartViewModel(timeZone: timeZone)
        chart.update(with: days(totals: [0, 0, 0, 0, 0, 0, 0]))
        #expect(chart.isEmptyWeek)

        chart.update(with: days(totals: [1, 0, 0, 0, 0, 0, 0]))

        #expect(chart.isEmptyWeek == false)
    }
}
//
 ⁠

---

### Arquivo: \⁠ ./LeafTests/TextContentValidatorTests.swift\ ⁠
⁠ swift
//
//  TextContentValidatorTests.swift
//  Leaf
//

import Testing
@testable import Leaf

@Suite("Text content validation")
struct TextContentValidatorTests {

    // MARK: - sanitize

    @Test("Sanitize removes special characters and keeps Portuguese letters")
    func sanitizeRemovesSpecialCharacters() {
        let clean = TextContentValidator.sanitize("Lavar #a $louça!", rules: .taskTitle)
        #expect(clean == "Lavar a louça")
    }

    @Test("Sanitize removes leading spaces and collapses repeated spaces")
    func sanitizeCollapsesSpaces() {
        let clean = TextContentValidator.sanitize("   Lavar     a  louça", rules: .taskTitle)
        #expect(clean == "Lavar a louça")
    }

    @Test("Sanitize keeps one trailing space so the next word can be typed")
    func sanitizeKeepsTrailingSpace() {
        #expect(TextContentValidator.sanitize("Lavar  ", rules: .taskTitle) == "Lavar ")
    }

    @Test("Sanitize cuts the text at the maximum length")
    func sanitizeCutsAtMaximum() {
        let long = String(repeating: "a", count: 50)
        #expect(TextContentValidator.sanitize(long, rules: .taskTitle).count == TextFieldRules.taskTitle.maxLength)
    }

    @Test("Sanitize drops emojis beyond the limit")
    func sanitizeDropsExtraEmojis() {
        #expect(TextContentValidator.sanitize("Regar 🌱💧🌻", rules: .taskTitle) == "Regar 🌱💧")
    }

    @Test("Sanitize removes digits from names")
    func sanitizeRemovesDigitsFromNames() {
        #expect(TextContentValidator.sanitize("Ana2", rules: .residentName) == "Ana")
    }

    @Test("Sanitize turns line breaks into a single space")
    func sanitizeReplacesLineBreaks() {
        #expect(TextContentValidator.sanitize("Lavar\n\nlouça", rules: .taskTitle) == "Lavar louça")
    }

    // MARK: - emoji detection

    @Test("Emoji detection recognizes emojis and ignores plain characters")
    func emojiDetection() {
        #expect(TextContentValidator.isEmoji("😀"))
        #expect(TextContentValidator.isEmoji("❤️"))
        #expect(TextContentValidator.isEmoji("👍🏽"))
        #expect(TextContentValidator.isEmoji("🇧🇷"))
        #expect(TextContentValidator.isEmoji("1") == false)
        #expect(TextContentValidator.isEmoji("a") == false)
        #expect(TextContentValidator.isEmoji("ç") == false)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/WeeklyReportTests.swift\ ⁠
⁠ swift
//
//  WeeklyReportTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//


// MARK: - Resumo dos testes
// O que cada teste faz:
// - weekHasSevenDaysStartingOnMonday: o relatório tem 7 dias e a semana começa na segunda-feira (ISO 8601).
// - taskInBothListsIsCountedOncePerDay: tarefa que aparece como pendente e concluída conta uma vez por dia.
// - tasksWithoutCreatorCountAsFailures: tarefas sem criador contam como falha e ficam fora do total por morador.
// - repositoryFailuresAreSummed: as falhas do repositório são somadas ao longo dos 7 dias.
// - listingErrorPropagates: um erro de listagem interrompe o relatório.


import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("Household weekly report")
struct WeeklyReportTests {

    private let accountID = CKRecord.ID(recordName: "_account-1")
    private let timeZone = TimeZone(identifier: "America/Sao_Paulo")!

    /// Quarta-feira, 9 de dezembro de 2026, ao meio-dia no fuso da residência.
    private var wednesday: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 12))!
    }

    @Test("A semana tem 7 dias, começando na segunda-feira (ISO 8601)")
    func weekHasSevenDaysStartingOnMonday() async throws {
        let repository = FakeTaskRepository()

        let report = try await repository.weeklyReport(
            containing: wednesday,
            timeZone: timeZone,
            currentAccountID: accountID
        )

        #expect(report.days.count == 7)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // No calendário gregoriano, segunda-feira = 2.
        #expect(calendar.component(.weekday, from: report.days[0].day) == 2)
        #expect(calendar.component(.weekday, from: report.days[6].day) == 1)
    }

    @Test("Uma tarefa que aparece como pendente e concluída conta uma vez por dia")
    func taskInBothListsIsCountedOncePerDay() async throws {
        let repository = FakeTaskRepository()
        let open = makeTaskRecord("aberta")
        let done = makeTaskRecord("feita")
        repository.pendingResult = (tasks: [open, done], failureCount: 0)
        repository.completedResult = (tasks: [done], failureCount: 0)

        let report = try await repository.weeklyReport(
            containing: wednesday,
            timeZone: timeZone,
            currentAccountID: accountID
        )

        for day in report.days {
            #expect(day.progress.total == 2)
            #expect(day.progress.completed == 1)
        }
    }

    @Test("Tarefas sem criador contam como falha e ficam fora do total por morador")
    func tasksWithoutCreatorCountAsFailures() async throws {
        let repository = FakeTaskRepository()
        repository.pendingResult = (tasks: [makeTaskRecord("a")], failureCount: 0)

        let report = try await repository.weeklyReport(
            containing: wednesday,
            timeZone: timeZone,
            currentAccountID: accountID
        )

        // 1 tarefa sem autor × 7 dias.
        #expect(report.failureCount == 7)
        #expect(report.byAccountName.isEmpty)
    }

    @Test("As falhas do repositório são somadas em todos os dias")
    func repositoryFailuresAreSummed() async throws {
        let repository = FakeTaskRepository()
        repository.pendingResult = (tasks: [], failureCount: 1)
        repository.completedResult = (tasks: [], failureCount: 2)

        let report = try await repository.weeklyReport(
            containing: wednesday,
            timeZone: timeZone,
            currentAccountID: accountID
        )

        #expect(report.failureCount == 21)
    }

    @Test("Um erro de listagem interrompe o relatório")
    func listingErrorPropagates() async {
        let repository = FakeTaskRepository()
        repository.listError = CloudKitError.cannotFindHousehold

        await #expect(throws: CloudKitError.cannotFindHousehold) {
            _ = try await repository.weeklyReport(
                containing: wednesday,
                timeZone: timeZone,
                currentAccountID: accountID
            )
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/HouseholdTaskIdentityTests.swift\ ⁠
⁠ swift
//
//  HouseholdTaskIdentityTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//


// MARK: - Resumo dos testes
// O que cada teste faz:
// - recordWithoutCreatorHasNoAuthor: registro local sem criador não tem autor.
// - noResidentReturnsAllTasks: sem morador no filtro, devolve todas as tarefas.
// - residentFilterDropsTasksWithoutAuthor: com morador no filtro, tarefas sem autor conhecido são removidas.


import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("Household task identity")
struct HouseholdTaskIdentityTests {

    private let accountID = CKRecord.ID(recordName: "_account-1")

    private func makeResident(accountRecordName: String) -> ResidentProfile {
        let zoneID = CKRecordZone.ID(zoneName: "Household", ownerName: CKCurrentUserDefaultName)
        return ResidentProfile(
            id: CKRecord.ID(recordName: "resident-\(accountRecordName)", zoneID: zoneID),
            name: "Ana",
            color: "postItBlue",
            avatar: Face.avatar1.assetName,
            accountRecordName: accountRecordName,
            householdID: CKRecord.ID(recordName: "household", zoneID: zoneID)
        )
    }

    @Test("Registro local sem criador não tem autor")
    func recordWithoutCreatorHasNoAuthor() {
        let name = HouseholdTaskIdentity.authorAccountName(
            of: makeTaskRecord("a"),
            currentAccountID: accountID
        )

        #expect(name == nil)
    }

    @Test("Sem morador, devolve todas as tarefas")
    func noResidentReturnsAllTasks() {
        let tasks = [makeTaskRecord("a"), makeTaskRecord("b")]

        let result = HouseholdTaskIdentity.tasks(tasks, for: nil, currentAccountID: accountID)

        #expect(result.count == 2)
    }

    @Test("Com morador, tarefas sem autor conhecido são filtradas")
    func residentFilterDropsTasksWithoutAuthor() {
        let tasks = [makeTaskRecord("a"), makeTaskRecord("b")]
        let resident = makeResident(accountRecordName: "_account-1")

        let result = HouseholdTaskIdentity.tasks(tasks, for: resident, currentAccountID: accountID)

        #expect(result.isEmpty)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/FacePostItColorTests.swift\ ⁠
⁠ swift
//
//  FacePostItColorTests.swift
//  LeafTests
//
//  Created by Tais Akemi Kawaguti on 09/12/26.
//

import Testing
import UIKit
@testable import Leaf

@MainActor
@Suite("Avatar and post-it color")
struct FacePostItColorTests {

    @Test("every avatar maps to an existing post-it color asset")
    func everyFaceHasAColorAsset() {
        for face in Face.allCases {
            #expect(
                UIColor(named: face.postItColor) != nil,
                "Missing color asset \(face.postItColor) for \(face.rawValue)"
            )
        }
    }

    @Test("the colors follow the avatar order in the assets")
    func colorsFollowAssetOrder() {
        #expect(Face.avatar1.postItColor == "postItYellow")
        #expect(Face.avatar2.postItColor == "postItPurple")
        #expect(Face.avatar3.postItColor == "postItGreen")
        #expect(Face.avatar4.postItColor == "postItBlue")
        #expect(Face.avatar5.postItColor == "postItPink")
        #expect(Face.avatar6.postItColor == "postItOrange")
        #expect(Face.avatar7.postItColor == "postItYellow")
        #expect(Face.avatar30.postItColor == "postItOrange")
    }

    @Test("choosing an avatar on the draft sets avatar and color together")
    func draftColorFollowsAvatar() {
        var draft = OnboardingDraft()

        draft.profileFace = .avatar4
        #expect(draft.resident.avatar == "Avatar4")
        #expect(draft.resident.color == "postItBlue")

        draft.profileFace = .avatar5
        #expect(draft.resident.color == "postItPink")
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/CloudKitSupportTests.swift\ ⁠
⁠ swift
//
//  CloudKitSupportTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//


// MARK: - Resumo dos testes
// O que cada teste faz (mapeamento de erros do CloudKit para HouseholdRepositoryError):
// - networkErrors: erros de rede viram networkUnavailable.
// - notAuthenticated: conta não autenticada vira notAuthenticated.
// - permissionFailure: falta de permissão vira permissionFailure.
// - zoneDeleted: zona removida vira zoneDeleted.
// - rateLimited: limite de requisições, serviço indisponível e zona ocupada viram rateLimited.
// - unknownItem: vira recordNotFound só quando há o ID do registro.
// - serverRecordChanged: vira saveConflict só quando há o ID do registro.
// - otherCodesArePreserved: outros códigos são preservados em cloudKit(_).
// - zoneValidation: validateZoneMatch aceita a mesma zona e recusa outra.


import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("CloudKit error mapping")
struct CloudKitSupportTests {

    private let recordID = CKRecord.ID(
        recordName: "resident-1",
        zoneID: CKRecordZone.ID(zoneName: "Household", ownerName: CKCurrentUserDefaultName)
    )

    @Test("Erros de rede viram networkUnavailable")
    func networkErrors() {
        #expect(CloudKitSupport.mapError(CKError(.networkUnavailable)) == .networkUnavailable)
        #expect(CloudKitSupport.mapError(CKError(.networkFailure)) == .networkUnavailable)
    }

    @Test("Conta não autenticada vira notAuthenticated")
    func notAuthenticated() {
        #expect(CloudKitSupport.mapError(CKError(.notAuthenticated)) == .notAuthenticated)
    }

    @Test("Falta de permissão vira permissionFailure")
    func permissionFailure() {
        #expect(CloudKitSupport.mapError(CKError(.permissionFailure)) == .permissionFailure)
    }

    @Test("Zona removida vira zoneDeleted")
    func zoneDeleted() {
        #expect(CloudKitSupport.mapError(CKError(.zoneNotFound)) == .zoneDeleted)
        #expect(CloudKitSupport.mapError(CKError(.userDeletedZone)) == .zoneDeleted)
    }

    @Test("Limite de requisições vira rateLimited")
    func rateLimited() {
        for code in [CKError.Code.requestRateLimited, .serviceUnavailable, .zoneBusy] {
            guard case .rateLimited = CloudKitSupport.mapError(CKError(code)) else {
                Issue.record("\(code) deveria virar rateLimited")
                continue
            }
        }
    }

    @Test("unknownItem vira recordNotFound só quando há o ID do registro")
    func unknownItem() {
        #expect(
            CloudKitSupport.mapError(CKError(.unknownItem), recordID: recordID)
                == .recordNotFound(recordID)
        )
        #expect(CloudKitSupport.mapError(CKError(.unknownItem)) == .cloudKit(.unknownItem))
    }

    @Test("serverRecordChanged vira saveConflict só quando há o ID do registro")
    func serverRecordChanged() {
        #expect(
            CloudKitSupport.mapError(CKError(.serverRecordChanged), recordID: recordID)
                == .saveConflict(recordID)
        )
        #expect(
            CloudKitSupport.mapError(CKError(.serverRecordChanged))
                == .cloudKit(.serverRecordChanged)
        )
    }

    @Test("Outros códigos são preservados em cloudKit(_)")
    func otherCodesArePreserved() {
        #expect(CloudKitSupport.mapError(CKError(.quotaExceeded)) == .cloudKit(.quotaExceeded))
    }

    @Test("validateZoneMatch aceita a mesma zona e recusa outra")
    func zoneValidation() throws {
        let zoneID = recordID.zoneID
        let otherZoneID = CKRecordZone.ID(zoneName: "Outra", ownerName: CKCurrentUserDefaultName)
        let database = CKContainer.default().privateCloudDatabase
        let context = HouseholdContext(database: database, zoneID: zoneID)

        try CloudKitSupport.validateZoneMatch(recordID: recordID, context: context)

        let foreign = CKRecord.ID(recordName: "x", zoneID: otherZoneID)
        #expect(throws: HouseholdRepositoryError.zoneMismatch(expected: zoneID, actual: otherZoneID)) {
            try CloudKitSupport.validateZoneMatch(recordID: foreign, context: context)
        }
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/TaskViewModelTests.swift\ ⁠
⁠ swift
//
//  TaskViewModelTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//


// MARK: - Resumo dos testes
// O que cada teste faz:
// - reloadFillsListsAndSumsFailures: reload() preenche pendentes e concluídas e soma as falhas das duas listas.
// - reloadStoresLoadError: reload() guarda o erro quando a listagem falha.
// - taskWithoutCreatorCannotBeManaged: tarefa sem criador conhecido não pode ser gerenciada.
// - completeIsRejectedForNonCreator: complete() é recusado e não chama o repositório se o usuário não é o criador.
// - deleteIsRejectedForNonCreator: delete() é recusado e não chama o repositório se o usuário não é o criador.
// - noSelectedResidentShowsEverything: sem morador selecionado no filtro, todas as tarefas ficam visíveis.

import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("Task view model")
@MainActor
struct TaskViewModelTests {

    private let accountID = CKRecord.ID(recordName: "_account-1")
    private let timeZone = TimeZone(identifier: "America/Sao_Paulo")!

    private func makeModel(_ repository: FakeTaskRepository) -> TaskViewModel {
        TaskViewModel(
            repository: repository,
            currentAccountID: accountID,
            timeZone: timeZone
        )
    }

    // MARK: - reload

    @Test("reload() preenche pendentes e concluídas e soma as falhas")
    func reloadFillsListsAndSumsFailures() async {
        let repository = FakeTaskRepository()
        repository.pendingResult = (tasks: [makeTaskRecord("a"), makeTaskRecord("b")], failureCount: 1)
        repository.completedResult = (tasks: [makeTaskRecord("c")], failureCount: 2)
        let model = makeModel(repository)

        await model.reload()

        #expect(model.pendingTasks.count == 2)
        #expect(model.completedTasks.count == 1)
        #expect(model.failureCount == 3)
        #expect(model.loadError == nil)
        #expect(model.isLoading == false)
    }

    @Test("reload() guarda o erro quando a listagem falha")
    func reloadStoresLoadError() async {
        let repository = FakeTaskRepository()
        repository.listError = CloudKitError.cannotFindHousehold
        let model = makeModel(repository)

        await model.reload()

        #expect(model.loadError != nil)
        #expect(model.pendingTasks.isEmpty)
        #expect(model.isLoading == false)
    }

    // MARK: - Regra "só o criador gerencia"

    @Test("Tarefa sem criador conhecido não pode ser gerenciada")
    func taskWithoutCreatorCannotBeManaged() {
        let model = makeModel(FakeTaskRepository())

        #expect(model.canManage(makeTaskRecord("a")) == false)
    }

    @Test("complete() é recusado e não chama o repositório quando o usuário não é o criador")
    func completeIsRejectedForNonCreator() async {
        let repository = FakeTaskRepository()
        let model = makeModel(repository)

        let completed = await model.complete(makeTaskRecord("a"))

        #expect(completed == false)
        #expect(repository.completedIDs.isEmpty)
    }

    @Test("delete() é recusado e não chama o repositório quando o usuário não é o criador")
    func deleteIsRejectedForNonCreator() async {
        let repository = FakeTaskRepository()
        let model = makeModel(repository)

        let deleted = await model.delete(makeTaskRecord("a"))

        #expect(deleted == false)
        #expect(repository.deletedIDs.isEmpty)
    }

    // MARK: - Filtro por morador

    @Test("Sem morador selecionado, todas as tarefas ficam visíveis")
    func noSelectedResidentShowsEverything() async {
        let repository = FakeTaskRepository()
        repository.pendingResult = (tasks: [makeTaskRecord("a"), makeTaskRecord("b")], failureCount: 0)
        repository.completedResult = (tasks: [makeTaskRecord("c")], failureCount: 0)
        let model = makeModel(repository)

        await model.reload()

        #expect(model.visiblePendingTasks.count == 2)
        #expect(model.visibleCompletedTasks.count == 1)
    }
    
    @Test("A Home carrega as pendências sem consultar a lista de concluídas")
    func homeReadsOnlyPendingTasks() async {
        let repository = FakeTaskRepository()
        repository.pendingResult = ([makeTaskRecord("a")], 0)

        let model = TaskViewModel(
            repository: repository,
            currentAccountID: accountID,
            timeZone: timeZone,
            pendingOnly: true
        )

        await model.reload()

        #expect(model.pendingTasks.count == 1)
        #expect(repository.completedListReads == 0)
        #expect(model.loadError == nil)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/BlockedTermsFilterTests.swift\ ⁠
⁠ swift
//
//  BlockedTermsFilterTests.swift
//  Leaf
//

import Testing
@testable import Leaf

@Suite("Blocked terms filter")
struct BlockedTermsFilterTests {

    @Test("Drug terms are blocked", arguments: [
        "Comprar maconha", "Esconder a cocaína", "Pegar o crack", "Usar drogas",
    ])
    func drugTermsAreBlocked(_ text: String) {
        #expect(BlockedTermsFilter.containsBlockedTerm(text))
    }

    @Test("Crime and weapon terms are blocked in any inflection", arguments: [
        "Roubar o vizinho", "Assalto ao mercado", "Sequestrar alguém",
        "Limpar a arma", "Esconder a pistola", "Traficante da rua",
    ])
    func crimeTermsAreBlocked(_ text: String) {
        #expect(BlockedTermsFilter.containsBlockedTerm(text))
    }

    @Test("Simple evasions are blocked", arguments: [
        "MACONHA", "maaaconha", "r0ub4r", "m a c o n h a", "Cocaina",
    ])
    func evasionsAreBlocked(_ text: String) {
        #expect(BlockedTermsFilter.containsBlockedTerm(text))
    }

    @Test("Household words are not blocked", arguments: [
        "Ir à drogaria", "Lavar a roupa", "Limpar o armário", "Tirar pó",
        "Comprar bala", "Regar a erva doce", "Evitar o tráfego",
        "Lavar a louça", "Comprar coca cola", "Ligar a bomba",
    ])
    func householdWordsAreAllowed(_ text: String) {
        #expect(BlockedTermsFilter.containsBlockedTerm(text) == false)
    }

    @Test("Normalization folds accents, case, look-alike digits and repeated letters")
    func normalization() {
        #expect(BlockedTermsFilter.normalize("CoCAÍÍNA") == "cocaina")
        #expect(BlockedTermsFilter.normalize("r0ub4r") == "roubar")
        #expect(BlockedTermsFilter.normalize("  Lavar   louça ") == "lavar louca")
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/TaskEditorViewModelTests.swift\ ⁠
⁠ swift
//
//  TaskEditorViewModelTests..swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//

// O que cada teste faz:
// - cannotSaveWithoutTitle: não permite salvar sem título.
// - cannotSaveWithBlankTitle: não permite salvar com título só de espaços.
// - newTaskStartsWithGeneralIcon: uma tarefa nova começa com o ícone Geral e pode ser salva.
// - cannotSaveWithoutIcon: não permite salvar com a chave de ícone vazia.
// - canSaveWithTitleAndIcon: permite salvar quando título e ícone estão preenchidos.
// - titleAboveValidatorLimitIsNotSavable: não permite salvar título acima do limite do TaskTitleValidator.
// - titleWithBlockedTermIsNotSavable: não permite salvar título com termo bloqueado e informa o motivo.
// - saveCreatesNewTask: sem tarefa existente, save() cria uma tarefa e apara os espaços dos campos.
// - saveEditsExistingTask: com tarefa existente, save() edita em vez de criar.
// - saveFailureKeepsError: se o repositório falhar, save() devolve false e guarda o erro.
// - saveDoesNothingWhenInvalid: save() não chama o repositório quando os dados são inválidos.
// - initLoadsFieldsFromRecord: preenche os campos a partir do registro e ignora dias de repetição inválidos.

import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("Task editor view model")
@MainActor
struct TaskEditorViewModelTests {

    // MARK: - canSave

    @Test("Não salva sem título")
    func cannotSaveWithoutTitle() {
        let editor = TaskEditorViewModel(repository: FakeTaskRepository())
        editor.iconKey = "Dish"

        #expect(editor.canSave == false)
    }

    @Test("Não salva com título só de espaços")
    func cannotSaveWithBlankTitle() {
        let editor = TaskEditorViewModel(repository: FakeTaskRepository())
        editor.title = "   "
        editor.iconKey = "Dish"

        #expect(editor.canSave == false)
    }

    @Test("Uma tarefa nova começa com Geral selecionado e pode ser salva")
    func newTaskStartsWithGeneralIcon() async {
        let repository = FakeTaskRepository()
        let editor = TaskEditorViewModel(repository: repository)
        editor.title = "Organizar a casa"

        #expect(TaskIconChoice.allCases.first == .general)
        #expect(editor.iconKey == "House")

        let saved = await editor.save()

        #expect(saved)
        #expect(repository.createdDrafts.first?.iconKey == "House")
    }

    @Test("Uma chave de ícone vazia impede o salvamento")
    func cannotSaveWithoutIcon() {
        let editor = TaskEditorViewModel(repository: FakeTaskRepository())
        editor.title = "Organizar a casa"
        editor.iconKey = ""

        #expect(!editor.canSave)
    }

    @Test("Salva com título e ícone preenchidos")
    func canSaveWithTitleAndIcon() {
        let editor = TaskEditorViewModel(repository: FakeTaskRepository())
        editor.title = "Lavar a louça"
        editor.iconKey = "Dish"

        #expect(editor.canSave)
    }

    @Test("Título acima do limite do TaskTitleValidator não pode ser salvo")
    func titleAboveValidatorLimitIsNotSavable() {
        let editor = TaskEditorViewModel(repository: FakeTaskRepository())
        editor.title = String(repeating: "A", count: TaskTitleValidator.maxLength + 1)
        editor.iconKey = "Dish"

        #expect(editor.canSave == false)
        #expect(editor.titleIssue == .tooLong(maximum: TaskTitleValidator.maxLength))
    }

    @Test("Título com termo bloqueado não pode ser salvo")
    func titleWithBlockedTermIsNotSavable() {
        let editor = TaskEditorViewModel(repository: FakeTaskRepository())
        editor.title = "Esconder a droga"
        editor.iconKey = "Dish"

        #expect(editor.canSave == false)
        #expect(editor.titleIssue == .blockedTerm)
    }

    // MARK: - save

    @Test("Sem tarefa existente, save() cria uma tarefa com os campos aparados")
    func saveCreatesNewTask() async {
        let repository = FakeTaskRepository()
        let editor = TaskEditorViewModel(repository: repository)
        editor.title = "  Lavar a louça  "
        editor.iconKey = " Dish "
        editor.repeatDays = [.monday, .friday]

        let saved = await editor.save()

        #expect(saved)
        #expect(repository.editedTasks.isEmpty)
        #expect(repository.createdDrafts.count == 1)

        let draft = repository.createdDrafts[0]
        #expect(draft.title == "Lavar a louça")
        #expect(draft.iconKey == "Dish")
        #expect(draft.repeatDays == [.monday, .friday])
        #expect(draft.scheduledDate == nil)
    }

    @Test("Com tarefa existente, save() edita em vez de criar")
    func saveEditsExistingTask() async {
        let repository = FakeTaskRepository()
        let record = makeTaskRecord("t1", title: "Varrer", iconKey: "Sweeping")
        let editor = TaskEditorViewModel(repository: repository, task: record)
        editor.title = "Varrer a sala"

        let saved = await editor.save()

        #expect(saved)
        #expect(repository.createdDrafts.isEmpty)
        #expect(repository.editedTasks.count == 1)
        #expect(repository.editedTasks[0].id == record.recordID)
        #expect(repository.editedTasks[0].draft.title == "Varrer a sala")
    }

    @Test("Se o repositório falhar, save() devolve false e guarda o erro")
    func saveFailureKeepsError() async {
        let repository = FakeTaskRepository()
        repository.mutationError = CloudKitError.cannotFindHousehold
        let editor = TaskEditorViewModel(repository: repository)
        editor.title = "Lavar a louça"
        editor.iconKey = "Dish"

        let saved = await editor.save()

        #expect(saved == false)
        #expect(editor.saveError != nil)
        #expect(editor.isSaving == false)
    }

    @Test("save() não faz nada quando canSave é falso")
    func saveDoesNothingWhenInvalid() async {
        let repository = FakeTaskRepository()
        let editor = TaskEditorViewModel(repository: repository)

        let saved = await editor.save()

        #expect(saved == false)
        #expect(repository.createdDrafts.isEmpty)
    }

    // MARK: - Carregando de um registro

    @Test("Os campos são preenchidos a partir do registro e dias inválidos são ignorados")
    func initLoadsFieldsFromRecord() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let record = makeTaskRecord(
            "t2",
            title: "Regar plantas",
            iconKey: "Plants",
            repeatDays: ["monday", "invalido", "friday"],
            scheduledDate: date
        )

        let editor = TaskEditorViewModel(repository: FakeTaskRepository(), task: record)

        #expect(editor.title == "Regar plantas")
        #expect(editor.iconKey == "Plants")
        #expect(editor.scheduledDate == date)
        #expect(editor.repeatDays == [.monday, .friday])
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/CollaborationLinkerTests.swift\ ⁠
⁠ swift
//
//  CollaborationLinkerTests.swift
//  LeafTests
//
//  Created by Tais Akemi Kawaguti on 08/12/26.
//

import Testing
import CloudKit
import Foundation
@testable import Leaf

@Suite("Collaboration linker")
struct CollaborationLinkerTests {

    private let zoneID = CKRecordZone.ID(
        zoneName: "Household",
        ownerName: CKCurrentUserDefaultName
    )

    private func resident(name: String, account: String) -> ResidentProfile {
        ResidentProfile(
            id: CKRecord.ID(recordName: "resident-\(account)", zoneID: zoneID),
            name: name,
            color: "green",
            avatar: "Avatar1",
            accountRecordName: account,
            householdID: CKRecord.ID(recordName: "household", zoneID: zoneID)
        )
    }

    private func accountKey(_ account: String, zone: CKRecordZone.ID? = nil) -> CKRecord.ID {
        CKRecord.ID(recordName: account, zoneID: zone ?? CKRecordZone.default().zoneID)
    }

    @Test("Three completions by Bruno's account reach Bruno's resident and Ana appears with zero")
    func linksCountsAndKeepsResidentsWithZero() {
        let ana = resident(name: "Ana", account: "account-ana")
        let bruno = resident(name: "Bruno", account: "account-bruno")

        let summary = CollaborationLinker.link(
            residents: [ana, bruno],
            counts: [accountKey("account-bruno"): 3]
        )

        #expect(summary.contributions.map(\.resident) == [bruno, ana])
        #expect(summary.contributions.map(\.completionCount) == [3, 0])
        #expect(summary.unmatchedCounts.isEmpty)
    }

    @Test("Matching uses the account record name, not the zone inside the key")
    func ignoresZoneInsideTheKey() {
        let bruno = resident(name: "Bruno", account: "account-bruno")
        let otherZone = CKRecordZone.ID(zoneName: "Other", ownerName: "someone")

        let summary = CollaborationLinker.link(
            residents: [bruno],
            counts: [accountKey("account-bruno", zone: otherZone): 2]
        )

        #expect(summary.contributions.first?.completionCount == 2)
    }

    @Test("Two residents with the same name stay separate because matching ignores names")
    func doesNotMatchByName() {
        let first = resident(name: "Alex", account: "account-first")
        let second = resident(name: "Alex", account: "account-second")

        let summary = CollaborationLinker.link(
            residents: [first, second],
            counts: [accountKey("account-second"): 5, accountKey("account-first"): 1]
        )

        #expect(summary.contributions.map(\.resident) == [second, first])
        #expect(summary.contributions.map(\.completionCount) == [5, 1])
    }

    @Test("Counts from an account without a profile are reported, not dropped")
    func reportsUnmatchedAccounts() {
        let ana = resident(name: "Ana", account: "account-ana")

        let summary = CollaborationLinker.link(
            residents: [ana],
            counts: [accountKey("account-ana"): 1, accountKey("account-stranger"): 4]
        )

        #expect(summary.contributions.map(\.completionCount) == [1])
        #expect(summary.unmatchedCounts == ["account-stranger": 4])
        #expect(summary.unmatchedTotal == 4)
    }

    @Test("Keys that share a record name are added together")
    func sumsKeysWithTheSameRecordName() {
        let bruno = resident(name: "Bruno", account: "account-bruno")
        let otherZone = CKRecordZone.ID(zoneName: "Other", ownerName: "someone")

        let summary = CollaborationLinker.link(
            residents: [bruno],
            counts: [
                accountKey("account-bruno"): 2,
                accountKey("account-bruno", zone: otherZone): 3
            ]
        )

        #expect(summary.contributions.first?.completionCount == 5)
    }

    @Test("Equal counts are ordered by name")
    func ordersByNameWhenCountsTie() {
        let carla = resident(name: "Carla", account: "account-carla")
        let ana = resident(name: "ana", account: "account-ana")

        let summary = CollaborationLinker.link(residents: [carla, ana], counts: [:])

        #expect(summary.contributions.map(\.resident.name) == ["ana", "Carla"])
    }

    @Test("A resident listed twice appears once")
    func removesDuplicateResidents() {
        let ana = resident(name: "Ana", account: "account-ana")

        let summary = CollaborationLinker.link(
            residents: [ana, ana],
            counts: [accountKey("account-ana"): 2]
        )

        #expect(summary.contributions.count == 1)
        #expect(summary.contributions.first?.completionCount == 2)
    }

    @Test("No residents and no counts gives an empty summary")
    func emptyInput() {
        let summary = CollaborationLinker.link(residents: [], counts: [:])

        #expect(summary.contributions.isEmpty)
        #expect(summary.unmatchedCounts.isEmpty)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/TaskReminderPlannerTests.swift\ ⁠
⁠ swift
//
//  TaskReminderPlannerTests.swift
//  Leaf
//

// O que cada teste faz:
// - scheduledTaskGetsOneReminder: tarefa agendada no futuro gera um lembrete no horário.
// - pastTaskHasNoReminder: tarefa agendada no passado não gera lembrete.
// - unscheduledTaskHasNoReminder: tarefa sem data e sem repetição não gera lembrete.
// - repeatingTaskUsesScheduledTime: tarefa repetida gera lembretes nos dias escolhidos, no horário da data.
// - repeatingTaskWithoutDateUsesDefaultHour: tarefa repetida sem data usa o horário padrão (9h).
// - completedOccurrenceIsSkipped: ocorrência já concluída não gera lembrete.
// - limitKeepsSoonestReminders: o limite mantém os lembretes mais próximos.

import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("Task reminder planner")
struct TaskReminderPlannerTests {

    private let timeZone = TimeZone(identifier: "America/Sao_Paulo")!

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// Quarta-feira, 9 de dezembro de 2026, 10h.
    private var now: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!
    }

    private func date(day: Int, hour: Int, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    @Test("Tarefa agendada no futuro gera um lembrete no horário")
    func scheduledTaskGetsOneReminder() {
        let task = makeTaskRecord("t1", title: "Lixo", scheduledDate: date(day: 10, hour: 18, minute: 30))

        let reminders = TaskReminderPlanner().reminders(
            for: [task], completedRecordNames: [], now: now, timeZone: timeZone
        )

        #expect(reminders.count == 1)
        #expect(reminders.first?.fireDate == date(day: 10, hour: 18, minute: 30))
        #expect(reminders.first?.title == "Lixo")
        #expect(reminders.first?.id == "task-reminder-t1-2026-12-10")
    }

    @Test("Tarefa agendada no passado não gera lembrete")
    func pastTaskHasNoReminder() {
        let task = makeTaskRecord("t1", scheduledDate: date(day: 9, hour: 8))

        let reminders = TaskReminderPlanner().reminders(
            for: [task], completedRecordNames: [], now: now, timeZone: timeZone
        )

        #expect(reminders.isEmpty)
    }

    @Test("Tarefa sem data e sem repetição não gera lembrete")
    func unscheduledTaskHasNoReminder() {
        let reminders = TaskReminderPlanner().reminders(
            for: [makeTaskRecord("t1")], completedRecordNames: [], now: now, timeZone: timeZone
        )

        #expect(reminders.isEmpty)
    }

    @Test("Tarefa repetida gera lembretes nos dias escolhidos, no horário da data")
    func repeatingTaskUsesScheduledTime() {
        // Começa na segunda, 7/12, às 20h; repete às segundas e quartas.
        let task = makeTaskRecord(
            "t1",
            repeatDays: [WeekDay.monday.rawValue, WeekDay.wednesday.rawValue],
            scheduledDate: date(day: 7, hour: 20)
        )

        let reminders = TaskReminderPlanner(horizonDays: 7).reminders(
            for: [task], completedRecordNames: [], now: now, timeZone: timeZone
        )

        // Quarta 9/12 às 20h e segunda 14/12 às 20h.
        #expect(reminders.map(\.fireDate) == [date(day: 9, hour: 20), date(day: 14, hour: 20)])
    }

    @Test("Tarefa repetida sem data usa o horário padrão")
    func repeatingTaskWithoutDateUsesDefaultHour() {
        let task = makeTaskRecord("t1", repeatDays: [WeekDay.thursday.rawValue])

        let reminders = TaskReminderPlanner(horizonDays: 7).reminders(
            for: [task], completedRecordNames: [], now: now, timeZone: timeZone
        )

        #expect(reminders.map(\.fireDate) == [date(day: 10, hour: 9)])
    }

    @Test("Ocorrência já concluída não gera lembrete")
    func completedOccurrenceIsSkipped() {
        let task = makeTaskRecord("t1", scheduledDate: date(day: 10, hour: 18))

        let reminders = TaskReminderPlanner().reminders(
            for: [task],
            completedRecordNames: ["completion-t1-2026-12-10"],
            now: now,
            timeZone: timeZone
        )

        #expect(reminders.isEmpty)
    }

    @Test("O limite mantém os lembretes mais próximos")
    func limitKeepsSoonestReminders() {
        let tasks = (11...15).map { day in
            makeTaskRecord("t\(day)", scheduledDate: date(day: day, hour: 12))
        }

        let reminders = TaskReminderPlanner(limit: 2).reminders(
            for: tasks.reversed(), completedRecordNames: [], now: now, timeZone: timeZone
        )

        #expect(reminders.map(\.fireDate) == [date(day: 11, hour: 12), date(day: 12, hour: 12)])
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/ResidentNameValidatorTests.swift\ ⁠
⁠ swift
//
//  ResidentNameValidatorTests.swift
//  Leaf
//

import Testing
@testable import Leaf

@Suite("Resident name validation")
struct ResidentNameValidatorTests {

    @Test("Names with Portuguese letters are valid")
    func portugueseNamesAreValid() {
        #expect(ResidentNameValidator.isValid("João"))
        #expect(ResidentNameValidator.isValid("Conceição Araújo"))
    }

    @Test("Two-letter names are valid")
    func shortNamesAreValid() {
        #expect(ResidentNameValidator.isValid("Li"))
    }

    @Test("One-letter names are invalid")
    func oneLetterNameIsInvalid() {
        #expect(ResidentNameValidator.issue(in: "A") == .tooFewLetters(minimum: 2))
    }

    @Test("Digits are invalid in names")
    func digitsAreInvalid() {
        #expect(ResidentNameValidator.issue(in: "Ana 2") == .invalidCharacters)
    }

    @Test("Names above the maximum length are invalid")
    func longNameIsInvalid() {
        let name = String(repeating: "a", count: ResidentNameValidator.maxLength + 1)
        #expect(ResidentNameValidator.issue(in: name) == .tooLong(maximum: ResidentNameValidator.maxLength))
    }

    @Test("A name with an emoji needs at least 3 letters")
    func emojiNeedsThreeLetters() {
        #expect(ResidentNameValidator.issue(in: "Li 🌸") == .tooFewLetters(minimum: 3))
        #expect(ResidentNameValidator.isValid("Ana 🌸"))
    }

    @Test("Names with only emojis are invalid")
    func onlyEmojisAreInvalid() {
        #expect(ResidentNameValidator.isValid("🌸🌸") == false)
    }

    @Test("Names with blocked terms are invalid")
    func blockedTermsAreInvalid() {
        #expect(ResidentNameValidator.issue(in: "Traficante") == .blockedTerm)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/OnboardingDraftTests.swift\ ⁠
⁠ swift
//
//  OnboardingDraftTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//
//
//  OnboardingDraftExtraTests.swift
//  LeafTests
//

// MARK: - Resumo dos testes
// O que cada teste faz:
// - draftWithAllFieldsIsComplete: rascunho com nome, cor e avatar é completo.
// - draftMissingAnyFieldIsIncomplete: faltando qualquer um dos três campos, o rascunho é incompleto.
// - blankFieldsAreIncomplete: campos só com espaços contam como vazios.
// - profileNameIsTrimmed: profileName apara espaços e guarda nil quando fica em branco.
// - profileFaceDefaultsToAvatar1: sem avatar válido, profileFace usa Avatar1.
// - profileFaceRoundTrips: profileFace guarda e devolve o avatar escolhido.
// - draftCapturesTimeZone: o fuso horário é capturado quando o rascunho é criado.
// - storeSavesLoadsAndClears: o store em UserDefaults grava, lê e apaga o rascunho.

import Foundation
import Testing
@testable import Leaf

/// Testa o rascunho do onboarding (nome, cor, avatar, fuso) e o store que o guarda no UserDefaults.
@Suite("Onboarding draft")
struct OnboardingDraftExtraTests {

    // MARK: - ResidentDraft.isComplete

    /// Verifica que o perfil só é considerado completo quando nome, cor e avatar estão preenchidos.
    @Test("Rascunho completo tem nome, cor e avatar")
    func draftWithAllFieldsIsComplete() {
        let draft = ResidentDraft(name: "Ana", color: "postItBlue", avatar: "Avatar1")

        #expect(draft.isComplete)
    }

    /// Verifica que faltar nome, cor ou avatar (nil) deixa o perfil incompleto.
    @Test("Falta de qualquer campo torna o rascunho incompleto")
    func draftMissingAnyFieldIsIncomplete() {
        #expect(ResidentDraft(name: nil, color: "postItBlue", avatar: "Avatar1").isComplete == false)
        #expect(ResidentDraft(name: "Ana", color: nil, avatar: "Avatar1").isComplete == false)
        #expect(ResidentDraft(name: "Ana", color: "postItBlue", avatar: nil).isComplete == false)
    }

    /// Verifica que campos só com espaços ou quebra de linha contam como vazios.
    @Test("Campos só com espaços contam como vazios")
    func blankFieldsAreIncomplete() {
        #expect(ResidentDraft(name: "   ", color: "postItBlue", avatar: "Avatar1").isComplete == false)
        #expect(ResidentDraft(name: "Ana", color: " ", avatar: "Avatar1").isComplete == false)
        #expect(ResidentDraft(name: "Ana", color: "postItBlue", avatar: "\n").isComplete == false)
    }

    // MARK: - OnboardingDraft

    /// Verifica que profileName remove espaços das pontas e guarda nil quando o nome fica em branco.
    @Test("profileName apara espaços e guarda nil quando fica em branco")
    func profileNameIsTrimmed() {
        var draft = OnboardingDraft()

        draft.profileName = "  Ana  "
        #expect(draft.profileName == "Ana")
        #expect(draft.resident.name == "Ana")

        draft.profileName = "   "
        #expect(draft.profileName == "")
        #expect(draft.resident.name == nil)
    }

    /// Verifica que, sem avatar (ou com um avatar inválido), o rascunho usa Avatar1.
    @Test("profileFace usa Avatar1 quando não há avatar válido")
    func profileFaceDefaultsToAvatar1() {
        var draft = OnboardingDraft()
        #expect(draft.profileFace == .avatar1)

        draft.resident.avatar = "NaoExiste"
        #expect(draft.profileFace == .avatar1)
    }

    /// Verifica que o avatar escolhido é gravado no rascunho e lido de volta igual.
    @Test("profileFace guarda e devolve o avatar escolhido")
    func profileFaceRoundTrips() {
        var draft = OnboardingDraft()

        draft.profileFace = .avatar7

        #expect(draft.profileFace == .avatar7)
        #expect(draft.resident.avatar == "Avatar7")
    }

    /// Verifica que o fuso horário informado na criação do rascunho é mantido.
    @Test("O fuso horário é capturado quando o rascunho é criado")
    func draftCapturesTimeZone() {
        let draft = OnboardingDraft(timeZoneIdentifier: "America/Sao_Paulo")

        #expect(draft.timeZoneIdentifier == "America/Sao_Paulo")
    }

    // MARK: - UserDefaultsOnboardingDraftStore

    /// Verifica o ciclo do store: começa vazio, grava e lê o mesmo rascunho, e depois apaga.
    @Test("O store grava, lê e apaga o rascunho")
    func storeSavesLoadsAndClears() {
        let suite = "leaf.tests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let store = UserDefaultsOnboardingDraftStore(suiteName: suite)

        #expect(store.load() == nil)

        var draft = OnboardingDraft(householdName: "Casa da Ana", timeZoneIdentifier: "America/Sao_Paulo")
        draft.profileName = "Ana"
        draft.resident.color = "postItBlue"
        draft.profileFace = .avatar3
        store.save(draft)

        #expect(store.load() == draft)

        store.clear()
        #expect(store.load() == nil)
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/TaskValidationTests.swift\ ⁠
⁠ swift
//
//  TaskValidationTests.swift
//  Leaf
//
//  Created by Mirella Bransford Lourenço on 08/12/26.
//

import Testing
@testable import Leaf

@Suite("Task title validation")
struct TaskValidationTests {

    @Test("Empty title is invalid")
    func emptyTitleIsInvalid() {
        #expect(TaskTitleValidator.isValid("") == false)
        #expect(TaskTitleValidator.issue(in: "") == .empty)
    }

    @Test("Title with only spaces is invalid")
    func titleWithOnlySpacesIsInvalid() {
        #expect(TaskTitleValidator.isValid("   ") == false)
    }

    @Test("Title with less than 3 letters is invalid")
    func titleBelowMinimumIsInvalid() {
        #expect(TaskTitleValidator.isValid("AB") == false)
        #expect(TaskTitleValidator.issue(in: "AB") == .tooFewLetters(minimum: 3))
    }

    @Test("Title with exactly 3 letters is valid")
    func titleAtMinimumIsValid() {
        #expect(TaskTitleValidator.isValid("ABC") == true)
    }

    @Test("Title at the maximum length is valid")
    func titleAtMaximumIsValid() {
        let title = String(repeating: "A", count: TaskTitleValidator.maxLength)
        #expect(TaskTitleValidator.isValid(title) == true)
    }

    @Test("Title above the maximum length is invalid")
    func titleAboveMaximumIsInvalid() {
        let title = String(repeating: "A", count: TaskTitleValidator.maxLength + 1)
        #expect(TaskTitleValidator.issue(in: title) == .tooLong(maximum: TaskTitleValidator.maxLength))
    }

    @Test("Leading and trailing spaces are ignored")
    func titleIgnoresOuterSpaces() {
        #expect(TaskTitleValidator.isValid("  Leaf  ") == true)
    }

    @Test("Portuguese accents, ç and digits are valid")
    func portugueseAndDigitsAreValid() {
        #expect(TaskTitleValidator.isValid("Lavar a louça às 18"))
        #expect(TaskTitleValidator.isValid("Tirar pó da estante"))
    }

    @Test("Special characters are invalid")
    func specialCharactersAreInvalid() {
        #expect(TaskTitleValidator.issue(in: "Lavar #louça") == .invalidCharacters)
        #expect(TaskTitleValidator.issue(in: "Varrer!") == .invalidCharacters)
    }

    @Test("Up to 2 emojis with text are valid")
    func twoEmojisWithTextAreValid() {
        #expect(TaskTitleValidator.isValid("Regar plantas 🌱💧"))
    }

    @Test("More than 2 emojis are invalid")
    func threeEmojisAreInvalid() {
        #expect(TaskTitleValidator.issue(in: "Regar 🌱💧🌻") == .tooManyEmojis(maximum: 2))
    }

    @Test("Emojis without enough letters are invalid")
    func emojisNeedText() {
        #expect(TaskTitleValidator.issue(in: "🧹🧽") == .tooFewLetters(minimum: 3))
        #expect(TaskTitleValidator.issue(in: "ok 🧹") == .tooFewLetters(minimum: 3))
    }

    @Test("Blocked terms are invalid")
    func blockedTermsAreInvalid() {
        #expect(TaskTitleValidator.issue(in: "Esconder a maconha") == .blockedTerm)
    }

    @Test("Normalized title has single spaces and no outer spaces")
    func normalizedCollapsesSpaces() {
        #expect(TaskTitleValidator.normalized("  Lavar    a   louça ") == "Lavar a louça")
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/FakeTaskRepository.swift\ ⁠
⁠ swift
//
//  FakeTaskRepository.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//


// O que este arquivo faz:
// - FakeTaskRepository: repositório de tarefas em memória, usado no lugar do CloudKit.
//   Guarda o que foi criado, editado, concluído e excluído, e devolve as listas que o teste configurar.
//   Também pode simular erros (mutationError e listError).
// - makeTaskRecord(...): cria um registro "Task" local para usar nos testes.
//   Atenção: ele não tem criador, pois o CloudKit só preenche isso ao salvar.


import CloudKit
import Foundation
@testable import Leaf

/// Repositório de tarefas em memória. Registra as chamadas e devolve o que o teste configurar.
final class FakeTaskRepository: TaskRepositoryProtocol {

    var createdDrafts: [ChoreDraft] = []
    var editedTasks: [(id: CKRecord.ID, draft: ChoreDraft)] = []
    var completedIDs: [CKRecord.ID] = []
    var deletedIDs: [CKRecord.ID] = []
    private(set) var completedListReads = 0

    /// Se definido, `createTask`, `editTask`, `completeTask` e `deleteTask` lançam este erro.
    var mutationError: (any Error)?
    /// Se definido, as listagens lançam este erro.
    var listError: (any Error)?

    var pendingResult: (tasks: [CKRecord], failureCount: Int) = ([], 0)
    var completedResult: (tasks: [CKRecord], failureCount: Int) = ([], 0)
    
    var completionCountsResult: [CKRecord.ID: Int] = [:]

    @discardableResult
    func createTask(_ draft: ChoreDraft) async throws -> CKRecord {
        if let mutationError {
            throw mutationError
        }

        createdDrafts.append(draft)

        return makeTaskRecord(
            UUID().uuidString,
            title: draft.title,
            iconKey: draft.iconKey,
            repeatDays: draft.repeatDays.map(\.rawValue).sorted(),
            scheduledDate: draft.scheduledDate
        )
    }

    func createHousehold() async throws {}

    func prepareHouseholdShare() async throws -> CKShare {
        CKShare(recordZoneID: CKRecordZone.ID(
            zoneName: "Household",
            ownerName: CKCurrentUserDefaultName
        ))
    }

    func acceptHouseholdInvitation(_ metadata: CKShare.Metadata) async throws {}

    func listTasks() async throws -> (tasks: [CKRecord], failureCount: Int) {
        if let listError { throw listError }
        return (
            tasks: pendingResult.tasks + completedResult.tasks,
            failureCount: pendingResult.failureCount + completedResult.failureCount
        )
    }
    
    func listTaskOverview(on day: Date, timeZone: TimeZone) async throws -> (pending: [CKRecord], completed: [CKRecord], failureCount: Int) {
        if let listError { throw listError }

        return (
            pending: pendingResult.tasks,
            completed: completedResult.tasks,
            failureCount: pendingResult.failureCount + completedResult.failureCount
        )
    }

    func listPendingTasks(for day: Date, timeZone: TimeZone) async throws -> (tasks: [CKRecord], failureCount: Int) {
        if let listError { throw listError }
        return pendingResult
    }

    func listCompletedTasks(for day: Date, timeZone: TimeZone) async throws -> (tasks: [CKRecord], failureCount: Int) {
        completedListReads += 1
        if let listError { throw listError }
        return completedResult
    }

    func completeTask(id: CKRecord.ID, occurrenceDate: Date, timeZone: TimeZone) async throws -> CKRecord {
        if let mutationError { throw mutationError }
        completedIDs.append(id)
        return CKRecord(
            recordType: "Completion",
            recordID: CKRecord.ID(recordName: "completion-\(id.recordName)", zoneID: id.zoneID)
        )
    }

    func editTask(id: CKRecord.ID, using draft: ChoreDraft) async throws {
        if let mutationError { throw mutationError }
        editedTasks.append((id: id, draft: draft))
    }

    func deleteTask(id: CKRecord.ID) async throws -> CKRecord.ID {
        if let mutationError { throw mutationError }
        deletedIDs.append(id)
        return id
    }

    func registerHouseholdSubscriptions() async throws {}

    func householdContext() async throws -> HouseholdContext {
        throw CloudKitError.cannotFindHousehold
    }
    
    func completionCounts(during interval: DateInterval) async throws -> [CKRecord.ID: Int] {
        if let listError { throw listError }
        return completionCountsResult
    }
}

/// Cria um registro `Task` local (sem criador, pois o CloudKit só preenche isso ao salvar).
func makeTaskRecord(
    _ name: String,
    title: String = "Tarefa",
    iconKey: String = "Dish",
    repeatDays: [String] = [],
    scheduledDate: Date? = nil,
    zoneName: String = "Household"
) -> CKRecord {
    let zoneID = CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    let record = CKRecord(
        recordType: "Task",
        recordID: CKRecord.ID(recordName: name, zoneID: zoneID)
    )
    record["title"] = title
    record["iconKey"] = iconKey
    record["repeatDays"] = repeatDays
    record["scheduledDate"] = scheduledDate
    return record
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/CloudKitTaskRepositoryTests.swift\ ⁠
⁠ swift
//
//  CloudKitTaskRepositoryTests.swift
//  LeafTests
//
//  Created by João Cláudio dos Santos Souza on 05/12/26.
//

import Testing
import CloudKit
import Foundation
@testable import Leaf

@Suite("CloudKit task repository")
struct CloudKitTaskRepositoryTests {
    
    @Test("A resident who already participates cannot create another household")
    @MainActor
    func creatingHouseholdThrowsWhenUserAlreadyParticipates() async {
        let repository = CloudKitTaskRepository()
        let sharedZoneID = CKRecordZone.ID(
            zoneName: "Household",
            ownerName: "household-owner"
        )

        await #expect(throws: CloudKitError.alreadyParticipatesInHousehold) {
            try await repository.createHousehold(
                lookupZone: { scope in
                    scope == .shared ? sharedZoneID : nil
                },
                saveZone: { _ in
                    Issue.record("A resident who already participates must not create a zone.")
                }
            )
        }
    }
    
    @Test("Creating household succeeds without saving another one when user already owns one")
    @MainActor
    func creatingHouseholdSucceedsWithoutSavingWhenUserAlreadyOwnsOne() async throws {
        let repository = CloudKitTaskRepository()
        let privateZoneID = CKRecordZone.ID(
            zoneName: "Household",
            ownerName: "house-owner"
        )
        
        try await repository.createHousehold(
            lookupZone: { scope in
                scope == .private ? privateZoneID : nil
            },
            saveZone: { _ in
                Issue.record("Saving a new zone was unexpected because the user already owns a household.")
            }
        )
    }

    @Test("A new task starts pending and uses the provided record ID")
    func newTaskHasPendingStatusAndUsesProvidedID() {
        let repository = CloudKitTaskRepository()
        let zoneID = CKRecordZone(zoneName: "Household").zoneID
        let taskID = CKRecord.ID(recordName: "wash-dishes", zoneID: zoneID)
        let draft = ChoreDraft(
            title: "Wash the dishes",
            iconKey: "dish",
            scheduledDate: nil,
            repeatDays: []
        )

        let record = repository.makeTaskRecord(from: draft, id: taskID)

        #expect(record.recordType == "Task")
        #expect(record["status"] as? String == "pending")
        #expect(record.recordID == taskID)
    }

    @Test("A new task preserves the fields from its draft")
    func newTaskPreservesDraftFields() {
        let repository = CloudKitTaskRepository()
        let zoneID = CKRecordZone(zoneName: "Household").zoneID
        let taskID = CKRecord.ID(recordName: "water-plants", zoneID: zoneID)
        let scheduledDate = Date(timeIntervalSince1970: 1_800_000_000)
        let draft = ChoreDraft(
            title: "Water the plants",
            iconKey: "plant",
            scheduledDate: scheduledDate,
            repeatDays: [.monday, .thursday]
        )

        let record = repository.makeTaskRecord(from: draft, id: taskID)

        #expect(record["title"] as? String == draft.title)
        #expect(record["iconKey"] as? String == draft.iconKey)
        #expect(record["scheduledDate"] as? Date == scheduledDate)

        let storedDays = record["repeatDays"] as? [String]
        #expect(storedDays == [WeekDay.monday.rawValue, WeekDay.thursday.rawValue])
    }
}
 ⁠

---

### Arquivo: \⁠ ./LeafTests/HouseholdModelsTests.swift\ ⁠
⁠ swift
//
//  HouseholdModelsTests.swift
//  Leaf
//
//  Created by Isabella Avelina on 08/12/26.
//

// MARK: - Resumo dos testes
// O que cada teste faz:
// - validTimeZone: um identificador de fuso válido vira TimeZone.
// - invalidTimeZone: um identificador de fuso inválido lança invalidTimeZone.
// - unknownAvatarFallsBack: avatar desconhecido cai em Avatar1.
// - repeatDaysAreStoredSorted: makeTaskRecord guarda os dias de repetição em ordem alfabética.
// - nilScheduledDateIsNotStored: rascunho sem data não grava data agendada no registro.


import CloudKit
import Foundation
import Testing
@testable import Leaf

@Suite("Household models")
struct HouseholdModelsTests {

    private let zoneID = CKRecordZone.ID(zoneName: "Household", ownerName: CKCurrentUserDefaultName)

    private func makeHousehold(timeZoneIdentifier: String) -> HouseholdInfo {
        HouseholdInfo(
            id: CKRecord.ID(recordName: "household", zoneID: zoneID),
            name: "Casa",
            createdAt: Date(),
            adminResidentID: CKRecord.ID(recordName: "resident-1", zoneID: zoneID),
            timeZoneIdentifier: timeZoneIdentifier
        )
    }

    @Test("Um identificador de fuso válido é convertido em TimeZone")
    func validTimeZone() throws {
        let household = makeHousehold(timeZoneIdentifier: "America/Sao_Paulo")

        #expect(try household.timeZone.identifier == "America/Sao_Paulo")
    }

    @Test("Um identificador de fuso inválido lança invalidTimeZone")
    func invalidTimeZone() {
        let household = makeHousehold(timeZoneIdentifier: "Marte/Olympus")

        #expect(throws: HouseholdRepositoryError.invalidTimeZone(identifier: "Marte/Olympus")) {
            _ = try household.timeZone
        }
    }

    @Test("Avatar desconhecido cai em Avatar1")
    func unknownAvatarFallsBack() {
        let profile = ResidentProfile(
            id: CKRecord.ID(recordName: "resident-1", zoneID: zoneID),
            name: "Ana",
            color: "postItBlue",
            avatar: "NaoExiste",
            accountRecordName: "_account-1",
            householdID: CKRecord.ID(recordName: "household", zoneID: zoneID)
        )

        #expect(profile.face == .avatar1)
    }

    @Test("makeTaskRecord guarda os dias de repetição em ordem alfabética")
    func repeatDaysAreStoredSorted() {
        let repository = CloudKitTaskRepository()
        let draft = ChoreDraft(
            title: "Lixo",
            iconKey: "Trash",
            scheduledDate: nil,
            repeatDays: [.wednesday, .monday, .friday]
        )

        let record = repository.makeTaskRecord(
            from: draft,
            id: CKRecord.ID(recordName: "t", zoneID: zoneID)
        )

        #expect(record["repeatDays"] as? [String] == ["friday", "monday", "wednesday"])
    }

    @Test("Um rascunho sem data limpa a data agendada do registro")
    func nilScheduledDateIsNotStored() {
        let repository = CloudKitTaskRepository()
        let draft = ChoreDraft(
            title: "Lixo",
            iconKey: "Trash",
            scheduledDate: nil,
            repeatDays: []
        )

        let record = repository.makeTaskRecord(
            from: draft,
            id: CKRecord.ID(recordName: "t", zoneID: zoneID)
        )

        #expect(record["scheduledDate"] == nil)
    }
}
 ⁠

---

