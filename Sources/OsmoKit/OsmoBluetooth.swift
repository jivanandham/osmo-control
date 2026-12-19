#if canImport(CoreBluetooth)
import CoreBluetooth
import Foundation

/// A Bluetooth LE peripheral seen while scanning.
public struct DiscoveredDevice: Identifiable, Hashable {
    public let id: UUID
    public var name: String
    public var rssi: Int
    /// Name, advertised service or manufacturer ID suggests a DJI gimbal.
    public var looksLikeGimbal: Bool
    /// Already connected to this Mac at system level (e.g. as a HID shutter button).
    public var alreadyConnected: Bool

    public init(id: UUID, name: String, rssi: Int, looksLikeGimbal: Bool, alreadyConnected: Bool) {
        self.id = id
        self.name = name
        self.rssi = rssi
        self.looksLikeGimbal = looksLikeGimbal
        self.alreadyConnected = alreadyConnected
    }
}

/// CoreBluetooth transport for Osmo Mobile gimbals.
///
/// The gimbal exposes vendor service `FFF0`: DUML packets are written to `FFF5`
/// and arrive as notifications on `FFF4`. All callbacks run on the queue passed
/// to `init` (the main queue by default).
public final class OsmoBluetooth: NSObject {
    public static let serviceUUID = CBUUID(string: "FFF0")
    public static let notifyUUID = CBUUID(string: "FFF4")
    public static let writeUUID = CBUUID(string: "FFF5")
    static let batteryServiceUUID = CBUUID(string: "180F")
    static let batteryLevelUUID = CBUUID(string: "2A19")
    static let hidServiceUUID = CBUUID(string: "1812")
    /// Bluetooth SIG company identifier of SZ DJI Technology.
    static let djiCompanyID: UInt16 = 0x08AA

    public enum Status: Equatable {
        case unavailable(String)
        case disconnected
        case connecting(String)
        case ready(String)
        case failed(String)

        public var isReady: Bool { if case .ready = self { return true } else { return false } }
    }

    // Callbacks
    public var onStatus: ((Status) -> Void)?
    public var onDevicesChanged: (([DiscoveredDevice]) -> Void)?
    public var onFrame: ((DUMLFrame) -> Void)?
    public var onLog: ((String) -> Void)?
    /// Standard BLE battery service (0x180F), when the gimbal provides it.
    public var onBatteryLevel: ((Int) -> Void)?

    public private(set) var status: Status = .disconnected { didSet { onStatus?(status) } }
    public private(set) var isScanning = false
    public private(set) var devices: [UUID: DiscoveredDevice] = [:] { didSet { onDevicesChanged?(sortedDevices) } }
    public var sortedDevices: [DiscoveredDevice] {
        devices.values.sorted {
            if $0.looksLikeGimbal != $1.looksLikeGimbal { return $0.looksLikeGimbal }
            return $0.rssi > $1.rssi
        }
    }

    /// Reconnect automatically when the link drops unexpectedly.
    public var autoReconnect = true

    private let queue: DispatchQueue?
    /// Created on first use, so a Bluetooth permission prompt only appears once Bluetooth is needed.
    private lazy var central = CBCentralManager(delegate: self, queue: queue)
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var pendingServices = 0
    private var wantsScan = false
    private var userDisconnected = false
    private var outbox: [Data] = []
    private let parser = DUMLStreamParser()
    private var sequence: UInt16 = 0

    public init(queue: DispatchQueue? = nil) {
        self.queue = queue
        super.init()
    }

    /// Starts Bluetooth (and its permission prompt) without scanning.
    public func activate() { _ = central }

    // MARK: Public API

    public var connectedName: String? { peripheral?.name }

