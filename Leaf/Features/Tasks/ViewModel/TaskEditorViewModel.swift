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
    /// The record ID of the room selected for the task.
    var roomID: CKRecord.ID?
    
    
    /// The rooms available in the current household.
    private(set) var rooms: [Room] = []
    /// Whether the household rooms are being loaded.
    private(set) var isLoadingRooms = false
    /// The error of the last room-loading operation, if it failed.
    private(set) var roomsError: (any Error)?
    /// Whether a save is in progress.
    private(set) var isSaving = false
    /// The error of the last save, if it failed.
    private(set) var saveError: (any Error)?
    
    private(set) var createdTask: CKRecord?

    private let repository: any TaskRepositoryProtocol
    /// The task being edited, or `nil` when creating a task.
    private let taskID: CKRecord.ID?
    /// The repository used to manage household rooms.
    private let roomRepository = CloudKitRoomRepository()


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
        
        let roomReference = task?["room"] as? CKRecord.Reference
        roomID = roomReference?.recordID

    }
    
    /// Loads the household rooms and ensures the default room exists.
    ///
    /// Selects the default room when the task has no valid room association.
    ///
    /// - Parameter context: The CloudKit database and zone of the household.
    func loadRooms(in context: HouseholdContext) async {
        isLoadingRooms = true
        roomsError = nil

        defer {
            isLoadingRooms = false
        }

        do {
            let defaultRoom = try await roomRepository.getOrCreateDefaultRoom(
                in: context
            )

            let loadedRooms = try await roomRepository.listRooms(
                in: context
            )

            rooms = loadedRooms

            if roomID == nil || !loadedRooms.contains(where: { $0.id == roomID }) {
                roomID = defaultRoom.id
            }

        } catch {
            roomsError = error
        }
    }
    
    /// Loads rooms from the household of the signed-in user.
    ///
    /// Resolves the household context before loading its rooms.
    func loadRooms() async {
        do {
            let context = try await CloudKitTaskRepository().householdContext()
            await loadRooms(in: context)
        } catch {
            roomsError = error
        }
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
            repeatDays: repeatDays,
            roomID: roomID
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
