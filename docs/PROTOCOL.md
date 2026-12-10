# Protokół Ferry, wersja 1

Ferry łączy komputery w tej samej sieci lokalnej (Mac ↔ Windows, Mac ↔ Mac, Windows ↔ Windows).
Ten dokument jest jedynym źródłem prawdy dla obu implementacji (`Ferry/` — Swift, `windows/` — C#).
Wektory testowe: `testvectors/v1.json` — obie implementacje muszą je przechodzić.

## 1. Wykrywanie (UDP 47801)

Co 5 s (i zaraz po starcie) każda kopia Ferry wysyła rozgłoszenie UDP na `255.255.255.255:47801`:

```json
{"ferry":1,"id":"8c0f…-uuid","name":"MacBook","platform":"mac","port":47800}
```

- `id` — UUID urządzenia (małe litery), stały, tworzony przy pierwszym uruchomieniu
- `platform` — `mac` albo `windows`
- `port` — port TCP (zwykle 47800; gdy zajęty, następny wolny)
- Własne rozgłoszenia (to samo `id`) się pomija. Urządzenie jest „w sieci”, jeśli było słychać je w ciągu 15 s.
- Adres urządzenia = adres nadawcy pakietu UDP.
- Sieci, które blokują rozgłoszenia (np. szkolne Wi-Fi), → można dodać urządzenie ręcznie po adresie IP.

## 2. Ramki (TCP 47800)

Każda ramka: długość `u32` big-endian + tyle bajtów treści. Maksymalna treść: 1 048 640 bajtów (1 MiB + 64).
Za długa ramka albo zerwane połączenie → koniec połączenia.

Jedno połączenie = jedna czynność (parowanie albo paczka wiadomości). Łączący się to **klient**, nasłuchujący to **serwer**.

## 3. Uzgadnianie

### 3.1 `hello` (jawne, JSON w UTF-8)

Klient wysyła pierwszy, serwer odpowiada tym samym kształtem:

```json
{"t":"hello","v":1,"id":"…","name":"…","platform":"mac","mode":"paired","key":"<base64>","nonce":"<base64>"}
```

- `mode` — `paired` (klient ma zapisany klucz dla `id` serwera) albo `pair` (parowanie)
- `key` — jednorazowy klucz publiczny ECDH **P-256**, 65 bajtów (nieskompresowany punkt X9.63: `04 || X || Y`), base64 standardowe
- `nonce` — 32 losowe bajty, base64

Serwer zamiast `hello` może odpowiedzieć `{"t":"error","code":"…"}` i zamknąć połączenie:
`unknown-device` (w trybie `paired` nie zna klienta), `version`, `busy` (trwa inne parowanie).

### 3.2 Klucze

- `ecdh` = współdzielony sekret ECDH P-256 = 32 bajty (współrzędna X)
- `salt` = `nonceKlienta || nonceSerwera` (64 bajty)
- `ikm` = `ecdh` w trybie `pair`; `K || ecdh` w trybie `paired` (`K` — 32-bajtowy klucz z parowania)
- `kC2S` = HKDF-SHA256(ikm, salt, info=`"ferry/1 c2s"`, 32 bajty)
- `kS2C` = HKDF-SHA256(ikm, salt, info=`"ferry/1 s2c"`, 32 bajty)

Tylko w trybie `pair`:
- `code` = HKDF-SHA256(ecdh, salt, info=`"ferry/1 code"`, 4 bajty) jako `u32` big-endian, modulo 1 000 000, 6 cyfr z zerami z przodu; wyświetlany jako `123 456`
- `K` = HKDF-SHA256(ecdh, salt, info=`"ferry/1 pair"`, 32 bajty)

### 3.3 Ramki szyfrowane

Wszystko po `hello` jest szyfrowane **AES-256-GCM**:
- klucz: `kC2S` dla ramek klient → serwer, `kS2C` dla serwer → klient
- nonce (12 bajtów): `00 00 00 00 || licznik u64 big-endian`; osobny licznik dla każdego kierunku, od 0, +1 po każdej ramce
- treść ramki: `szyfrogram || tag (16 bajtów)`, bez AAD
- tekst jawny: 1 bajt rodzaju + dane. `0x01` = JSON (UTF-8), `0x02` = kawałek pliku (surowe bajty)

Błąd odszyfrowania → koniec połączenia.

### 3.4 Parowanie (`mode: "pair"`)

1. Po `hello` obie strony pokazują ten sam 6-cyfrowy kod. Użytkownik porównuje kody na obu ekranach.
2. Każda strona po decyzji użytkownika wysyła `{"t":"pair-ok"}` albo `{"t":"pair-no"}` (szyfrowane).
3. Parowanie udane, gdy strona **wysłała i odebrała** `pair-ok` → zapisuje `{id, name, platform, K}` drugiej strony. Potem obie strony zamykają połączenie.
4. Limit czasu: 120 s.

Zgodność kodów chroni przed podsłuchem i podszyciem w sieci (porównanie wartości jak przy Bluetooth).

### 3.5 Połączenie sparowane (`mode: "paired"`)

1. Klient wysyła `{"t":"auth"}`, serwer odpowiada `{"t":"auth"}` (szyfrowane). Udane odszyfrowanie = obie strony znają `K`.
2. Klient wysyła wiadomości (rozdział 4), serwer odpowiada na każdą „zamykającą” wiadomość `{"t":"ok"}` albo `{"t":"error","code":"…","message":"…"}`.
3. Klient kończy `{"t":"bye"}` i zamyka połączenie.

Limity czasu: uzgadnianie 10 s, bezczynność 30 s.

## 4. Wiadomości

| Wiadomość | Odpowiedź | Znaczenie |
|---|---|---|
| `{"t":"clip","text":"…"}` | `ok` | tekst schowka (≤ 1 MiB UTF-8) |
| `{"t":"files","count":3,"bytes":12345}` | `ok` / `error` | zapowiedź paczki plików (pasek postępu; `disabled`, gdy odbiór wyłączony) |
| `{"t":"file","name":"folder/plik.txt","size":1234}` | — | początek pliku; potem dokładnie `size` bajtów w ramkach `0x02` (≤ 256 KiB każda) |
| `{"t":"file-end","sha256":"<hex>"}` | `ok` / `error` | koniec pliku, SHA-256 całości (małe litery) |
| `{"t":"bye"}` | — | koniec |

Kody błędów: `disabled` (odbiór wyłączony), `checksum`, `io`, `too-big`, `bad-name`.

### 4.1 Nazwy plików

- `name` to ścieżka względna z `/` jako separatorem (nadawca z Windows zamienia `\` na `/`).
- Odbiorca: dzieli po `/` i `\`, pomija puste, `.` i `..`; usuwa znaki sterujące i `<>:"|?*`; ucina kropki i spacje na końcu; zastrzeżone nazwy Windows (`CON`, `PRN`, `AUX`, `NUL`, `COM1–9`, `LPT1–9`, także z rozszerzeniem) dostają `_` na początku; każda część ≤ 200 znaków. Nic nie zostało → `plik`.
- Pliki trafiają do `Pobrane/Ferry/`. Zajęta nazwa → `nazwa (1).ext`, `nazwa (2).ext`… (dotyczy pierwszego członu ścieżki — pliku albo folderu najwyższego poziomu w paczce).
- Odbiór idzie do pliku tymczasowego `.ferry-*.part`, po zgodnym SHA-256 zmiana nazwy.

## 5. Schowek

- Tylko tekst (wersja 1). Strona, która ma włączony „Wspólny schowek”, po zmianie schowka wysyła `clip` do wszystkich sparowanych urządzeń w sieci.
- Odbiorca wstawia tekst tylko, jeśli sam ma włączony „Wspólny schowek”; inaczej odpowiada `error` `disabled`.
- Wstawiony z sieci tekst nie jest odsyłany z powrotem (pętla).
- Pomijane: schowek z menedżerów haseł (macOS: `org.nspasteboard.ConcealedType` / `TransientType`; Windows: format `ExcludeClipboardContentFromMonitorProcessing`) i tekst > 1 MiB.
