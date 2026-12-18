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
- `app` (opcjonalne, od 1.3.1) — wersja aplikacji, np. `"1.3.1"` (tylko do diagnozy)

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

## 6. Rozszerzenia 1.1 (lista funkcji w `hello`)

`hello` może mieć pole `"caps": ["resume", "clip-image", "sync", "screen", "screen-config", "h264", "kvm", "status", …]` (1.4: rozdział 7). Brak pola = wersja 1.0 (żadnych rozszerzeń).
Rozszerzenia działają tylko, gdy **obie** strony je zgłosiły; inaczej obowiązuje zachowanie z wersji 1.0.

### 6.1 Wznawianie przesyłania (`resume`)

- `files` ma pole `"batch": "<uuid>"`. Odbiorca pamięta przez 24 h, do jakich nazw najwyższego poziomu zapisał paczkę — ponowione wysłanie tej samej paczki trafia do tych samych folderów (bez „Projekt (1)”).
- `file` ma pole `"key": "<32 znaki hex>"` (nadawca: SHA-256 z `id nadawcy|ścieżka|rozmiar|czas modyfikacji`, pierwsze 16 bajtów).
- Odbiorca odpowiada na `file`: `{"t":"offset","bytes":N}` — tyle bajtów ma już w pliku `.ferry-<key>.part` (0, jeśli nie ma albo za duży). Nadawca pomija N bajtów i wysyła resztę. `file-end.sha256` dotyczy zawsze całego pliku.
- Pliki `.ferry-*.part` starsze niż 24 h są usuwane przy starcie.
- Nadawca po zerwaniu połączenia ponawia do 3 razy (po 2, 5 i 10 s), wysyłając tylko pliki jeszcze niepotwierdzone, z tym samym `batch`.

### 6.2 Obrazek w schowku (`clip-image`)

`{"t":"clip-image","format":"png","size":N}` → kawałki `0x02` (razem N bajtów) → `{"t":"clip-image-end","sha256":"…"}` → odpowiedź `ok` / `error` (`disabled`, `too-big` > 32 MiB, `checksum`).

### 6.3 Folder synchronizowany (`sync`)

- Każda strona ma folder `Ferry Sync` (Mac: `~/Ferry Sync`, Windows: `%USERPROFILE%\Ferry Sync`) i wybrane jedno urządzenie do synchronizacji. Obie strony muszą wybrać siebie nawzajem, inaczej `error` `disabled`.
- **Prowadzi** strona z mniejszym `id` (porównanie tekstowe). Prowadzący co 30 s (i po `sync-poke`) porównuje stan i wykonuje zmiany. Druga strona po zmianie u siebie wysyła sesję z samym `{"t":"sync-poke"}` → `ok`.
- `{"t":"sync-list"}` → jedna lub więcej odpowiedzi `{"t":"sync-list","files":[{"path":"a/b.txt","size":1,"mtime":1733840000.5,"sha256":"…"}],"more":true|false}` (≤ 2000 pozycji w wiadomości).
- `{"t":"sync-get","path":"…"}` → druga strona wysyła `file` (`name` = ścieżka, `size`, `mtime`) + kawałki + `file-end`; albo `error` `missing`.
- `{"t":"sync-put","path":"…","size":N,"mtime":…}` + kawałki + `{"t":"file-end","sha256":"…"}` → `ok` / `error`. Odbiorca zapisuje dokładnie pod tą ścieżką (stara wersja do Kosza), ustawia czas modyfikacji.
- `{"t":"sync-delete","path":"…"}` → plik/folder do Kosza → `ok`.
- Pomijane: pliki ukryte (`.`), `.ferry-*`, `~$*`, `Thumbs.db`, `desktop.ini`, `.DS_Store`, dowiązania.
- Prowadzący pamięta **bazę** (stan po ostatniej synchronizacji: ścieżka → sha256). Dla każdej ścieżki: L = lokalnie, R = zdalnie, B = baza:
  - L = R → nic (baza := L)
  - tylko L: L = B → usunięto zdalnie → usuń lokalnie; inaczej → wyślij
  - tylko R: R = B → usunięto lokalnie → usuń zdalnie; inaczej → pobierz
  - L ≠ R: L = B → pobierz; R = B → wyślij; inaczej **konflikt** → lokalny plik zostaje jako `nazwa (konflikt <nazwa urządzenia>).ext` i jest wysyłany, zdalny jest pobierany.
