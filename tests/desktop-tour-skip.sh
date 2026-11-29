#!/usr/bin/env bash
# The tour judge must honour an explicit .skip marker and name its reason.
# A missing screenshot with no marker is still a FAIL - a version gap may only
# be declared by the probe that actually observed it.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d)"; trap 'rm -rf "$temp"' EXIT
source <(sed -n '/^_desktop_tour_judge()/,/^}/p' "$root/lib/boot.sh")

pass_n=0 fail_n=0
ok() { printf 'ok   %s\n' "$1"; pass_n=$((pass_n + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail_n=$((fail_n + 1)); }

# Two 1x1 black PNGs: identical frames would normally fail the 0.5% delta.
python3 - "$temp" <<'PY'
import base64, sys
png = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")
open(f"{sys.argv[1]}/desktop.png", "wb").write(png)
import os
os.makedirs(f"{sys.argv[1]}/tour", exist_ok=True)
open(f"{sys.argv[1]}/tour/tour-launcher.png", "wb").write(png)
PY
mkdir -p "$temp/tour"
DESKTOP_TOUR_STEPS=(launcher calculator)
printf '%s' "this shell predates IPC function 'calculatorOpen' (Function not found.)" \
  > "$temp/tour/tour-calculator.skip"

out="$(cd "$temp/tour" && _desktop_tour_judge "$temp/tour" "$temp/desktop.png" 2>&1)"; rc=$?
[[ "$rc" -eq 0 ]] && ok "an explicit skip keeps the tour green" \
  || no "skip not honoured" "$out"
grep -F "tour-calculator" <<<"$out" | grep -F "SKIP (this shell predates IPC function 'calculatorOpen'" >/dev/null \
  && ok "the skip reason is printed" || no "skip reason" "$out"

# Negative control: no marker, no screenshot -> still FAIL.
rm -f "$temp/tour/tour-calculator.skip" "$temp/tour/tour-launcher.png"
out="$(cd "$temp/tour" && _desktop_tour_judge "$temp/tour" "$temp/desktop.png" 2>&1)"; rc=$?
[[ "$rc" -ne 0 ]] && ok "a bare missing screenshot still fails" \
  || no "missing screenshot accepted" "$out"
grep -F 'tour-calculator' <<<"$out" | grep -F 'FAIL (step produced no screenshot)' >/dev/null \
  && ok "the failing step is named" || no "failing step" "$out"

printf '\n%d ok, %d failed\n' "$pass_n" "$fail_n"
[[ "$fail_n" -eq 0 ]]
