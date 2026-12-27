import CoreBluetooth
import SwiftUI
import UIKit
import WebKit

@main
struct LichtleisteApp: App {
    var body: some Scene {
        WindowGroup { WebScreen().ignoresSafeArea().preferredColorScheme(.dark) }
    }
}

struct WebScreen: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> WebController { WebController() }
    func updateUIViewController(_ controller: WebController, context: Context) {}
}

final class WebController: UIViewController {
    private let ble = Bluetooth()

    override func viewDidLoad() {
        super.viewDidLoad()
        let wall = UIColor(red: 0x1c / 255, green: 0x17 / 255, blue: 0x14 / 255, alpha: 1)
        view.backgroundColor = wall
        guard let bridge = Bundle.main.url(forResource: "bridge", withExtension: "js"),
              let source = try? String(contentsOf: bridge, encoding: .utf8),
              let page = Bundle.main.url(forResource: "index", withExtension: "html") else { return }
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(
            WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addScriptMessageHandler(ble, contentWorld: .page, name: "ble")
        let web = WKWebView(frame: view.bounds, configuration: config)
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        web.isOpaque = false
        web.backgroundColor = wall
        web.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(web)
        ble.web = web
        ble.host = self
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }
}

/// Alle Aufrufe laufen auf dem Haupt-Thread (Web-Nachrichten und CoreBluetooth mit queue nil).
final class Bluetooth: NSObject, WKScriptMessageHandlerWithReply, CBCentralManagerDelegate, CBPeripheralDelegate {
    typealias Reply = (Any?, String?) -> Void
    private struct Write { let data: Data; let char: CBCharacteristic; let reply: Reply }

    weak var web: WKWebView?
    weak var host: UIViewController?
    private var central: CBCentralManager!
    private var peripherals: [String: CBPeripheral] = [:]
    private var names: [String: String] = [:]
    private var whenReady: [(String?) -> Void] = []
    private var connecting: [String: Reply] = [:]
    private var discovering: [String: (left: Int, reply: Reply)] = [:]
    private var confirmed: [String: [Reply]] = [:]
    private var unsent: [String: [Write]] = [:]
    private var picker: Picker?
    private var wantedNames: [String] = []
    private var wantedServices: [String] = []
    private var wantAny = false

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: Gemerkte Streifen

