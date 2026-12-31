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
        ZStack {
            tabs
            // Навигатор поверх вкладок. Свёрнутый — остаётся жив (маршрут и голос продолжаются),
            // просто не виден; сверху вкладок — плашка, чтобы развернуть.
            if let target = router.navTarget {
                CarNavigationView(target: target)
                    .id(target.id)
                    .opacity(router.navMinimized ? 0 : 1)
                    .allowsHitTesting(!router.navMinimized)
                    .accessibilityHidden(router.navMinimized)
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: router.navMinimized)
        .animation(.easeInOut(duration: 0.25), value: router.navTarget?.id)
        .onAppear { DispatchQueue.main.async { KeyboardDismiss.install() } }
        // Файл выгрузки, открытый из «Поделиться» / AirDrop («Открыть в Pulse Drive»), — импорт поездок.
        .onOpenURL { url in
            guard url.isFileURL, url.pathExtension.lowercased() == "json" else { return }
            router.importSummary = TripImporter.run(url)
        }
        .alert("Импорт поездок", isPresented: Binding(
            get: { router.importSummary != nil },
            set: { if !$0 { router.importSummary = nil } }), presenting: router.importSummary) { _ in
            Button("OK") { router.importSummary = nil }
        } message: { summary in
            Text(summary.text)
        }
        // По прибытии в несохранённое место: «Сохранить ли новое место назначения?» (ответ голосом или кнопкой).
        .alert("Сохранить новое место назначения?", isPresented: Binding(
            get: { router.arrivalToSave != nil },
            set: { if !$0 { router.arrivalToSave = nil } }), presenting: router.arrivalToSave) { target in
            Button("Сохранить") {
                router.arrivalToSave = nil
                VoiceCommander.shared.stop()
                ArrivalPrompt.save(target)
            }
            Button("Не сохранять", role: .cancel) {
                router.arrivalToSave = nil
                VoiceCommander.shared.stop()
            }
        } message: { target in
            Text(target.name)
        }
    }

    @ViewBuilder
    private var tabs: some View {
        if AppVariant.newInterface {
            labTabs
        } else {
            classicTabs
        }
    }

    /// Новый интерфейс: «Куда едем» (стартовый), «Поездка» (трек и навигация), «История», «Авто».
    private var labTabs: some View {
        TabView(selection: $router.selectedTab) {
            NavigationStack { CarPlacesView() }
                .tabItem { Label("Куда едем", systemImage: "magnifyingglass") }
                .tag(MainTab.go)
            NavigationStack { TripHomeView() }
                .tabItem { Label("Поездка", systemImage: "car.side") }
                .tag(MainTab.trip)
            NavigationStack { CarJournalView() }
                .tabItem { Label("История", systemImage: "clock.arrow.circlepath") }
                .tag(MainTab.history)
            NavigationStack { AutoView() }
                .tabItem { Label("Авто", systemImage: "car") }
                .tag(MainTab.auto)
            #if LAB
            NavigationStack { LabDeveloperView() }
                .tabItem { Label("Lab", systemImage: "flask") }
                .tag(MainTab.lab)
            #endif
        }
        .tint(PulseStyle.coral)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top, spacing: 0) {
            if router.navTarget != nil, router.navMinimized { NavMiniBar() }
        }
        .overlay(alignment: .top) {
            VoiceStatusBanner()
                .padding(.horizontal, 12)
                .padding(.top, 4)
        }
        #if LAB
        .overlay(alignment: .topTrailing) {
            LabBadge()
                .padding(.trailing, 12)
                .allowsHitTesting(false)
        }
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { CarTripService.shared.wake() }
        }
    }

    /// Прежний интерфейс (рабочая Pulse Drive).
    private var classicTabs: some View {
        TabView {
            NavigationStack { CarMonitorView() }
                .tabItem { Label("Приборы", systemImage: "gauge.with.dots.needle.67percent") }
            NavigationStack { CarJournalView() }
                .tabItem { Label("Журнал", systemImage: "list.bullet.rectangle") }
            NavigationStack { CarPlacesView() }
                .tabItem { Label("Места", systemImage: "mappin.and.ellipse") }
            NavigationStack { CarSettingsView() }
                .tabItem { Label("Машина", systemImage: "car") }
            #if LAB
            NavigationStack { LabDeveloperView() }
                .tabItem { Label("Lab", systemImage: "flask") }
            #endif
        }
        .tint(.red)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .top, spacing: 0) {
            if router.navTarget != nil, router.navMinimized { NavMiniBar() }
        }
        // Ответы голосового помощника видны на любой вкладке.
        .overlay(alignment: .top) {
            VoiceStatusBanner()
                .padding(.horizontal, 12)
                .padding(.top, 4)
        }
        #if LAB
        // Сразу видно, что это не рабочая версия.
        .overlay(alignment: .topTrailing) {
            LabBadge()
                .padding(.trailing, 12)
                .allowsHitTesting(false)
        }
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { CarTripService.shared.wake() }
        }
    }
}

/// Плашка свёрнутого навигатора над вкладками: куда едем, прибытие; касание разворачивает.
struct NavMiniBar: View {
    @ObservedObject private var router = AppRouter.shared

    var body: some View {
        Button {
            router.navMinimized = false
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "location.north.line.fill")
                    .font(.headline)
                VStack(alignment: .leading, spacing: 1) {
                    Text(router.navTarget?.name ?? "Навигация")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if !router.navStatus.isEmpty {
                        Text(router.navStatus)
                            .font(.caption.monospacedDigit())
                            .opacity(0.9)
                    }
                }
                Spacer(minLength: 0)
                Text("Развернуть")
                    .font(.subheadline.weight(.semibold))
                Image(systemName: "chevron.up")
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color(red: 0.0, green: 0.42, blue: 0.95))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Вернуться в навигатор")
    }
}
