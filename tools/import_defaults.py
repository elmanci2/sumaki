#!/usr/bin/env python3
"""Copia los ajustes de la app Swift (UserDefaults com.sumaki.app) a settings.json de la versión Zig.

Solo añade las claves que aún no existen (lo cambiado en la versión Zig se respeta).
Uso: python3 -I tools/import_defaults.py
"""
import json
import os
import plistlib
import subprocess

DOMAIN = "com.sumaki.app"
SETTINGS = os.path.expanduser("~/Library/Application Support/Sumaki/settings.json")
SKIP_PREFIXES = ("NS", "Apple", "com.apple", "AV", "export.")


def main():
    raw = subprocess.run(["defaults", "export", DOMAIN, "-"], check=True, capture_output=True).stdout
    defaults = plistlib.loads(raw)
    try:
        with open(SETTINGS) as f:
            settings = json.load(f)
    except FileNotFoundError:
        settings = {}
    added = []
    for key, value in defaults.items():
        if key.startswith(SKIP_PREFIXES) or key in settings:
            continue
        if isinstance(value, (bool, int, float, str)):
            settings[key] = value
            added.append(key)
    tmp = SETTINGS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(settings, f, ensure_ascii=False, indent=2, sort_keys=True)
    os.replace(tmp, SETTINGS)
    print(f"{len(added)} ajustes importados: {', '.join(sorted(added))}")


if __name__ == "__main__":
    main()
