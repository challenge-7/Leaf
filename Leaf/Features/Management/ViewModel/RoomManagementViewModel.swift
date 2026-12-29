//
//  RoomManagementViewModel.swift
//  Leaf
//
//  Created by Gabriel Groppo on 28/12/26.
//

import Foundation
import Observation

/// Manages the rooms displayed in the household management screen.
///
/// Coordinates room creation, renaming, validation and CloudKit loading.
@MainActor
@Observable
final class RoomManagementViewModel {

    /// The rooms available in the household.
    private(set) var rooms: [Room] = []

    /// Whether the room list is being loaded.
    private(set) var isLoading = false

    /// Whether a room is being created.
    private(set) var isCreatingRoom = false

    /// Whether a room is being renamed.
    private(set) var isRenamingRoom = false
    
    /// Whether a room deletion is in progress.
    private(set) var isDeletingRoom = false

    /// The error message of the last operation.
    private(set) var errorMessage: String?

    /// The CloudKit database and zone of the household.
    private let context: HouseholdContext

    /// The repository responsible for room persistence.
    private let repository = CloudKitRoomRepository()

    /// Creates a view model for the specified household.
    ///
    /// - Parameter context: The database and zone of the household.
    init(context: HouseholdContext) {
        self.context = context
    }

    /// Loads all rooms belonging to the household.
    func loadRooms() async {
        isLoading = true
        errorMessage = nil

        defer {
            isLoading = false
        }

        do {
            rooms = try await repository.listRooms(in: context)
        } catch {
            errorMessage = error.leafMessage
        }
    }

    /// Checks whether a room with the given name already exists.
    ///
    /// The comparison ignores capitalization, accents and surrounding spaces.
    ///
    /// - Parameter name: The name entered by the user.
    /// - Returns: `true` if a matching room exists.
    func isDuplicateName(_ name: String) -> Bool {
        let normalizedName = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )

        guard !normalizedName.isEmpty else {
            return false
        }

        return rooms.contains { room in
            room.name
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: .current
                ) == normalizedName
        }
    }

    /// Creates a room and immediately updates the displayed list.
    ///
    /// - Parameter name: The name of the new room.
    /// - Returns: `true` if the room was created successfully.
    func createRoom(named name: String) async -> Bool {
        guard !isCreatingRoom else {
            return false
        }

        isCreatingRoom = true
        errorMessage = nil

        defer {
            isCreatingRoom = false
        }

        do {
            let createdRoom = try await repository.createRoom(
                name: name,
                in: context
            )

            if !rooms.contains(where: { $0.id == createdRoom.id }) {
                rooms.append(createdRoom)
            }

            sortRooms()
            return true
        } catch {
            errorMessage = error.leafMessage
            return false
        }
    }

    /// Renames an existing room and updates the displayed list.
    ///
    /// - Parameters:
    ///   - room: The room to rename.
    ///   - name: The new name of the room.
    /// - Returns: `true` if the room was renamed successfully.
    func renameRoom(_ room: Room, to name: String) async -> Bool {
        guard !isRenamingRoom else {
            return false
        }

        isRenamingRoom = true
        errorMessage = nil

        defer {
            isRenamingRoom = false
        }

        do {
            let updatedRoom = try await repository.renameRoom(
                room,
                to: name,
                in: context
            )

            if let index = rooms.firstIndex(where: { $0.id == room.id }) {
                rooms[index] = updatedRoom
            }

            sortRooms()
            return true
        } catch {
            errorMessage = error.leafMessage
            return false
        }
    }
    
    /// Deletes a room while preserving its associated tasks.
    ///
    /// The repository moves the room's tasks to the default room
    /// before deleting the original room record.
    ///
    /// - Parameter room: The room to be deleted.
    /// - Returns: `true` if the room was deleted successfully.
    func deleteRoom(_ room: Room) async -> Bool {
        guard !isDeletingRoom else {
            return false
        }

        isDeletingRoom = true
        errorMessage = nil

        defer {
            isDeletingRoom = false
        }

        do {
            try await repository.deleteRoom(
                room,
                in: context
            )

            rooms.removeAll { $0.id == room.id }

            return true
        } catch {
            errorMessage = error.leafMessage
            return false
        }
    }

    /// Sorts the rooms alphabetically by their displayed names.
    private func sortRooms() {
        rooms.sort {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
