import AppKit
import Foundation

// Wysyłanie plików, kolejka „wyślij, gdy się pojawi”, tryb gościa i schowek na żądanie (część FerryModel).

extension FerryModel {
    // MARK: Wysyłanie

    func address(of device: DeviceItem) -> (PairedPeer, String, UInt16)? {
        guard let peer = store.peer(device.id), let host = device.host else { return nil }
        return (peer, host, device.port ?? FerryNode.defaultPort)
    }

    func sendFiles(_ urls: [URL], to device: DeviceItem, group: String? = nil) {
        guard !urls.isEmpty else { return }
        // Niesparowane z trybem gościa — wysyłka bez parowania (PROTOCOL 7.4).
        if !device.paired {
            guard device.acceptsGuests, let host = device.host else { return }
            let guest = PairedPeer.guest(id: device.id, name: device.name, platform: device.platform)
            let port = device.port ?? FerryNode.defaultPort
            deviceErrors[device.id] = nil
            Task {
                do {
                    try await node.sendFiles(urls, to: guest, host: host, port: port)
                } catch {
                    deviceErrors[device.id] = describe(error, peerID: device.id)
                }
            }
            return
        }
        // Poza siecią — pliki czekają w kolejce i pójdą, gdy urządzenie się pojawi.
        guard device.online, let (peer, host, port) = address(of: device) else {
            enqueue(urls, for: device)
            return
        }
        deviceErrors[device.id] = nil
        Task {
            do {
                try await node.sendFiles(urls, to: peer, host: host, port: port, group: group)
            } catch FerryError.remote(code: "paused", _) {
                // Druga strona nas rozłączyła: pliki czekają w kolejce, aż ktoś kliknie „Połącz”.
                notePausedByPeer(device.id)
                enqueue(urls, for: device)
            } catch let error as FerryError where error.isTransient {
                // Rozgłoszenie jest, a połączenia nie ma — do kolejki, następna próba za minutę (inaczej pętla).
                queueHold[device.id] = Date().addingTimeInterval(60)
                enqueue(urls, for: device)
            } catch {
                deviceErrors[device.id] = describe(error, peerID: device.id)
            }
        }
    }

    // MARK: Kolejka „wyślij, gdy się pojawi”

    private func enqueue(_ urls: [URL], for device: DeviceItem) {
        guard device.paired else { return }
        let first = queue.items(for: device.id).isEmpty
        queue.add(urls, for: device.id)
        queueVersion += 1
        deviceErrors[device.id] = nil
        if first {
            notify(title: String(localized: "W kolejce do: \(device.name)"), body: String(localized: "Wyślę, gdy komputer pojawi się w sieci."))
        }
    }

    /// „W kolejce: 3 pliki · wyślę, gdy będzie w sieci”; nil = pusto.
    func queuedText(for device: DeviceItem) -> String? {
        _ = queueVersion
        let count = queue.count(for: device.id)
        guard count > 0 else { return nil }
        return String(localized: "W kolejce: \(count) plików · wyślę, gdy będzie w sieci")
    }

    func cancelQueue(_ device: DeviceItem) {
        queue.clear(device.id)
        queueVersion += 1
    }

    /// Urządzenia w sieci — wysyłamy to, co na nie czekało.
    func flushQueues() {
        for device in devices where device.paired && device.online && !queue.items(for: device.id).isEmpty {
            if let until = queueHold[device.id], Date() < until { continue }
            let urls = queue.take(device.id)
            queueVersion += 1
            if !urls.isEmpty { sendFiles(urls, to: device) }
        }
    }

    func sendClipboard(to device: DeviceItem) {
        guard let content = clipboard.current else {
            deviceErrors[device.id] = String(localized: "Schowek nie zawiera tekstu ani obrazka.")
            return
        }
        send(content, to: device, manual: true)
    }

    /// Pliki skopiowane w Finderze → schowek Maców w sieci (PROTOCOL 7.7). Za duże albo za dużo — pomijane.
    /// Windows 2.0 (bez `clip-files`) odmawia bez wysyłania danych, po cichu.
    func broadcastClipboardFiles(_ urls: [URL]) {
        guard clipboardSync, clipboardFiles else { return }
        let limit = Self.clipboardFilesLimit
        Task {
            // Liczenie rozmiaru poza wątkiem głównym (skopiowany folder może być duży); przerwane po przekroczeniu limitu.
            let fits = await Task.detached(priority: .utility) { () -> Bool in
                var total: Int64 = 0, count = 0
                func add(_ entry: URL) -> Bool {
                    let values = try? entry.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    guard values?.isRegularFile == true else { return true }
                    total += Int64(values?.fileSize ?? 0)
                    count += 1
                    return total <= limit && count <= 500
                }
                for url in urls {
                    guard add(url) else { return false }
                    let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
                    while let entry = walk?.nextObject() as? URL {
                        guard add(entry) else { return false }
                    }
                }
                return count > 0
            }.value
            guard fits else { return }
            let batch = "clip-\(UUID().uuidString.lowercased())"
            for device in onlinePaired {
                guard let (peer, host, port) = address(of: device) else { continue }
                Task { try? await node.sendFiles(urls, to: peer, host: host, port: port, clipBatch: batch) }
            }
        }
    }

