import Foundation

// Tymczasowo: obsługa rozszerzeń sync i ekranu (uzupełniane w osobnych plikach).
extension FerryNode {
    func serveSync(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool { false }
    func serveScreen(_ type: String, json: [String: Any], session: Session, peer: PairedPeer) async throws -> Bool { false }
}