    private var known: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "strips") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "strips") }
    }

    // MARK: Aufrufe aus der Oberfläche

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler reply: @escaping Reply) {
        guard let m = message.body as? [String: Any], let op = m["op"] as? String else { return reply(nil, "Ungültiger Aufruf") }
        let id = m["id"] as? String ?? ""
        switch op {
        case "copy":
            UIPasteboard.general.string = m["text"] as? String
            reply(true, nil)
        case "known":
            ready { [self] error in
                if let error { return reply(nil, error) }
                let saved = known
                let found = central.retrievePeripherals(withIdentifiers: saved.keys.compactMap(UUID.init(uuidString:)))
                reply(found.map { p -> [String: String] in
                    let id = p.identifier.uuidString
                    remember(p, name: saved[id])
                    return ["id": id, "name": names[id] ?? "LED-Streifen"]
                }.sorted { $0["name"]! < $1["name"]! }, nil)
            }
        case "request":
            ready { [self] error in
                if let error { return reply(nil, error) }
                scan(m, reply)
            }
        case "forget":
            known[id] = nil
            reply(true, nil)
        case "connect":
            guard let p = peripherals[id] else { return reply(nil, "Streifen unbekannt") }
            connecting.removeValue(forKey: id)?(nil, "Abgebrochen")
            connecting[id] = reply
            p.delegate = self
            central.connect(p)
        case "disconnect":
            connecting.removeValue(forKey: id)?(nil, "Abgebrochen")
            if let p = peripherals[id] { central.cancelPeripheralConnection(p) }
            reply(true, nil)
        case "discover":
            guard let p = peripherals[id], p.state == .connected else { return reply(nil, "Nicht verbunden") }
            discovering.removeValue(forKey: id)?.reply(nil, "Abgebrochen")
            discovering[id] = (0, reply)
            p.discoverServices(nil)
        case "write":
            write(id, m, reply)
        default:
            reply(nil, "Unbekannter Aufruf")
        }
    }

    private func remember(_ p: CBPeripheral, name: String?) {
        let id = p.identifier.uuidString
        peripherals[id] = p
        if let name { names[id] = name }
    }

    private func write(_ id: String, _ m: [String: Any], _ reply: @escaping Reply) {
        guard let p = peripherals[id], p.state == .connected,
              let svc = m["svc"] as? String, let chr = m["chr"] as? String, let bytes = m["data"] as? [NSNumber],
              let char = p.services?.first(where: { full($0.uuid) == svc })?.characteristics?.first(where: { full($0.uuid) == chr })
        else { return reply(nil, "Nicht verbunden") }
        let data = Data(bytes.map(\.uint8Value))
        if m["response"] as? Bool == true {
            confirmed[id, default: []].append(reply)
            p.writeValue(data, for: char, type: .withResponse)
        } else {
            unsent[id, default: []].append(Write(data: data, char: char, reply: reply))
            flush(p)
        }
    }

    private func flush(_ p: CBPeripheral) {
        let id = p.identifier.uuidString
        while p.canSendWriteWithoutResponse, let next = unsent[id]?.first {
            unsent[id]?.removeFirst()
            p.writeValue(next.data, for: next.char, type: .withoutResponse)
            next.reply(true, nil)
        }
    }

    // MARK: Suche

    private func scan(_ m: [String: Any], _ reply: @escaping Reply) {
        guard picker == nil, let host else { return reply(nil, "Suche läuft schon") }
        wantAny = m["any"] as? Bool ?? false
        wantedNames = m["names"] as? [String] ?? []
        wantedServices = m["services"] as? [String] ?? []
        let sheet = Picker { [weak self] id in
            guard let self else { return }
            self.central.stopScan()
            self.picker = nil
            guard let id else { return reply(nil, "NotFoundError") }
            let name = self.names[id] ?? "LED-Streifen"
            self.known[id] = name
            reply(["id": id, "name": name], nil)
        }
        picker = sheet
        host.present(UINavigationController(rootViewController: sheet), animated: true)
        central.scanForPeripherals(withServices: nil)
    }

    func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral,
                        advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = ad[CBAdvertisementDataLocalNameKey] as? String ?? p.name
        let services = (ad[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []).map(full)
        let fits = wantedNames.contains { name?.hasPrefix($0) == true } || services.contains { wantedServices.contains($0) }
        guard fits || (wantAny && name != nil) else { return }
        remember(p, name: name ?? "LED-Streifen")
        picker?.add(p.identifier.uuidString, name ?? "LED-Streifen")
    }

    // MARK: Zustand

    private func ready(_ then: @escaping (String?) -> Void) {
        switch central.state {
        case .poweredOn: then(nil)
        case .unknown, .resetting: whenReady.append(then)
        case .unauthorized: then("Bluetooth ist für diese App nicht erlaubt")
        case .poweredOff: then("Bluetooth ist ausgeschaltet")
        default: then("Bluetooth wird nicht unterstützt")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { Array(peripherals.keys).forEach { lost($0, "Bluetooth ist nicht verfügbar") } }
        let waiting = whenReady
        whenReady = []
        waiting.forEach(ready)
    }

    func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        connecting.removeValue(forKey: p.identifier.uuidString)?(true, nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        connecting.removeValue(forKey: p.identifier.uuidString)?(nil, error?.localizedDescription ?? "Verbindung fehlgeschlagen")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        lost(p.identifier.uuidString, error?.localizedDescription ?? "Getrennt")
    }

    private func lost(_ id: String, _ reason: String) {
        connecting.removeValue(forKey: id)?(nil, reason)
        discovering.removeValue(forKey: id)?.reply(nil, reason)
        confirmed.removeValue(forKey: id)?.forEach { $0(nil, reason) }
        unsent.removeValue(forKey: id)?.forEach { $0.reply(nil, reason) }
        web?.evaluateJavaScript("window.bleLost && bleLost('\(id)')", completionHandler: nil)
    }

    // MARK: Dienste und Schreiben

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        let id = p.identifier.uuidString, services = p.services ?? []
        guard let job = discovering[id] else { return }
        if error != nil || services.isEmpty {
            discovering[id] = nil
            return job.reply(nil, error?.localizedDescription ?? "Keine Dienste gefunden")
        }
        discovering[id] = (services.count, job.reply)
        services.forEach { p.discoverCharacteristics(nil, for: $0) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = p.identifier.uuidString
        guard let job = discovering[id] else { return }
        guard job.left <= 1 else { discovering[id] = (job.left - 1, job.reply); return }
        discovering[id] = nil
        var table: [String: [String: [String: Bool]]] = [:]
        for s in p.services ?? [] {
            var chars: [String: [String: Bool]] = [:]
            for c in s.characteristics ?? [] {
                chars[full(c.uuid)] = ["write": c.properties.contains(.write),
                                       "writeWithoutResponse": c.properties.contains(.writeWithoutResponse)]
            }
            table[full(s.uuid)] = chars
        }
        job.reply(table, nil)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
        let id = p.identifier.uuidString
        guard confirmed[id]?.isEmpty == false, let reply = confirmed[id]?.removeFirst() else { return }
        if let error { reply(nil, error.localizedDescription) } else { reply(true, nil) }
    }

    func peripheralIsReady(toSendWriteWithoutResponse p: CBPeripheral) { flush(p) }
}

/// Kurze Bluetooth-Kennungen (FFD5) in die lange Schreibweise der Web-Oberfläche bringen.
func full(_ uuid: CBUUID) -> String {
    let s = uuid.uuidString.lowercased()
    switch s.count {
    case 4: return "0000\(s)-0000-1000-8000-00805f9b34fb"
    case 8: return "\(s)-0000-1000-8000-00805f9b34fb"
    default: return s
    }
}

final class Picker: UITableViewController {
    private var rows: [(id: String, name: String)] = []
    private var done: ((String?) -> Void)?

    init(done: @escaping (String?) -> Void) {
        self.done = done
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("nicht verwendet") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Streifen auswählen"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancel))
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        navigationItem.rightBarButtonItem = UIBarButtonItem(customView: spinner)
    }

    func add(_ id: String, _ name: String) {
        if let i = rows.firstIndex(where: { $0.id == id }) {
            guard rows[i].name != name else { return }
            rows[i].name = name
        } else { rows.append((id, name)) }
        tableView.reloadData()
    }

    @objc private func cancel() { dismiss(animated: true) }

    // Deckt Abbrechen und Herunterwischen ab.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        finish(nil)
    }
    private func finish(_ id: String?) { let d = done; done = nil; d?(id) }

    override func tableView(_ t: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }
    override func tableView(_ t: UITableView, titleForFooterInSection section: Int) -> String? {
        "Suche läuft. Der Streifen muss Strom haben und darf nicht mit einer anderen App verbunden sein."
    }
    override func tableView(_ t: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.textLabel?.text = rows[path.row].name
        return cell
    }
    override func tableView(_ t: UITableView, didSelectRowAt path: IndexPath) {
        finish(rows[path.row].id)
        dismiss(animated: true)
    }
}