    public func startScan() {
        wantsScan = true
        guard central.state == .poweredOn else { return }
        // A paired gimbal may already be connected to macOS and therefore not advertising.
        for p in central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID, Self.hidServiceUUID]) {
            remember(p, rssi: 0, advertisement: [:], alreadyConnected: true)
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
        log("Scanning…")
    }

    public func stopScan() {
        wantsScan = false
        guard isScanning else { return }
        central.stopScan()
        isScanning = false
    }

    public func connect(_ id: UUID) {
        guard let target = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else {
            log("Unknown device \(id)")
            return
        }
        if let current = peripheral, current.identifier != id { central.cancelPeripheralConnection(current) }
        stopScan()
        userDisconnected = false
        resetLink()
        peripheral = target
        target.delegate = self
        status = .connecting(target.name ?? "device")
        log("Connecting to \(target.name ?? id.uuidString)…")
        central.connect(target, options: nil)
    }

    public func disconnect() {
        userDisconnected = true
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        resetLink()
        peripheral = nil
        status = .disconnected
    }

    public func nextSequence() -> UInt16 {
        sequence &+= 1
        return sequence
    }

    /// Encodes and sends a frame. Returns `false` when not connected.
    @discardableResult
    public func send(_ frame: DUMLFrame) -> Bool {
        sendRaw(frame.encoded())
    }

    @discardableResult
    public func sendRaw(_ bytes: [UInt8]) -> Bool {
        guard let p = peripheral, let ch = writeCharacteristic, status.isReady else { return false }
        let type: CBCharacteristicWriteType = ch.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let chunk = max(20, p.maximumWriteValueLength(for: type))
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + chunk, bytes.count)
            outbox.append(Data(bytes[offset..<end]))
            offset = end
        }
        flush()
        return true
    }

    // MARK: Internals

    private func flush() {
        guard let p = peripheral, let ch = writeCharacteristic else { outbox.removeAll(); return }
        let withoutResponse = ch.properties.contains(.writeWithoutResponse)
        while !outbox.isEmpty {
            if withoutResponse && !p.canSendWriteWithoutResponse { return } // resumes in peripheralIsReady
            let data = outbox.removeFirst()
            p.writeValue(data, for: ch, type: withoutResponse ? .withoutResponse : .withResponse)
        }
    }

    private func resetLink() {
        writeCharacteristic = nil
        notifyCharacteristic = nil
        outbox.removeAll()
        parser.reset()
        pendingServices = 0
    }

    private func log(_ message: String) { onLog?(message) }

    private func remember(_ p: CBPeripheral, rssi: Int, advertisement: [String: Any], alreadyConnected: Bool) {
        peripherals[p.identifier] = p
        let name = (advertisement[CBAdvertisementDataLocalNameKey] as? String) ?? p.name ?? "Unnamed"
        let services = (advertisement[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        var isDJI = false
        if let mfg = advertisement[CBAdvertisementDataManufacturerDataKey] as? Data, mfg.count >= 2 {
            isDJI = UInt16(mfg[mfg.startIndex]) | UInt16(mfg[mfg.startIndex + 1]) << 8 == Self.djiCompanyID
        }
        let lower = name.lowercased()
        let looksLike = isDJI || services.contains(Self.serviceUUID)
            || name.hasPrefix("OM") || lower.contains("osmo") || lower.contains("dji")
        let previous = devices[p.identifier]
        // Avoid republishing the list for every advertisement when nothing visible changed.
        if let previous, previous.name == name, abs(previous.rssi - rssi) < 6, previous.looksLikeGimbal == looksLike { return }
        devices[p.identifier] = DiscoveredDevice(id: p.identifier,
                                                 name: name,
                                                 rssi: rssi,
                                                 looksLikeGimbal: looksLike || (previous?.looksLikeGimbal ?? false),
                                                 alreadyConnected: alreadyConnected || (previous?.alreadyConnected ?? false))
    }

    private func checkReady(_ p: CBPeripheral) {
        guard writeCharacteristic != nil, notifyCharacteristic != nil else {
            if pendingServices == 0 {
                let found = (p.services ?? []).map { s in
                    "\(s.uuid): " + (s.characteristics ?? []).map { $0.uuid.uuidString }.joined(separator: ", ")
                }.joined(separator: " | ")
                log("Gimbal control characteristics FFF4/FFF5 not found. Services: \(found)")
                status = .failed("This device does not expose the Osmo control service")
            }
            return
        }
        guard !status.isReady else { return }
        status = .ready(p.name ?? "Gimbal")
        log("Ready: \(p.name ?? "gimbal")")
    }
}

// MARK: - CBCentralManagerDelegate

extension OsmoBluetooth: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if case .unavailable = status { status = .disconnected }
            if wantsScan { startScan() }
        case .poweredOff:
            isScanning = false
            status = .unavailable("Bluetooth is turned off")
        case .unauthorized:
            status = .unavailable("Bluetooth permission denied — enable it in System Settings › Privacy & Security › Bluetooth")
        case .unsupported:
            status = .unavailable("Bluetooth LE is not supported on this Mac")
        default:
            break
        }
    }

    public func centralManager(_ central: CBCentralManager,
                               didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any],
                               rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        remember(peripheral, rssi: rssi == 127 ? -100 : rssi, advertisement: advertisementData, alreadyConnected: false)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        log("Connected, discovering services…")
        peripheral.discoverServices(nil)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        status = .failed(error?.localizedDescription ?? "Connection failed")
        log("Connection failed: \(error?.localizedDescription ?? "unknown error")")
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        resetLink()
        if !userDisconnected && autoReconnect {
            status = .connecting(peripheral.name ?? "device")
            log("Link lost (\(error?.localizedDescription ?? "no reason")); reconnecting…")
            central.connect(peripheral, options: nil) // pending connect: completes when the gimbal is back in range
        } else {
            self.peripheral = nil
            status = .disconnected
            log("Disconnected")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension OsmoBluetooth: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { log("Service discovery failed: \(error.localizedDescription)") }
        let services = peripheral.services ?? []
        pendingServices = services.count
        if services.isEmpty { checkReady(peripheral) }
        for service in services { peripheral.discoverCharacteristics(nil, for: service) }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        pendingServices -= 1
        for ch in service.characteristics ?? [] {
            switch ch.uuid {
            case Self.writeUUID:
                writeCharacteristic = ch
            case Self.notifyUUID:
                notifyCharacteristic = ch
                peripheral.setNotifyValue(true, for: ch)
            case Self.batteryLevelUUID:
                peripheral.readValue(for: ch)
                if ch.properties.contains(.notify) { peripheral.setNotifyValue(true, for: ch) }
            default:
                break
            }
        }
        checkReady(peripheral)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value else { return }
        switch characteristic.uuid {
        case Self.notifyUUID:
            for frame in parser.feed(value) { onFrame?(frame) }
        case Self.batteryLevelUUID:
            if let level = value.first { onBatteryLevel?(Int(level)) }
        default:
            break
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error { log("Subscribe to \(characteristic.uuid) failed: \(error.localizedDescription)") }
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error { log("Write failed: \(error.localizedDescription)") }
    }

    public func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        flush()
    }
}
#endif
