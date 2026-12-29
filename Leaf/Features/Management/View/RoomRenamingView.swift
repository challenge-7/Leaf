//
//  RoomRenamingView.swift
//  Leaf
//
//  Created by Gabriel Groppo on 28/12/26.
//
    
import SwiftUI

/// A form for renaming an existing household room.
///
/// Updates the room without changing its CloudKit record ID.
struct RoomRenamingView: View {

    /// Dismisses the renaming form.
    @Environment(\.dismiss) private var dismiss

    /// The room being renamed.
    let room: Room

    /// The view model responsible for updating the room.
    let viewModel: RoomManagementViewModel

    /// The name entered by the user.
    @State private var roomName: String

    /// Whether the entered name contains non-whitespace characters.
    private var isValidName: Bool {
        !roomName.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
    }

    /// Creates the renaming form with the room's current name.
    ///
    /// - Parameters:
    ///   - room: The room to rename.
    ///   - viewModel: The view model responsible for room management.
    init(room: Room, viewModel: RoomManagementViewModel) {
        self.room = room
        self.viewModel = viewModel

        _roomName = State(initialValue: room.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Nome do cômodo", text: $roomName)
                        .textInputAutocapitalization(.words)
                } header: {
                    Text("Nome")
                }

                if let errorMessage = viewModel.errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetsToolbar(
                    onConfirm: {
                        Task {
                            let success = await viewModel.renameRoom(
                                room,
                                to: roomName
                            )

                            if success {
                                dismiss()
                            }
                        }
                    },
                    onClose: {
                        dismiss()
                    },
                    title: "Editar cômodo",
                    isConfirmDisabled: !isValidName || viewModel.isRenamingRoom,
                    isSaving: viewModel.isRenamingRoom,
                    confirmAccessibilityLabel: "Salvar alterações"
                )
            }
            .interactiveDismissDisabled(viewModel.isRenamingRoom)
        }
    }
}
