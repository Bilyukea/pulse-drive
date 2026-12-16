import SwiftUI
import SwiftData

/// Одна база на всё приложение.
@MainActor
enum MainStore {
    static let shared = Store.make()
}

@main
@MainActor
struct PulseDriveApp: App {
    init() {
        GoogleNav.configure()
        // Журнал пробегов: ждём адаптер OBD2 в фоне (если он сопряжён и журнал включён).
        CarTripService.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .modelContainer(MainStore.shared.container)
    }
}

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var router = AppRouter.shared

    var body: some View {
        TabView {
            NavigationStack { CarMonitorView() }
                .tabItem { Label("Приборы", systemImage: "gauge.with.dots.needle.67percent") }
            NavigationStack { CarJournalView() }
                .tabItem { Label("Журнал", systemImage: "list.bullet.rectangle") }
            NavigationStack { CarPlacesView() }
                .tabItem { Label("Места", systemImage: "mappin.and.ellipse") }
            NavigationStack { CarSettingsView() }
                .tabItem { Label("Машина", systemImage: "car") }
        }
        .tint(.red)
        // Навигатор открывается поверх любой вкладки: из «Мест» и по команде Siri.
        .fullScreenCover(item: $router.navTarget) { target in
            CarNavigationView(target: target)
        }
        // Ответы голосового помощника видны на любой вкладке.
        .overlay(alignment: .top) {
            VoiceStatusBanner()
                .padding(.horizontal, 12)
                .padding(.top, 4)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { CarTripService.shared.wake() }
        }
    }
}
