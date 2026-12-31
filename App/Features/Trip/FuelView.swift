import SwiftUI

/// «Авто» → «Топливо»: остаток в баке по журналу, запас хода, заправки и поправка расхода.
struct FuelView: View {
    @ObservedObject private var store = FuelStore.shared
    @AppStorage(FuelStore.capacityKey) private var capacity = FuelStore.defaultCapacity
    @AppStorage(CarPrefs.fuelFactor) private var factor = 1.0
    @AppStorage(CarPrefs.fuelPrice) private var price = 0.0
    @State private var sheet: FillSheet.Kind?

    var body: some View {
        Form {
            Section {
                if let remaining = store.remaining {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("≈\(remaining.liters.short) л")
                                .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                            Text("из \(capacity.short) л").foregroundStyle(.secondary)
                        }
                        ProgressView(value: min(1, remaining.liters / max(1, capacity)))
                            .tint(remaining.liters < 7 ? .red : (remaining.liters < 12 ? .orange : .green))
                        if let range = store.rangeKm {
                            Text("Запас хода ≈ \(Int(range.rounded())) км по расходу последних поездок")
                                .font(.subheadline)
                        }
                        Text("С полного бака \(remaining.since.formatted(.dateTime.day().month().hour().minute()))")
                            .font(.caption).foregroundStyle(.secondary)
                        if remaining.unknownKm > 0.5 {
                            Text("\(Int(remaining.unknownKm.rounded())) км проехано без адаптера — их расход не учтён, остаток завышен.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                } else {
                    Text("Отметьте «Полный бак» после заправки — дальше остаток считается сам по расходу поездок.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button { sheet = .full } label: { Label("Залил полный бак", systemImage: "fuelpump.fill") }
                Button { sheet = .partial } label: { Label("Долил", systemImage: "plus.circle") }
                    .disabled(store.remaining == nil)
            } header: {
                Text("В баке")
            } footer: {
                Text("Остаток — оценка: литры считаются по датчику расхода воздуха с поправкой. Когда в следующий раз "
                     + "заправитесь до полного, введите, сколько залили, — поправка уточнится сама.")
            }

            Section {
                LabeledContent("Объём бака для расчёта, л") {
                    TextField("50", value: $capacity, format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                }
                LabeledContent("Цена топлива, zł за литр") {
                    TextField("6,20", value: $price, format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                }
                LabeledContent("Поправка расхода", value: "×" + factor.formatted(.number.precision(.fractionLength(2))))
                if let note = store.calibrationNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Бак считается не до дна: по паспорту больше, но досуха его никто не вырабатывает.")
            }

            if !store.fills.isEmpty {
                Section("Заправки") {
                    ForEach(Array(store.fills.reversed())) { fill in
                        HStack {
                            Label(fill.full ? "Полный бак" : "Долив", systemImage: fill.full ? "fuelpump.fill" : "plus.circle")
                            Spacer()
                            VStack(alignment: .trailing) {
                                Text(fill.liters.map { "\($0.short) л" } ?? "—").monospacedDigit()
                                Text(fill.date.formatted(.dateTime.day().month().hour().minute()))
                                    .font(.caption).foregroundStyle(.secondary)
                                if let before = store.beforeFill[fill.id] {
                                    Text("перед заправкой ≈\(before.short) л")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if fill.full, let poured = fill.liters {
                                        Text("по расчёту влезало ≈\(max(0, capacity - before).short) л, залито \(poured.short)")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .swipeActions { Button("Удалить", role: .destructive) { store.delete(fill) } }
                    }
                }
            }
        }
        .navigationTitle("Топливо")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.recompute() }
        .onChange(of: capacity) { _, _ in store.recompute() }
        .onChange(of: factor) { _, _ in store.recompute() }
        .sheet(item: $sheet) { kind in
            FillSheet(kind: kind) { store.add($0) }
                .presentationDetents([.medium])
        }
    }
}

/// Отметка заправки: когда и сколько.
struct FillSheet: View {
    enum Kind: String, Identifiable {
        case full, partial
        var id: String { rawValue }
    }

    let kind: Kind
    let done: (FuelFill) -> Void
    @State private var date = Date()
    @State private var liters: Double?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Когда", selection: $date, in: ...Date())
                LabeledContent(kind == .full ? "Залито, л (если знаете)" : "Залито, л") {
                    TextField(kind == .full ? "необязательно" : "10", value: $liters, format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 120)
                }
                if kind == .full {
                    Text("Литры с чека нужны, чтобы уточнить поправку расхода по двум полным бакам. Для первого раза "
                         + "можно не вводить — остаток всё равно станет полным баком.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(kind == .full ? "Полный бак" : "Долив")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        done(FuelFill(date: date, liters: liters.flatMap { $0 > 0 ? $0 : nil }, full: kind == .full))
                        dismiss()
                    }
                    .disabled(kind == .partial && (liters ?? 0) <= 0)
                }
            }
        }
    }
}

/// Карточка топлива на экране «Поездка».
struct FuelHomeCard: View {
    @ObservedObject private var store = FuelStore.shared

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Label("Топливо", systemImage: "fuelpump").font(.headline)
                if let remaining = store.remaining {
                    Text("≈\(remaining.liters.short) л" + (store.rangeKm.map { " · ≈\(Int($0.rounded())) км" } ?? ""))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(remaining.liters < 7 ? Color.red : Color.primary)
                } else {
                    Text("Отметьте полный бак").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
    }
}
