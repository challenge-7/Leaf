//
//  RoomManagementView.swift
//  Leaf
//
//  Created by Gabriel Groppo on 28/12/26.
//

import SwiftUI

/// Displays and manages the rooms belonging to a household.
struct RoomManagementView: View {

    /// The view model responsible for room management.
    @State private var viewModel: RoomManagementViewModel

    /// Whether the room creation sheet is presented.
    @State private var showsCreateRoom = false

    /// The room selected for renaming.
    @State private var roomToRename: Room?
    
    /// The room selected for deletion.
    @State private var roomToDelete: Room?

    /// Creates the room management screen for a household.
    ///
    /// - Parameter context: The CloudKit database and zone of the household.
    init(context: HouseholdContext) {
        _viewModel = State(
            initialValue: RoomManagementViewModel(context: context)
        )
    }

    var body: some View {
        List {
            if let errorMessage = viewModel.errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if viewModel.isLoading {
                ProgressView("Carregando cômodos...")
            } else {
                ForEach(viewModel.rooms) { room in
                    roomRow(room)
                }
            }
        }
        .navigationTitle("Cômodos")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showsCreateRoom = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Adicionar cômodo")
            }
        }
        .alert(
            "Excluir cômodo?",
            isPresented: Binding(
                get: { roomToDelete != nil },
                set: { if !$0 { roomToDelete = nil } }
            )
        ) {
            Button("Cancelar", role: .cancel) {
                roomToDelete = nil
            }

            Button("Excluir cômodo", role: .destructive) {
                guard let room = roomToDelete else { return }

                roomToDelete = nil

                Task {
                    _ = await viewModel.deleteRoom(room)
                }
            }
        } message: {
            if let room = roomToDelete {
                Text(
                    "Deseja excluir o cômodo \"\(room.name)\"? "
                    + "As tarefas associadas serão transferidas para "
                    + "\"Outros\" e não serão apagadas."
                )
            }
        }
        .sheet(isPresented: $showsCreateRoom) {
            RoomCreationView(viewModel: viewModel)
                .presentationDetents([.height(300)])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $roomToRename) { room in
            RoomRenamingView(
                room: room,
                viewModel: viewModel
            )
            .presentationDetents([.height(300)])
            .presentationDragIndicator(.visible)
        }
        .task {
            await viewModel.loadRooms()
        }
    }

    /// Displays a room with its available management actions.
    ///
    /// - Parameter room: The room represented by the row.
    private func roomRow(_ room: Room) -> some View {
        HStack {
            Text(room.name)

            Spacer()

            if room.isDefault {
                Text("Padrão")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Menu {
                    Button {
                        prepareRename(room)
                    } label: {
                        Label("Editar", systemImage: "pencil")
                    }

                    Button(role: .destructive) {
                        roomToDelete = room
                    } label: {
                        Label("Excluir", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Opções de \(room.name)")
            }
        }
        .swipeActions(edge: .trailing) {
            if !room.isDefault {
                Button {
                    prepareRename(room)
                } label: {
                    Label("Editar", systemImage: "pencil")
                }
                .tint(.blue)

                Button(role: .destructive) {
                    roomToDelete = room
                } label: {
                    Label("Excluir", systemImage: "trash")
                }
            }
        }
    }

    /// Selects the room to be renamed and presents its editing sheet.
    ///
    /// - Parameter room: The room to be edited.
    private func prepareRename(_ room: Room) {
        roomToRename = room
    }
}
