import Foundation
import Network
import dnssd
import JS8TCI

/// Lists the TCI radios announced on the local network by Bonjour, for the settings screen.
@MainActor final class TCIBrowser: ObservableObject {
    /// Instance names, sorted, no duplicates. They stay after `stop()`, and are read afresh on `start()`.
    @Published private(set) var services: [String] = []
    /// The local network permission was refused.
    @Published private(set) var denied = false

    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: TCI.serviceType, domain: "local."), using: .tcp)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.changed(to: state)
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.show(results)
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private func changed(to state: NWBrowser.State) {
        switch state {
        case .ready:
            denied = false
            // With no radio about, no result ever comes to clear names left from before.
            show(browser?.browseResults ?? [])
        case .waiting(let error):
            denied = Self.isDenial(error)
        case .failed(let error):
            denied = Self.isDenial(error)
            stop()
            // The system drops the browser of an app it has suspended.
            if case .dns(let code) = error, Int(code) == Int(kDNSServiceErr_DefunctConnection) { start() }
        default:
            break
        }
    }

    private func show(_ results: Set<NWBrowser.Result>) {
        let names = results.compactMap { result -> String? in
            guard case .service(let name, _, _, _) = result.endpoint else { return nil }
            return name
        }
        services = Set(names).sorted()
    }

    private static func isDenial(_ error: NWError) -> Bool {
        guard case .dns(let code) = error else { return false }
        return Int(code) == Int(kDNSServiceErr_PolicyDenied)
    }
}
