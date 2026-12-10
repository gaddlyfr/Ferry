using System.Text.Json.Nodes;

namespace Ferry.Core;

public sealed partial class FerryNode
{
    /// <summary>Rozszerzenia (sync, ekran, wspólna mysz). true = rozmowa zakończona.</summary>
    private async Task<bool> ServeExtensionAsync(string type, JsonObject message, Session session, PairedPeer peer)
    {
        if (await ServeSyncAsync(type, message, session, peer)) return false;
        if (await ServeScreenAsync(type, message, session, peer)) return true;
        throw new FerryException(FerryError.Protocol, $"nieznana wiadomość {type}");
    }

    private Task<bool> ServeSyncAsync(string type, JsonObject message, Session session, PairedPeer peer) => Task.FromResult(false);
    private Task<bool> ServeScreenAsync(string type, JsonObject message, Session session, PairedPeer peer) => Task.FromResult(false);
}
