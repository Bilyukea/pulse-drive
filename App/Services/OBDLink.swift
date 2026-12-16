import Foundation
import CoreBluetooth
import UIKit

/// Адаптер, найденный при поиске.
struct OBDAdapterCandidate: Identifiable, Hashable {
    let id: UUID
    var name: String
    var rssi: Int
    /// Устройство объявляет, что принимает подключения; nil — не сообщает.
    var connectable: Bool?
    /// Сервисы из рекламного пакета.
    var services: [String] = []
}

/// Связь с адаптером OBD2 (ELM327) по Bluetooth LE: поиск, сопряжение, очередь команд.
///
/// Работает в фоне: приложение держит постоянный запрос на соединение с сохранённым адаптером,
/// и когда адаптер появляется в эфире (завели машину), система будит приложение — даже если оно
/// было выгружено (восстановление состояния Bluetooth). Не работает только после того, как
/// приложение смахнули из списка запущенных.
///
/// Все вызовы и обратные вызовы — на главном потоке.
final class OBDLink: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let shared = OBDLink()

    enum State: Equatable {
        /// Связь выключена.
        case off
        /// Ждём, пока адаптер появится в эфире.
        case waiting
        /// Соединяемся и настраиваем адаптер.
        case preparing
        /// Адаптер готов принимать команды.
        case ready
    }

    @Published private(set) var state: State = .off
    /// Что не так с Bluetooth; nil — всё в порядке.
    @Published private(set) var bluetoothProblem: String?
    @Published private(set) var found: [OBDAdapterCandidate] = []
    @Published private(set) var isScanning = false
    /// Версия адаптера из ответа на сброс («ELM327 v1.5»).
    @Published private(set) var adapterVersion = ""
    /// Журнал связи: последние шаги подключения и ответы адаптера (для диагностики).
    @Published private(set) var log: [String] = []

    /// Адаптер настроен и готов к запросам.
    var onReady: (() -> Void)?
    /// Связь с адаптером пропала.
    var onDisconnect: (() -> Void)?

    static let adapterIDKey = "car.adapterID"
    static let adapterNameKey = "car.adapterName"
    private static let restoreID = "pl.bilyukea.pulsedrive.obd"

    static var savedAdapterID: UUID? {
        UserDefaults.standard.string(forKey: adapterIDKey).flatMap(UUID.init(uuidString:))
    }
    static var savedAdapterName: String {
        UserDefaults.standard.string(forKey: adapterNameKey) ?? ""
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var pendingServices = 0
    private var seen: [UUID: CBPeripheral] = [:]
    /// Держать соединение с сохранённым адаптером.
    private var wantsLink = false
    private var wantsScan = false
    /// Ищем сохранённый адаптер в эфире, чтобы подключиться к свежему объекту устройства.
    private var huntingSaved = false
    private var connectSerial = 0

    // Очередь команд: адаптер отвечает на одну команду за раз, конец ответа — символ «>».
    private struct Command {
        let text: String
        let timeout: TimeInterval
        let done: (String?) -> Void
    }
    private var queue: [Command] = []
    private var current: Command?
    private var buffer = ""
    private var commandSerial = 0

    var isReady: Bool { state == .ready }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Записать шаг в журнал связи.
    func note(_ text: String) {
        log.insert("\(Self.clock.string(from: Date()))  \(text)", at: 0)
        if log.count > 60 { log.removeLast(log.count - 60) }
    }

    private static func describe(_ state: CBPeripheralState) -> String {
        switch state {
        case .connected: return "подключён"
        case .connecting: return "подключается"
        case .disconnecting: return "отключается"
        default: return "не подключён"
        }
    }

    private static func describe(_ properties: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if properties.contains(.read) { parts.append("read") }
        if properties.contains(.write) { parts.append("write") }
        if properties.contains(.writeWithoutResponse) { parts.append("writeNR") }
        if properties.contains(.notify) { parts.append("notify") }
        if properties.contains(.indicate) { parts.append("indicate") }
        return parts.joined(separator: ",")
    }

    /// Ответ адаптера одной строкой для журнала.
    private static func short(_ response: String?) -> String {
        guard let response else { return "нет ответа" }
        let text = response.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? "пусто" : String(text.prefix(60))
    }

    // MARK: - Управление

    /// Включить связь с сохранённым адаптером (вызывается при запуске приложения и после сопряжения).
    func activate() {
        guard Self.savedAdapterID != nil else { return }
        wantsLink = true
        ensureCentral()
        if central?.state == .poweredOn { connectSaved() }
    }

    /// Выключить связь: соединение разрывается, приложение перестаёт ждать адаптер.
    func deactivate() {
        wantsLink = false
        huntingSaved = false
        connectSerial += 1
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        failAll()
        writeCharacteristic = nil
        notifyCharacteristic = nil
        state = .off
    }

    /// Начать поиск адаптеров для сопряжения (только при открытом приложении).
    func startScan() {
        found = []
        seen = [:]
        wantsScan = true
        ensureCentral()
        if central?.state == .poweredOn { scan() }
    }

    func stopScan() {
        wantsScan = false
        isScanning = false
        if !huntingSaved { central?.stopScan() }
    }

    /// Разорвать текущую попытку и подключиться заново (кнопка в настройках).
    func reconnect() {
        guard Self.savedAdapterID != nil else { return }
        note("Переподключение вручную")
        let wasLinked = state == .ready || state == .preparing
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        failAll()
        writeCharacteristic = nil
        notifyCharacteristic = nil
        bluetoothProblem = nil
        state = .waiting
        wantsLink = true
        if wasLinked { onDisconnect?() }
        ensureCentral()
        guard central?.state == .poweredOn else { return }
        huntSaved()
    }

    /// Запомнить выбранный адаптер и соединиться с ним.
    func pair(_ candidate: OBDAdapterCandidate) {
        stopScan()
        if let peripheral, peripheral.identifier != candidate.id {
            central?.cancelPeripheralConnection(peripheral)
        }
        UserDefaults.standard.set(candidate.id.uuidString, forKey: Self.adapterIDKey)
        UserDefaults.standard.set(candidate.name, forKey: Self.adapterNameKey)
        peripheral = seen[candidate.id]
        note("Сопряжение: \(candidate.name), сигнал \(candidate.rssi) дБм"
             + (candidate.connectable == false ? ", устройство сообщает, что подключений не принимает" : ""))
        activate()
    }

    /// Забыть адаптер.
    func forget() {
        deactivate()
        peripheral = nil
        UserDefaults.standard.removeObject(forKey: Self.adapterIDKey)
        UserDefaults.standard.removeObject(forKey: Self.adapterNameKey)
        UserDefaults.standard.removeObject(forKey: "car.busProtocol")
        adapterVersion = ""
    }

    private func ensureCentral() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID])
    }

    private func scan() {
        central?.scanForPeripherals(withServices: nil, options: nil)
        isScanning = true
        note("Поиск устройств")
    }

    /// Адаптер не ответил на запрос подключения: ищем его в эфире и подключаемся к тому,
    /// что нашли. Помогает, когда система держит устаревшую запись об устройстве.
    private func huntSaved() {
        guard let central, central.state == .poweredOn else { return }
        if let peripheral, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
        huntingSaved = true
        connectSerial += 1
        central.scanForPeripherals(withServices: nil, options: nil)
        note("Ищу адаптер в эфире…")
        let serial = connectSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.huntingSaved, self.connectSerial == serial else { return }
            self.huntingSaved = false
            if !self.wantsScan { central.stopScan() }
            self.note("Адаптер в эфире не найден за 15 с. Включено ли зажигание? Не подключено ли к нему другое приложение или телефон?")
            // Остаётся постоянный запрос на подключение — сработает, когда адаптер появится.
            self.requestConnect()
        }
    }

    /// Запрос на подключение с проверкой: если за 12 с при открытом приложении ответа нет — ищем заново.
    private func requestConnect() {
        guard let central, let peripheral else { return }
        state = .waiting
        connectSerial += 1
        let serial = connectSerial
        central.connect(peripheral, options: nil)
        note("Запрос на подключение отправлен")
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.connectSerial == serial, self.wantsLink, self.state == .waiting,
                  !self.huntingSaved, UIApplication.shared.applicationState == .active else { return }
            self.note("Адаптер не ответил на подключение за 12 с")
            self.huntSaved()
        }
    }

    private func connectSaved() {
        guard wantsLink, let central, central.state == .poweredOn, let id = Self.savedAdapterID else { return }
        if peripheral?.identifier != id {
            peripheral = central.retrievePeripherals(withIdentifiers: [id]).first
        }
        guard let peripheral else {
            // Система не помнит такой адаптер — найдём его в эфире.
            note("Система не помнит адаптер — ищу в эфире")
            state = .waiting
            huntSaved()
            return
        }
        peripheral.delegate = self
        guard !huntingSaved else { return }
        note("Адаптер: \(Self.describe(peripheral.state))")
        switch peripheral.state {
        case .connected:
            // Уже настроенное соединение не трогаем.
            if state == .off || state == .waiting { beginDiscovery(peripheral) }
        case .connecting:
            state = .waiting
        default:
            // Запрос без срока давности: сработает, когда адаптер появится в эфире, в том числе в фоне.
            requestConnect()
        }
    }

    private func beginDiscovery(_ peripheral: CBPeripheral) {
        state = .preparing
        writeCharacteristic = nil
        notifyCharacteristic = nil
        pendingServices = 0
        note("Ищу сервисы адаптера")
        peripheral.discoverServices(nil)
        // Если адаптер так и не раскрыл сервисы — переподключаемся.
        let serial = connectSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.connectSerial == serial, self.state == .preparing,
                  self.notifyCharacteristic == nil else { return }
            self.note("Сервисы за 15 с не получены — разрываю соединение")
            self.central?.cancelPeripheralConnection(peripheral)
        }
    }

    // MARK: - Команды

    /// Отправить команду адаптеру. `done` получает ответ целиком (без «>») или nil, если ответа нет.
    func send(_ text: String, timeout: TimeInterval = 3, done: @escaping (String?) -> Void) {
        guard writeCharacteristic != nil, state == .ready || state == .preparing else {
            done(nil)
            return
        }
        queue.append(Command(text: text, timeout: timeout, done: done))
        pump()
    }

    /// Отправить несколько команд подряд, без чужих команд между ними. Ответы — в том же порядке.
    func sendSequence(_ commands: [String], timeout: TimeInterval = 3, done: @escaping ([String?]) -> Void) {
        guard !commands.isEmpty else {
            done([])
            return
        }
        var responses: [String?] = []
        for (index, text) in commands.enumerated() {
            send(text, timeout: timeout) { response in
                responses.append(response)
                if index == commands.count - 1 { done(responses) }
            }
        }
    }

    private func pump() {
        guard current == nil, !queue.isEmpty,
              let peripheral, let characteristic = writeCharacteristic else { return }
        let command = queue.removeFirst()
        current = command
        buffer = ""
        commandSerial += 1
        let serial = commandSerial
        let type: CBCharacteristicWriteType =
            characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(Data((command.text + "\r").utf8), for: characteristic, type: type)
        DispatchQueue.main.asyncAfter(deadline: .now() + command.timeout) { [weak self] in
            guard let self, self.commandSerial == serial, self.current != nil else { return }
            self.complete(nil)
        }
    }

    private func complete(_ response: String?) {
        guard let command = current else { return }
        current = nil
        buffer = ""
        command.done(response)
        pump()
    }

    private func failAll() {
        let waiting = queue
        queue = []
        let active = current
        current = nil
        buffer = ""
        commandSerial += 1
        active?.done(nil)
        waiting.forEach { $0.done(nil) }
    }

    /// Настройка адаптера после соединения: сброс, без эха, без пробелов и заголовков, автовыбор протокола.
    private func prepareAdapter() {
        note("Настраиваю адаптер (ATZ…)")
        send("ATZ", timeout: 5) { [weak self] response in
            guard let self else { return }
            self.note("ATZ → \(Self.short(response))")
            guard let response else { return }
            let lines = OBDMath.clean(response).components(separatedBy: "\n")
            if let line = lines.first(where: { $0.contains("ELM") }) {
                self.adapterVersion = line
            }
        }
        sendSequence(["ATE0", "ATL0", "ATS0", "ATH0", "ATSP0"]) { [weak self] responses in
            guard let self, self.state == .preparing, self.writeCharacteristic != nil else { return }
            self.note("ATE0/ATL0/ATS0/ATH0/ATSP0 → " + responses.map { Self.short($0) }.joined(separator: " | "))
            // Адаптер ни на что не ответил — это не ELM327 или не та характеристика.
            if responses.allSatisfy({ $0 == nil }) {
                self.bluetoothProblem = "Адаптер не отвечает на команды"
                if let peripheral = self.peripheral { self.central?.cancelPeripheralConnection(peripheral) }
                return
            }
            self.bluetoothProblem = nil
            self.state = .ready
            self.note("Адаптер готов")
            self.onReady?()
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            note("Bluetooth включён")
            bluetoothProblem = nil
            if wantsScan { scan() }
            connectSaved()
        case .poweredOff:
            bluetoothProblem = "Bluetooth выключен"
            linkDropped()
        case .unauthorized:
            bluetoothProblem = "Нет доступа к Bluetooth: Настройки → Pulse Drive → Bluetooth"
        case .unsupported:
            bluetoothProblem = "Bluetooth не поддерживается"
        default:
            bluetoothProblem = "Bluetooth недоступен"
        }
    }

    /// Система перезапустила приложение в фоне ради адаптера: забираем восстановленное соединение.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let id = Self.savedAdapterID,
              let match = restored.first(where: { $0.identifier == id }) else { return }
        peripheral = match
        match.delegate = self
        wantsLink = true
        note("Система восстановила связь с адаптером в фоне")
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if huntingSaved, peripheral.identifier == Self.savedAdapterID {
            huntingSaved = false
            if !wantsScan { central.stopScan() }
            let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
            note("Адаптер найден в эфире, сигнал \(RSSI.intValue) дБм"
                 + (connectable == false ? ", но сообщает, что подключений не принимает" : ""))
            self.peripheral = peripheral
            peripheral.delegate = self
            requestConnect()
            return
        }
        guard wantsScan else { return }
        let advertised = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard let name = advertised ?? peripheral.name, !name.isEmpty else { return }
        seen[peripheral.identifier] = peripheral
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(\.uuidString)
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        let candidate = OBDAdapterCandidate(id: peripheral.identifier, name: name, rssi: RSSI.intValue,
                                            connectable: connectable, services: services)
        if let index = found.firstIndex(where: { $0.id == candidate.id }) {
            // Уровень сигнала обновляем редко, чтобы список не дёргался.
            if abs(found[index].rssi - candidate.rssi) > 8 || found[index].name != name {
                found[index] = candidate
            }
        } else {
            found.append(candidate)
            found.sort { Self.looksLikeOBD($0.name) && !Self.looksLikeOBD($1.name) }
        }
    }

    /// Похоже на адаптер OBD2 — такие показываем в начале списка.
    static func looksLikeOBD(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["OBD", "ELM", "VLINK", "V-LINK", "VEEPEAK", "VGATE", "ICAR", "KONNWEI", "INFOCAR", "CARISTA", "VIECAR"]
            .contains { upper.contains($0) }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == Self.savedAdapterID else { return }
        self.peripheral = peripheral
        peripheral.delegate = self
        huntingSaved = false
        note("Подключено")
        beginDiscovery(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == Self.savedAdapterID else { return }
        note("Подключение не удалось: \(error?.localizedDescription ?? "без описания")")
        linkDropped()
        connectSaved()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == Self.savedAdapterID else { return }
        note("Отключено" + (error.map { ": \($0.localizedDescription)" } ?? ""))
        linkDropped()
        connectSaved()
    }

    private func linkDropped() {
        let wasLinked = state == .ready || state == .preparing
        failAll()
        writeCharacteristic = nil
        notifyCharacteristic = nil
        state = wantsLink ? .waiting : .off
        if wasLinked { onDisconnect?() }
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        note("Сервисы: " + ((peripheral.services ?? []).map(\.uuid.uuidString).joined(separator: ", "))
             + (error.map { " (ошибка: \($0.localizedDescription))" } ?? ""))
        let services = (peripheral.services ?? []).filter { !Self.standardServices.contains($0.uuid) }
        guard !services.isEmpty else {
            bluetoothProblem = "У адаптера нет канала данных Bluetooth LE"
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        pendingServices = services.count
        services.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral, notifyCharacteristic == nil else { return }
        note("\(service.uuid.uuidString): " + (service.characteristics ?? [])
            .map { "\($0.uuid.uuidString) [\(Self.describe($0.properties))]" }.joined(separator: ", "))
        pendingServices -= 1
        // Ждём все сервисы, затем берём лучший: сначала известные адаптерам, потом любой подходящий.
        guard pendingServices <= 0 else { return }
        let services = (peripheral.services ?? [])
            .filter { !Self.standardServices.contains($0.uuid) }
            .sorted { Self.knownServices.contains($0.uuid) && !Self.knownServices.contains($1.uuid) }
        for candidate in services {
            let characteristics = candidate.characteristics ?? []
            let notify = characteristics.first { $0.properties.contains(.notify) }
                ?? characteristics.first { $0.properties.contains(.indicate) }
            let write = characteristics.first { $0.properties.contains(.writeWithoutResponse) }
                ?? characteristics.first { $0.properties.contains(.write) }
            if let notify, let write {
                notifyCharacteristic = notify
                writeCharacteristic = write
                note("Канал данных: чтение \(notify.uuid.uuidString), запись \(write.uuid.uuidString)")
                peripheral.setNotifyValue(true, for: notify)
                return
            }
        }
        bluetoothProblem = "У адаптера нет канала данных Bluetooth LE"
        central?.cancelPeripheralConnection(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, characteristic === notifyCharacteristic, state == .preparing else { return }
        guard error == nil, characteristic.isNotifying else {
            note("Подписка на данные не включилась" + (error.map { ": \($0.localizedDescription)" } ?? ""))
            bluetoothProblem = "Адаптер не включил передачу данных"
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        prepareAdapter()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral, characteristic === notifyCharacteristic,
              let data = characteristic.value, current != nil else { return }
        buffer += String(decoding: data, as: UTF8.self)
        guard let end = buffer.firstIndex(of: ">") else { return }
        complete(String(buffer[..<end]))
    }

    /// Служебные сервисы Bluetooth — в них данных адаптера нет.
    private static let standardServices: Set<CBUUID> = [
        CBUUID(string: "1800"), CBUUID(string: "1801"), CBUUID(string: "180A"), CBUUID(string: "180F"),
    ]

    /// Сервисы данных распространённых адаптеров ELM327 BLE (Vgate, Veepeak, Viecar, OBDLink и клоны).
    private static let knownServices: Set<CBUUID> = [
        CBUUID(string: "FFF0"), CBUUID(string: "FFE0"), CBUUID(string: "18F0"),
        CBUUID(string: "E7810A71-73AE-499D-8C15-FAA9AEF0C3F2"),
    ]
}
