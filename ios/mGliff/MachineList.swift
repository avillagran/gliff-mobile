import SwiftUI

struct MachineList: View {
    @EnvironmentObject private var store: MachineStore
    @State private var editing: Machine?
    let open: (Machine, Use) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16)], spacing: 16) {
                    ForEach(store.machines) { machine in
                        MachineCard(machine: machine, edit: { editing = machine }, open: { open(machine, $0) })
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .overlay {
                if store.machines.isEmpty {
                    ContentUnavailableView {
                        Label("No computers yet", systemImage: "desktopcomputer")
                    } description: {
                        Text("Add a computer that has Gliff installed. You can control it from here or use this device as one more screen for it.")
                    } actions: {
                        Button("Add computer") { editing = Machine() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("mGliff")
            .toolbar {
                Button("Add computer", systemImage: "plus") { editing = Machine() }
            }
            .sheet(item: $editing) { MachineEditor(machine: $0) }
        }
    }
}

private struct MachineCard: View {
    @EnvironmentObject private var store: MachineStore
    let machine: Machine
    let edit: () -> Void
    let open: (Use) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Image(systemName: "desktopcomputer")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(machine.title).font(.headline).lineLimit(1)
                    if !machine.name.isEmpty {
                        Text(machine.address).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Menu {
                    Button("Edit", systemImage: "pencil", action: edit)
                    Button("Delete", systemImage: "trash", role: .destructive) { store.remove(machine) }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).padding(4)
                }
                .accessibilityLabel("Options")
            }
            HStack {
                Button { open(.control) } label: {
                    Label("Control", systemImage: "cursorarrow.motionlines").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button { open(.extraScreen) } label: {
                    Label("Extra screen", systemImage: "rectangle.on.rectangle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }
}

struct MachineEditor: View {
    @EnvironmentObject private var store: MachineStore
    @Environment(\.dismiss) private var dismiss
    @State var machine: Machine

    private var known: Bool { store.machines.contains { $0.id == machine.id } }
    private var valid: Bool { Address(machine.address) != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("user@192.168.1.20", text: $machine.address)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Name (optional)", text: $machine.name)
                } header: {
                    Text("Computer")
                } footer: {
                    Text("Your user name on that computer and its address. Add :port only if its SSH server uses another one.")
                }
                Section {
                    Picker("Position", selection: $machine.side) {
                        Text("Left").tag(ScreenSide.left)
                        Text("Right").tag(ScreenSide.right)
                        Text("Above").tag(ScreenSide.above)
                        Text("Below").tag(ScreenSide.below)
                    }
                } header: {
                    Text("As an extra screen")
                } footer: {
                    Text("Which side of the computer’s screens this one goes on. Extra screens need Omarchy on the computer.")
                }
                Section {
                    Toggle("Full color detail", isOn: $machine.fullColor)
                } footer: {
                    Text("Sharper colored text. Turn it off on a slow network.")
                }
            }
            .navigationTitle(known ? "Edit computer" : "Add computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.put(machine)
                        dismiss()
                    }
                    .disabled(!valid)
                }
            }
        }
    }
}