- Od 2.0 ostatnia strona `sync-list` może mieć `"skipped":["a/zablokowany.docx","folder/"]` (≤ 2000) — pliki i foldery (z `/` na końcu), których ta strona nie mogła odczytać. Prowadzący nie wykonuje dla nich żadnej zmiany w tej rundzie (nie są „usunięte”), a w bazie zostają ich poprzednie wpisy. Starsze wersje pole pomijają.
- Zabezpieczenie (od 2.0): gdy po jednej stronie folder jest pusty, a baza ma ≥ 5 plików, prowadzący nie usuwa plików po drugiej stronie, tylko je przywraca do pustego folderu (zniknięty / przeniesiony folder, odłączony dysk — nie celowe usunięcie).

### 6.4 Podgląd ekranu i sterowanie (`screen`)

- Klient: `{"t":"screen-start","maxWidth":1600,"fps":30,"quality":0.6,"control":true|false}` — `fps` 1…60 (domyślnie 15), `quality` JPEG 0,2…0,95 (domyślnie 0,6), `maxWidth` 320…3840 → serwer `{"t":"ok","control":true|false,"w":…,"h":…}` albo `error` `disabled` (podgląd niedozwolony w ustawieniach). `control` = czy sterowanie jest dozwolone.
- Serwer wysyła `{"t":"frame","w":W,"h":H}` + jeden kawałek `0x02` (JPEG ≤ 1 MiB). Bez potwierdzenia (`{"t":"ack"}` od klienta po każdej klatce, wysyłane zaraz po odebraniu) mogą być w drodze najwyżej **4** klatki; nie częściej niż `fps`. Gdy obraz się nie zmienia, serwer nie wysyła nic (najwyżej powtórkę ostatniej klatki co 5 s).
- W trakcie (rozszerzenie `screen-config`, gdy obie strony je mają): klient `{"t":"screen-config","maxWidth":…,"fps":…,"quality":…}` zmienia ustawienia bez ponownego łączenia (pola opcjonalne, bez odpowiedzi).
- **Wideo H.264** (rozszerzenie `h264` — strona zgłasza je tylko, gdy umie i kodować, i dekodować H.264): klient dodaje do `screen-start` `"codec":"h264"`, serwer odpowiada `"codec":"h264"` albo `"jpeg"` (gdy nie może kodować). Przy H.264:
  - `{"t":"frame","w":W,"h":H,"codec":"h264","key":true|false}` + kawałek `0x02` = jedna klatka w formacie Annex B (kody startu `00 00 00 01`); klatka kluczowa zawiera SPS i PPS
  - klatki nie mogą być pomijane (klatki P zależą od poprzednich); gdy kolejka się zapycha, serwer ją czyści i wysyła klatkę kluczową
  - klient po błędzie dekodowania wysyła `{"t":"keyframe"}` — serwer koduje następną klatkę jako kluczową; klatka kluczowa też co ok. 2 s
  - `quality` wyznacza przepływność (ok. 4 / 8 / 16 Mbit/s dla 1080p przy jakości niskiej / średniej / wysokiej, proporcjonalnie do rozdzielczości)
- Klient może w dowolnej chwili wysłać `input` (ignorowane, gdy sterowanie niedozwolone):
  - `{"t":"input","k":"move","x":0.5,"y":0.25}` — współrzędne 0…1 względem udostępnianego ekranu
  - `{"t":"input","k":"button","b":0,"down":true}` — 0 lewy, 1 prawy, 2 środkowy (w bieżącym miejscu kursora); od Mac 2.3 i Windows 2.3.3 także 3 boczny „wstecz” i 4 boczny „dalej” — starsze wersje (np. Windows 2.0) takie zdarzenie pomijają (nieznany numer przycisku = brak zdarzenia, nigdy „lewy”)
  - `{"t":"input","k":"scroll","dx":0,"dy":-3}` — w liniach (dodatnie dy = w dół)
  - `{"t":"input","k":"key","code":"KeyA","down":true}` — `code` jak w `KeyboardEvent.code` (W3C), lista w `testvectors/v1.json` → `keyCodes`. Od Mac 2.3 także F13–F20, `Insert`, `NumLock`, `NumpadEqual`, `ContextMenu`, `IntlYen`, `IntlRo`, `Lang1`, `Lang2` oraz multimedialne `AudioVolumeUp`, `AudioVolumeDown`, `AudioVolumeMute`, `MediaPlayPause`, `MediaTrackNext`, `MediaTrackPrevious` (Mac przyjmuje też `PrintScreen`, `ScrollLock`, `Pause` jako F13–F15). Windows 2.3.3 zna F13–F20, `Insert`, `NumLock`, `ContextMenu`, `PrintScreen`, `ScrollLock`, `Pause` i multimedialne. Nieznany kod strona sterowana pomija
