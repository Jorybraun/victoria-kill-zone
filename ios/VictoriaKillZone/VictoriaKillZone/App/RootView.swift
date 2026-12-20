import SwiftUI

struct RootView: View {
  @StateObject private var store: LobbyStore

  init(environment: AppEnvironment = .liveOrShell()) {
    _store = StateObject(wrappedValue: LobbyStore(environment: environment))
  }

  var body: some View {
    NavigationStack {
      ZStack {
        VKZPalette.background
          .ignoresSafeArea()

        if store.waitingForFirstSnapshot {
          VStack(spacing: 16) {
            ProgressView().tint(.white)
            Text("Connecting to duel").font(.title2.bold())
            Button("Retry connection", action: store.retryLobbyConnection)
              .buttonStyle(VKZPrimaryButtonStyle())
            Button("Return home", action: store.leave)
              .buttonStyle(VKZSecondaryButtonStyle())
          }
          .padding(20).frame(maxWidth: 420)
        } else {
          content
        }
      }
      .foregroundStyle(VKZPalette.text)
      .animation(.easeInOut(duration: 0.2), value: store.route)
      .alert(
        "Unable to Continue",
        isPresented: Binding(
          get: { store.errorMessage != nil && !showsInlineCombatErrors },
          set: { isPresented in
            if !isPresented { store.dismissError() }
          }
        )
      ) {
        Button("OK") {
          store.dismissError()
        }
      } message: {
        Text(store.errorMessage ?? "SOMETHING WENT WRONG")
      }
    }
    .onOpenURL { store.openInviteLink($0) }
  }

  @ViewBuilder private var content: some View {
    switch store.route {
    case .home:
      HomeView(store: store)
    case .join:
      JoinDuelView(store: store)
    case .waiting(let room):
      WaitingRoomView(room: room, store: store)
    case .active(let duel):
      if let arena = store.realtimeArena {
        RealtimeArenaView(controller: arena, onLeave: store.leave)
          .id(arena.session.matchId)
      } else {
        ActiveDuelView(duel: duel, combat: store.duel, store: store)
      }
    }
  }

  /// Combat feedback is shown inline by `ActiveDuelView`; a modal would
  /// interrupt aiming.
  private var showsInlineCombatErrors: Bool {
    guard store.realtimeArena == nil else { return false }
    if case .active(let duel) = store.route { return duel.phase == .running }
    return false
  }

}
