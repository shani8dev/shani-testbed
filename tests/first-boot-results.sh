#!/bin/bash
# A check of the harness itself: slot-tests/first-boot.sh's GDM verdicts, run
# against a fixture image tree so every one of them can be seen going red.
#
# WHY. Promotion 46324950954 failed `iso:slot-tests` on
# `first-boot-setup-user`: the slot test demanded a static
# `gnome-initial-setup` passwd entry. GDM 49+ allocates the setup session's
# user through systemd-userdb at boot, so no such entry exists on a healthy
# image - the SAME CI run's iso:first-screen step saw the setup session
# running. The old assertion was a wrong expectation, not a product fault.
# This file keeps that finding honest: a GDM 48 image with no account still
# FAILs, an unreadable GDM version FAILs rather than silently passing, and a
# missing setup session or a disabled setup FAILs too.
#
# WHAT IS FAKED: /etc/gdm/custom.conf, the passwd database, `gdm --version`
# and the three files GDM reads are fixtures. The SCRIPT is not copied or
# stubbed - it runs unmodified with FIRST_BOOT_TEST_ROOT pointed at the tree
# and stub executables first on PATH. On a real slot those overrides are
# absent, so nothing about slot behaviour changes.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SLOT_TEST="$ROOT/slot-tests/first-boot.sh"
[[ -f "$SLOT_TEST" ]] || { echo "FAIL: no $SLOT_TEST" >&2; exit 1; }

pass_n=0 fail_n=0
ok() { printf 'ok   %s\n' "$1"; pass_n=$((pass_n + 1)); }
no() { printf 'FAIL %s -- %s\n' "$1" "$2"; fail_n=$((fail_n + 1)); }

verdict() { # <case> <result-name> <PASS|FAIL|SKIP>
    awk -v n="$2" -v v="$3" '$1 == "RESULT" && $2 == n { print ($3 == v ? "yes" : "no"); exit }' \
        "$TMP/$1/out"
}
detail() { awk -v n="$2" '$1 == "RESULT" && $2 == n { $1=""; $2=""; $3=""; sub(/^ +/, ""); print; exit }' "$TMP/$1/out"; }

TMP=$(mktemp -d /tmp/first-boot-results.XXXXXX)
trap '[[ ${KEEP_TMP:-0} == 1 ]] || rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"

