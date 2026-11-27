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
    parser = argparse.ArgumentParser(description="Fetch recent high-MMR Dota 2 replays via OpenDota")
    parser.add_argument("--count", type=int, default=1, help="Number of replays to download")
    parser.add_argument("--min-rank", type=int, default=75, help="Minimum OpenDota rank tier (75=Divine+, 80=Immortal)")
    parser.add_argument("--out", type=str, default="../../Replays", help="Output directory for .dem files")
    args = parser.parse_args()

    os.makedirs(args.out, exist_ok=True)
    print(f"[Fetch] Querying OpenDota publicMatches (min_rank={args.min_rank})...")
    matches = http_get_json(f"https://api.opendota.com/api/publicMatches?min_rank={args.min_rank}")
    if not isinstance(matches, list) or not matches:
        print("[Fetch] No matches returned by OpenDota.", file=sys.stderr)
        return 1

    # Prefer recent matches with normal duration (20-55 min)
    candidates = [
        m for m in matches
        if isinstance(m, dict) and m.get("match_id") and 1200 <= (m.get("duration") or 0) <= 3300
    ]
    print(f"[Fetch] Found {len(candidates)} candidate matches.")

    downloaded = 0
    for m in candidates:
        if downloaded >= args.count:
            break
        match_id = m["match_id"]
        out_path = os.path.join(args.out, f"{match_id}.dem")
        if os.path.exists(out_path) and os.path.getsize(out_path) > 1024 * 1024:
            print(f"[Fetch] Already exists: {out_path}")
            downloaded += 1
            continue

        # Query OpenDota match details for cluster + replay_salt / replay_url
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
            print(f"[Fetch] Skip {match_id} (no replay_url/replay_salt available)")
            time.sleep(0.5)
            continue

        print(f"[Fetch] Trying match {match_id} (rank={m.get('avg_rank_tier')}, dur={m.get('duration')}s): {replay_url}")
        if download_and_decompress(replay_url, out_path):
            downloaded += 1
        time.sleep(1.0)

    print(f"[Fetch] Done: {downloaded}/{args.count} replay(s) ready in {args.out}")
    return 0 if downloaded > 0 else 1


if __name__ == "__main__":
    sys.exit(main())
