using System.Text.Json.Nodes;

namespace Ferry.Core;

public sealed partial class FerryNode
{
    /// <summary>Rozszerzenia (sync, ekran, wspólna mysz). true = rozmowa zakończona.</summary>
    private async Task<bool> ServeExtensionAsync(string type, JsonObject message, Session session, PairedPeer peer)
    {
        if (await ServeSyncAsync(type, message, session, peer)) return false;
        if (await ServeStatusAsync(type, session)) return false;
        if (await ServeClipGetAsync(type, session)) return false;
        if (await ServeGroupAsync(type, message, session, peer)) return false;
        if (type == "displays") { await ServeScreenAsync(type, message, session, peer); return false; }
        if (await ServeScreenAsync(type, message, session, peer)) return true;
        throw new FerryException(FerryError.Protocol, $"nieznana wiadomość {type}");
    }

}
