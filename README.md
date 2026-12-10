<p align="center"><img src="docs/logo.png" width="128" alt="Ferry"></p>

# Ferry

Pliki i schowek między **Makiem a Windowsem** (i Mac ↔ Mac, PC ↔ PC) w domowej sieci — bez chmury, bez kabla.

## Co robi

- **Wspólny schowek** — kopiujesz tekst na jednym komputerze, wklejasz na drugim.
- **Pliki i foldery** — przeciągnij na komputer w okienku Ferry, wybierz „Wyślij pliki…”, albo:
  - Mac: zaznacz w Finderze → prawy przycisk → **Usługi → Wyślij przez Ferry**,
  - Windows: prawy przycisk → **Wyślij do → Ferry (Mac i PC)** (do włączenia w ustawieniach).
- Odebrane pliki trafiają do **Pobrane/Ferry**; nic nie jest nadpisywane (`plik (1).txt`).
- Komputery znajdują się same w tej samej sieci. Gdy sieć blokuje wykrywanie (np. szkolne Wi-Fi) — **Połącz po adresie IP…**.
- **Obrazki w schowku** (np. zrzut ekranu) i **historia** ostatnich 20 wpisów z obu komputerów — kliknięcie wraca do schowka.
- **Folder synchronizowany** `Ferry Sync` — ta sama zawartość na obu komputerach; usunięte trafiają do Kosza, przy konflikcie zostają obie wersje.
- **Podgląd ekranu i sterowanie** drugim komputerem w oknie (oglądany komputer musi na to pozwolić w ustawieniach) — wideo **H.264** (Mac: VideoToolbox, Windows: Media Foundation), do 60 kl./s; rozdzielczość, kl./s i jakość do wyboru. Gdy któraś strona nie ma H.264 — automatycznie JPEG.
- **Wspólna mysz i klawiatura** — wyjeżdżasz kursorem za krawędź ekranu i sterujesz drugim komputerem (powrót: z powrotem kursorem albo ⌃⌥⎋ / Ctrl+Alt+Esc).
- Przerwane przesyłanie **wznawia się samo**; widać prędkość i czas do końca.
- Skrót **⌃⌥F** (Mac, Finder) / **Ctrl+Alt+F** (Windows, Eksplorator) wysyła zaznaczone pliki; na Macu pliki można też upuścić na ikonę w pasku menu.
- Mac: ikona w pasku menu. Windows: ikona w zasobniku.

## Bezpieczeństwo

- Komputery łączą się **bezpośrednio** w sieci lokalnej. Żadnego serwera, konta ani chmury.
- **Parowanie z kodem**: oba komputery pokazują ten sam 6-cyfrowy kod — porównujesz i zatwierdzasz na obu.
- Wszystko jest **szyfrowane** (ECDH P-256 + AES-256-GCM, nowe klucze przy każdym połączeniu); niesparowany komputer niczego nie wyśle ani nie odbierze.
- Każdy plik jest sprawdzany sumą SHA-256; nazwy plików są oczyszczane (bez `..`, bez ścieżek systemowych).
- Schowek z menedżerów haseł nie jest wysyłany.
- Szczegóły: [docs/PROTOCOL.md](docs/PROTOCOL.md).

## Instalacja

### Mac (ze źródeł)

```bash
git clone https://github.com/gaddlyfr/Ferry.git
cd Ferry
./scripts/install.sh
```

Wymaga macOS 14+ i Xcode (XcodeGen skrypt zainstaluje przez Homebrew).

### Windows

Gotowy plik: `Ferry.exe` z wydania na GitHubie. Albo ze źródeł (wymaga [.NET 9 SDK](https://dotnet.microsoft.com/download/dotnet/9.0)):

```powershell
git clone https://github.com/gaddlyfr/Ferry.git
cd Ferry\windows
dotnet publish Ferry -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -o publish
.\publish\Ferry.exe
```

Przy pierwszym uruchomieniu **Zapora Windows** zapyta o dostęp — zaznacz **sieci prywatne** i kliknij „Zezwalaj”.
Sieć Wi-Fi w Windows powinna być ustawiona jako **prywatna** (w sieci publicznej Windows blokuje wykrywanie).

### Uprawnienia na Macu
- **Sieć lokalna** — przy pierwszym uruchomieniu (bez tego komputery się nie znajdą).
- **Nagrywanie ekranu** — gdy pozwolisz innym oglądać ekran Maca.
- **Dostępność** — gdy pozwolisz sterować Makiem albo używasz wspólnej myszy.
- **Sterowanie Finderem** — przy pierwszym użyciu skrótu ⌃⌥F.

## Pierwsze połączenie

1. Uruchom Ferry na obu komputerach (ta sama sieć Wi-Fi).
2. W okienku Ferry kliknij **Sparuj** przy drugim komputerze.
3. Porównaj kody na obu ekranach i zatwierdź na obu.
4. Gotowe — kopiuj, przeciągaj pliki.

## Dla programistów

```bash
./scripts/check.sh            # Mac: xcodegen + build + testy
./scripts/check-windows.sh    # Windows: build (działa też na Macu) + testy Ferry.Core
./scripts/interop.sh          # zgodność: aplikacja Maca ↔ Ferry.Core (C#) przez localhost
python3 -I scripts/update_strings.py
```

- `Ferry/` — aplikacja na Maca (Swift/SwiftUI), `windows/` — Windows (C#/WPF, `Ferry.Core` + `ferry-cli` do diagnostyki).
- `testvectors/v1.json` — wspólne wektory testowe protokołu (obie wersje muszą je przechodzić).

## Licencja

MIT — zobacz [LICENSE](LICENSE).
