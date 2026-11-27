#!/usr/bin/env python3
"""
Downloads all official Dota 2 minimap hero icons (32x32 transparent PNGs)
from Valve's CDN into Assets/heroes/<hero_id>.png.

Usage:
    python3 Tools/fetch_hero_icons.py
"""
import concurrent.futures
import json
import os
import sys
import urllib.request

CDN_BASES = [
    "https://cdn.cloudflare.steamstatic.com",
    "https://cdn.steamstatic.com",
]


def fetch_one(hero_id: str, icon_rel: str, out_dir: str) -> tuple[str, bool, str]:
    out_path = os.path.join(out_dir, f"{hero_id}.png")
    if os.path.exists(out_path) and os.path.getsize(out_path) > 100:
        return hero_id, True, "cached"

    clean_rel = icon_rel.split("?")[0]
    for base in CDN_BASES:
        url = base + clean_rel
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "DotaGankSense/1.0"})
            data = urllib.request.urlopen(req, timeout=15).read()
            if data[:8] == b"\x89PNG\r\n\x1a\n":
                with open(out_path, "wb") as f:
                    f.write(data)
                return hero_id, True, "downloaded"
        except Exception:
            continue
    return hero_id, False, "failed"


def main():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    out_dir = os.path.normpath(os.path.join(script_dir, "..", "Assets", "heroes"))
    os.makedirs(out_dir, exist_ok=True)

    req = urllib.request.Request(
        "https://api.opendota.com/api/heroStats",
        headers={"User-Agent": "DotaGankSense/1.0"},
    )
    heroes = json.loads(urllib.request.urlopen(req, timeout=20).read().decode("utf-8"))

    tasks = []
    for h in heroes:
        raw_name = h.get("name", "")
        icon = h.get("icon", "")
        if not raw_name or not icon:
            continue
        hero_id = raw_name.replace("npc_dota_hero_", "").lower()
        tasks.append((hero_id, icon))

    ok = 0
    failed = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
        futs = [pool.submit(fetch_one, hid, rel, out_dir) for hid, rel in tasks]
        for fut in concurrent.futures.as_completed(futs):
            hid, success, status = fut.result()
            if success:
                ok += 1
            else:
                failed.append(hid)

    print(f"[Icons] Ready: {ok}/{len(tasks)} hero minimap icons in {out_dir}")
    if failed:
        print(f"[Icons] Failed ({len(failed)}): {', '.join(sorted(failed))}", file=sys.stderr)
    return 0 if ok > 0 else 1


if __name__ == "__main__":
    sys.exit(main())