- Koniec: klient `{"t":"bye"}` albo zamknięcie połączenia.

### 6.5 Wspólna mysz i klawiatura (`kvm`)

- Klient = komputer, którego mysz i klawiatura sterują drugim. Gdy kursor klienta wyjedzie za ustawioną krawędź, klient wysyła `{"t":"kvm-start","edge":"left|right|top|bottom","pos":0.4}` — `edge` to krawędź ekranu **serwera**, przez którą kursor wjeżdża; `pos` 0…1 wzdłuż tej krawędzi.
- Od 1.8.7 opcjonalnie `"display": id` (z `displays`, 7.3) — ekran serwera, przez którego krawędź kursor wjeżdża (układ ekranów z kilkoma monitorami drugiego komputera). Serwer wpuszcza kursor na ten ekran, pozwala chodzić po wszystkich swoich ekranach (poza nimi — przyciśnięty do ekranu, na którym był) i oddaje go (`kvm-leave`) tylko przez tę krawędź tego ekranu, gdy kursor nie trafia na inny ekran. Bez `display` — jak wcześniej (Mac: ekran główny, Windows: cały pulpit). Starsze wersje pole pomijają.
- Serwer → `ok` albo `error` `disabled` (sterowanie niedozwolone) albo — od 1.9.0 — `error` `kvm-busy` (serwer sam steruje teraz klientem albo właśnie przejmuje kursor; obie strony naraz nie sterują sobą nawzajem). Ustawia kursor przy tej krawędzi. Strona sterowana wspólną myszą sama nie wysyła `kvm-start`, dopóki sesja trwa.
- Klient przechwytuje swoją mysz i klawiaturę i wysyła `input` jak w 6.4, z ruchem względnym `{"t":"input","k":"rel","dx":3,"dy":-1}` (punkty ekranu).
- Gdy kursor serwera wyjedzie z powrotem przez krawędź wejścia, serwer wysyła `{"t":"kvm-leave","pos":0.6}`. Klient oddaje kursor u siebie (w miejscu `pos` przy swojej krawędzi) i kończy `bye`.
- Awaryjnie: zerwane połączenie albo skrót ⌃⌥⎋ / Ctrl+Alt+Esc u klienta kończy przechwytywanie.
- Podtrzymanie (Mac 2.3, Windows 2.3.3): serwer kończy sesję po 120 s bez żadnej wiadomości, więc klient, którego mysz stoi, co 30 s wysyła `{"t":"input","k":"ping"}`. Nieznany rodzaj `input` każda wersja pomija (bez ruchu kursora i bez budzenia ekranu), więc to działa także ze starszymi serwerami.

## 7. Rozszerzenia 1.4

### 7.0 Rozpoznanie urządzenia po adresie (bez nowej funkcji)

Klient, który zna tylko adres (np. wpisany ręcznie, Tailscale/VPN, inna podsieć — tam nie docierają rozgłoszenia), wysyła `hello` z `mode: "paired"`, a klucz `K` wybiera **po `id` z odpowiedzi serwera**. Potem zwykłe `auth` i `bye`. Udane `auth` = to sparowane urządzenie jest pod tym adresem („ping”). Niezgodny klucz albo nieznane `id` → urządzenie niesparowane (klient zamyka połączenie).

### 7.1 Stan komputera (`status`)

- Klient: `{"t":"status"}` → serwer `{"t":"status","battery":0.82,"charging":true,"cpu":0.12,"ram":0.61,"diskFree":123456789,"diskTotal":512000000000,"uptime":86400}` albo `error` `disabled` (udostępnianie stanu wyłączone).
- `battery` 0…1 — brak pola = komputer bez baterii. `cpu` (zajętość procesora z ostatnich sekund) i `ram` (zajęta pamięć) 0…1. `diskFree`/`diskTotal` w bajtach (dysk systemowy). `uptime` w sekundach od uruchomienia.
- Rozmowa trwa dalej (klient może zapytać ponownie) — kończy `bye`.

