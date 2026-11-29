#!/usr/bin/env bash
# tests/niri-desktop-user-results.sh
# The 2026-11-29 promote-stable gate failed fresh:desktop-phone with
#   useradd: user 'shani-niri-test-602' already exists
# _desktop_niri derives the name from BASHPID; /etc persists in the slot's
# overlay, and the gate calls `desktop` twice on one slot, so the second call
# reuses the first call's name. Run the REAL user-lifecycle lines from
# lib/boot.sh twice against fake useradd/userdel/id. Both calls must succeed
# and leave no user; removing either cleanup line must go red.
# No root, no disk, no docker.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
db="$temp/passwd"
: > "$db"
mkdir -p "$temp/bin"

cat >"$temp/bin/useradd" <<'SH'
#!/usr/bin/env bash
u="${!#}"
if grep -qx "$u" "$TESTUSER_DB"; then
  printf "useradd: user '%s' already exists\n" "$u" >&2
  exit 9
fi
printf '%s\n' "$u" >> "$TESTUSER_DB"
SH
cat >"$temp/bin/userdel" <<'SH'
#!/usr/bin/env bash
u="${!#}"
grep -vx "$u" "$TESTUSER_DB" > "$TESTUSER_DB.new" || true
mv "$TESTUSER_DB.new" "$TESTUSER_DB"
SH
cat >"$temp/bin/id" <<'SH'
#!/usr/bin/env bash
u="${!#}"
grep -qx "$u" "$TESTUSER_DB" || exit 1
echo 1000
SH
cat >"$temp/bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$temp"/bin/*
export PATH="$temp/bin:$PATH" TESTUSER_DB="$db"

res() { printf 'RESULT %-40s %s\n' "$1" "$2"; }
fail=0
verdict() { res "$1" "$2"; [[ "$2" == PASS ]] || fail=1; }

# Slice the real Niri heredoc out of lib/boot.sh — never a hand-copied fixture.
sed -n "/<<'NIRI_EOF'/,/^NIRI_EOF$/p" "$root/lib/boot.sh" > "$temp/heredoc"
sed -n '/^user="shani-niri-test-/,/^useradd -m -s/p' "$temp/heredoc" \
  | grep -E '^(user=|systemctl|userdel|useradd)' > "$temp/setup"
awk '/^fi$/ {f=1} f && /^exit "\$result"/ {print prev; exit} {prev=$0}' "$temp/heredoc" > "$temp/cleanup"
if [[ $(wc -l < "$temp/setup") -eq 4 && $(wc -l < "$temp/cleanup") -eq 1 ]] \
   && grep -qF 'userdel -r "$user"' "$temp/setup" \
   && grep -qF 'userdel -r "$user"' "$temp/cleanup"; then
  verdict extraction PASS
else
  verdict extraction FAIL
  exit 1
fi

# Two desktop calls on one slot: same BASHPID, same persistent /etc overlay.
run_call() {
  local script="$1" log="$2" rc=0
  sed 's/${BASHPID}/602/' "$script" > "$temp/call.sh"
  bash "$temp/call.sh" > "$log" 2>&1 || rc=$?
  return "$rc"
}
cat "$temp/setup" "$temp/cleanup" > "$temp/fixed"
run_call "$temp/fixed" "$temp/call1.log" && first=0 || first=$?
run_call "$temp/fixed" "$temp/call2.log" && second=0 || second=$?
if [[ $first -eq 0 && $second -eq 0 ]]; then
  verdict niri-user-two-calls PASS
else
  verdict niri-user-two-calls FAIL
  cat "$temp/call1.log" "$temp/call2.log" >&2
fi
if [[ ! -s "$db" ]]; then verdict niri-user-no-leftover PASS
else verdict niri-user-no-leftover FAIL; fi

# Control A: the pre-fix block (no cleanup on either side) must go red on the
# second call — the exact 2026-11-29 gate failure, not a vacuous control.
sed '/^userdel -r/d' "$temp/setup" > "$temp/setup-nopre"
cat "$temp/setup-nopre" > "$temp/no-pre"
run_call "$temp/no-pre" "$temp/ctl1a.log" || true
run_call "$temp/no-pre" "$temp/ctl1b.log" && ctl1=0 || ctl1=$?
if [[ $ctl1 -ne 0 ]] && grep -q 'already exists' "$temp/ctl1b.log"; then
  verdict niri-user-prefix-control PASS
else
  verdict niri-user-prefix-control FAIL
  cat "$temp/ctl1b.log" >&2
fi

# Control B: without the trailing cleanup, a leftover user must be visible.
cat "$temp/setup" > "$temp/no-post"
: > "$db"
run_call "$temp/no-post" "$temp/ctl2a.log" || true
run_call "$temp/no-post" "$temp/ctl2b.log" || true
if [[ -s "$db" ]]; then verdict niri-user-cleanup-control PASS
else verdict niri-user-cleanup-control FAIL; fi

exit "$fail"