cat > "$TMP/bin/getent" <<'EOF'
#!/bin/bash
[[ "${1:-}" == passwd ]] || exit 1
if (( $# == 1 )); then cat "${GETENT_PASSWD:?}"; exit 0; fi
grep -q "^${2}:" "${GETENT_PASSWD:?}"
EOF
cat > "$TMP/bin/gdm" <<'EOF'
#!/bin/bash
[[ "${1:-}" == --version ]] || exit 1
[[ -n "${GDM_VERSION_STUB:-}" ]] || exit 1
printf 'GDM %s\n' "$GDM_VERSION_STUB"
EOF
chmod +x "$TMP/bin/getent" "$TMP/bin/gdm"

# <name> <gdm-version> <passwd-file> [setup=1] [desktop=1] [conf-line...]
fixture() {
    local name="$1" ver="$2" passwd="$3" setup="${4:-1}" desktop="${5:-1}"
    shift 5 || true
    local r="$TMP/$name/root"
    mkdir -p "$r/etc/systemd/system" "$r/etc/gdm" "$r/usr/lib" \
             "$r/usr/lib/systemd/system" "$r/usr/bin" \
             "$r/usr/share/gdm/greeter/wayland-sessions"
    : > "$r/usr/lib/systemd/system/gdm.service"
    ln -sf "$r/usr/lib/systemd/system/gdm.service" "$r/etc/systemd/system/display-manager.service"
    (( setup )) && : > "$r/usr/lib/gnome-initial-setup"
    if (( desktop )); then
        cat > "$r/usr/share/gdm/greeter/wayland-sessions/gnome-initial-setup.desktop" <<'EOF'
[Desktop Entry]
Exec=gnome-session --session gnome-initial-setup
TryExec=gnome-session
EOF
        : > "$r/usr/bin/gnome-session"
    fi
    printf '%s\n' "$@" > "$r/etc/gdm/custom.conf"
    printf 'GDM_VERSION_STUB=%q\n' "$ver" > "$TMP/$name/env"
    printf 'GETENT_PASSWD=%q\n' "$passwd" >> "$TMP/$name/env"
}

cat > "$TMP/passwd-dynamic" <<'EOF'
root:x:0:0::/root:/bin/bash
gdm:x:120:120::/var/lib/gdm:/usr/bin/nologin
EOF
cat > "$TMP/passwd-static" <<'EOF'
root:x:0:0::/root:/bin/bash
gdm:x:120:120::/var/lib/gdm:/usr/bin/nologin
gnome-initial-setup:x:993:993::/var/lib/gnome-initial-setup:/usr/bin/nologin
EOF

run_case() { # <name> -> writes $TMP/<name>/out
    mkdir -p "$TMP/$1"
    ( . "$TMP/$1/env"; export GDM_VERSION_STUB GETENT_PASSWD FIRST_BOOT_TEST_ROOT="$TMP/$1/root"
      PATH="$TMP/bin:$PATH" bash "$SLOT_TEST" ) > "$TMP/$1/out" 2>&1
}

fixture dynamic    51 "$TMP/passwd-dynamic"
fixture static     48 "$TMP/passwd-static"
fixture oldgdm     48 "$TMP/passwd-dynamic"
fixture unknownver '' "$TMP/passwd-dynamic"
fixture nosession  51 "$TMP/passwd-dynamic" 1 0
fixture noexec     51 "$TMP/passwd-dynamic" 1 1
# noexec needs a desktop file with a binary that is not there
rm -f "$TMP/noexec/root/usr/bin/gnome-session"
fixture nobinary   51 "$TMP/passwd-dynamic" 0
fixture disabled   51 "$TMP/passwd-dynamic" 1 1 'InitialSetupEnable=false'
fixture autologin  51 "$TMP/passwd-dynamic" 1 1 'AutomaticLoginEnable=True' 'AutomaticLogin=ghost'

for c in dynamic static oldgdm unknownver nosession noexec nobinary disabled autologin; do run_case "$c"; done

# --- positive: a dynamic-user GDM image is a healthy first boot ---------------
[[ "$(verdict dynamic first-boot-setup-user PASS)" == yes ]] \
    && ok 'dynamic GDM: no static account needed, setup-user PASS' \
    || no 'dynamic GDM: setup-user PASS' "$(detail dynamic first-boot-setup-user)"
[[ "$(verdict dynamic first-boot-setup-session PASS)" == yes ]] \
    && ok 'dynamic GDM: the setup session file resolves to a real Exec' \
    || no 'dynamic GDM: setup-session PASS' "$(detail dynamic first-boot-setup-session)"
if grep -qE '^RESULT [^ ]+ +FAIL' "$TMP/dynamic/out"; then
    no 'healthy image: no FAIL lines' "$(grep -E '^RESULT [^ ]+ +FAIL' "$TMP/dynamic/out" | tr '\n' ';')"
else
    ok 'healthy image: no FAIL lines'
fi
for n in first-boot-display-manager first-boot-no-account first-boot-setup-present \
         first-boot-setup-session first-boot-setup-enabled first-boot-no-stale-autologin \
         first-boot-setup-user; do
    [[ "$(verdict dynamic "$n" PASS)" == yes || "$(verdict dynamic "$n" SKIP)" == yes ]] \
        && ok "healthy image: $n has a verdict" \
        || no "healthy image: $n has a verdict" "$(grep "^RESULT $n" "$TMP/dynamic/out")"
done

# --- the old expectation stays valid only where it was true ------------------
[[ "$(verdict static first-boot-setup-user PASS)" == yes ]] \
    && ok 'GDM 48 with a static account: setup-user PASS' \
    || no 'GDM 48 with a static account: setup-user PASS' "$(detail static first-boot-setup-user)"

# --- negative controls: each can go red --------------------------------------
[[ "$(verdict oldgdm first-boot-setup-user FAIL)" == yes ]] \
    && ok 'GDM 48 without a static account: setup-user FAIL' \
    || no 'GDM 48 without a static account: setup-user FAIL' "$(detail oldgdm first-boot-setup-user)"
[[ "$(verdict unknownver first-boot-setup-user FAIL)" == yes ]] \
    && grep -q 'version unreadable' "$TMP/unknownver/out" \
    && ok 'unknown GDM version: FAIL names the cause, never a silent PASS' \
    || no 'unknown GDM version: FAIL names the cause' "$(detail unknownver first-boot-setup-user)"
[[ "$(verdict nosession first-boot-setup-session FAIL)" == yes ]] \
    && ok 'no setup session file: setup-session FAIL' \
    || no 'no setup session file: setup-session FAIL' "$(detail nosession first-boot-setup-session)"
[[ "$(verdict noexec first-boot-setup-session FAIL)" == yes ]] \
    && ok 'setup session Exec missing: setup-session FAIL' \
    || no 'setup session Exec missing: setup-session FAIL' "$(detail noexec first-boot-setup-session)"
[[ "$(verdict nobinary first-boot-setup-present FAIL)" == yes ]] \
    && ok 'no gnome-initial-setup binary: setup-present FAIL' \
    || no 'no gnome-initial-setup binary: setup-present FAIL' "$(detail nobinary first-boot-setup-present)"
[[ "$(verdict disabled first-boot-setup-enabled FAIL)" == yes ]] \
    && ok 'InitialSetupEnable=false: setup-enabled FAIL' \
    || no 'InitialSetupEnable=false: setup-enabled FAIL' "$(detail disabled first-boot-setup-enabled)"
[[ "$(verdict autologin first-boot-no-stale-autologin FAIL)" == yes ]] \
    && ok 'autologin into a missing account: no-stale-autologin FAIL' \
    || no 'autologin into a missing account: no-stale-autologin FAIL' "$(detail autologin first-boot-no-stale-autologin)"

# --- one verdict per name, and only recognised verdicts ----------------------
bad=""
for c in dynamic static oldgdm unknownver nosession noexec nobinary disabled autologin; do
    while read -r name v; do
        case "$v" in PASS|FAIL|SKIP) ;; *) bad+="$c:$name=$v " ;; esac
    done < <(awk '$1 == "RESULT" { print $2, $3 }' "$TMP/$c/out")
    dup=$(awk '$1 == "RESULT" { print $2 }' "$TMP/$c/out" | sort | uniq -d)
    [[ -z "$dup" ]] || bad+="$c:dup=${dup//$'\n'/,} "
done
[[ -z "$bad" ]] && ok 'every RESULT line has one recognised verdict and a unique name' \
                 || no 'every RESULT line has one recognised verdict and a unique name' "$bad"

printf '\n%d pass %d fail\n' "$pass_n" "$fail_n"
(( fail_n == 0 ))
