#!/bin/bash
# Boot-probe: prove the generated Plymouth OSK theme is live in the initramfs.
# The helper itself is installed in the initramfs, not the root disk, so a
# missing root-fs copy is a WARN here; the generated script is the real check.
set -u
say() { printf 'OSK %s\n' "$*"; }

say "kernel: $(uname -r)"

if [ -x /usr/lib/shanios/shanios-osk ]; then
  say "PASS helper present in root"
else
  say "WARN helper not in root (expected for an initramfs-only test overlay)"
fi

if [ -f /usr/share/plymouth/themes/shani-osk/shani-osk.plymouth ]; then
  say "PASS theme descriptor present"
else
  say "WARN theme descriptor not in root (expected for an initramfs-only test overlay)"
fi

script=/run/shanios-osk/generated.script
say "run dir: $(ls -la /run/shanios-osk 2>&1 | tr '\n' ' ')"
journal=$(journalctl -b 2>/dev/null | grep -i 'shanios-osk\|shani-osk' | tail -10)
say "journal: $(echo "$journal" | tr '\n' ' ')"
if echo "$journal" | grep -q 'generated [0-9]* keys'; then
  keys=$(echo "$journal" | grep -o 'generated [0-9]* keys' | tail -1 | grep -o '[0-9]*')
  say "PASS initramfs generated $keys keys"
  [ "$keys" -gt 50 ] || { say "FAIL too few keys"; exit 1; }
  echo "$journal" | grep -q 'mouse /dev/input' && say "PASS pointer device detected" || say "WARN no pointer device in this boot"
  echo "$journal" | grep -q 'Deactivated successfully' && say "PASS services exited cleanly" || say "WARN services did not exit cleanly"
  say "DONE"
  exit 0
fi
if [ -f "$script" ]; then
  keys=$(grep -c 'key_label\[' "$script")
  say "PASS generated script: $keys keys"
  [ "$keys" -gt 50 ] || { say "FAIL too few keys"; exit 1; }
  grep -q 'Plymouth.SetDisplayPasswordFunction' "$script" || { say "FAIL no password callback"; exit 1; }
  grep -q 'Plymouth.SetKeyboardInputFunction' "$script" || { say "FAIL no keyboard callback"; exit 1; }
  grep -q 'OSKX' "$script" || { say "FAIL no cursor X control"; exit 1; }
  grep -q 'OSKY' "$script" || { say "FAIL no cursor Y control"; exit 1; }
  grep -q 'OSKS' "$script" || { say "FAIL no OSK visibility control"; exit 1; }
  grep -q 'osk_button_sprite' "$script" || { say "FAIL no OSK button"; exit 1; }
else
  say "FAIL generated script missing"
  exit 1
fi

if [ -x /usr/lib/shanios/shanios-osk ]; then
  tmp=$(mktemp -d)
  SHANIOS_OSK_RUN_DIR="$tmp" /usr/lib/shanios/shanios-osk --generate >/dev/null 2>&1 || {
    say "FAIL --generate failed"; rm -rf "$tmp"; exit 1;
  }
  n=$(grep -c 'key_label\[' "$tmp/generated.script")
  [ "$n" -gt 50 ] || { say "FAIL regeneration produced $n keys"; rm -rf "$tmp"; exit 1; }
  say "PASS regeneration: $n keys"
  rm -rf "$tmp"

  /usr/lib/shanios/shanios-osk --bogus >/dev/null 2>&1 && { say "FAIL unknown mode accepted"; exit 1; }
  say "PASS negative control"
else
  say "SKIP regeneration/negative control (helper not in root)"
fi

say "DONE"