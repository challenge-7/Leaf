//
//  RoomCreationView.swift
//  Leaf
//
//  Created by Gabriel Groppo on 28/12/26.
//

import SwiftUI

/// A form for creating a room in the current household.
///
/// Warns about duplicate names without preventing their creation.
struct RoomCreationView: View {

    /// Dismisses the creation form.
    @Environment(\.dismiss) private var dismiss

    /// The view model responsible for room creation and validation.
    let viewModel: RoomManagementViewModel

    /// The name entered by the user.
    @State private var roomName = ""

    /// Whether the entered name matches an existing room.
    private var isDuplicate: Bool {
        viewModel.isDuplicateName(roomName)
    }

    /// Whether the entered name contains non-whitespace characters.
    private var isValidName: Bool {
        !roomName.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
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

                if isDuplicate {
                    Section {
                        Label {
                            Text(
                                "Já existe um cômodo com esse nome. "
                                + "Você pode adicioná-lo mesmo assim."
                            )
                        } icon: {
                            Image(systemName: "info.circle")
                        }
                        .foregroundStyle(.secondary)
                    }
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
                            let success = await viewModel.createRoom(
                                named: roomName
                            )

                            if success {
                                dismiss()
                            }
                        }
                    },
                    onClose: {
                        dismiss()
                    },
                    title: "Novo cômodo",
                    isConfirmDisabled: !isValidName || viewModel.isCreatingRoom,
                    isSaving: viewModel.isCreatingRoom,
                    confirmAccessibilityLabel: "Adicionar cômodo"
                )
            }
            .interactiveDismissDisabled(viewModel.isCreatingRoom)
        }
    }
}
