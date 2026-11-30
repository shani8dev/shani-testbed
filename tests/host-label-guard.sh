#!/usr/bin/env bash
# tests/host-label-guard.sh — the by-label host-disk guard in lib/disk.sh.
# On a host that RUNS ShaniOS, /dev/disk/by-label/{shani_boot,shani_root} are
# the host's own ESP and LUKS root — the same labels the test image carries.
# The harness used to repoint them at the test image's loop partitions
# unconditionally (harmless on the Ubuntu dev box where the links did not
# exist; hijacks the host's real disk here) and `clean` rm -f'd them, leaving
# the host's udev links dangling. These guards make disk commands refuse —
# or, for clean, preserve the host's links — and must go red when the guard
# is removed.
#
#   tests/host-label-guard.sh      (no root, no disks, no container needed)
set -Eeuo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
pass=0; fails=0
check() { if eval "$2"; then echo "PASS: $1"; pass=$((pass + 1)); else echo "FAIL: $1"; fails=$((fails + 1)); fi; }

# The real functions, extracted so the test runs the live code, not a copy.
src="$(sed -n \
  -e '/^_mapper_is_ours()/,/^}/p' \
  -e '/^_by_label_link_is_host_disk()/,/^}/p' \
  -e '/^_assert_labels_repointable()/,/^}/p' \
  -e '/^_remove_test_by_label_links()/,/^}/p' \
  "$here/lib/disk.sh")"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bl="$tmp/by-label"; mkdir -p "$bl"
# a real, existing, non-loop device (present on every machine)
real="$(ls /dev/sd[a-z]*1 2>/dev/null | head -1 || true)"; real="${real:-/dev/null}"

# Each case runs the extracted functions inside a subshell with stubs;
# _by_label_link_is_host_disk <link> prints "rc=<0|1>".
run_case() {
  bash -c "
    set -Eeuo pipefail
    log() { :; }
    die() { echo 'DIE'; exit 9; }
    $(printf '%s\n' "$src")
    byl() { local rc=0; _by_label_link_is_host_disk \"\$1\" || rc=\$?; echo \"rc=\$rc\"; }
    $1
  " 2>/dev/null
}

# 1. a loop-backed link is ours, not the host's
ln -sf /dev/loop7p2 "$bl/shani_boot"
check "loop-backed link is not the host's" \
  '[[ "$(run_case "byl \"$bl/shani_boot\"")" == *"rc=1"* ]]'

# 2. a real-disk link IS the host's
ln -sf "$real" "$bl/shani_root"
check "real-disk link is the host's" \
  '[[ "$(run_case "byl \"$bl/shani_root\"")" == *"rc=0"* ]]'

# 3. a dangling link is ours (an already-detached loop), not the host's
ln -sf "$tmp/no-such-thing" "$bl/shani_root"
check "dangling link is not the host's" \
  '[[ "$(run_case "byl \"$bl/shani_root\"")" == *"rc=1"* ]]'

# 4. the guard refuses to repoint when a link is the host's (die → exit 9)
ln -sf "$real" "$bl/shani_root"; ln -sf /dev/loop7p1 "$bl/shani_boot"
check "repoint refusal actually dies" \
  '! run_case "_assert_labels_repointable \"$bl\"" >/dev/null 2>&1'

# 5. the escape hatch repoints anyway
check "SHANIOS_TEST_ALLOW_HOST_LABELS=1 lifts the refusal" \
  'run_case "SHANIOS_TEST_ALLOW_HOST_LABELS=1 _assert_labels_repointable \"$bl\"; echo OK" | grep -q OK'

# 6. with no host-disk links the guard says nothing
rm -f "$bl/shani_root"; ln -sf /dev/loop7p2 "$bl/shani_root"
check "guard silent when links are all ours" \
  'run_case "_assert_labels_repointable \"$bl\"; echo OK" | grep -q OK'

# 7. clean removes only ours and keeps the host's
ln -sf "$real" "$bl/shani_root"; ln -sf /dev/loop7p1 "$bl/shani_boot"
run_case "_remove_test_by_label_links \"$bl\""
check "clean keeps the host's link" '[[ "$(readlink "$bl/shani_root")" == "$real" ]]'
check "clean removes the loop-backed link" '[[ ! -L "$bl/shani_boot" ]]'

# 8. live on THIS machine: if the real links are the host's, the guard must
# fire against /dev/disk/by-label itself (read-only assertion, no root needed)
if [[ -L /dev/disk/by-label/shani_boot ]] && run_case "byl /dev/disk/by-label/shani_boot" | grep -q "rc=0"; then
  check "live guard fires on this host's real links" \
    '! run_case "_assert_labels_repointable /dev/disk/by-label" >/dev/null 2>&1'
else
  check "no real host links here — guard correctly silent" \
    'run_case "_assert_labels_repointable /dev/disk/by-label; echo OK" | grep -q OK'
fi

# 9. negative control: the guard call must be present in lib/disk.sh, above
# the repoint (the ln -sf line legitimately remains, now guarded)
check "the guard is wired into _ensure_install_by_label_symlinks" \
  'awk "/^_ensure_install_by_label_symlinks/,/^}/" "$here/lib/disk.sh" | grep -q _assert_labels_repointable'

# 9. the harness's LUKS-mapper close only touches a mapper that sits on a
# test loop — never the host's own shani_root (same name; real root here)
run_case2() {  # <code> <status-device-path> — cryptsetup status reports that path
  bash -c "
    set -Eeuo pipefail
    closed=0
    cryptsetup() {
      case \"\$1\" in
        status) echo \"device:  $2\" ;;
        close)  closed=1 ;;
      esac
    }
    log() { echo \"LOG: \$*\"; }
    die() { echo 'DIE'; exit 9; }
    $(printf '%s\n' "$src2")
    $1
    echo \"closed=\$closed\"
  " 2>/dev/null
}
src2="$(sed -n '/^_close_stale_shani_root_mapper()/,/^}/p' "$here/lib/disk.sh")"
check "close skipped for the host's own mapper (sda-backed)" \
  'src2="$src2"; [[ "$(run_case2 "_close_stale_shani_root_mapper" /dev/sda2)" == *"closed=0"* ]]'
check "close attempted for a test-loop mapper" \
  'src2="$src2"; [[ "$(run_case2 "_close_stale_shani_root_mapper" /dev/loop0p2)" == *"closed=1"* ]]'
check "no misleading close log for the host's mapper" \
  'src2="$src2"; [[ "$(run_case2 "_close_stale_shani_root_mapper" /dev/sda2)" != *Closing* ]]'

echo "host-label-guard: $pass passed, $fails failed"
exit $(( fails > 0 ))
