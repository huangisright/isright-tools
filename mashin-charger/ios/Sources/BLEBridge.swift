import UIKit
import WebKit
import CoreBluetooth

struct BLEFilterSpec {
    let name: String?
    let namePrefix: String?
    let services: [String]
}

struct DiscoveredCharger {
    let id: String
    var name: String
    var rssi: Int
    var matchesFilter: Bool
}

protocol BLEScanPickerDelegate: AnyObject {
    func scanPickerDidSelect(deviceId: String)
    func scanPickerDidCancel()
}

final class BLEScanViewController: UITableViewController, UIAdaptivePresentationControllerDelegate {
    weak var pickerDelegate: BLEScanPickerDelegate?
    private var allItems: [DiscoveredCharger] = []
    private var showAllDevices = false
    private var hasResolved = false
    private let spinner = UIActivityIndicatorView(style: .medium)

    private var visibleItems: [DiscoveredCharger] {
        if showAllDevices { return allItems }
        return allItems.filter { $0.matchesFilter }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "選擇麻新充電器"
        view.backgroundColor = .systemBackground
        tableView.rowHeight = 58
        tableView.tableFooterView = UIView()

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "取消",
            style: .plain,
            target: self,
            action: #selector(onTapCancel)
        )

        spinner.startAnimating()
        let toggleBtn = UIBarButtonItem(
            title: "全部藍牙",
            style: .plain,
            target: self,
            action: #selector(onToggleShowAll(_:))
        )
        navigationItem.rightBarButtonItems = [UIBarButtonItem(customView: spinner), toggleBtn]
    }

    func updateDevices(_ items: [DiscoveredCharger]) {
        allItems = items
        tableView.reloadData()
    }

    @objc private func onToggleShowAll(_ sender: UIBarButtonItem) {
        showAllDevices.toggle()
        sender.title = showAllDevices ? "僅充電器" : "全部藍牙"
        tableView.reloadData()
    }

    @objc private func onTapCancel() {
        guard !hasResolved else { return }
        hasResolved = true
        dismiss(animated: true) { [weak self] in
            self?.pickerDelegate?.scanPickerDidCancel()
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard !hasResolved else { return }
        hasResolved = true
        pickerDelegate?.scanPickerDidCancel()
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if visibleItems.isEmpty {
            return showAllDevices
                ? "正在搜尋附近的藍牙 BLE 裝置…"
                : "正在搜尋 SC1000 Series Charger…（請確認充電器已夾上電瓶或插電，藍牙燈閃爍中）"
        }
        return "點選裝置立即連線（共 \(visibleItems.count) 台）"
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return visibleItems.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cellId = "BLEDeviceCell"
        let cell = tableView.dequeueReusableCell(withIdentifier: cellId)
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: cellId)
        let item = visibleItems[indexPath.row]
        cell.textLabel?.text = item.name
        cell.textLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        cell.detailTextLabel?.text = "訊號 \(item.rssi) dBm" + (item.matchesFilter ? " · 相容充電器" : "")
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !hasResolved, indexPath.row < visibleItems.count else { return }
        let chosen = visibleItems[indexPath.row]
        hasResolved = true
        dismiss(animated: true) { [weak self] in
            self?.pickerDelegate?.scanPickerDidSelect(deviceId: chosen.id)
        }
    }
}

private final class PendingOp {
    let reqId: Int
    let deviceId: String
    var timer: Timer?

    init(reqId: Int, deviceId: String, timer: Timer? = nil) {
        self.reqId = reqId
        self.deviceId = deviceId
        self.timer = timer
    }

    func cancelTimer() {
        timer?.invalidate()
        timer = nil
    }
}

final class BLEBridge: NSObject, WKScriptMessageHandler, CBCentralManagerDelegate, CBPeripheralDelegate, BLEScanPickerDelegate {
    weak var webView: WKWebView?
    weak var hostViewController: UIViewController?

    private var central: CBCentralManager!
    private var stateWaiters: [(CBManagerState) -> Void] = []

    // Active scan state
    private var scanReqId: Int?
    private var scanFilters: [BLEFilterSpec] = []
    private var scanAcceptAll = false
    private var discoveredOrder: [String] = []
    private var discoveredMap: [String: DiscoveredCharger] = [:]
    private weak var scanVC: BLEScanViewController?

