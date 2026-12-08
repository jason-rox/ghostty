#if os(macOS)
import Cocoa
import CoreLocation
import CoreWLAN
import GhosttyKit
import SystemConfiguration

/// Polls the primary network identity only while a player needs it.
final class MediaNetworkMonitor: NSObject, CLLocationManagerDelegate {
    private weak var app: Ghostty.App?
    private let queue = DispatchQueue(label: "ghostty.media-network", qos: .utility)
    private var timer: Timer?
    private var locationManager: CLLocationManager?
    private var querying = false
    private var pushed = false
    private var lastValue: String?
    private var warnedDenied = false

    init(app: Ghostty.App) { self.app = app }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            self.tick()
        }
    }

    func stop() {
        if Thread.isMainThread {
            timer?.invalidate()
            timer = nil
        } else {
            DispatchQueue.main.sync {
                timer?.invalidate()
                timer = nil
            }
        }
    }

    private func tick() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let core = app?.app, ghostty_app_media_network_wanted(core) else { return }
        if locationManager == nil {
            locationManager = CLLocationManager()
            locationManager?.delegate = self
        }
        if let manager = locationManager {
            switch manager.authorizationStatus {
            case .notDetermined:
                manager.requestWhenInUseAuthorization()
            case .denied, .restricted:
                if !warnedDenied {
                    warnedDenied = true
                    Ghostty.logger.warning("Location Services access denied; Wi-Fi network names are unavailable")
                }
            default:
                break
            }
        }
        guard !querying else { return }
        querying = true
        queue.async { [weak self] in
            let value = Self.queryNetworkName()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.querying = false
                guard let core = self.app?.app else { return }
                guard self.pushed == false || value != self.lastValue else { return }
                self.pushed = true
                self.lastValue = value
                if let value {
                    value.withCString { ghostty_app_set_media_network(core, $0) }
                } else {
                    ghostty_app_set_media_network(core, nil)
                }
            }
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        tick()
    }

    private static func queryNetworkName() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "ghostty.media-network" as CFString, nil, nil) else { return nil }
        func dictionary(_ key: String) -> [String: Any]? {
            SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
        }
        guard let global = dictionary("State:/Network/Global/IPv4") ?? dictionary("State:/Network/Global/IPv6"),
              let interface = global["PrimaryInterface"] as? String,
              let service = global["PrimaryService"] as? String else { return nil }
        let client = CWWiFiClient.shared()
        if client.interfaceNames()?.contains(interface) == true {
            return client.interface(withName: interface)?.ssid()
        }
        return dictionary("Setup:/Network/Service/\(service)")?["UserDefinedName"] as? String
    }
}
#endif