    func broadcastClipboard(_ content: ClipboardContent) {
        guard clipboardSync else { return }
        for device in onlinePaired { send(content, to: device, manual: false) }
    }

    private func send(_ content: ClipboardContent, to device: DeviceItem, manual: Bool) {
        guard let (peer, host, port) = address(of: device) else { return }
        busyDevices.insert(device.id)
        Task {
            defer { busyDevices.remove(device.id) }
            do {
                try await node.sendClipboard(content, to: peer, host: host, port: port)
                deviceErrors[device.id] = nil
            } catch FerryError.remote(code: "disabled", _) where !manual {
                // Druga strona ma wyłączony wspólny schowek — przy automatycznym wysyłaniu to nie błąd.
            } catch FerryError.remote(code: "unsupported", _) where !manual {
                // Starsza wersja po drugiej stronie nie zna obrazków — tekst nadal działa.
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(device.id)
            } catch {
                deviceErrors[device.id] = describe(error, peerID: device.id)
            }
        }
    }

    // MARK: Tryb gościa (pliki od niesparowanych, 10 min)

    static let guestDuration: TimeInterval = 600

    var guestActive: Bool { guestRemaining > 0 }

    func setGuestMode(_ on: Bool) {
        guestGate.set(on ? Date().addingTimeInterval(Self.guestDuration) : .distantPast)
        guestRemaining = guestGate.remaining
        discovery?.announceNow()
        if on {
            // Odliczanie w menu co sekundę, póki tryb trwa.
            Task {
                while guestGate.active {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guestRemaining = guestGate.remaining
                }
                guestRemaining = 0
                discovery?.announceNow()
            }
        }
    }

    // MARK: Schowek na żądanie (⌃⌥V)

    /// Komputer, z którego wkleja ⌃⌥V: ten ze wspólnej myszy, a jeśli go nie ma — jedyny sparowany w sieci.
    var pasteSource: DeviceItem? {
        let online = onlinePaired
        return sharedPeerIDs.lazy.compactMap { id in online.first { $0.id == id } }.first ?? (online.count == 1 ? online[0] : nil)
    }

    /// ⌃⌥V: pobiera schowek i od razu wkleja w aktywnym oknie.
    func pasteFromRemote() {
        guard let device = pasteSource else {
            NSSound.beep()
            notify(title: String(localized: "Nie wiem, z którego komputera wkleić"),
                   body: String(localized: "⌃⌥V działa, gdy w sieci jest jeden sparowany komputer albo wybrano wspólną mysz."))
            return
        }
        pullClipboard(from: device, paste: true)
    }

    /// Pobiera schowek drugiego komputera do tego; `paste` = od razu wkleja (⌘V).
    func pullClipboard(from device: DeviceItem, paste: Bool) {
        guard let (peer, host, port) = address(of: device) else {
            deviceErrors[device.id] = FerryError.unreachable.localizedDescription
            return
        }
        busyDevices.insert(device.id)
        Task {
            defer { busyDevices.remove(device.id) }
            do {
                let content = try await node.clipboard(of: peer, host: host, port: port)
                clipboard.write(content)
                remember(content, from: device.name)
                lastClipboard = (device.name, Date())
                deviceErrors[device.id] = nil
                if paste { await PasteHotKey.paste() }
            } catch FerryError.remote(code: "disabled", _) {
                report(String(localized: "\(device.name) nie pozwala pobierać schowka (ustawienia Ferry)."), for: device, notifyToo: paste)
            } catch FerryError.remote(code: "paused", _) {
                notePausedByPeer(device.id)
            } catch {
                report(error.localizedDescription, for: device, notifyToo: paste)
            }
        }
    }

    /// Błąd przy urządzeniu; przy skrócie (menu zamknięte) także powiadomienie.
    private func report(_ message: String, for device: DeviceItem, notifyToo: Bool) {
        deviceErrors[device.id] = message
        if notifyToo { notify(title: String(localized: "Schowek z: \(device.name)"), body: message) }
    }
}
