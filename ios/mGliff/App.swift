import SwiftUI

@main
struct MGliffApp: App {
    @StateObject private var store = MachineStore()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(store)
        }
    }
}

/// The list of computers, or the one in use.
struct HomeView: View {
    @EnvironmentObject private var store: MachineStore
    @Environment(\.scenePhase) private var phase
    @State private var session: Session?

    var body: some View {
        ZStack {
            MachineList(open: open)
            if let session {
                SessionView(session: session) {
                    session.close()
                    self.session = nil
                }
                .id(session.id)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: session?.id)
        .onChange(of: phase) { _, phase in
            switch phase {
            case .background: session?.pause()
            case .active: session?.resume()
            default: break
            }
        }
        .onChange(of: session == nil) { _, idle in
            UIApplication.shared.isIdleTimerDisabled = !idle
        }
        #if DEBUG
            .task { await TestDrive.run(store: store, open: { open($0, $1); return session }) }
        #endif
    }

    private func open(_ machine: Machine, _ use: Use) {
        session = Session(machine: machine, use: use, store: store)
        session?.connect()
    }
}