    // Known peripherals (must retain strong references for CoreBluetooth)
    private var peripherals: [String: CBPeripheral] = [:]
    private var peripheralNames: [String: String] = [:]

    // Pending GATT operations keyed by identifier
    private var pendingConnect: [String: PendingOp] = [:]
    private var pendingServiceDiscovery: [String: [PendingOp]] = [:]     // key: "\(deviceId)|\(serviceUUID)"
    private var pendingCharDiscovery: [String: [PendingOp]] = [:]        // key: "\(deviceId)|\(serviceUUID)"
    private var pendingReads: [String: [PendingOp]] = [:]                // key: "\(deviceId)|\(serviceUUID)|\(charUUID)"
    private var pendingWrites: [String: [PendingOp]] = [:]               // key: "\(deviceId)|\(serviceUUID)|\(charUUID)"
    private var pendingNotifyChanges: [String: [PendingOp]] = [:]        // key: "\(deviceId)|\(serviceUUID)|\(charUUID)"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Canonical UUID Helpers

    private func canonicalUUID(_ uuid: CBUUID) -> String {
        let s = uuid.uuidString.lowercased()
        if s.count == 4 {
            return "0000\(s)-0000-1000-8000-00805f9b34fb"
        }
        if s.count == 8 {
            return "\(s)-0000-1000-8000-00805f9b34fb"
        }
        return s
    }

    private func canonicalUUIDString(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.count == 4 { return "0000\(s)-0000-1000-8000-00805f9b34fb" }
        if s.count == 8 { return "\(s)-0000-1000-8000-00805f9b34fb" }
        return s
    }

    private func updateIdleTimer() {
        let anyConnected = peripherals.values.contains { $0.state == .connected }
        UIApplication.shared.isIdleTimerDisabled = anyConnected
    }

    // MARK: - JS Callback Bridge

