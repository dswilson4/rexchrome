#!/bin/bash
# Check for (or apply) the latest macOS arm64 minimal CEF build from Spotify's
# official CEF CDN index.
#
# Usage:
#   ./scripts/update-cef.sh                       # Dry-run against stable channel
#   ./scripts/update-cef.sh --channel any         # Check newest build across channels
#   ./scripts/update-cef.sh --apply               # Update scripts/fetch-cef.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
FETCH_SCRIPT="$ROOT/scripts/fetch-cef.sh"
APPLY=0
CHANNEL="stable"
ALLOW_DOWNGRADE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --channel) CHANNEL="${2:?--channel requires stable, beta, or any}"; shift 2 ;;
    --channel=*) CHANNEL="${1#*=}"; shift ;;
    --allow-downgrade) ALLOW_DOWNGRADE=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--channel stable|beta|any] [--apply] [--allow-downgrade]"
      exit 0
      ;;
    *) echo "Unknown flag: $1" >&2; exit 1 ;;
  esac
done

CURRENT_VER="$(sed -n 's/^CEF_VERSION="\([^"]*\)"$/\1/p' "$FETCH_SCRIPT")"
CURRENT_SHA1="$(sed -n 's/^CEF_SHA1="\([^"]*\)"$/\1/p' "$FETCH_SCRIPT")"

python3 - "$FETCH_SCRIPT" "$CURRENT_VER" "$CURRENT_SHA1" "$CHANNEL" "$APPLY" "$ALLOW_DOWNGRADE" <<'PY'
import json
import re
import sys
import urllib.request

fetch_script, cur_ver, cur_sha1, channel, apply_flag, allow_downgrade = (
    sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5] == "1", sys.argv[6] == "1"
)

def parse_ver(v: str):
    m = re.match(r"^(\d+)\.(\d+)\.(\d+)", v)
    return tuple(int(x) for x in m.groups()) if m else (0, 0, 0)

url = "https://cef-builds.spotifycdn.com/index.json"
req = urllib.request.Request(url, headers={"User-Agent": "rexchrome-cef-updater/1.0"})
with urllib.request.urlopen(req, timeout=20) as resp:
    data = json.load(resp)

versions = data.get("macosarm64", {}).get("versions", [])
candidates = []
for v in versions:
    ch = v.get("channel", "")
    if channel != "any" and ch != channel:
        continue
    for f in v.get("files", []):
        if f.get("type") == "minimal" and f.get("name", "").endswith(".tar.bz2"):
            candidates.append((parse_ver(v["cef_version"]), v["cef_version"], v["chromium_version"], ch, f["sha1"]))
            break

if not candidates:
    print(f"Error: no macosarm64 minimal build found for channel '{channel}'.", file=sys.stderr)
    sys.exit(1)

candidates.sort(key=lambda x: x[0], reverse=True)
latest_tuple, latest_ver, latest_chrome, latest_ch, latest_sha1 = candidates[0]
cur_tuple = parse_ver(cur_ver)

print(f"Channel        : {channel}")
print(f"Current pinned : {cur_ver}")
print(f"Current SHA-1  : {cur_sha1}")
print(f"Latest found   : {latest_ver} (Chromium {latest_chrome}, channel={latest_ch})")
print(f"Latest SHA-1   : {latest_sha1}")

if latest_ver == cur_ver and latest_sha1 == cur_sha1:
    print("Status         : up to date.")
    sys.exit(0)

if latest_tuple < cur_tuple and not allow_downgrade:
    print("Status         : pinned version is newer than channel head (pass --channel any to check newer channels or --allow-downgrade to roll back).")
    sys.exit(0)

print("Status         : update available.")
if not apply_flag:
    print("Run './scripts/update-cef.sh --channel " + channel + " --apply' to update scripts/fetch-cef.sh.")
    sys.exit(0)

text = open(fetch_script, "r", encoding="utf-8").read()
new_text, n1 = re.subn(r'^CEF_VERSION="[^"]*"$', f'CEF_VERSION="{latest_ver}"', text, count=1, flags=re.M)
new_text, n2 = re.subn(r'^CEF_SHA1="[^"]*"$', f'CEF_SHA1="{latest_sha1}"', new_text, count=1, flags=re.M)
if n1 != 1 or n2 != 1:
    print("Error: failed to update CEF_VERSION/CEF_SHA1 in scripts/fetch-cef.sh", file=sys.stderr)
    sys.exit(1)

open(fetch_script, "w", encoding="utf-8").write(new_text)
print(f"Updated {fetch_script} to {latest_ver}.")
print("Next: make clean && make fetch-cef && make test && make build && ./Tests/Integration/run_e2e.sh")
PY