### 7.2 Schowek na żądanie (`clip-get`)

- Klient: `{"t":"clip-get"}` → serwer odsyła swój schowek tak, jakby go wysyłał: `{"t":"clip","text":"…"}` albo `clip-image` + kawałki `0x02` + `clip-image-end` (obrazek tylko, gdy obie strony mają `clip-image`).
- Albo `error`: `disabled` (pobieranie schowka wyłączone), `empty` (schowek pusty), `too-big`.
- Działa niezależnie od „Wspólnego schowka” — to jednorazowe pobranie na prośbę użytkownika klienta (skrót ⌃⌥V / Ctrl+Alt+V). Rozmowa trwa dalej, kończy `bye`.

### 7.3 Wybór ekranu w podglądzie (`displays`)

- Przed `screen-start` (albo w osobnej rozmowie — np. do układu wspólnej myszy) klient może zapytać: `{"t":"displays"}` → `{"t":"displays","list":[{"id":0,"name":"DELL U2720Q","w":3840,"h":2160,"main":true},{"id":1,"name":"Ekran 2","w":1920,"h":1080,"main":false}]}`. Pusta lista = ani podgląd, ani sterowanie niedozwolone. Rozmowa trwa dalej.
- Od 1.8.7 każdy ekran ma też `"frame":[x,y,w,h]` — położenie i rozmiar w układzie pulpitu serwera (jednostki systemu: Mac — punkty, Windows — piksele; tylko proporcje i ułożenie są ważne). Klient pokazuje z tego wszystkie monitory drugiego komputera w układzie ekranów wspólnej myszy. Brak pola = starsza wersja (jeden prostokąt).
- `screen-start` i `screen-config` mają pole `"display": id` (domyślnie 0 = ekran główny). Po zmianie ekranu serwer zaczyna od klatki kluczowej; klatki mają nowe `w`/`h`.
- Współrzędne `input` `move` (6.4) dotyczą wybranego ekranu.
- Nieznany `id` → ekran główny.

### 7.4 Tryb gościa (`mode: "guest"`)

- Odbiorca może na chwilę (w aplikacji: 10 minut) włączyć tryb gościa. Wtedy jego rozgłoszenie UDP ma dodatkowo `"guest": true` (bez tego pola = wyłączony; rozgłoszenie bez zmian względem 1.0).
- Niesparowany nadawca łączy się z `hello` `mode: "guest"`. Klucze jak przy parowaniu (bez `K`), bez kodu i bez `auth` — połączenie jest szyfrowane, ale **niesprawdzone** (jak AirDrop „dla wszystkich”), dlatego gość może tylko wysłać pliki.
- Tryb wyłączony → serwer odpowiada zamiast `hello`: `{"t":"error","code":"guest-off"}`.
- Gość może wysłać wyłącznie `files` / `file` / kawałki / `file-end` / `bye` (jak w rozdziale 4, także z `resume`). Każda inna wiadomość → `error` `not-paired` i koniec rozmowy.
- Urządzenie gościa nie jest zapisywane jako sparowane. Pliki trafiają do zwykłego folderu odbioru (niezależnie od „Odbieraj pliki”).
- Starsze wersje nie znają `guest` w `hello` (błąd protokołu) — nadawca pokazuje wysyłkę jako gość tylko urządzeniom z `"guest": true`.

### 7.5 Przeciąganie plików przez krawędź (`kvm-drag`)

- W trakcie wspólnej myszy (6.5): klient zaczął przeciągać pliki u siebie i wjechał z nimi na ekran serwera (przycisk wciąż wciśnięty). Wysyła w tej sesji `{"t":"drag","batch":"<id>","files":["zdjecie.png","Folder"]}` — `batch` to litery/cyfry/„-” (do 64 znaków), `files` = nazwy najwyższego poziomu.
- Serwer wciska u siebie lewy przycisk w miejscu kursora (dalej przychodzą zwykłe `input`).
- Same pliki idą osobną rozmową jak w rozdziale 4, z polem `"drag": "<id>"` w `files`. Serwer zapisuje je w folderze tymczasowym tej paczki (nie w Pobranych) i nie pokazuje ich jako zwykłego odbioru.
- Gdy pliki dotrą, a przycisk jest nadal wciśnięty, serwer zaczyna u siebie systemowe przeciąganie tych plików — puszczenie przycisku (`input` `button` `down:false`) upuszcza je tam, gdzie wskazuje kursor (np. w folderze). Jeśli przycisk puszczono wcześniej — pliki trafiają do zwykłego folderu odbioru.
- Bez `kvm-drag` po którejś stronie klient wysyła pliki zwyczajnie (do Pobranych).