    private func jsonLiteral(_ value: Any) -> String {
        if let s = value as? String {
            if let data = try? JSONSerialization.data(withJSONObject: [s]),
               let arrStr = String(data: data, encoding: .utf8),
               arrStr.count >= 2 {
                return String(arrStr.dropFirst().dropLast())
            }
            return "\"\""
        }
        if let data = try? JSONSerialization.data(withJSONObject: value),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    private func resolveJS(_ reqId: Int, payload: [String: Any] = [:]) {
        let js = "window.__bleBridgeCallback && window.__bleBridgeCallback.resolve(\(reqId), \(jsonLiteral(payload)));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func rejectJS(_ reqId: Int, message: String, name: String = "NetworkError") {
        let js = "window.__bleBridgeCallback && window.__bleBridgeCallback.reject(\(reqId), \(jsonLiteral(message)), \(jsonLiteral(name)));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func notifyJSDisconnected(_ deviceId: String) {
        let js = "window.__bleBridgeCallback && window.__bleBridgeCallback.onDisconnected(\(jsonLiteral(deviceId)));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func notifyJSValueChanged(deviceId: String, serviceUUID: String, charUUID: String, data: Data) {
        let b64 = data.base64EncodedString()
        let js = "window.__bleBridgeCallback && window.__bleBridgeCallback.onCharacteristicValueChanged(\(jsonLiteral(deviceId)), \(jsonLiteral(serviceUUID)), \(jsonLiteral(charUUID)), \(jsonLiteral(b64)));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let reqId = body["reqId"] as? Int,
              let cmd = body["cmd"] as? String else {
            return
        }

        switch cmd {
        case "getAvailability":
            waitForCentralReady { [weak self] state in
                self?.resolveJS(reqId, payload: ["available": state == .poweredOn])
            }

        case "copyText":
            let text = body["text"] as? String ?? ""
            UIPasteboard.general.string = text
            resolveJS(reqId)

        case "requestDevice":
            handleRequestDevice(reqId: reqId, body: body)

        case "connect":
            guard let deviceId = body["deviceId"] as? String else {
                rejectJS(reqId, message: "Missing deviceId", name: "InvalidStateError")
                return
            }
            handleConnect(reqId: reqId, deviceId: deviceId)

        case "disconnect":
            if let deviceId = body["deviceId"] as? String {
                handleDisconnectRequest(deviceId: deviceId)
            }
            resolveJS(reqId)

        case "getPrimaryService":
            guard let deviceId = body["deviceId"] as? String,
                  let serviceUUID = body["serviceUUID"] as? String else {
                rejectJS(reqId, message: "Missing service parameters", name: "InvalidStateError")
                return
            }
            handleGetPrimaryService(reqId: reqId, deviceId: deviceId, serviceUUID: canonicalUUIDString(serviceUUID))

        case "getCharacteristics":
            guard let deviceId = body["deviceId"] as? String,
                  let serviceUUID = body["serviceUUID"] as? String else {
                rejectJS(reqId, message: "Missing characteristic parameters", name: "InvalidStateError")
                return
            }
            handleGetCharacteristics(reqId: reqId, deviceId: deviceId, serviceUUID: canonicalUUIDString(serviceUUID))

        case "readValue":
            guard let deviceId = body["deviceId"] as? String,
                  let serviceUUID = body["serviceUUID"] as? String,
                  let charUUID = body["charUUID"] as? String else {
                rejectJS(reqId, message: "Missing read parameters", name: "InvalidStateError")
                return
            }
            handleReadValue(
                reqId: reqId,
                deviceId: deviceId,
                serviceUUID: canonicalUUIDString(serviceUUID),
                charUUID: canonicalUUIDString(charUUID)
            )

        case "writeValue":
            guard let deviceId = body["deviceId"] as? String,
                  let serviceUUID = body["serviceUUID"] as? String,
                  let charUUID = body["charUUID"] as? String,
                  let b64 = body["valueBase64"] as? String,
                  let data = Data(base64Encoded: b64) else {
                rejectJS(reqId, message: "Invalid write payload", name: "InvalidStateError")
                return
            }
            let withResponse = (body["withResponse"] as? Bool) ?? true
            handleWriteValue(
                reqId: reqId,
                deviceId: deviceId,
                serviceUUID: canonicalUUIDString(serviceUUID),
                charUUID: canonicalUUIDString(charUUID),
                data: data,
                withResponse: withResponse
            )

        case "startNotifications":
            guard let deviceId = body["deviceId"] as? String,
                  let serviceUUID = body["serviceUUID"] as? String,
                  let charUUID = body["charUUID"] as? String else {
                rejectJS(reqId, message: "Missing notify parameters", name: "InvalidStateError")
                return
            }
            handleSetNotify(
                reqId: reqId,
                deviceId: deviceId,
                serviceUUID: canonicalUUIDString(serviceUUID),
                charUUID: canonicalUUIDString(charUUID),
                enabled: true
            )

        case "stopNotifications":
            guard let deviceId = body["deviceId"] as? String,
                  let serviceUUID = body["serviceUUID"] as? String,
                  let charUUID = body["charUUID"] as? String else {
                rejectJS(reqId, message: "Missing notify parameters", name: "InvalidStateError")
                return
            }
            handleSetNotify(
                reqId: reqId,
                deviceId: deviceId,
                serviceUUID: canonicalUUIDString(serviceUUID),
                charUUID: canonicalUUIDString(charUUID),
                enabled: false
            )

        default:
            rejectJS(reqId, message: "Unsupported BLE command: \(cmd)", name: "NotSupportedError")
        }
    }

    // MARK: - Central State Readiness

    private func waitForCentralReady(_ callback: @escaping (CBManagerState) -> Void) {
        if central.state != .unknown && central.state != .resetting {
            callback(central.state)
            return
        }
        var fired = false
        let done: (CBManagerState) -> Void = { st in
            guard !fired else { return }
            fired = true
            callback(st)
        }
        stateWaiters.append(done)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            done(self.central.state)
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .unknown && central.state != .resetting {
            let waiters = stateWaiters
            stateWaiters.removeAll()
            waiters.forEach { $0(central.state) }
        }
        if central.state != .poweredOn {
            if let sReq = scanReqId {
                scanReqId = nil
                scanVC?.dismiss(animated: true, completion: nil)
                rejectJS(sReq, message: bluetoothStateMessage(central.state), name: "InvalidStateError")
            }
            let allIds = Array(peripherals.keys)
            for id in allIds {
                failAllPendingForDevice(id, message: "藍牙已關閉或重置")
                notifyJSDisconnected(id)
            }
            updateIdleTimer()
        }
    }

    private func bluetoothStateMessage(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOff:
            return "iPhone 藍牙目前為關閉狀態，請開啟藍牙後再試"
        case .unauthorized:
            return "尚未授權藍牙權限，請至 iPhone「設定 → 麻新 BC-1000」開啟藍牙權限"
        case .unsupported:
            return "此裝置硬體不支援藍牙 BLE"
        default:
            return "藍牙尚未就緒，請稍候再試"
        }
    }

