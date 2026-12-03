#!/bin/bash
# splash: render the generated ShaniOS Plymouth theme (shanios-osk) with the
# real plymouthd and its x11 renderer under Xvfb, drive it through every
# scene, and screenshot each one.
#
#   splash [--osk-bin=PATH|--osk-src=FILE.c] [--size=WxH] [--layout=XKB]
#          [--out=DIR] [--logo=PNG]
#
# Scenes: boot, prompt, typing (real keystrokes through xdotool), osk,
# osk-shift, osk-press (key flash + cursor), updates (mode + progress),
# shutdown (the same theme says "Shutting down").
# Also compares the boot frame with what systemd-stub draws from the UKI
# splash BMP (black + centred logo), so the firmware hand-off cannot drift.
# Checks: the generated script loads with no parse/execution error in
# plymouthd's debug log, every frame has real content, and each scene that
# should change the screen does (a theme that ignores a callback fails).

_splash_need() {
  local -a pk=(plymouth xorg-server-xvfb imagemagick xdotool libxkbcommon xkeyboard-config ttf-dejavu inter-font fontconfig gtk3 gcc pkgconf util-linux)
  local missing=() p
  for p in "${pk[@]}"; do pacman -Q "$p" >/dev/null 2>&1 || missing+=("$p"); done
  ((${#missing[@]})) || return 0
  log "splash: installing ${missing[*]}"
  pacman -Sy --noconfirm --needed "${missing[@]}" >/dev/null || die "splash: pacman failed"
}

_splash_shot() {  # <name>
  sleep "${SPLASH_SETTLE:-0.8}"
  DISPLAY="$SPLASH_DISPLAY" import -window root "${SPLASH_OUT}/$1.png" 2>/dev/null \
    || { warn "splash: screenshot $1 failed"; return 1; }
  log "splash: shot $1"
}

_splash_differs() {  # <a> <b> <label>  - pass when the frames differ
  local d
  d=$(compare -metric AE "${SPLASH_OUT}/$1.png" "${SPLASH_OUT}/$2.png" null: 2>&1 | awk '{print int($1)}' || true)
  if (( ${d:-0} > 200 )); then echo "RESULT splash-$3 PASS ($d px changed)"
  else echo "RESULT splash-$3 FAIL (only ${d:-0} px changed between $1 and $2)"; SPLASH_FAIL=1; fi
}

cmd_splash() {
  local usage_s="Usage: $(basename "$0") splash [--osk-bin=PATH|--osk-src=FILE.c] [--size=WxH] [--layout=XKB] [--out=DIR] [--logo=PNG]"
  local bin="" src="" size="1280x800" layout="us" logo=""
  SPLASH_OUT="${DATA_DIR}/splash"
  while (( $# )); do
    case "$1" in
      --osk-bin=*) bin="${1#*=}" ;;
      --osk-src=*) src="${1#*=}" ;;
      --size=*) size="${1#*=}" ;;
      --layout=*) layout="${1#*=}" ;;
      --out=*) SPLASH_OUT="${1#*=}" ;;
      --logo=*) logo="${1#*=}" ;;
      -h|--help) echo "$usage_s"; return 0 ;;
      *) die "$usage_s" ;;
    esac
    shift
  done
  # The shani-splash checkout: /opt/shani-splash in the builder container.
  local repo=/opt/shani-splash
  [[ -d "$repo" ]] || repo="${TESTBED_ROOT}/../shani-splash"
  [[ -d "$repo" ]] || die "splash: no shani-splash checkout (sibling of shani-install-media)"
  [[ -z "$src" && -z "$bin" ]] && src="$repo/src/shanios-osk.c"
  # The logo is the UKI firmware splash from shani-branding (shani-pkgbuilds),
  # the same file the product reads; the hand-off check compares against it.
  local branding=/opt/shani-pkgbuilds/shani-branding
  [[ -d "$branding" ]] || branding="${TESTBED_ROOT}/../shani-pkgbuilds/shani-branding"
  local bmp="$branding/usr/share/systemd/bootctl/splash-shani.bmp"
  [[ -z "$logo" ]] && logo="$bmp"
  _splash_need
  mkdir -p "$SPLASH_OUT"; rm -f "$SPLASH_OUT"/*.png
  local work; mkdir -p "${DATA_DIR}"; work=$(mktemp -d -p "${DATA_DIR}" splash-work.XXXXXX)
  if [[ -n "$src" ]]; then
    bin="$work/shanios-osk"
    gcc -O2 -Wall -Wextra -Werror -o "$bin" "$src" $(pkg-config --cflags --libs xkbcommon) -lm \
      || die "splash: $src does not compile"
  fi

  # The theme, generated exactly as the initramfs unit does it.
  local run=/run/shanios-osk
  rm -rf "$run"
  printf 'KEYMAP=us\nXKBLAYOUT=%s\n' "$layout" >"$work/vconsole.conf"
  env SHANIOS_OSK_RUN_DIR="$run" SHANIOS_OSK_VCONSOLE="$work/vconsole.conf" \
    SHANIOS_OSK_SIZE="$size" SHANIOS_OSK_LOGO="$logo" "$bin" --generate || die "splash: --generate failed"
  install -Dm644 "$repo/theme/shani-osk.plymouth" /usr/share/plymouth/themes/shani-osk/shani-osk.plymouth
  printf '[Daemon]\nTheme=shani-osk\n' | tee /etc/plymouth/plymouthd.conf >/dev/null
  # Draw text the way the initramfs does: freetype label plugin, one font
  # linked as Plymouth.ttf (dracut/99shanios-splash picks Inter, else sans).
  # pango is never in the initramfs, so a pango render proves nothing there.
  rm -f /usr/lib/plymouth/label-pango.so
  local font; font=$(fc-match -f '%{file}' 'Inter:style=Regular')
  mkdir -p /usr/share/fonts; ln -sf "$font" /usr/share/fonts/Plymouth.ttf
  log "splash: label font $font"

  SPLASH_DISPLAY=:47
  local w=${size%x*} h=${size#*x}
  Xvfb "$SPLASH_DISPLAY" -screen 0 "${w}x${h}x24" -nolisten tcp >"$work/xvfb.log" 2>&1 &
  local xpid=$!
  sleep 1
  pkill -x plymouthd 2>/dev/null || true; sleep 0.3
  # x11.so needs gtk3; `script` gives plymouthd the terminal it insists on.
  script -qfec "env DISPLAY=$SPLASH_DISPLAY plymouthd --no-daemon --debug --debug-file=$work/plymouthd.log --mode=boot --kernel-command-line='quiet splash'" /dev/null >/dev/null 2>&1 &
  local ppid=$!
  sleep 1.5
  plymouth show-splash || true
  # The x11 renderer draws in its own window; make it fill the screen.
  sleep 1
  DISPLAY="$SPLASH_DISPLAY" xdotool search --name . windowmove 0 0 2>/dev/null || true

  SPLASH_FAIL=0
  _splash_shot boot
  plymouth display-message --text="Starting Shani OS" || true
  _splash_shot boot-message
  timeout 30 plymouth ask-for-password --prompt="Please enter passphrase for disk shani_root" \
    >"$work/answer" 2>/dev/null &
  local apid=$!
  _splash_shot prompt
  DISPLAY="$SPLASH_DISPLAY" xdotool type --delay 40 "secret12" 2>/dev/null || true
  _splash_shot typing
  plymouth display-message --text=OSKB1 || true
  plymouth display-message --text=OSKS1 || true
  _splash_shot osk
  plymouth display-message --text=OSKM100 || true
  _splash_shot osk-shift
  plymouth display-message --text=OSKM000 || true
  plymouth display-message --text=OSKP020 || true
  plymouth display-message --text="OSKC00640${h:+$(printf '%05d' $((h - 120)))}" || true
  SPLASH_SETTLE=0.05 _splash_shot osk-press
  DISPLAY="$SPLASH_DISPLAY" xdotool key Return 2>/dev/null || true
  wait "$apid" 2>/dev/null || true
  _splash_shot after-unlock
  plymouth change-mode --updates || true
  plymouth system-update --progress=45 || true
  _splash_shot updates
  # Shutdown/reboot as systemd does them: plymouth-poweroff/-reboot.service
  # start a fresh plymouthd --mode=shutdown|reboot from the real root.
  local m
  for m in shutdown reboot; do
    plymouth quit 2>/dev/null || true; sleep 0.5
    pkill -x plymouthd 2>/dev/null || true; sleep 0.3
    script -qfec "env DISPLAY=$SPLASH_DISPLAY plymouthd --no-daemon --debug --debug-file=$work/plymouthd-$m.log --mode=$m --kernel-command-line='quiet splash'" /dev/null >/dev/null 2>&1 &
    sleep 1.5; plymouth show-splash || true; sleep 0.5
    DISPLAY="$SPLASH_DISPLAY" xdotool search --name . windowmove 0 0 2>/dev/null || true
    _splash_shot "$m"
  done

  # --serve-prompt gating (real root): keeps running only while a systemd
  # password prompt is pending AND plymouthd is up; never types into a
  # desktop. SHANIOS_OSK_NO_UINPUT keeps it off any real input device.
  mkdir -p /run/systemd/ask-password; : >/run/systemd/ask-password/ask.splashtest
  SHANIOS_OSK_NO_UINPUT=1 SHANIOS_OSK_SIZE="$size" "$bin" --serve-prompt 2>/dev/null &
  local spid=$!; sleep 5
  if kill -0 "$spid" 2>/dev/null; then echo "RESULT splash-serve-stays-for-prompt PASS"
  else echo "RESULT splash-serve-stays-for-prompt FAIL (exited with a prompt pending and plymouthd up)"; SPLASH_FAIL=1; fi
  rm -f /run/systemd/ask-password/ask.splashtest; sleep 5
  if kill -0 "$spid" 2>/dev/null; then echo "RESULT splash-serve-exits-after-prompt FAIL (still running 5 s after the prompt went)"; SPLASH_FAIL=1; kill "$spid" 2>/dev/null || true
  else echo "RESULT splash-serve-exits-after-prompt PASS"; fi
  plymouth quit 2>/dev/null || true; sleep 0.5
  kill "$ppid" 2>/dev/null || true; pkill -x plymouthd 2>/dev/null || true; sleep 0.5
  : >/run/systemd/ask-password/ask.splashtest
  SHANIOS_OSK_NO_UINPUT=1 SHANIOS_OSK_SIZE="$size" "$bin" --serve-prompt 2>/dev/null &
  spid=$!; sleep 6
  if kill -0 "$spid" 2>/dev/null; then echo "RESULT splash-serve-gated-on-plymouth FAIL (would type into a desktop: prompt pending, no plymouthd)"; SPLASH_FAIL=1; kill "$spid" 2>/dev/null || true
  else echo "RESULT splash-serve-gated-on-plymouth PASS"; fi
  rm -f /run/systemd/ask-password/ask.splashtest
  kill "$xpid" 2>/dev/null || true
  wait 2>/dev/null || true

  # Checks.
  if grep -qiE 'parse error|script error|failed to parse|could not.*script' "$work/plymouthd.log"; then
    echo "RESULT splash-script-loads FAIL ($(grep -iE 'parse error|script error|failed to parse' "$work/plymouthd.log" | head -2 | tr '\n' ' '))"
    SPLASH_FAIL=1
  elif ! grep -q 'script' "$work/plymouthd.log"; then
    echo "RESULT splash-script-loads FAIL (plymouthd never loaded the script plugin)"; SPLASH_FAIL=1
  else echo "RESULT splash-script-loads PASS"; fi
  local f sd
  for f in "$SPLASH_OUT"/*.png; do
    sd=$(convert "$f" -format '%[fx:int(standard_deviation*1000)]' info: 2>/dev/null || true)
    if (( ${sd:-0} > 5 )); then echo "RESULT splash-frame-$(basename "$f" .png) PASS (stddev ${sd})"
    else echo "RESULT splash-frame-$(basename "$f" .png) FAIL (blank frame, stddev ${sd:-0})"; SPLASH_FAIL=1; fi
  done
  _splash_differs boot prompt prompt-drawn
  _splash_differs prompt typing bullets-drawn
  _splash_differs typing osk osk-drawn
  _splash_differs osk osk-shift shift-relabels
  _splash_differs osk osk-press press-feedback
  _splash_differs after-unlock updates updates-mode
  _splash_differs boot shutdown shutdown-titled
  _splash_differs shutdown reboot reboot-titled
  # Firmware hand-off: systemd-stub fills the screen black and draws the UKI
  # splash BMP unscaled at the centre. The theme's first frame must be that
  # same picture plus only the spinner, or the logo jumps or the background
  # flashes when Plymouth takes over.
  local hd
  if [[ -f "$bmp" ]]; then
    convert -size "$size" xc:black "$bmp" -gravity center -composite "$work/stub.png" 2>/dev/null || true
    hd=$(compare -metric AE -fuzz 4% "$work/stub.png" "${SPLASH_OUT}/boot.png" null: 2>&1 | awk '{print int($1)}' || true)
    if [[ -n "$hd" ]] && (( hd < 3000 )); then echo "RESULT splash-firmware-handoff PASS ($hd px differ from the firmware frame: the spinner)"
    else echo "RESULT splash-firmware-handoff FAIL (${hd:-?} px differ from systemd-stub's frame: logo moved or background changed)"; SPLASH_FAIL=1; fi
  else echo "RESULT splash-firmware-handoff FAIL (no firmware splash at $bmp: shani-pkgbuilds/shani-branding)"; SPLASH_FAIL=1; fi
  if [[ "$(cat "$work/answer" 2>/dev/null)" == "secret12" ]]; then
    echo "RESULT splash-password-answer PASS"
  else echo "RESULT splash-password-answer FAIL (plymouth returned '$(cat "$work/answer" 2>/dev/null)')"; SPLASH_FAIL=1; fi
  cp "$work/plymouthd.log" "$SPLASH_OUT/plymouthd.log" 2>/dev/null
  chown -R "$(id -u):$(id -g)" "$SPLASH_OUT" 2>/dev/null
  rm -rf "$work"
  log "splash: frames in $SPLASH_OUT"
  return "$SPLASH_FAIL"
}
