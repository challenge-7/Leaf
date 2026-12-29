//
//  CloudKitRoomRepository.swift
//  Leaf
//
//  Created by Gabriel Groppo on 28/12/26.
//

import Foundation
import CloudKit

struct CloudKitRoomRepository{
    func createRoom(
        name: String,
        isDefault: Bool = false,
        in context: HouseholdContext
    ) async throws -> Room {

        let trimmedName = name.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !trimmedName.isEmpty else {
            throw RoomError.emptyName
        }

        let roomID = CKRecord.ID(
            recordName: UUID().uuidString,
            zoneID: context.zoneID
        )

        let record = CKRecord(
            recordType: "Room",
            recordID: roomID
        )

        record["name"] = trimmedName
        record["isDefault"] = NSNumber(value: isDefault)

        let savedRecord = try await context.database.save(record)

        return Room(
            id: savedRecord.recordID,
            name: trimmedName,
            isDefault: isDefault
        )
    }
    
    /// Fetches all rooms belonging to the household.
    ///
    /// Retrieves every CloudKit query page and sorts the rooms by name.
    ///
    /// - Parameter context: The database and zone of the household.
    /// - Returns: The rooms sorted alphabetically.
    /// - Throws: An error if a record or query page cannot be loaded.
    func listRooms(
        in context: HouseholdContext
    ) async throws -> [Room] {

        let query = CKQuery(
            recordType: "Room",
            predicate: NSPredicate(value: true)
        )

        var page = try await context.database.records(
            matching: query,
            inZoneWith: context.zoneID
        )

        var rooms: [Room] = []

        while true {
            for (_, recordResult) in page.matchResults {
                let record = try recordResult.get()

                guard let name = record["name"] as? String else {
                    continue
                }

                let isDefault = (record["isDefault"] as? NSNumber)?
                    .boolValue ?? false

                let room = Room(
                    id: record.recordID,
                    name: name,
                    isDefault: isDefault
                )

                rooms.append(room)
            }

            guard let cursor = page.queryCursor else {
                break
            }

            try Task.checkCancellation()

            page = try await context.database.records(
                continuingMatchFrom: cursor
            )
        }

        return rooms.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    
    func getOrCreateDefaultRoom(
        in context: HouseholdContext
    ) async throws -> Room {

        let roomID = CKRecord.ID(
            recordName: "room-default-others",
            zoneID: context.zoneID
        )

        if let existingRecord = try await CloudKitSupport.fetchExistingRecord(
            withID: roomID,
            in: context.database
        ) {
            return Room(
                id: existingRecord.recordID,
                name: existingRecord["name"] as? String ?? "Outros",
                isDefault: true
            )
        }

        let record = CKRecord(
            recordType: "Room",
            recordID: roomID
        )

        record["name"] = "Outros"
        record["isDefault"] = NSNumber(value: true)

        do {
            let savedRecord = try await context.database.save(record)

            return Room(
                id: savedRecord.recordID,
                name: "Outros",
                isDefault: true
            )
        } catch let error as CKError where error.code == .serverRecordChanged {
            let existingRecord = try await context.database.record(for: roomID)

            return Room(
                id: existingRecord.recordID,
                name: existingRecord["name"] as? String ?? "Outros",
                isDefault: true
            )
        }
    }
    
    func renameRoom(
        _ room: Room,
        to newName: String,
        in context: HouseholdContext
    ) async throws -> Room {

        guard !room.isDefault,
              room.id.recordName != "room-default-others" else {
            throw RoomError.cannotEditDefaultRoom
        }

        let trimmedName = newName.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !trimmedName.isEmpty else {
            throw RoomError.emptyName
        }

        try CloudKitSupport.validateZoneMatch(
            recordID: room.id,
            context: context
        )

        let record = try await context.database.record(
            for: room.id
        )

        guard record.recordType == "Room",
              (record["isDefault"] as? NSNumber)?.boolValue != true else {
            throw RoomError.cannotEditDefaultRoom
        }

        record["name"] = trimmedName

        let savedRecord = try await context.database.save(record)

        return Room(
            id: savedRecord.recordID,
            name: trimmedName,
            isDefault: false
        )
    }
    
    /// Fetches the tasks associated with a specific room.
    ///
    /// Uses the existing task repository to retrieve household tasks
    /// and filters them by their CloudKit room reference.
    ///
    /// - Parameters:
    ///   - room: The room whose tasks should be retrieved.
    ///   - context: The database and zone of the household.
    /// - Returns: The tasks associated with the specified room.
    /// - Throws: An error if the task list cannot be loaded completely.
    func listTasks(
        for room: Room,
        in context: HouseholdContext
    ) async throws -> [CKRecord] {

        let taskRepository = CloudKitTaskRepository(
            readContext: context
        )

        let result = try await taskRepository.listTasks(
            in: context
        )

        guard result.failureCount == 0 else {
            throw RoomError.incompleteTaskList
        }

        return result.tasks.filter { task in
            guard let reference = task["room"] as? CKRecord.Reference else {
                return false
            }

            return reference.recordID == room.id
        }
    }
    
    /// Deletes a room after moving its tasks to the default room.
    ///
    /// Preserves all associated tasks by updating their room references
    /// before removing the original room record.
    ///
    /// - Parameters:
    ///   - room: The room to delete.
    ///   - context: The database and zone of the household.
    /// - Throws: An error if the room cannot be deleted or a task update fails.
    func deleteRoom(
        _ room: Room,
        in context: HouseholdContext
    ) async throws {

        guard !room.isDefault,
              room.id.recordName != "room-default-others" else {
            throw RoomError.cannotDeleteDefaultRoom
        }

        try CloudKitSupport.validateZoneMatch(
            recordID: room.id,
            context: context
        )

        let existingRoom = try await context.database.record(
            for: room.id
        )

        guard existingRoom.recordType == "Room",
              (existingRoom["isDefault"] as? NSNumber)?.boolValue != true else {
            throw RoomError.cannotDeleteDefaultRoom
        }

        let defaultRoom = try await getOrCreateDefaultRoom(
            in: context
        )

        let associatedTasks = try await listTasks(
            for: room,
            in: context
        )

        for task in associatedTasks {
            task["room"] = CKRecord.Reference(
                recordID: defaultRoom.id,
                action: .none
            )

            _ = try await context.database.save(task)
        }

        _ = try await context.database.deleteRecord(
            withID: room.id
        )
    }
}
/// Errors that can occur during room management.
enum RoomError: Error {
    case emptyName
    case cannotEditDefaultRoom
    case cannotDeleteDefaultRoom
    case incompleteTaskList
}
