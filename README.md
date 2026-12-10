<p align="center"><img src="docs/logo.png" width="128" alt="Most"></p>

# Most

Pliki i schowek między **Makiem a Windowsem** (i Mac ↔ Mac, PC ↔ PC) w domowej sieci — bez chmury, bez kabla.

## Co robi

- **Wspólny schowek** — kopiujesz tekst na jednym komputerze, wklejasz na drugim.
- **Pliki i foldery** — przeciągnij na komputer w okienku Most, wybierz „Wyślij pliki…”, albo:
  - Mac: zaznacz w Finderze → prawy przycisk → **Usługi → Wyślij przez Most**,
  - Windows: prawy przycisk → **Wyślij do → Most (Mac i PC)** (do włączenia w ustawieniach).
- Odebrane pliki trafiają do **Pobrane/Most**; nic nie jest nadpisywane (`plik (1).txt`).
- Komputery znajdują się same w tej samej sieci. Gdy sieć blokuje wykrywanie (np. szkolne Wi-Fi) — **Połącz po adresie IP…**.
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
git clone https://github.com/gaddlyfr/Most.git
cd Most
./scripts/install.sh
```

Wymaga macOS 14+ i Xcode (XcodeGen skrypt zainstaluje przez Homebrew).

### Windows

Gotowy plik: `Most.exe` z wydania na GitHubie. Albo ze źródeł (wymaga [.NET 9 SDK](https://dotnet.microsoft.com/download/dotnet/9.0)):

```powershell
git clone https://github.com/gaddlyfr/Most.git
cd Most\windows
dotnet publish Most -c Release -r win-x64 --self-contained false -p:PublishSingleFile=true -o publish
.\publish\Most.exe
```

Przy pierwszym uruchomieniu **Zapora Windows** zapyta o dostęp — zaznacz **sieci prywatne** i kliknij „Zezwalaj”.
Sieć Wi-Fi w Windows powinna być ustawiona jako **prywatna** (w sieci publicznej Windows blokuje wykrywanie).

## Pierwsze połączenie

1. Uruchom Most na obu komputerach (ta sama sieć Wi-Fi).
2. W okienku Most kliknij **Sparuj** przy drugim komputerze.
3. Porównaj kody na obu ekranach i zatwierdź na obu.
4. Gotowe — kopiuj, przeciągaj pliki.

## Dla programistów

```bash
./scripts/check.sh            # Mac: xcodegen + build + testy
./scripts/check-windows.sh    # Windows: build (działa też na Macu) + testy Most.Core
./scripts/interop.sh          # zgodność: aplikacja Maca ↔ Most.Core (C#) przez localhost
python3 -I scripts/update_strings.py
```

- `Most/` — aplikacja na Maca (Swift/SwiftUI), `windows/` — Windows (C#/WPF, `Most.Core` + `most-cli` do diagnostyki).
- `testvectors/v1.json` — wspólne wektory testowe protokołu (obie wersje muszą je przechodzić).

## Licencja

MIT — zobacz [LICENSE](LICENSE).