### 7.6 Tekst sformatowany w schowku (`clip-rich`, Mac 2.3, Windows 2.3.3)

- Gdy obie strony mają `clip-rich`, `clip` może mieć oprócz `text` pola `"rtf": "<base64>"` i/lub `"html": "…"` (formatowanie tego samego tekstu). Odbiorca wstawia do schowka tekst i formatowanie. Całość mieści się w jednej ramce — za duże formatowanie nadawca pomija (sam `text`).
- To samo w odpowiedzi na `clip-get` (7.2). Bez `clip-rich` po którejś stronie — tylko `text`, jak wcześniej.
- `rtf` to bajty pliku .rtf, `html` — sam HTML (Windows zamienia go na format schowka CF_HTML z nagłówkiem i z powrotem).

### 7.7 Pliki skopiowane do schowka (`clip-files`, Mac 2.3, Windows 2.3.3)

- Pliki skopiowane u nadawcy (np. ⌘C w Finderze, razem do 100 MB) idą jak w rozdziale 4, z polem `"clip": "<id>"` w `files` (`id` jak `batch` w 7.5). Nadawca wysyła je tylko stronie z `clip-files`; bez niej — nic nie wysyła.
- Odbiorca przyjmuje je, gdy ma włączony wspólny schowek i pliki w schowku (inaczej `error` `disabled`), bez pytania „Akceptuj” i bez listy przesyłania: zapisuje je w folderze tymczasowym paczki i po `bye` wstawia ich ścieżki do schowka (⌘V w Finderze je kopiuje).

### 7.8 Potok małych plików (`pipeline`, Mac 2.3, Windows 2.3.3)

- Gdy obie strony mają `pipeline`, nadawca dla pliku do 1 MiB dodaje do `file` pole `"nowait": true`: odbiorca nie odpowiada `offset` (plik zawsze od zera, bez wznawiania), a nadawca od razu wysyła dane i `file-end`, nie czekając na `ok`. Odpowiedzi (`ok` / `error`) przychodzą po kolei; nadawca czeka na nie najpóźniej po 32 plikach, przed plikiem bez `nowait` i przed `bye`.
- Błąd zapisu u odbiorcy przy pliku z `nowait`: odbiorca pomija dalsze dane i na każde `file-end` odpowiada tym samym `error` (np. `io`) — nadawca kończy wysyłkę z tym błędem.
- Bez `pipeline` po którejś stronie: jak wcześniej (`offset` i `ok` przy każdym pliku).

## 8. Zgody użytkownika i wiele folderów (Mac 1.6, Windows 1.8.2, bez nowych wiadomości)

### 8.1 „Pytaj przed przyjęciem plików”
Odbiorca może wstrzymać odpowiedź na `files`, aż użytkownik kliknie Akceptuj — **najwyżej 25 s** (nadawca czeka na `ok` 30 s). Odmowa albo brak decyzji: `{"t":"error","code":"declined"}`; nadawca pokazuje „Drugi komputer nie przyjął plików”. Pliki przeciągane przez krawędź (`files` z polem `drag`, 7.5) nie wymagają zgody.

### 8.2 „Pytaj przed zmianą plików w Ferry Sync”
- **Strona nieprowadząca**: przed nadpisaniem istniejącego pliku (`sync-put`) albo usunięciem (`sync-delete`) może czekać na decyzję **najwyżej 55 s** (prowadzący czeka 60 s). Odmowa: dane pliku są odczytywane i odrzucane, odpowiedź to zwykłe `ok` — plik zostaje. W następnej rundzie odrzucona zmiana daje konflikt (obie wersje), a odrzucone usunięcie przywraca plik u prowadzącego. Jedna decyzja obowiązuje dla całej rundy (2 min).
- **Strona prowadząca**: gdy plan nadpisuje albo usuwa jej pliki, kończy rundę (`bye`) przed zmianami, pyta użytkownika bez otwartego połączenia, a potem robi nową rundę z decyzją. Odmowa = zamiast pobrać/usunąć — wysyła swoją wersję (`sync-put`).

