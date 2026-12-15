import AppKit
import Foundation

// Podgląd ekranu, sterowanie i wspólna mysz (część FerryModel).

extension FerryModel {
    // MARK: Ekran

    /// Komputer wspólnej myszy, jeśli jest w sieci (adres + układ).
    func sharedTarget(_ id: String) -> SharedMouseController.Target? {
        guard sharedPeerIDs.contains(id), let device = devices.first(where: { $0.id == id }), device.online,
              let (peer, host, port) = address(of: device) else { return nil }
        return (peer, host, port, currentKvmLayout(for: id))
    }

    /// Układy wszystkich komputerów wspólnej myszy, które są teraz w sieci (kolejność = pierwszeństwo przy wspólnej krawędzi).
    var sharedLayouts: [(id: String, layout: KvmLayout)] {
        sharedPeerIDs.compactMap { id in sharedTarget(id).map { (id, $0.layout) } }
    }

    func isSharing(with id: String) -> Bool { sharedPeerIDs.contains(id) }

    /// Włącza / wyłącza wspólną mysz z komputerem; nowy dostaje pierwszą wolną krawędź pulpitu.
    func setSharing(_ on: Bool, with id: String) {
        if on {
            guard !sharedPeerIDs.contains(id) else { return }
            if sharedEdges[id] == nil, kvmLayouts[id] == nil {
                let used = Set(sharedPeerIDs.map { sharedEdge(for: $0) })
                sharedEdges[id] = [ScreenEdge.right, .left, .top, .bottom].first { !used.contains($0) } ?? .right
            }
            sharedPeerIDs.append(id)
        } else {
            sharedPeerIDs.removeAll { $0 == id }
        }
    }

    static var monitorBoxes: [Box] { SharedMouseController.monitors.map(Box.init) }

    /// Krawędź pulpitu dla komputera (bez własnego układu): zapisana albo prawa.
    func sharedEdge(for id: String) -> ScreenEdge {
        kvmLayouts[id]?.edge ?? sharedEdges[id] ?? .right
    }

    /// Inna krawędź całego pulpitu — własny układ ekranów przestaje obowiązywać.
    func setSharedEdge(_ edge: ScreenEdge, for id: String) {
        kvmLayouts[id] = nil
        sharedEdges[id] = edge
        sharedMouse.refreshTarget()
    }

    /// Zapisany układ, jeśli pasuje do obecnych monitorów; inaczej cała krawędź pulpitu (jak przed 1.4).
    func currentKvmLayout(for id: String) -> KvmLayout {
        let monitors = Self.monitorBoxes
        if let saved = kvmLayouts[id], monitors.contains(saved.monitor), !monitors.contains(where: { $0.overlaps(saved.remote) }) {
            return saved
        }
        return KvmLayout.whole(Box(SharedMouseController.desktop), edge: sharedEdges[id] ?? kvmLayouts[id]?.edge ?? .right)
    }

    func hasCustomKvmLayout(for id: String) -> Bool { kvmLayouts[id] != nil && currentKvmLayout(for: id) == kvmLayouts[id] }

    func saveKvmLayout(_ layout: KvmLayout?, for id: String) {
        kvmLayouts[id] = layout
        if let layout { sharedEdges[id] = layout.edge }
        sharedMouse.refreshTarget()
    }

    /// Prostokąty pozostałych komputerów wspólnej myszy (do edytora układu — żeby ich nie zasłaniać).
    func otherSharedRemotes(than id: String) -> [Box] {
        sharedPeerIDs.filter { $0 != id }.map { currentKvmLayout(for: $0).remote }
    }

    /// „Po prawej od monitora głównego” — opis w ustawieniach.
    func kvmLayoutText(for id: String) -> String {
        let layout = currentKvmLayout(for: id)
        let side = switch layout.edge {
        case .left: String(localized: "Po lewej")
        case .right: String(localized: "Po prawej")
        case .top: String(localized: "Nad")
        case .bottom: String(localized: "Pod")
        }
        guard hasCustomKvmLayout(for: id) else { return String(localized: "\(side) od całego pulpitu") }
        if Self.monitorBoxes.count == 1 { return String(localized: "\(side) od ekranu") }
        let isMain = layout.monitor == Box(CGDisplayBounds(CGMainDisplayID()))
        return isMain ? String(localized: "\(side) od monitora głównego") : String(localized: "\(side) od monitora bocznego")
    }

    /// Ekrany drugiego komputera (od 1.8.7 z położeniem) — do edytora układu; nil = nie wiadomo.
    func remoteDisplays(of device: DeviceItem) async -> [DisplayInfo]? {
        guard let (peer, host, port) = address(of: device),
              let list = try? await node.displays(of: peer, host: host, port: port), !list.isEmpty else { return nil }
        return list
    }

    /// Ustawienia wspólnej myszy do wątku przechwytywania.
    func applySharedOptions() {
        sharedMouse.options = SharedMouseTap.Options(speed: sharedSpeed, edgeDelay: sharedEdgeDelay, deadCorners: sharedDeadCorners,
                                                     hotkeys: sharedHotkeys)
    }

    /// Ekran zablokowany / uśpiony: wspólna mysz oddaje kursor w obie strony.
    func returnCursorForLock() {
        sharedMouse.releaseForLock()
        injector.leaveShared()
    }

    /// Włącza nasłuch krawędzi, gdy wybrano komputer (wymaga zgody „Dostępność”).
    func updateSharedMouse() {
        guard !Self.isRunningTests else { return }
        if sharedPeerIDs.isEmpty {
            sharedMouse.stop()
            sharedError = nil
        } else if !sharedMouse.start() {
            sharedError = String(localized: "Wspólna mysz potrzebuje zgody „Dostępność” (Ustawienia systemowe → Prywatność i ochrona).")
        } else {
            sharedError = nil
            sharedMouse.refreshTarget()
        }
    }

    /// Okno z podglądem ekranu drugiego komputera.
    func openScreen(of device: DeviceItem, control: Bool) {
        guard let (peer, host, port) = address(of: device) else {
            deviceErrors[device.id] = FerryError.unreachable.localizedDescription
            return
        }
        deviceErrors[device.id] = nil
        Task {
            do {
                let screen = try await node.openScreen(of: peer, host: host, port: port, settings: ScreenViewerWindow.savedSettings,
                                                       control: control)
                ScreenViewerWindow.show(screen, title: device.name, peerID: device.id)
            } catch FerryError.remote(code: "disabled", _) {
                deviceErrors[device.id] = String(localized: "Na drugim komputerze włącz „Pozwól oglądać ekran” w ustawieniach Ferry.")
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(device.id)
            } catch {
                deviceErrors[device.id] = describe(error, peerID: device.id)
            }
        }
    }
}
