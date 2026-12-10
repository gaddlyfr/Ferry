#!/usr/bin/env python3
"""Aktualizuje <Aplikacja>/Resources/Localizable.xcstrings na podstawie kluczy wyemitowanych przez kompilator.

Użycie (po zbudowaniu projektu): python3 -I scripts/update_strings.py

- Język źródłowy to polski (klucz = tekst polski); tłumaczenia angielskie są w scripts/translations_en.json:
  {"strings": {"polski tekst": "English text"}, "plurals": {"klucz": {"pl": {"one": …, "few": …, "many": …, "other": …}, "en": {"one": …, "other": …}}}}
- Istniejące tłumaczenia w katalogu są zachowywane; klucze usunięte z kodu są oznaczane jako "stale".
"""
import glob
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
with open(os.path.join(ROOT, "project.yml"), encoding="utf-8") as handle:
    APP = re.search(r"^name:\s*(\S+)", handle.read(), re.M).group(1)
CATALOG = os.path.join(ROOT, APP, "Resources", "Localizable.xcstrings")
STRINGSDATA = os.path.join(ROOT, "build", f"{APP}.build", "*", f"{APP}.build", "Objects-normal", "*", "*.stringsdata")
TRANSLATIONS = os.path.join(ROOT, "scripts", "translations_en.json")


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def plural(forms):
    return {"variations": {"plural": {k: unit(v) for k, v in forms.items()}}}


def main():
    files = glob.glob(STRINGSDATA)
    if not files:
        sys.exit("Brak plików .stringsdata — najpierw zbuduj projekt (xcodebuild … build).")
    keys = set()
    for path in files:
        with open(path, encoding="utf-8") as handle:
            for entries in json.load(handle).get("tables", {}).values():
                keys.update(entry["key"] for entry in entries if entry["key"])

    with open(TRANSLATIONS, encoding="utf-8") as handle:
        translations = json.load(handle)
    english, plurals = translations.get("strings", {}), translations.get("plurals", {})

    catalog = {"sourceLanguage": "pl", "strings": {}, "version": "1.0"}
    if os.path.exists(CATALOG):
        with open(CATALOG, encoding="utf-8") as handle:
            catalog = json.load(handle)
    strings = catalog.setdefault("strings", {})

    missing = []
    for key in sorted(keys | set(strings)):
        entry = strings.setdefault(key, {})
        if key not in keys:
            entry["extractionState"] = "stale"
            continue
        entry.pop("extractionState", None)
        localizations = entry.setdefault("localizations", {})
        if key in plurals:
            localizations["pl"] = plural(plurals[key]["pl"])
            localizations["en"] = plural(plurals[key]["en"])
        elif key in english:
            localizations["en"] = unit(english[key])
        elif "en" not in localizations:
            missing.append(key)
        if not localizations:
            entry.pop("localizations")

    with open(CATALOG, "w", encoding="utf-8") as handle:
        json.dump(catalog, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")
    print(f"{APP}: kluczy {len(keys)}, brak tłumaczenia EN: {len(missing)}")
    for key in missing:
        print("  -", repr(key))


if __name__ == "__main__":
    main()