### 8.3 Wiele folderów synchronizowanych
Każda para komputerów synchronizuje osobny folder; protokół się nie zmienia — każda strona sama wybiera folder dla danego `id`. Mac: `~/Ferry Sync/<nazwa komputera>` (nazwa ustalona raz), osobna baza `sync-<id>.json`. Windows (od 1.8.2) tak samo: `%USERPROFILE%\Ferry Sync\<nazwa komputera>`, baza `sync-<id>.json` w `%APPDATA%\Ferry`; starsze wersje Windows miały jeden folder dla jednego komputera — zgodne.

### 8.4 Podtrzymanie czekania na decyzję (`wait`, funkcja `wait`)
Gdy obie strony mają w `hello` funkcję `wait`, odbiorca czekający na decyzję użytkownika (8.1, 8.2) wysyła co ok. 10 s `{"t":"wait"}`. Nadawca czekający na `ok` pomija `wait` i liczy swój limit (30 s; przy `sync-put`/`sync-delete` 60 s) od nowa po każdym. Czas na decyzję rośnie wtedy do **2 minut**. Ostatnie `wait` zawsze wychodzi przed właściwą odpowiedzią. Bez funkcji `wait` po którejś stronie — limity z 8.1/8.2 (25 s / 55 s).

### 8.5 Rozłączony komputer (bez nowej funkcji)
Użytkownik może rozłączyć sparowany komputer bez zapominania go. Połączenia od niego przechodzą uzgadnianie, a na pierwszą wiadomość dostają `{"t":"error","code":"paused"}` i rozmowa się kończy. Strona rozłączona pokazuje „Drugi komputer jest z Tobą rozłączony”. Parowanie i klucze zostają.
Gdy obie strony mają funkcję `pause`, rozłączający od razu wysyła `{"t":"pause"}` (odpowiedź `ok`), a przy ponownym połączeniu `{"t":"resume"}`. Strona rozłączona przestaje wtedy cokolwiek wysyłać (schowek, Sync, pliki trafiają do kolejki) i pokazuje „Rozłączony przez drugi komputer”. Niezależnie od powiadomienia: odmowa `paused` przy dowolnej prośbie (np. `status` co 20 s) oznacza rozłączenie, a udana odpowiedź — że już nie. Strona rozłączona **tylko przez drugą** (nie własną decyzją) traktuje każdą zwykłą rozmowę od niej jako ponowne połączenie i sama się łączy — naprawia to stan jednostronny, gdy `resume` nie dotarło albo stara wersja go nie wysyła. Własne rozłączenie (albo wyłączone „Łącz automatycznie”) trzyma się do „Połącz”.

### 8.6 Łączenie automatyczne i zamykanie Ferry (pole `reason`)
`pause` / `resume` mogą mieć pole `reason`: brak = kliknięcie użytkownika („Połącz” łączy obie strony zawsze), `"auto"` = start Ferry z „Łącz automatycznie” (wysyłane każdemu sparowanemu komputerowi raz, gdy pojawi się w sieci; druga strona łączy się tylko, jeśli u siebie też ma łączenie automatyczne), `"quit"` = zamykanie Ferry (druga strona od razu się rozłącza i pokazuje „Ferry wyłączony na drugim komputerze”; po ponownym uruchomieniu przychodzi `resume` z `"auto"`). Starsze wersje ignorują pole.


