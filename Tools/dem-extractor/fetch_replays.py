#!/usr/bin/env python3
"""
Downloads recent high-MMR Dota 2 .dem replays using the public OpenDota API.
Usage:
    python3 fetch_replays.py --count 2 --out ../../Replays --min-rank 75
"""
import argparse
import bz2
import json
import os
import sys
import time
import urllib.request
import urllib.error


def http_get_json(url: str, timeout: int = 20):
    req = urllib.request.Request(url, headers={"User-Agent": "DotaGankSense/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def download_and_decompress(url: str, out_dem_path: str) -> bool:
    raw_path = out_dem_path + ".download"
    req = urllib.request.Request(url, headers={"User-Agent": "DotaGankSense/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=120) as resp, open(raw_path, "wb") as f:
            total = 0
            while True:
                chunk = resp.read(1024 * 256)
                if not chunk:
                    break
                f.write(chunk)
                total += len(chunk)

        with open(raw_path, "rb") as f:
            magic = f.read(8)
        print(f"[Fetch] Downloaded {total / (1024 * 1024):.1f} MB (magic={magic!r}) -> unpacking...")

        if magic.startswith(b"PBDEMS2"):
            os.replace(raw_path, out_dem_path)
        elif magic.startswith(b"BZh"):
            with bz2.open(raw_path, "rb") as src, open(out_dem_path, "wb") as dst:
                while True:
                    chunk = src.read(1024 * 512)
                    if not chunk:
                        break
                    dst.write(chunk)
            os.remove(raw_path)
        elif magic.startswith(b"\x1f\x8b"):
            import gzip
            with gzip.open(raw_path, "rb") as src, open(out_dem_path, "wb") as dst:
                while True:
                    chunk = src.read(1024 * 512)
                    if not chunk:
                        break
                    dst.write(chunk)
            os.remove(raw_path)
        else:
            # Try system bzip2 / zstd or report exact magic
            import subprocess
            if magic.startswith(b"\x28\xb5\x2f\xfd"):
                subprocess.run(["zstd", "-d", "-f", raw_path, "-o", out_dem_path], check=True)
                os.remove(raw_path)
            else:
                raise RuntimeError(f"Unrecognized replay magic bytes: {magic!r}")

        size_mb = os.path.getsize(out_dem_path) / (1024 * 1024)
        print(f"[Fetch] Ready: {out_dem_path} ({size_mb:.1f} MB)")
        return True
    except Exception as e:
        print(f"[Fetch] Download/decompress failed for {url}: {e}", file=sys.stderr)
        for p in (raw_path, out_dem_path):
            if os.path.exists(p):
                os.remove(p)
        return False


def main():
    parser = argparse.ArgumentParser(description="Fetch recent Dota 2 replays via OpenDota")
    parser.add_argument("--count", type=int, default=1, help="Number of replays to download")
    parser.add_argument("--min-rank", type=int, default=75, help="Minimum OpenDota rank tier for publicMatches")
    parser.add_argument("--player-id", type=int, default=None, help="OpenDota account_id (32-bit Steam ID)")
    parser.add_argument("--lane-role", type=int, default=None, help="Lane role filter (1=Safe, 2=Mid, 3=Off, 4=Jungle)")
    parser.add_argument("--out", type=str, default="../../Replays", help="Output directory for .dem files")
    args = parser.parse_args()

    os.makedirs(args.out, exist_ok=True)
    hero_map = {}
    if args.player_id is not None:
        try:
            heroes = http_get_json("https://api.opendota.com/api/heroes")
            for h in heroes:
                hero_map[h["id"]] = h["name"].replace("npc_dota_hero_", "")
        except Exception:
            pass
        url = f"https://api.opendota.com/api/players/{args.player_id}/matches?limit=30"
        if args.lane_role is not None:
            url += f"&lane_role={args.lane_role}"
        print(f"[Fetch] Querying OpenDota player {args.player_id} (lane_role={args.lane_role})...")
        matches = http_get_json(url)
        candidates = [m for m in (matches or []) if isinstance(m, dict) and m.get("match_id")]
    else:
        print(f"[Fetch] Querying OpenDota publicMatches (min_rank={args.min_rank})...")
        matches = http_get_json(f"https://api.opendota.com/api/publicMatches?min_rank={args.min_rank}")
        candidates = [
            m for m in (matches or [])
            if isinstance(m, dict) and m.get("match_id") and 1200 <= (m.get("duration") or 0) <= 3300
        ]

    if not candidates:
        print("[Fetch] No candidate matches returned by OpenDota.", file=sys.stderr)
        return 1

    print(f"[Fetch] Found {len(candidates)} candidate matches.")
    meta_records = []
    downloaded = 0

    for m in candidates:
        if downloaded >= args.count:
            break
        match_id = m["match_id"]
        out_path = os.path.join(args.out, f"{match_id}.dem")
        hero_name = hero_map.get(m.get("hero_id"), f"hero_{m.get('hero_id')}")

        if os.path.exists(out_path) and os.path.getsize(out_path) > 1024 * 1024:
            print(f"[Fetch] Already exists: {out_path} ({hero_name})")
            meta_records.append({
                "match_id": match_id,
                "hero": hero_name,
                "hero_id": m.get("hero_id"),
                "player_slot": m.get("player_slot"),
                "kills": m.get("kills"),
                "deaths": m.get("deaths"),
                "assists": m.get("assists"),
                "duration": m.get("duration"),
                "start_time": m.get("start_time"),
                "dem_path": out_path,
            })
            downloaded += 1
            continue

        try:
            detail = http_get_json(f"https://api.opendota.com/api/matches/{match_id}")
        except Exception as e:
            print(f"[Fetch] Skip {match_id} (detail lookup error: {e})")
            time.sleep(1.0)
            continue

        replay_url = detail.get("replay_url")
        if not replay_url:
            cluster = detail.get("cluster")
            salt = detail.get("replay_salt")
            if cluster and salt:
                replay_url = f"http://replay{cluster}.valve.net/570/{match_id}_{salt}.dem.bz2"

        if not replay_url:
            print(f"[Fetch] Skip {match_id} ({hero_name}, no replay_url/replay_salt — likely not parsed on OpenDota yet)")
            time.sleep(0.5)
            continue

        print(f"[Fetch] Trying match {match_id} ({hero_name}, K/D/A={m.get('kills')}/{m.get('deaths')}/{m.get('assists')}, dur={m.get('duration')}s): {replay_url}")
        if download_and_decompress(replay_url, out_path):
            meta_records.append({
                "match_id": match_id,
                "hero": hero_name,
                "hero_id": m.get("hero_id"),
                "player_slot": m.get("player_slot"),
                "kills": m.get("kills"),
                "deaths": m.get("deaths"),
                "assists": m.get("assists"),
                "duration": m.get("duration"),
                "start_time": m.get("start_time"),
                "dem_path": out_path,
            })
            downloaded += 1
        time.sleep(0.8)

    meta_path = os.path.join(args.out, "matches_meta.json")
    with open(meta_path, "w", encoding="utf-8") as mf:
        json.dump(meta_records, mf, indent=2, ensure_ascii=False)
    print(f"[Fetch] Done: {downloaded}/{args.count} replay(s) ready in {args.out} (metadata: {meta_path})")
    return 0 if downloaded > 0 else 1


if __name__ == "__main__":
    sys.exit(main())