    // MARK: - Scan & Device Picker

    private func handleRequestDevice(reqId: Int, body: [String: Any]) {
        if let prevReq = scanReqId {
            scanReqId = nil
            central.stopScan()
            scanVC?.dismiss(animated: false, completion: nil)
            rejectJS(prevReq, message: "Cancelled previous scan", name: "NotFoundError")
        }

        let rawFilters = body["filters"] as? [[String: Any]] ?? []
        scanFilters = rawFilters.map { dict in
            BLEFilterSpec(
                name: dict["name"] as? String,
                namePrefix: dict["namePrefix"] as? String,
                services: (dict["services"] as? [String] ?? []).map { canonicalUUIDString($0) }
            )
        }
        scanAcceptAll = (body["acceptAllDevices"] as? Bool) ?? false

        waitForCentralReady { [weak self] state in
            guard let self = self else { return }
            guard state == .poweredOn else {
                self.rejectJS(reqId, message: self.bluetoothStateMessage(state), name: "InvalidStateError")
                return
            }
            guard let presenter = self.topPresenter() else {
                self.rejectJS(reqId, message: "無法開啟藍牙裝置選單", name: "InvalidStateError")
                return
            }

            self.scanReqId = reqId
            self.discoveredOrder.removeAll()
            self.discoveredMap.removeAll()

            // Include any already-connected peripherals matching filter
            for (id, p) in self.peripherals where p.state == .connected {
                let disp = self.peripheralNames[id] ?? p.name ?? "已連線裝置"
                let matched = self.matchesAnyFilter(names: [disp, p.name].compactMap { $0 }, advServiceUUIDs: [])
                let item = DiscoveredCharger(id: id, name: disp, rssi: -50, matchesFilter: matched)
                self.discoveredOrder.append(id)
                self.discoveredMap[id] = item
            }

            let picker = BLEScanViewController(style: .insetGrouped)
            picker.pickerDelegate = self
            let nav = UINavigationController(rootViewController: picker)
            nav.modalPresentationStyle = .pageSheet
            nav.presentationController?.delegate = picker
            self.scanVC = picker
            picker.updateDevices(self.orderedDiscovered())

            presenter.present(nav, animated: true) { [weak self] in
                guard let self = self, self.scanReqId == reqId else { return }
                self.central.scanForPeripherals(
                    withServices: nil,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
                )
            }
        }
    }

    private func topPresenter() -> UIViewController? {
        var top = hostViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private func matchesAnyFilter(names: [String], advServiceUUIDs: [String]) -> Bool {
        if scanAcceptAll || scanFilters.isEmpty { return true }
        for f in scanFilters {
            var ok = true
            var checkedAnyCriterion = false
            if let exact = f.name, !exact.isEmpty {
                checkedAnyCriterion = true
                let hit = names.contains { $0.caseInsensitiveCompare(exact) == .orderedSame }
                if !hit { ok = false }
            }
            if ok, let prefix = f.namePrefix, !prefix.isEmpty {
                checkedAnyCriterion = true
                let lowerPrefix = prefix.lowercased()
                let hit = names.contains { $0.lowercased().hasPrefix(lowerPrefix) }
                if !hit { ok = false }
            }
            if ok, !f.services.isEmpty {
                checkedAnyCriterion = true
                let advSet = Set(advServiceUUIDs)
                if !Set(f.services).isSubset(of: advSet) { ok = false }
            }
            if checkedAnyCriterion && ok { return true }
        }
        return false
    }

    private func orderedDiscovered() -> [DiscoveredCharger] {
        return discoveredOrder.compactMap { discoveredMap[$0] }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard scanReqId != nil else { return }
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateNames = [advName, pName].compactMap { $0 }.filter { !$0.isEmpty }
        guard let displayName = candidateNames.first else {
            return
        }

        var advUUIDs: [String] = []
        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            advUUIDs.append(contentsOf: uuids.map { canonicalUUID($0) })
        }
        if let overflow = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] {
            advUUIDs.append(contentsOf: overflow.map { canonicalUUID($0) })
        }