### 8.7 Odzyskiwanie adresu i nasłuchu (zachowanie implementacji, bez zmian w protokole)
- **Kandydaci adresu** sparowanego komputera (Mac `PeerAddresses`, Windows `PeerAddresses`): adres wskazany przez aplikację, adresy z udanych połączeń, rozgłoszenia z ostatnich 2 min (także z kilku interfejsów), adres nadawcy połączeń przychodzących (z ostatnio znanym portem), adres ręczny i ostatni. Adres, który zawiódł w ostatnich 30 s, idzie na koniec.
- **Ponowienie tylko przy nieudanym nawiązaniu połączenia** (TCP albo uzgadnianie) — nic nie zostało jeszcze wysłane, więc bez ryzyka duplikatów. Każdy adres jest potwierdzany uzgadnianiem z kluczem parowania (`hello`/`auth`); obce Ferry pod starym adresem odpowiada `unknown-device` albo nie przechodzi uwierzytelnienia i jest pomijane. Błąd `unknown-device` tylko wtedy, gdy żaden adres nie zadziałał, a któryś odpowiedział tym kodem (sprawa parowania, nie sieci). Tuż po sparowaniu `unknown-device` od pierwszego adresu — jedno ponowienie po 300 ms.
- **Stan „w sieci, ale nie można się połączyć”**: widać rozgłoszenia, a ostatnia próba nie powiodła się pod żadnym adresem (wygasa po 60 s albo przy udanym połączeniu); z poradą zależną od przyczyny: odmowa (Ferry zamknięty / zapora), brak odpowiedzi (izolacja klientów Wi-Fi, zapora, inna sieć), brak trasy (inna podsieć, VPN), zablokowana Sieć lokalna (macOS).
- **Nasłuch**: obserwowany stale; po przejściu w błąd (zmiana sieci, uśpienie) albo awarii gniazda uruchamiany ponownie na tym samym porcie (jest w rozgłoszeniach); sprawdzany co kilka sekund, po wybudzeniu i (Windows) zmianie adresu sieci. Pojedynczy błąd `accept` (np. `ConnectionReset` na Windows) nie kończy nasłuchu.

## 9. Grupy połączeń (funkcja `group`, Mac 1.8, Windows 1.8.2)

Grupa = nazwa + PIN (4–8 cyfr ASCII). Kto zna PIN, dołącza do grupy i paruje się z każdym jej członkiem **bez porównywania kodów**.
PIN nigdy nie idzie przez sieć; sprawdza go uzgodnienie klucza z hasłem (CPace na P-256), więc z podsłuchanej ani podstawionej
rozmowy nie da się zgadywać PIN-u „na sucho” — każda rozmowa sprawdza najwyżej jeden PIN. Wektor: `testvectors/group.json`.

### 9.1 Rozgłoszenie

Członek grupy dodaje do rozgłoszenia (rozdział 1) pole `groups` (bez PIN-u; brak pola = żadnej grupy):

```json
{"ferry":1,"id":"…","name":"…","platform":"mac","port":47800,"groups":[{"id":"<uuid małymi literami>","name":"Biuro"}]}
```

Najwyżej 8 grup, nazwa ≤ 40 znaków; całe rozgłoszenie ≤ 1200 bajtów (nadmiarowe grupy pomijane).

### 9.2 Dołączenie (`mode: "group"`)

1. Klient wysyła `hello` z `"mode":"group"` i `"group":"<id>"`. Serwer zamiast `hello` może odpowiedzieć błędem:
   `no-group` (nie należy do tej grupy), `group-locked` (zablokowana, 9.4), `busy` (za dużo dołączeń naraz).
2. Klucze sesji jak przy parowaniu (`ikm = ecdh`, rozdz. 3.2); kodu nie pokazuje się. Dalej wszystko szyfrowane.
3. `sid = nonceKlienta || nonceSerwera`. Punkt bazowy `G`: dla `ctr` = 0, 1, … 255 pierwszy poprawny punkt krzywej o postaci
   skompresowanej `02 || SHA-256("ferry/1 group-gen" || sid || u8(len id) || id || u8(len PIN) || PIN || u8(ctr))` (id i PIN w UTF-8).
4. Każda strona losuje skalar `s` i liczy `y = x(s·G)` (32 bajty, sama współrzędna X). Klient wysyła `{"t":"group-y","y":"<base64>"}`,
   serwer odpowiada tym samym.
5. `Z = x(s · P)`, gdzie `P` = punkt o współrzędnej X równej `y` drugiej strony (`02 || y`; znak bez znaczenia, bo x(−P) = x(P)).
   Nie ma takiego punktu → błąd protokołu.
6. `T = SHA-256(keyKlienta || keySerwera || yKlienta || ySerwera)` (`key` — 65 bajtów z `hello`);
   `isk = HKDF-SHA256(Z, salt = sid || T, info = "ferry/1 group isk", 32 bajty)`.
7. Klient: `{"t":"group-ok","mac":"<base64 HMAC-SHA256(isk, "client")>"}`. Serwer sprawdza; zły → `{"t":"error","code":"pin"}`.
   Dobry → `{"t":"group-ok","mac":"<base64 HMAC-SHA256(isk, "server")>","name":"<nazwa grupy>"}`; klient sprawdza.
8. Obie strony zapisują drugą jako sparowaną z kluczem `K = HKDF-SHA256(isk, salt = sid, info = "ferry/1 group pair", 32 bajty)`
   (zastępuje wcześniejszy klucz, jeśli były już sparowane). Klient kończy `bye`. Dalej zwykłe połączenia `paired` (3.5).

Limity czasu: uzgadnianie 15 s.

### 9.3 Pozostali członkowie

Po dołączeniu nowy członek ogłasza grupę. Członek, który słyszy rozgłoszenie z tą samą grupą od komputera, z którym nie jest
sparowany **albo nie ma jeszcze potwierdzonej tej grupy** (np. sparowany wcześniej kodem), sam wykonuje 9.2 z zapisanym PIN-em — **tylko strona o mniejszym `id`** (porównanie napisów), najwyżej raz na minutę
i najwyżej 3 nieudane próby z tym komputerem (do ponownego uruchomienia). Tak cała grupa paruje się każdy z każdym.
Członkiem grupy (dostęp z 9.7 i 9.8) jest tylko komputer, który przeszedł 9.2 — samo rozgłoszenie grupy niczego nie daje,
bo da się je podrobić.

### 9.4 Limit błędnych PIN-ów

Każdy błędny PIN liczy się w grupie: po stronie serwera (zły `mac` klienta) i klienta (zły `mac` serwera, odpowiedź `pin`
albo zerwane połączenie zaraz po wysłaniu `group-ok`). Po 10 błędach grupa jest zablokowana: serwer odpowiada `group-locked`,
nie ma automatycznych dołączeń, dopóki użytkownik nie kliknie „Odblokuj”.

### 9.5 Wyjście z grupy (`group-leave`)

Wychodzący wysyła sparowanym członkom w sieci `{"t":"group-leave","group":"<id>"}` (odpowiedź `ok`) i przestaje ogłaszać grupę.
Obie strony usuwają grupę przy tym komputerze; komputer sparowany **tylko** przez grupy (nie kodem), bez innych wspólnych grup,
jest zapominany.

### 9.6 Przesyłka w grupie (pole `group` w `files`)

Wysyłka „do grupy” to zwykłe `files` do każdego członka w sieci, z dodatkowym `"group":"<id>"` (tylko przy funkcji `group`).
Odbiorca, który należy do tej grupy, oznacza przesyłkę w historii; pole niczego więcej nie zmienia (starsze wersje je pomijają).

### 9.7 Wspólny folder grupy (funkcja `group-sync`, pole `group` w wiadomościach `sync-*`)

Tylko gdy obie strony mają funkcję `group-sync` (1.8.0 miał samo `group` i pominąłby pole, synchronizując folder grupy
z folderem pary). Bez niej pytający pomija tego członka (`unsupported`), a odpowiadający nie czyta pola `group`.

Folder `Ferry Sync/<nazwa grupy>` u każdego członka, który go włączy. Synchronizacja parami jak w 6.3 (prowadzi mniejsze `id`,
osobna baza dla każdej pary), ale każda wiadomość `sync-list` / `sync-get` / `sync-put` / `sync-delete` / `sync-poke` ma pole
`"group":"<id>"` — wtedy odpowiadający używa folderu grupy zamiast folderu tego komputera. Odpowiada `disabled`, gdy folderu
grupy nie włączył albo pytający nie jest członkiem (9.3). Zmiana u jednego członka dochodzi do pozostałych przez kolejne pary.

### 9.8 Ekran w grupie (funkcja `group-screen`, `group-stream`)

- Nadawanie: `{"t":"group-stream","group":"<id>","on":true|false}` → `ok`. Nadający wysyła je członkom w sieci (także tym,
  którzy pojawią się później) i pozwala im oglądać swój ekran (6.4) bez ogólnej zgody w ustawieniach, do wyłączenia.
  Odbiorca pokazuje „X nadaje ekran — Oglądaj” tylko, gdy X jest członkiem tej grupy.
- „Pozwól członkom oglądać i sterować” (ustawienie po stronie sterowanego) — członkowie grupy mogą oglądać i sterować (6.4).
- Zgody systemu (nagrywanie ekranu, dostępność) i powiadomienia „X ogląda / steruje” obowiązują jak zawsze.