        let id = peripheral.identifier.uuidString
        peripherals[id] = peripheral
        peripheralNames[id] = displayName

        let matched = matchesAnyFilter(names: candidateNames, advServiceUUIDs: advUUIDs)
        let rssiVal = RSSI.intValue == 127 ? -75 : RSSI.intValue

        if var existing = discoveredMap[id] {
            let changedName = existing.name != displayName
            let changedMatch = existing.matchesFilter != (existing.matchesFilter || matched)
            existing.name = displayName
            existing.rssi = rssiVal
            existing.matchesFilter = existing.matchesFilter || matched
            discoveredMap[id] = existing
            if changedName || changedMatch {
                scanVC?.updateDevices(orderedDiscovered())
            }
        } else {
            discoveredOrder.append(id)
            discoveredMap[id] = DiscoveredCharger(
                id: id,
                name: displayName,
                rssi: rssiVal,
                matchesFilter: matched
            )
            scanVC?.updateDevices(orderedDiscovered())
        }
    }

    func scanPickerDidSelect(deviceId: String) {
        central.stopScan()
        guard let reqId = scanReqId else { return }
        scanReqId = nil
        let name = peripheralNames[deviceId] ?? peripherals[deviceId]?.name ?? "SC1000 Series Charger"
        resolveJS(reqId, payload: ["id": deviceId, "name": name])
    }

    func scanPickerDidCancel() {
        central.stopScan()
        guard let reqId = scanReqId else { return }
        scanReqId = nil
        rejectJS(reqId, message: "User cancelled the requestDevice() chooser.", name: "NotFoundError")
    }

    // MARK: - Connect & Disconnect

    private func handleConnect(reqId: Int, deviceId: String) {
        guard let peripheral = peripherals[deviceId] else {
            rejectJS(reqId, message: "找不到已選擇的藍牙裝置，請重新搜尋", name: "NotFoundError")
            return
        }
        peripheral.delegate = self
        if peripheral.state == .connected {
            updateIdleTimer()
            resolveJS(reqId)
            return
        }

        if let old = pendingConnect.removeValue(forKey: deviceId) {
            old.cancelTimer()
            rejectJS(old.reqId, message: "已被新的連線請求取代", name: "AbortError")
        }

        let op = PendingOp(reqId: reqId, deviceId: deviceId)
        op.timer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            guard let self = self, let timedOut = self.pendingConnect.removeValue(forKey: deviceId) else { return }
            self.central.cancelPeripheralConnection(peripheral)
            self.rejectJS(timedOut.reqId, message: "藍牙連線逾時，請確認充電器在附近且未被其他手機佔用", name: "NetworkError")
        }
        pendingConnect[deviceId] = op
        central.connect(peripheral, options: nil)
    }

    private func handleDisconnectRequest(deviceId: String) {
        failAllPendingForDevice(deviceId, message: "連線已手動中斷")
        if let peripheral = peripherals[deviceId],
           peripheral.state == .connected || peripheral.state == .connecting {
            central.cancelPeripheralConnection(peripheral)
        }
        updateIdleTimer()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier.uuidString
        updateIdleTimer()
        if let op = pendingConnect.removeValue(forKey: id) {
            op.cancelTimer()
            resolveJS(op.reqId)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier.uuidString
        updateIdleTimer()
        if let op = pendingConnect.removeValue(forKey: id) {
            op.cancelTimer()
            rejectJS(op.reqId, message: error?.localizedDescription ?? "無法連線至充電器", name: "NetworkError")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let id = peripheral.identifier.uuidString
        failAllPendingForDevice(id, message: error?.localizedDescription ?? "充電器藍牙連線已中斷")
        updateIdleTimer()
        notifyJSDisconnected(id)
    }

    // MARK: - Service & Characteristic Discovery

    private func findService(peripheral: CBPeripheral, serviceUUID: String) -> CBService? {
        return peripheral.services?.first { canonicalUUID($0.uuid) == serviceUUID }
    }

    private func findCharacteristic(peripheral: CBPeripheral, serviceUUID: String, charUUID: String) -> CBCharacteristic? {
        guard let svc = findService(peripheral: peripheral, serviceUUID: serviceUUID) else { return nil }
        return svc.characteristics?.first { canonicalUUID($0.uuid) == charUUID }
    }

    private func handleGetPrimaryService(reqId: Int, deviceId: String, serviceUUID: String) {
        guard let peripheral = peripherals[deviceId], peripheral.state == .connected else {
            rejectJS(reqId, message: "充電器尚未連線", name: "NetworkError")
            return
        }
        if findService(peripheral: peripheral, serviceUUID: serviceUUID) != nil {
            resolveJS(reqId, payload: ["uuid": serviceUUID])
            return
        }

        let key = "\(deviceId)|\(serviceUUID)"
        let op = PendingOp(reqId: reqId, deviceId: deviceId)
        op.timer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.timeoutOp(in: &self.pendingServiceDiscovery, key: key, reqId: reqId, message: "搜尋服務逾時")
        }
        pendingServiceDiscovery[key, default: []].append(op)
        peripheral.discoverServices([CBUUID(string: serviceUUID)])
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let deviceId = peripheral.identifier.uuidString
        let matchingKeys = pendingServiceDiscovery.keys.filter { $0.hasPrefix("\(deviceId)|") }
        for key in matchingKeys {
            guard let ops = pendingServiceDiscovery.removeValue(forKey: key) else { continue }
            let parts = key.split(separator: "|")
            let targetUUID = parts.count > 1 ? String(parts[1]) : ""
            for op in ops {
                op.cancelTimer()
                if let error = error {
                    rejectJS(op.reqId, message: error.localizedDescription, name: "NetworkError")
                } else if findService(peripheral: peripheral, serviceUUID: targetUUID) != nil {
                    resolveJS(op.reqId, payload: ["uuid": targetUUID])
                } else {
                    rejectJS(op.reqId, message: "找不到指定的藍牙服務 \(targetUUID)", name: "NotFoundError")
                }
            }
        }
    }

    private func serializeCharacteristics(of service: CBService) -> [[String: Any]] {
        let chars = service.characteristics ?? []
        return chars.map { c in
            let p = c.properties
            return [
                "uuid": canonicalUUID(c.uuid),
                "properties": [
                    "read": p.contains(.read),
                    "write": p.contains(.write),
                    "writeWithoutResponse": p.contains(.writeWithoutResponse),
                    "notify": p.contains(.notify) || p.contains(.notifyEncryptionRequired),
                    "indicate": p.contains(.indicate) || p.contains(.indicateEncryptionRequired)
                ]
            ]
        }
    }

    private func handleGetCharacteristics(reqId: Int, deviceId: String, serviceUUID: String) {
        guard let peripheral = peripherals[deviceId], peripheral.state == .connected else {
            rejectJS(reqId, message: "充電器尚未連線", name: "NetworkError")
            return
        }
        guard let service = findService(peripheral: peripheral, serviceUUID: serviceUUID) else {
            rejectJS(reqId, message: "找不到服務 \(serviceUUID)", name: "NotFoundError")
            return
        }
        if let existing = service.characteristics, !existing.isEmpty {
            resolveJS(reqId, payload: ["characteristics": serializeCharacteristics(of: service)])
            return
        }

        let key = "\(deviceId)|\(serviceUUID)"
        let op = PendingOp(reqId: reqId, deviceId: deviceId)
        op.timer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.timeoutOp(in: &self.pendingCharDiscovery, key: key, reqId: reqId, message: "搜尋特徵值逾時")
        }
        pendingCharDiscovery[key, default: []].append(op)
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let deviceId = peripheral.identifier.uuidString
        let serviceUUID = canonicalUUID(service.uuid)
        let key = "\(deviceId)|\(serviceUUID)"
        guard let ops = pendingCharDiscovery.removeValue(forKey: key) else { return }
        let serialized = serializeCharacteristics(of: service)
        for op in ops {
            op.cancelTimer()
            if let error = error {
                rejectJS(op.reqId, message: error.localizedDescription, name: "NetworkError")
            } else {
                resolveJS(op.reqId, payload: ["characteristics": serialized])
            }
        }
    }

    // MARK: - Read / Write / Notify

    private func handleReadValue(reqId: Int, deviceId: String, serviceUUID: String, charUUID: String) {
        guard let peripheral = peripherals[deviceId], peripheral.state == .connected else {
            rejectJS(reqId, message: "藍牙無回應（可能已超出連線距離）", name: "NetworkError")
            return
        }
        guard let ch = findCharacteristic(peripheral: peripheral, serviceUUID: serviceUUID, charUUID: charUUID) else {
            rejectJS(reqId, message: "找不到特徵值 \(charUUID)", name: "NotFoundError")
            return
        }
        let key = "\(deviceId)|\(serviceUUID)|\(charUUID)"
        let op = PendingOp(reqId: reqId, deviceId: deviceId)
        op.timer = Timer.scheduledTimer(withTimeInterval: 4.5, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.timeoutOp(in: &self.pendingReads, key: key, reqId: reqId, message: "藍牙讀取逾時（可能已超出連線距離）")
        }
        pendingReads[key, default: []].append(op)
        peripheral.readValue(for: ch)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let deviceId = peripheral.identifier.uuidString
        guard let svc = characteristic.service else { return }
        let serviceUUID = canonicalUUID(svc.uuid)
        let charUUID = canonicalUUID(characteristic.uuid)
        let key = "\(deviceId)|\(serviceUUID)|\(charUUID)"

        if var queue = pendingReads[key], !queue.isEmpty {
            let op = queue.removeFirst()
            if queue.isEmpty {
                pendingReads.removeValue(forKey: key)
            } else {
                pendingReads[key] = queue
            }
            op.cancelTimer()
            if let error = error {
                rejectJS(op.reqId, message: error.localizedDescription, name: "NetworkError")
            } else {
                let b64 = (characteristic.value ?? Data()).base64EncodedString()
                resolveJS(op.reqId, payload: ["valueBase64": b64])
            }
            return
        }

        if error == nil, let data = characteristic.value {
            notifyJSValueChanged(deviceId: deviceId, serviceUUID: serviceUUID, charUUID: charUUID, data: data)
        }
    }

    private func handleWriteValue(
        reqId: Int,
        deviceId: String,
        serviceUUID: String,
        charUUID: String,
        data: Data,
        withResponse: Bool
    ) {
        guard let peripheral = peripherals[deviceId], peripheral.state == .connected else {
            rejectJS(reqId, message: "充電器已斷線", name: "NetworkError")
            return
        }
        guard let ch = findCharacteristic(peripheral: peripheral, serviceUUID: serviceUUID, charUUID: charUUID) else {
            rejectJS(reqId, message: "找不到特徵值 \(charUUID)", name: "NotFoundError")
            return
        }

        if withResponse && ch.properties.contains(.write) {
            let key = "\(deviceId)|\(serviceUUID)|\(charUUID)"
            let op = PendingOp(reqId: reqId, deviceId: deviceId)
            op.timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.timeoutOp(in: &self.pendingWrites, key: key, reqId: reqId, message: "寫入指令逾時未獲回應")
            }
            pendingWrites[key, default: []].append(op)
            peripheral.writeValue(data, for: ch, type: .withResponse)
        } else if ch.properties.contains(.writeWithoutResponse) {
            peripheral.writeValue(data, for: ch, type: .withoutResponse)
            resolveJS(reqId)
        } else {
            rejectJS(reqId, message: "此特徵值不支援寫入", name: "NotSupportedError")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        let deviceId = peripheral.identifier.uuidString
        guard let svc = characteristic.service else { return }
        let serviceUUID = canonicalUUID(svc.uuid)
        let charUUID = canonicalUUID(characteristic.uuid)
        let key = "\(deviceId)|\(serviceUUID)|\(charUUID)"

        guard var queue = pendingWrites[key], !queue.isEmpty else { return }
        let op = queue.removeFirst()
        if queue.isEmpty {
            pendingWrites.removeValue(forKey: key)
        } else {
            pendingWrites[key] = queue
        }
        op.cancelTimer()
        if let error = error {
            rejectJS(op.reqId, message: error.localizedDescription, name: "NetworkError")
        } else {
            resolveJS(op.reqId)
        }
    }

    private func handleSetNotify(
        reqId: Int,
        deviceId: String,
        serviceUUID: String,
        charUUID: String,
        enabled: Bool
    ) {
        guard let peripheral = peripherals[deviceId], peripheral.state == .connected else {
            rejectJS(reqId, message: "充電器尚未連線", name: "NetworkError")
            return
        }
        guard let ch = findCharacteristic(peripheral: peripheral, serviceUUID: serviceUUID, charUUID: charUUID) else {
            rejectJS(reqId, message: "找不到特徵值 \(charUUID)", name: "NotFoundError")
            return
        }
        if ch.isNotifying == enabled {
            resolveJS(reqId)
            return
        }
        let key = "\(deviceId)|\(serviceUUID)|\(charUUID)"
        let op = PendingOp(reqId: reqId, deviceId: deviceId)
        op.timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.timeoutOp(in: &self.pendingNotifyChanges, key: key, reqId: reqId, message: "訂閱通知逾時")
        }
        pendingNotifyChanges[key, default: []].append(op)
        peripheral.setNotifyValue(enabled, for: ch)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        let deviceId = peripheral.identifier.uuidString
        guard let svc = characteristic.service else { return }
        let serviceUUID = canonicalUUID(svc.uuid)
        let charUUID = canonicalUUID(characteristic.uuid)
        let key = "\(deviceId)|\(serviceUUID)|\(charUUID)"

        guard var queue = pendingNotifyChanges[key], !queue.isEmpty else { return }
        let op = queue.removeFirst()
        if queue.isEmpty {
            pendingNotifyChanges.removeValue(forKey: key)
        } else {
            pendingNotifyChanges[key] = queue
        }
        op.cancelTimer()
        if let error = error {
            rejectJS(op.reqId, message: error.localizedDescription, name: "NetworkError")
        } else {
            resolveJS(op.reqId)
        }
    }

    // MARK: - Timeout & Cleanup Helpers

    private func timeoutOp(in dict: inout [String: [PendingOp]], key: String, reqId: Int, message: String) {
        guard var list = dict[key] else { return }
        if let idx = list.firstIndex(where: { $0.reqId == reqId }) {
            let op = list.remove(at: idx)
            op.cancelTimer()
            if list.isEmpty {
                dict.removeValue(forKey: key)
            } else {
                dict[key] = list
            }
            rejectJS(reqId, message: message, name: "NetworkError")
        }
    }

    private func failAllPendingForDevice(_ deviceId: String, message: String) {
        if let op = pendingConnect.removeValue(forKey: deviceId) {
            op.cancelTimer()
            rejectJS(op.reqId, message: message, name: "NetworkError")
        }
        drainDevicePrefix(in: &pendingServiceDiscovery, deviceId: deviceId, message: message)
        drainDevicePrefix(in: &pendingCharDiscovery, deviceId: deviceId, message: message)
        drainDevicePrefix(in: &pendingReads, deviceId: deviceId, message: message)
        drainDevicePrefix(in: &pendingWrites, deviceId: deviceId, message: message)
        drainDevicePrefix(in: &pendingNotifyChanges, deviceId: deviceId, message: message)
    }

    private func drainDevicePrefix(in dict: inout [String: [PendingOp]], deviceId: String, message: String) {
        let prefix = "\(deviceId)|"
        let keys = dict.keys.filter { $0.hasPrefix(prefix) }
        for k in keys {
            if let ops = dict.removeValue(forKey: k) {
                for op in ops {
                    op.cancelTimer()
                    rejectJS(op.reqId, message: message, name: "NetworkError")
                }
            }
        }
    }
}
