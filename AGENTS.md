# Agent instructions — shani-testbed

This file applies to any AI coding assistant working in this repository
(Claude Code, opencode, Kilo Code, Cursor, Aider, or similar). Read this
before editing, and follow the verification steps before calling any change
done.

## Start here (fast path)

This file holds both the rules you must follow and a dated record
of past defects. Read what your change touches; don't page through
the rest.

**Always read these first:**
- `What this repo is` — the nspawn slots, vmspawn, and MCP server
- `Empirical verification (mandatory)`
- `Fast checks (run first; they are the floor, not the proof)`
- `Never edit a harness file while a harness run is using it`
- `Boundaries`

**Read when your change touches them:**
- `Extend the harness — don't write one-off test scripts`
- `Slot tests cannot all be unit tests — the distro is part of the contract`
- `Rules that have bitten this harness before`

**Current known issues — read this before you start:**
- `Audit-verified known issues (confirmed present)` — ~238 lines

  This section mixes fixed history with issues that are **still open**,
  including Critical security ones. Grep it for `not fixed`,
  `still open`, and your subsystem name before you touch anything.

This repo has no `AUDIT-HISTORY.md` yet, so the detail lives here. **Grep it for the subsystem you are changing**, then read
the hits in full; skip the rest.

## What this repo is

The ShaniOS test harness: installs a real ShaniOS image onto loop-backed
disks with the real `install.sh`/`configure.sh`, enters or boots its
`@blue`/`@green` slots with `systemd-nspawn`, runs real `shani-deploy`
upgrades/rollbacks, drives GUI apps inside a slot (`app`), and boots real
UEFI firmware (`vmspawn`, `qemu`, `iso`, `gui`). `mcp/` exposes the GUI and
harness commands to AI agents over MCP.

It was split out of `shani-install-media/test-env/` on 2026-09-23. That repo
is still what it tests and how it runs: it provides `config/config.sh`,
`image_profiles/`, `cache/output/`, the builder-container runner
(`run_in_container.sh`, which mounts this repo at `/opt/shani-testbed`), and
the state dir `test-env/disk/`. `shani-install-media/test-env/test.sh` is a
shim that execs `testbed`, so every existing `build.sh test <cmd>`
invocation keeps working.

## Empirical verification (mandatory)

**Reading code is analysis; running code is verification.** A change here is
verified by running the changed command for real against a bootstrapped
slot, not by `bash -n`. For a change to anything on the boot/deploy path,
run the mandatory sequence from `shani-install-media`:

```bash
cd ../shani-install-media
./run_in_container.sh build.sh test suite -p gnome     # clean → ca → bootstrap → upgrade → rollback → clean
# (or the six steps one by one — see shani-install-media/AGENTS.md)
```

Plus the command you changed (`probe`, `verify-boot`, `desktop`, `app`, ...)
with a positive case **and** a negative control.

## Fast checks (run first; they are the floor, not the proof)

```bash
for f in testbed lib/*.sh slot-tests/*.sh tests/*.sh; do bash -n "$f"; done
tests/critical-writes.sh      # no script truncates a boot-critical ESP file in place
python3 -m py_compile lib/*.py mcp/*.py
tests/run-app-actions.sh        # real Xvfb + GTK4/libadwaita test of lib/app.sh + lib/a11y_client.py, in docker
tests/run-web-client.sh         # real headless Chromium test of lib/web_client.py + web_serve.py, in docker
tests/chronoa-singing-results.sh  # proves slot-tests/chronoa-singing.sh's style checks can go red (host, no docker)
tests/sysctl-hardening-results.sh  # proves slot-tests/sysctl-hardening.sh's comparisons can go red (host, no docker)
tests/pad-pointer-verify-results.sh  # proves boot-probes/pad-pointer-verify.sh can go red (host, no docker)
tests/suspend-verify-results.sh  # proves boot-probes/suspend-verify.sh can go red (host, no docker)
tests/niri-first-login-results.sh # proves the Niri first-login probe can FAIL, SKIP and refuse console-text frames (host, no docker)
tests/first-boot-results.sh  # proves the GDM first-boot verdicts can FAIL on a fixture image (host, no docker)
tests/visual-progress-results.sh   # proves lib/visual_progress.py's framebuffer verdict goes both ways (host, no docker)
tests/osk-robot-wait.sh   # proves the OSK robot's prompt detector says no to frames without the OSK button (host, no docker)
```

- **`tests/critical-writes.sh` is the suite's FIRST step, and that placement is
  the point (2026-10-18).** Nine non-atomic writes to boot-critical files existed
  across `shani-deploy` and `os-installer-config` - `loader.conf`, the type-1
  boot entries, the rollback UKI copy, and the first-install secure-boot
  binaries including `BOOTX64.EFI` - and **every step the suite ran passed while
  all of them were present**, because the suite exercises the deploy and none of
  them looks at the source. A power cut is not in the test set.

  So the check is static, and runs first: a violation costs 0 seconds instead of
  five minutes of bootstrap and deploy. Verified in both directions — with a
  planted in-place `loader.conf` write the suite reports `FAIL(1)` at 0s and
  skips every later step; reverted, it is green again.

  Its own negative control lives inside it (a fixture that writes
  `loader.conf` directly must be counted exactly once), and it refuses to PASS
  when it scans **zero** scripts — which is the state its first run was in,
  because the sibling roots resolved one directory short and "no files" was
  reported as "no violations". Read its header before trusting a PASS: it
  matches a literal critical path after a redirect, or a `cp`/`mv`/`tee`
  destination, and **cannot see a target built from shell variables**. Two real
  violations got past it for exactly that reason before the variable case was
  at least surfaced as an unresolvable `REVIEW` line.

## Extend the harness — don't write one-off test scripts

When verifying something needs a capability the harness lacks, add it
here instead of a throwaway script (scratchpad, `.verify-bin/`, a heredoc
piped into `probe --exec`):

- **an in-slot check** → a file in `slot-tests/` with a
  `# slot-test-mode: boot` header, printing `RESULT <name> PASS|FAIL` lines,
  run by `slot-test <slot> <name|all>` (one boot for many checks);
- **a new way to drive or observe** a boot, an app, a VM or a web page → a
  command option, an `app` action, or a `web_client.py` check in `lib/`,
  documented in `usage` + README, with a negative control in its self-test
  (`tests/run-app-actions.sh`, `tests/run-web-client.sh`);
- **a repeatable walk through a real app** → an `app-scripts/<app>.actions`
  file (`cassini-tour.actions`), run with `app --script=`;
- **a script run inside a firmware boot** (`--console-put`/`--console-exec`) →
  `boot-probes/`, its host-side verifier beside it, its negative control in `tests/`;
- **a check of the harness itself** → `tests/`;
- **a test of a product's own code** (shani-deploy's scripts, the dracut
  module) → that product's `tests/`, not here. README "Where each kind of file
  lives" is the map; keep it true when you add a directory.

A test that only exists in one session's scratchpad is lost the moment the
session ends, and the next agent re-derives it.

## Slot tests cannot all be unit tests — the distro is part of the contract

`slot-tests/chronoa-machine-state.sh` exists because of a specific, repeated
failure, and the reason generalises to anything in `shani-chronoa/senses/`.

**The senses were written and unit-tested on an Ubuntu 24.04 dev box. ShaniOS
is Arch-based.** Four of the eleven senses shell out to a binary and one asks
the package manager a distro-specific question, so the unit suite cannot speak
to them at all. Three were green while returning a confident wrong answer on Arch:

- `contention` reported every camera and microphone **free** when `fuser`
  (psmisc) was missing — the OSError was swallowed into "no holders";
- `privilege` used Debian's `dpkg-query`, so on Arch it found no owner for
  anything and reported **every process as unmanaged third-party software**;
- `bluetooth` reported "0 devices" when `bluetoothctl` was not installed.

584 passing unit tests caught none of it. A green suite on the wrong
distribution is not weak evidence about the right one — it is no evidence, and
the three failures were all *plausible* rather than loud.

**So a sense test that touches a distro-specific dependency belongs here, not
in `tests/`.** The test asserts the eleven senses register, that all eleven
consent keys are in the *running compiled* schema, that consent genuinely
refuses, and the two properties this class of bug violates: a sense must not
report UNKNOWN while its dependency **is** installed, and must never call a
device "free" while undetermined.

**The count is derived from a list for that reason, and it is still not
self-maintaining — so the failure mode is a sense with no slot coverage at
all.** `hwmon` and `modelfit` were added to the registry and were simply
absent from `SENSES=(...)` here, which is the same rot as the overlay banner's
hardcoded key count: a literal that adding a sense does not update. A sense
missing from that list is a sense that regresses to a plausible wrong answer
the first time it is touched on Arch, while this file reports a comfortable
pass. Check the list against the registry, not against this paragraph.

**A sense with no external dependency makes the generic step unanswerable, and
the honest result is SKIP.** `hwmon` and `modelfit` read `/sys` and
`/proc` directly, so no missing tool can account for an UNKNOWN from them —
and the loop has no way to know whether the UNKNOWN was legitimate. It
therefore reports SKIP rather than a verdict, and `modelfit` gets a dedicated
check below it, because its UNKNOWN has a nameable cause (Ollama not
answering). Two earlier versions of that branch were wrong and both looked
fine: one asserted a *reason* for the UNKNOWN that was not true, and one
required a 3+ digit number as proof the sense had read something, which fails
`senses` whose real readings are all one or two digits (`rfsense` legitimately
reports `link=70/70 level=-29dBm`). Neither a confident PASS nor a confident
FAIL is available here; say so instead of guessing.

**Status: run and green — 42 pass, 0 fail, rc=0** (2026-09-28) on a real
booted slot (`@blue`, testbed `9be7139`, Chronoa overlaid from `d6b0362` and
packaged as `shani-chronoa 0.1.0-6`), after a full `bootstrap -p gnome -d
latest`. The decisive lines:

```
RESULT privilege-uses-package-manager  PASS (18 further holder attributed to
  distribution packages, so the ownership lookup is actually working)
```

which is exactly the assertion that would have failed before the Arch fix,
and the modelfit pair that the dedicated check added:

```
RESULT modelfit-ollama-unknown-honest  PASS (Ollama did not answer and the
                                  sense said UNKNOWN rather than claiming a count)
RESULT modelfit-hardware-half-still-real PASS (31795 MB RAM total, 25656 MB
                                  available - the kernel half read fine even
                                  though Ollama did not answer)
```
Run it with the invocation already documented under "Running it for real"
below — that section carries the `--cgroupns=host` and extra-`-v` details, and
they apply unchanged to this test.

One harness fix came out of the same run: the overlay banner hardcoded "all
five *-sense-enabled consent keys" and had gone stale. It now counts the keys
it just read out of the compiled schema, and `slot-tests/chronoa-senses.sh`
derives its count from the list it checks, so neither can rot silently again.

## Never edit a harness file while a harness run is using it

bash reads a script as it executes. Editing `testbed`, a `lib/*.sh` module,
or `shani-install-media/run_in_container.sh` while a `build.sh test ...` run
is in progress can corrupt that run mid-way. Check `status` / running
containers first.

## Rules that have bitten this harness before

- **Never hard-kill a live `--boot` container.** Use `_boot_bg_stop`
  (graceful poweroff, 30 s, then SIGKILL with a warning). A hard kill
  mid-write once left both `@blue` and `@green` missing. Any caller's outer
  timeout must exceed the command's own timeout plus 30 s.
- **`--local-src` overlays are reverted at the start of the next run**
  (`_revert_local_src_overlay`). Don't bypass `_overlay_one` when adding a
  new overlay path, or that file will leak into later runs again.
- **`set -e` + command substitution:** `x=$(pgrep ... | head -1)` kills the
  script when nothing matches (pipefail). Keep the `|| true` on such
  assignments, and don't write bare `cmd && break` in loops.
- **A line-buffered filter in a console pipe hides partial lines.** getty
  prints `login: ` with no newline; `vmspawn` keeps only an unbuffered `tr`
  in the live pipe for that reason.
- **The virtual display has no window manager.** `app` focuses the app's
  window before `type`/`key`; don't remove `_app_ensure_focus`.
- **at-spi2-core role names changed** (`button`, not `push button`). Take
  role names from a real `tree`, not from memory.
- **`gate` must stay a test of what users get.** No `--local-src`, no
  `--local-pkg`, no loosened checks to make a candidate pass: it is what
  `promote-stable.yml` trusts. A check for a feature newer than an image's
  packages reports `SKIP` via `since` (fresh-user.sh), never a silent PASS.
  Verifying downloads uses a public-only keyring (`_release_keyring`);
  `gpg_prepare_keyring` needs the secret key and would fail on CI.
- **A boot probe's SKIP is not a pass (2026-11-28).** `_gate_step` reads only
  the step's rc, so a probe that printed SKIP and exited 0 would have counted
  as a clean step. `niri-first-login.sh` uses rc 77 for "guest exposes no
  Wayland output" and prints the exact observation in its `RESULT ... SKIP`
  line; the gate names 77 `SKIP(blocked)` and blocks promotion. Missing
  greetd/niri/qs, no login target, failed login units and a setup stuck on a
  live output are FAILs, not SKIPs. `tests/niri-first-login-results.sh` and
  `tests/gate-flow.sh` hold both sides; a console-text or truncated PNG is
  never a UI frame.
- **GDM's first-boot user is dynamic, not a passwd entry (2026-11-30).**
  Promotion run 46324950954 failed `iso:slot-tests` on
  `first-boot-setup-user`: the check demanded a static `gnome-initial-setup`
  account, which Arch's gdm has never shipped. The SAME run's
  `iso:first-screen` step proved the setup session was actually running
  (`gnome-session --session gnome-initial-setup`, `/usr/lib/gnome-initial-setup`)
  and the first screen had content. GDM 49+ allocates the greeter/setup user at
  boot through systemd-userdb, so `getent passwd` in a slot says nothing about
  it; only GDM older than 49 needs the preallocated account. The check now
  PASSes with either mechanism and FAILs when neither is available, and adds
  a real `first-boot-setup-session` assertion (the session file and its Exec
  must exist). `tests/first-boot-results.sh` drives every GDM verdict red on a
  fixture tree, including old GDM without an account, an unreadable GDM
  version, and a missing setup session. **A missing static account is not a
  broken first boot when the runtime obtains its own identity.**
- **A `qs ipc call` caller must share the running shell's display tag — not
  just its runtime dir (2026-11-29).** Run 46211466287 failed
  `iso:first-login` with "setup never reported the welcome page on a live
  Niri output" although a DRM output was up. The probe guessed
  `WAYLAND_DISPLAY` from the niri IPC socket name and never passed the private
  bus `dbus-run-session` gave shani-setup. Measured against the real setup
  config in `shani-shell-dev` (Quickshell 0.3.2): the CLI resolves an instance
  by `XDG_RUNTIME_DIR` + config path **+ the caller's display tag**, and a
  caller on another display gets rc 255 and **no JSON** ("No running
  instances … Some instances on other displays match"). The bus alone is not
  the mechanism — a bogus `DBUS_SESSION_BUS_ADDRESS` still answered; a wrong
  `WAYLAND_DISPLAY=wayland-1.sock` did not. `niri-first-login.sh` now reads
  `WAYLAND_DISPLAY`, `DBUS_SESSION_BUS_ADDRESS` and `XDG_RUNTIME_DIR` from
  `/proc/<setup pid>/environ` and calls the shell with those, falling back to
  the socket-derived display only when no setup process exists (then a live
  output with no state is still a FAIL). `tests/niri-first-login-results.sh`
  stubs a shell that refuses a wrong bus or display; dropping either from the
  probe turns it red. **Generalises: a CLI's "no running instance" can mean
  "wrong identity", not "no product" — never let that read as a product FAIL
  without checking the caller's identity first.**
- **`iso-install` replays os-installer, it doesn't reinvent it.** The
  in-guest runner (`_isovm_runner`) mirrors installation_scripting.py /
  envvar_creator.py from the ISO: live user, pty, cwd `/`, ONLY the step's
  `OSI_*` vars (prepare gets none - `printf '%q '` with no args yields `''`,
  which once made every prepare exit 127), and `finished` only after all
  three steps succeed (it was once written unconditionally: a failed install
  would have passed). `tests/iso-install-runner.sh` guards both. qemu-base
  has no virtio-gpu (use `-vga std`); a comma inside a `-smbios` value must
  be written `,,`.
- Never read or enumerate `shani-install-media/test-env/disk/` or `cache/`
  contents by hand: loop-mounted images and build artifacts.

## Boundaries

- ✅ **Always**: pre-seed `cache/pacman_cache/pkg` from the workspace's
  existing caches before a first `vmspawn` run — it is created **empty**.
  `lib/vmspawn.sh` sets `pacman_cache="${REPO_ROOT}/cache/pacman_cache/pkg"`
  (`:60`), `mkdir -p`s it (`:65`), bind-mounts it at `/var/cache/pacman/pkg`
  (`:73`), and then installs `qemu-base edk2-ovmf swtpm openssh` (`:86`). As
  checked on 2026-09-26, that directory does not exist in this repo, so the
  mount is empty and the first run downloads all four — while every one of
  them is **already** in the sibling caches: `qemu-base` (4 files),
  `edk2-ovmf` (2), `swtpm` (1), `openssh` (1) in
  `shani-install-media/cache/pacman_cache/pkg` (6.0G) and
  `shani-pkgbuilds/cache/pacman_cache/pkg` (3.2G). Symlink those package
  files in rather than copying them. The same two caches cover the full KDE
  Plasma stack, so anything else that runs `pacman -S` in a container should
  mount one too — a from-scratch Plasma install dropped from ~2G of downloads
  to 681 MiB with them mounted. See the parent `AGENTS.md` for the full list.
  Verify on a new machine: on the 2026-11-18 ShaniOS host only `openssh` is
  in the sibling caches — `qemu-base`, `edk2-ovmf` and `swtpm` are not, so
  the first `vmspawn` there downloads all three.
- ✅ **Always**: verify by running the real command; keep every existing
  `build.sh test <cmd>` interface (commands, flags, env vars, paths) working,
  since other repos' AGENTS.md files and CI call them.
- ⚠️ **Ask first**: changing where state lives (`test-env/disk/`), adding a
  host-side privileged step, or anything that injects input into the HOST
  display (`app --display=host`).
- 🚫 **Never**: point `app`/`gui` input at a real user session by default;
  disable the graceful-shutdown path; commit anything from `test-env/disk/`.

## Audit-verified known issues (confirmed present)

- **`install-module-into-slot.sh` copied only `*.sh`, so no regenerated initramfs
  ever contained the dracut module's unit file (fixed 2026-10-18).** The copy
  was `cp -f "$SRC"/*.sh "$DEST/"`, which silently dropped
  `shanios-recover-default.service`. Every firmware boot in the power-cut
  investigation then reported `shanios-recover-default.service does not exist` -
  a message that names systemd and the unit search path, and is neither. The
  real cause was this line.

  **What it cost:** every test of the in-boot recovery ran against a unit that
  was never installed, for an entire investigation. It is the same shape as
  everything else in this file's history - a check that cannot fail because its
  subject is not present - except that here the *fixture* was missing, so the
  subject under test was absent and the harness reported a result anyway. The
  file count it printed (`5 files`) looked plausible; the unit was not in it.

  It now copies every file in the module and **refuses any file type it does not
  recognise**, so the next file added to a module cannot be dropped the same
  quiet way, and prints the unit count explicitly rather than a bare total.

- **`vmspawn --commit` raced qemu's exit and blamed `qemu-img` (fixed 2026-10-18).**
  `pkill -f qemu-system` is asynchronous, and `qemu-img commit` ran immediately
  after it while qemu still held the backing file open. The result was

      --commit: qemu-img commit failed; the image is unchanged

  which names the commit and not the cause. The real damage was not the failed
  commit but the reading of the run: a boot whose guest rebooted ITSELF had its
  recovery rewrite `loader.conf`, clear its marker and reach a login prompt -
  all visible on the console - and then every on-disk check read the **pre-boot**
  state. That is byte-identical to a boot where the recovery did nothing, which
  is the specific question `--commit` exists to answer. A commit that silently
  loses the guest's writes is worse than no `--commit`, because it converts an
  honest "writes discarded" into a confident wrong answer.

  Now bounded-waits (30 s) for qemu to actually be gone before touching the
  image. **Generalises: any commit/flush/close that follows a kill must wait for
  the killed thing to be gone, or it reports on the wrong moment.**


- **`--crawl=N` reported PASS having crawled nothing, and the real docs site hit
  it (2026-10-01).** Found while verifying a `shani-docs` change: the run said
  `RESULT crawl PASS (0/0 same-origin pages clean)` and I read it as a pass.
  It is not one. `crawl()` collects `a[href]` from the start page, and
  **`shani-docs` and `shani-blog` navigate with `<button onclick="navigate(...)">`
  — the home page's cards and quick-links have no `href` at all**, so the crawl
  collected nothing, examined nothing, and reported the confidence of a green
  check. Same class as every other absence-shaped green in this workspace's
  history, and the reason CI's `--crawl=20` was doing nothing for the two sites
  most likely to need it.
  Two fixes, both needed. `crawl()` already had a `sitemap.xml` fallback for
  exactly this shape (untracked, added earlier the same day), so the docs site
  now reports `PASS (20/20 … from sitemap.xml: the start page has no
  same-origin <a href> page)`. That fallback cannot rescue a site with **no**
  sitemap, so **zero pages crawled is now a FAIL**, with the detail naming the
  cause rather than just going red — the message says a link that navigates via
  `onclick` rather than `href` is invisible to the crawler, so the failure is
  actionable instead of mysterious.
  The fixture is `tests/web-fixtures/anchors-but-not-links/`: real markup, no
  sitemap, destinations as buttons. **Both new assertions were run against the
  un-guarded client and both failed** (`88/90`; the run reported
  `PASS (0/0 same-origin pages clean)`) — so they are holding the guard and not
  merely the sitemap's presence. Suite **91/91** with it.
  The lesson generalises past this check: **`0/0` in a detail string is a
  result that examined nothing, so treat a zero as a failure unless the check
  has a stated reason to be vacuous.**

- **Plain nspawn boots do not reproduce `systemd.volatile=state` (2026-10-01).**
  Every real ShaniOS boot has an empty tmpfs `/var`; nspawn shows the image's
  whole `/var`. So every slot-test until then ran with package-shipped `/var`
  directories present that real machines never have - smb/nmb/winbind,
  rpc-statd, libvirtd and **AppArmor** (the snap-confine profile includes
  `/var/lib/snapd/apparmor/snap-confine`) failed on every fresh install and no
  slot-test could see it. `slot-test --volatile` boots with `/var` a tmpfs (`--tmpfs=/var`; nspawn's
  `--volatile=state` would also make `/etc` read-only, which ShaniOS's is not);
  slot-tests that need pacman read the db from the slot's subvolume
  (`slot-tests/_pacdb.sh`). The fix (shani-install-media
  `scripts/gen-var-tmpfiles.sh`) was verified on a real UEFI boot with
  `iso-install --boot-only --console-exec`. Default is still non-volatile:
  run `service-start`, `unit-verify` and anything `/var`-touching both ways.
- **GTK4 AT-SPI coordinates (fixed 2026-10-01).** GTK 4.22 reports `SCREEN`
  extents as `0,0` for every widget (it cannot know its window's position);
  only `WINDOW` extents are real, relative to the frame (itself at -5,-5, the
  CSD shadow margin). `click-element` and `monkey` clicked the window's
  top-left on every GTK4 app (Cassini, Chronoa). `a11y_client.extents()` maps
  WINDOW coordinates through the X window origin for GTK 4. The self-test
  drove a GTK3 yad dialog, whose SCREEN extents are right, so it never showed
  - it now drives `tests/fixtures/adw_fixture.py` (libadwaita, Cassini's
  widgets). Keep the fixture GTK4.
- **`iso-install --boot-only` firmware state (fixed 2026-10-01).** (1) It
  booted a disk `bootstrap` had re-created with the previous iso-install's
  NVRAM and TPM; now a changed disk (inode) gets fresh ones, and
  `--reset-firmware` forces it. (2) swtpm drops capabilities, so it could not
  read a 0640 `tpm2-00.permall` owned by another uid: every boot after the
  first failed `CMD_INIT: 0x101`. The state dir is chowned to the running uid
  before swtpm starts, and a TPM-side qemu failure now prints swtpm.log. (3) A
  leftover `swtpm.log` from another uid made swtpm exit at once.
- **`app` against GTK4 apps on the virtual display (fixed 2026-10-01).** No
  window manager runs there, so (1) a window larger than the display stays
  larger - Cassini opened 1280x1100 on 1280x800 and half its sidebar sat below
  the screen; `wait-window` now fits such windows to the display, as a WM
  would - and (2) GTK4 has no AT-SPI `scroll_to`, so `click-element` on an
  off-screen element now falls back to focusing it (GTK4 scrolls a focused
  child into view), then to the mouse wheel. `monkey` skips Close/Quit-named
  controls: ending the app is their job, not a crash.
  `tests/run-app-actions.sh` covers both (Item 40 in a scrolled list).
- **`web` measured overflow against `innerWidth` (fixed 2026-10-01).** On a
  mobile viewport innerWidth GROWS with the overflow (898 on a 390px phone),
  so a page twice the screen's width passed. It is `clientWidth` now, and the
  self-test's broken fixture has a page that only that catches.
- **`desktop --tour` on GNOME runs gnome-shell as root (open).** As root,
  GNOME 50 shows a "privileged user" banner (the tour clears it) and has no
  screen shield, so the lock-screen step is SKIP. A fresh-user session (as
  the Plasma path does) produced 0-byte screenshots from the Screenshot API
  - render-node access or the API's caller checks as a user, not yet
  resolved. Until it is, the GNOME desktop is checked as root.
- **`repo-pytest` (2026-10-01): give the Broadway daemon and every suite one
  `XDG_RUNTIME_DIR`.** The socket is looked up under it (else `~/.cache`);
  with a per-suite HOME and no shared runtime dir GTK had no display and the
  first widget segfaulted. A crashing suite is now reported with the test
  that was running.

- **`repo-pytest` reported nothing useful about Arch for a week after that fix,
  and it was the display (2026-10-04; fixed).** The 2026-10-01 entry above reads
  like the display problem was closed. It was not - that entry fixed *where* the
  socket is looked up, and nothing ever checked that a socket appeared. Two
  things were still wrong:

  1. **The display was hardcoded to `:5`.** A Broadway display `:N` also binds
     TCP port `8080+N`, so a busy 8085 made `gtk4-broadwayd` log
     `Unable to listen to port 8085: ... Address already in use` and **exit**,
     leaving no socket. `GDK_BACKEND=broadway` then found no display,
     `gtk_icon_theme_get_for_display` asserted on a NULL `GdkDisplay`, and the
     first widget of every suite died with signal 11 - Cassini at its first
     test, Chronoa after 266, Backup twice.

     The only diagnostic was `command -v gtk4-broadwayd`, which reports
     **nothing at all** for a daemon that is present but cannot listen. That is
     the absence-shaped guard this repo keeps being bitten by, and it was the
     entire bug: three suites dying at their first widget reads as "the GUI apps
     are broken on Arch", not "there was no display". Five candidate displays
     are now tried, the first with a live socket wins (`:9` here), every rejected
     candidate's log is kept for the message, and if none comes up the test FAILs
     naming the cause and exits non-zero **instead of running the suites into a
     segfault**.

  2. **Failing test ids were printed with no reasons.** It reported 25 failures
     whose ids all read "a machine without <tool> says so" - tests about tools
     the image *does* ship, so the ids pointed at the opposite of the cause, and
     triaging needed 25 separate runs. The `E` assertion lines are printed now,
     capped at 60 (it was 20, which is below one suite's own failure count, so a
     third of the reasons were still being cut).

  Measured, same slot, same command:

  | | before | after |
  |---|---|---|
  | `broadway` | *(no line at all)* | `PASS (GDK_BACKEND=broadway BROADWAY_DISPLAY=:9)` |
  | `pytest-shani-cassini` | `FAIL (crashed, signal 11; 0 passed before it)` | `FAIL (38 failed, 2548 passed, 20 skipped)` |

  **The 38 were not failing before - they were not running.** That is the
  general point: this slot-test is the only thing in the workspace that runs
  these suites on the distribution the app ships on, and a display failure had
  turned it into a segfault reporter. If it ever reports signal 11 again, check
  the display before believing anything about the apps.

- **A GApplication action can be LISTED over D-Bus but not ACTIVATED with a
  parameter, from PyGObject (2026-10-04; measured, not worked out).** Cassini
  publishes `show-section`, and the obvious way to drive a 57-page app by id
  rather than by clicking a sidebar that does not fit an 800px window is to
  activate that action. `DescribeAll` lists it — the **name** is fine, and the
  usual "a D-Bus method name may not contain a hyphen" rule does not apply,
  because the action name is an *argument* of `Activate(s action_name, av
  parameter, a{sv} platform-data)`, not a method name. (Cassini had a comment
  claiming the opposite and a duplicate `show_section` action added to work
  around it; both are gone.)

  What does not work is supplying the **`av`** argument:

  | route | result |
  |---|---|
  | `gdbus call ... Activate show-section '<"storage">' '{}'` | `can not parse as value of type av` — and so do `'["x"]'`, `["x"]`, `"x"` |
  | `busctl ... Activate sa{sv} ...` | reads the map's first token as an entry count |
  | `gapplication action APP show-section '<"storage">'` | **reaches the handler**, but delivers the literal text `<"storage">` as the string |
  | `gapplication action APP show-section ''` | reaches the handler with an **empty** string — which is why it looks like it works |
  | `GLib.Variant.parse(GLib.VariantType.new("(sava{sv})"), "('show-section', <'storage'>, {})")` | `can not parse as value of type av` — four spellings, all the same |
  | `GLib.Variant("(sava{sv})", (name, GLib.Variant("s", param), {}))` | `TypeError: Expected GLib.Variant, but got str` |
  | `GLib.Variant("(sav@a{sv})", ...)` | `Invalid GVariant format string` |

  **So: drive a page by `--section=<id>` on the command line, one launch per
  page.** That is the interface that works, and it is the one callers already
  use. An `app`-script action that switches pages in a running instance is the
  thing to build if that becomes too slow, and this table is why it cannot be
  built out of `org.gtk.Actions`.

  Two lessons worth more than the table. `gapplication action ... show-section
  storage` answers `error parsing action parameter: unknown keyword: storage` —
  which reads as "no such action", and it is not: it found the action and is
  complaining about the parameter's shape. **An error naming the wrong thing is
  worse than no error**, because it invites a fix to the wrong code. And four of
  the failures above were shell-quoting corruption inside `python3 -c` heredocs,
  each of which looked like a different bug; the marshalling questions only
  became answerable once the probe was a *file*.

- **Feature checks (`lib/web_features.py`) - pitfalls already paid for:**
  re-find an element by its `data-sf-pick` tag, never by a selector string
  (several share one); measure a theme at the top of the page (a reload
  restores the scroll position); judge each colour scheme on a FIRST visit
  (clear storage, set the media feature, reload - a saved choice wins, and
  sites read the preference once at load); disable transitions when comparing
  a focused look with an unfocused one; parse `color(srgb ...)` channels as
  0-1; clip text boxes to their clipping ancestors before calling it overlap;
  **never dispatch a click at coordinates measured a moment ago** (fixed
  2026-10-05 - see the next entry).
- **A click was dispatched at stale coordinates, and it read as a site bug
  (2026-10-05; fixed in `click()`).** `shani-website` reported
  `disclosure mobile FAIL (button.btn.btn-secondary ... did not expand)` while
  passing the identical check on desktop and tablet. It was not a site bug:
  `assets/css/style.css:23` sets `scroll-behavior: smooth` globally, so the
  page can still be animating when a check measures a control. The sequence,
  captured in the page rather than inferred:
  `box()` measured the hero's install-guide button at **scrollY=189**; the
  click's own `mouseMoved` fired a **scroll** event that advanced the page to
  **453**; `pointerdown`, `mousedown`, `mouseup` and `click` all arrived at
  `SECTION.hero-section` - `atButton: false` - with `aria-expanded` still
  `false`. The button was fine: a fresh box after the scroll settled expanded
  and collapsed normally, and the same click with touch events instead of
  mouse events failed identically, which is what ruled out the input type.
  `click()` now re-measures through the `data-sf-pick` tag and waits for
  `scrollY` to hold still before dispatching. `_disclosure` already had a
  settle loop, but it ran **after** the click - the coordinates were stale by
  then.
  `tests/web-fixtures/smooth-scroll/` is the regression: it reproduces the
  failure against the previous `click()` (`disclosure mobile FAIL`) and passes
  with the fix, and `tests/web-client.sh` asserts both the pass and the shape
  of the fault. **The first version of that fixture could not fail** - it only
  scrolled from a button the disclosure check never clicked, and a fixture that
  SKIPs the menu check never reaches the preceding scroll. It reproduces now
  because the menu check's **Escape** - the last thing that check does - starts
  a long smooth scroll on a 24,000px page, so the disclosure check inherits a
  page mid-animation. Re-run the fixture against the old `click()` before
  trusting the assertion; a control that cannot fail is not a control.
- **Two harness runs on one disk corrupt shared state** - now refused:
  `disk/.testbed.lock` (flock) is taken by every disk-touching command.
- **TCG guests stall under host load.** With Chrome/Docker work on the same
  CPUs a firmware boot sat 30 min in `calibrate_delay_direct()` after `tsc:
  Unable to calibrate against PIT` and timed out. Keep the host idle during
  `iso-install`/`vmspawn` under TCG; a timeout there is not evidence about the
  image until rerun on an idle host.
- **`bootstrap -d latest` is the LOCAL build, not the published image.**
  Without `--from-r2` it installs `cache/output/<profile>/latest.txt` - on
  2026-10-01 a month-old 20260821 build (shani-deploy 62) while R2's
  latest was 20260925 (87). Overlaying current units onto it failed
  mark-boot-success (it calls a script that image predates). To test what
  users run: `bootstrap -p <p> -d latest --from-r2`; check with
  `enter <slot> cat /etc/shani-version`.
- **R2 sidecars are re-fetched every time (fixed 2026-10-01).** R2 downloads
  share `cache/output/<p>/<date>/` with local builds, and `_r2_get` skips
  files that exist: a local build's `.sha256` was trusted forever, so the
  real image failed its check and was deleted on every run.

- **A container's `swapon` is the host's.** install.sh / shani-deploy swap
  on a test disk's swapfile inside the container, i.e. on the host kernel;
  deleted images then stayed allocated (3 found, 31 GB). `_release_test_swap`
  (disk.sh) turns them off before loops are detached and after every
  command — keep it when touching teardown. Check: `cat /proc/swaps` lists
  only the host's own swap. (2026-09-25)
- **Console on a firmware-booted install:** `iso-install --boot-only
  --console-exec=CMD [--console-put=LOCAL:REMOTE]` runs as root in systemd's
  debug shell on a virtio console (hvc0).
  **It is also the only way to run a command against the image's OWN kernel, and
  that is what proved the new audit rules load (2026-10-10).** nspawn cannot: it
  shares this host's kernel, and this environment refuses every audit netlink
  request from it (measured with `--userns=host` and real uid 0 - still EPERM), so
  `config-validators`' `audit-rules-loaded` SKIPs there by design. A VM boots the
  image's kernel, where audit is independent of the host: the proof ran inside a
  guest on **`7.2.6-arch2-1`** with **auditd active** and loaded **64 of 64** rules,
  plus both controls. Harness-side pieces: `boot-probes/audit-boot-proof.sh` and the
  digest-pinned snapshot in `tests/fixtures/` - the snapshot is a copy because
  shani-settings is not in run_in_container.sh's sibling-mount loop, so
  `--console-put` otherwise cannot reach it, and the recorded sha256 keeps a stale
  snapshot detectable instead of silent. The script was dry-run against a stub
  kernel in both directions before the boot (a kernel refusing the capset rules
  made it report `FAIL 62 of 64`), so the boot was confirming a check already known
  to discriminate. **Two flag traps:** this boot takes `--iso=` only to satisfy the
  arg parser - the fetch is in the non-`--boot-only` branch, so `--iso=iso-latest`
  downloads nothing - and `--timeout`/`--settle` are slot-test flags here, so the
  boot's own is `--boot-timeout=`. Not a second serial port (OVMF
  stopped at the boot menu); not a login (the ISO installer creates no
  user, `skip_user`). `--expect-tpm-unlock` fails a boot that asks for the
  passphrase. Used to verify TPM2 enroll → prompt-free boot → remove.
- **LUKS on the serial console is plymouth's prompt:** type one key at a
  time (a burst lost all but 2 characters). The kernel prints
  "Kernel **c**ommand line:" (lower-case c) — the slot check matches it
  case-insensitively.

- **The shim was never applied until 2026-09-24 — FIXED.** After the split,
  `shani-install-media/test-env/test.sh` was still the old 3544-line harness
  and `run_in_container.sh` never mounted this repo, so every `build.sh test`
  ran the pre-split code: `status`/`suite`/`slot-test`/`app` didn't exist
  there (`status` printed usage), and this session's harness fixes that only
  live here (pacstrap extra packages, no `rm -rf` across live mounts) weren't
  running. The staged shim, runner and README are now applied; verified by
  `build.sh test status` running from `/opt/shani-testbed` in the builder
  container, and `slot-test blue fresh-user` booting a real slot. The same
  staged runner restores the pinned GitHub/SourceForge SSH host keys (checked
  against the live servers' keys on 2026-09-24: all 6 match). This repo got
  its git history and GitHub remote the same day.
- **Slot overlays were corrupted by the runner and never reset; one disk
  instead of three — FIXED (2026-09-24).** `test-env/disk` was 144 GB:
  `nspawn-overlay-blue/upper` held 121 GB, of which 107 GB was one
  `var/log/cups/error_log`. Cause: `run_in_container.sh`'s post-run `chown -R
  <host user> test-env/disk` also recursed into the overlay upper layers, so
  all 331,467 copied-up slot files were owned by the host user, with setuid
  stripped (`sudo`, `dbus-daemon-launch-helper`; `/etc/shadow` user-owned);
  cupsd rejected its "insecure" dbus notifier in an endless retry loop.
  Every slot test since that chown ran on a broken permission model. And
  nothing reset the overlays on re-bootstrap, so `/usr` copies from 09-17
  (13 GB) shadowed newer slots. Fixed: the chown skips `nspawn-overlay-*`;
  `install` resets both overlays (`_reset_slot_overlays`). Verified: suite
  PASSED, both upper layers root-only, disk/ 14 GB. The never-bootable
  `root.img`/`esp.img` pair is removed; `_mount_root` attaches install.img
  (it called `_ensure_disk_attached`, which only worked because the
  install path's by-label links made it return early).
- **`desktop` supports Plasma; `bootstrap --from-r2`; `--local-pkg` (2026-09-24).**
  Only gnome had ever been built locally, so no other profile could be
  bootstrapped; `--from-r2` installs a published, SHA-256+GPG-verified
  release from R2 (first Plasma slot bootstrapped this way). rclone is used
  only for the pointer fallback: a multi-thread object download can't
  resume, and one stalled stream crawled at ~13 KB/s for the last 55 MB of
  3.1 GB (default 5-min idle timeout; its stats print below the default log
  level, so it looked hung). Plasma `desktop` findings, confirmed live, so
  nobody re-derives them:
  - **KWin's `org.kde.KWin.ScreenShot2` does not work on a headless output.**
    `spectacle -b` blocked for 13+ min; a direct Gio call got `NoAuthorized`
    (only executables whose .desktop declares the interface may call it;
    `KWIN_SCREENSHOT_NO_PERMISSION_CHECKS=1` lifts that), then `Cancelled`
    for every capture under QPainter, and never returned under OpenGL even
    with forced damage. Hence: kwin nested on an X11 display, X-side
    `import`. Never call an unbounded screenshot command.
  - **The fresh user needs the render node's group** (in the slot the host's
    `render` gid maps to `input`); without it kwin dies silently. kwin is
    silent on success, so an empty log proves nothing.
  - **Plasma's first-login theme comes from `startplasma`**, not plasmashell:
    without `plasma-apply-lookandfeel` + kdedefaults first in
    XDG_CONFIG_DIRS the session is stock Breeze.
  - kded's bluedevil module re-activates `org.bluez.obex` in a loop without
    bluetoothd (14k activations in ~2 min) - disabled for the test user.
  - Image findings, not harness bugs: published plasma 20260922
    (shani-desktop-plasma 1.0-35) shows the stock wallpaper (`[Wallpaper]
    Image=file://...png` instead of a package name) and a light panel;
    1.0-36 via `--local-pkg` shows the full Saturn desktop. R2 has no
    `flatpakfs.zst` for plasma, so its flatpak dock launchers are blank.
    `xdg-desktop-portal-gtk` aborts with "Settings schema
    'org.appmenu.gtk-module' is not installed" in the session - not yet
    investigated.
- **`suite` always exited 1 and truncated its summary — FIXED
  (2026-09-24).** `json+="$([[ $i -gt 0 ]] && echo ,)..."` in the summary
  loop returns 1 on the first row and `set -Eeuo pipefail` killed the
  harness there: one summary line, no JSON, no `suite PASSED/FAILED`, exit 1
  even when every step passed. Regression test: `tests/suite-summary.sh`
  (the real `cmd_suite` with stubbed steps; the old line fails 4/9 checks,
  the fix passes 9/9); confirmed live by a full passing suite.
- **A slot overlay left mounted pinned that slot during the next command —
  FIXED (2026-09-24).** `_enter_prep` only unmounted a stale overlay of the
  slot being entered, so the suite's `upgrade` (in @blue) left @blue's
  overlay mounted and `rollback` (in @green) deleted the old @blue while
  the harness still held it as lowerdir: shani-deploy's `subvolume sync`
  sat out its full 900 s timeout (rollback 925 s). Now both slots' overlays
  are unmounted before entering either (a real machine never has the
  non-booted slot mounted). That alone did not cure it: the real pin was
  `/mnt` in the builder namespace, where install.sh/configure.sh mount the
  top level and then @blue and the harness never released them (a real
  install reboots). `cmd_configure` now detaches `/mnt` after configure.sh;
  the suite's rollback went from 915 s (sync timeout) to 19 s.
- **`fresh-user` fails on images built before 2026-09-24 — expected.** It
  reports the tools, `/etc/tmux.conf`, the Nerd Font and the greeting that
  the new `shani-settings`/`shani-tools-extra`/`shani-fonts` add, and the
  dead keys (gnome-terminal/gedit/file-roller, wrong-case file chooser) that
  the new `shani-desktop-gnome` removes. It should pass once those packages
  are built and an image is rebuilt; if it doesn't, that's a real regression.

- **`usage` executed commands — FIXED (2026-09-23).** The usage text was an
  unquoted heredoc full of `backticked` names, so bash ran them as command
  substitutions: every mistyped command (and `help`) ran `pacstrap`, `ca`
  and **`gnome-shell --headless`** on the host. Found by running the shim on
  the host (libmutter output appeared in the help text). Now a quoted
  heredoc with `@PROG@` substituted by sed; re-run shows 0 executed commands.
  Keep every heredoc that contains backticks quoted.

- **`shani-install-media`'s shim needs this checkout next to it** (or
  `SHANI_TESTBED`): it is `github.com/shani8dev/shani-testbed` (created and
  first pushed 2026-09-24), cloned beside shani-install-media.
- **Native-Wayland input injection is not supported** by `app` (no
  virtual-pointer compositor in the image); apps run on X11 backends. Real
  Wayland-only apps can only be screenshotted via `desktop`.
- **`gui`'s full desktop click/type flow is still unverified end to end**
  (see shani-install-media AGENTS.md, "Fully-automated GUI test harness").
  The shared QMP client (`lib/qmp_client.py`) is verified against a real
  QEMU 8.2 QMP socket (screendump, click scaling `(400,300) → abs(10240,12288)`
  on 1280×800, key, type, move, error paths).
- **`root.img`/`esp.img`** (the `disk` command) only feed `qemu`/`gui`'s
  PXE-bound fallback and `iso`'s optional blank target. Proposal (not done):
  make `install.img` the single disk and boot ISOs via `vmspawn`.

- **Chronoa has no testbed coverage yet — ADDED (2026-09-27).** `lib/chronoa.sh`
  is a Chronoa **source** overlay (`--local-src-chronoa=<dir>`, also
  `SHANIOS_TEST_CHRONOA_SRC=<dir>`) accepted by `app`, `slot-test`, `enter`,
  `probe` and `desktop`; it overlays a checkout's `usr/bin` launchers, the
  Python package and the gsettings schema, recompiles the schema in place, and
  reverts on the next run like `--local-src`. `slot-tests/chronoa-senses.sh` is
  the acceptance test for the senses layer, and `tests/chronoa-overlay.sh` is
  the fast host self-test of the overlay itself. Verified live against a real
  booted slot: 15/15 checks pass, including real tesseract OCR over a real
  generated PNG. See README.md, "Testing an unpackaged app: `--local-src-chronoa`".

  Two harness bugs this work found and fixed, both real and both confirmed in
  the slot before fixing:

  - **`slot-test` accepted no `--local-pkg`.** Every other slot-booting
    command (`app`, `desktop`, `enter`) parses it; `cmd_slot_test`'s arg loop
    fell through to `--*) die`, so the tesseract stack could never be got into
    a booted slot. Wired onto `SHANIOS_TEST_LOCAL_PKGS` so `_enter_prep`
    applies it through the same path as everything else.
  - **A slot-test has no session D-Bus, so gsettings writes silently no-op.**
    `_ensure_dbus` starts only a SYSTEM bus for nspawn itself, and dconf is a
    session-bus service, so `shani-chronoa-sense enable <sense>` printed
    "ocr-sense-enabled = true (enabled)" and then failed to commit — the same
    `run` the test had just "enabled" was refused with exit 4, so the
    PASS/FAIL pair could not both be green in any environment. Fixed by
    running each slot-test inside `dbus-run-session`, the same mechanism
    `desktop` already uses for exactly this reason. Confirmed live: before the
    fix `enable ocr` → `gsettings get` → `false` → `run ocr` → exit 4; after,
    `true` → `ok: true`.

  Two findings about `shani-chronoa` itself, reported here rather than patched
  (this harness does not modify that repo):

  - **`shani-pkgbuilds/shani-chronoa/PKGBUILD` declares neither `tesseract`
    nor `tesseract-data-eng`**, so no published image ships tesseract and the
    ocr sense is unusable as packaged. `shani-install-media/image_profiles/*/
    Packages-Desktop` does pin `tesseract-data-eng`, so a freshly built image
    gets the data but not the binary — both halves are needed. Supply them for
    a test with `--local-pkg=...` (the recorded evidence used
    `tesseract-5.5.3-1`, `tesseract-data-eng-2:4.1.0-5`,
    `tesseract-data-osd-2:4.1.0-5` and `leptonica-1.87.0-2` from the pacman
    cache).
  - **`shani-chronoa-sense percepts` has no `--durable-file` flag** (only
    `--json`). It is a `run`/`forget` option, not a percepts one — the
    slot-test asserted it and reported a harness defect. `--durable-file` on a
    `run memory` is also a known no-op (the memory sense holds its own store),
    which chronoa's own `AGENTS.md` records; the slot-test deliberately does
    not assert that as expected behaviour.

  **`run_in_container.sh` DOES mount the chronoa checkout** — at `/opt/shani-chronoa:ro`.
  This line used to say the opposite, and the hand-rolled `docker run` block below
  existed only because of that false claim. `run_in_container.sh:316` loops over
  `shani-cassini shani-chronoa shani-backup shani-docs shani-blog shani-website
  shani-wiki` and bind-mounts each sibling that exists, so the plain invocation is
  all you need:

  ```bash
  cd ../shani-install-media
  SHANIOS_NO_PULL=1 ./run_in_container.sh build.sh test slot-test blue chronoa-speech \
    --local-src-chronoa=/opt/shani-chronoa --timeout=300 --settle=10
  ```

  Verified 2026-10-01: **11 pass, 0 fail** on `@blue`. If you do drive the container
  yourself, `SHANIOS_TEST_CHRONOA_SRC=<dir>` still works and is equivalent.

  ### `chronoa-singing`: the label has to be earned, and proved able to go red

  `slot-tests/chronoa-singing.sh` had a stage named *"a sung line in a soothing
  voice"* that sang a line, printed PASS, and never touched `voice_style` at
  all — the label described an effect the output did not have. The stage now
  applies the `soothing` preset (`equalizer 180 1.0q +2.16`,
  `equalizer 3500 1.0q -1.20`) to the sung WAV and **measures** it with a
  Goertzel filter at those two frequencies (no numpy on the image, and a
  two-band EQ needs no FFT). Two changes came with it, both found by running:

  - **The gate under-implemented its own comment.** The comment promised a skip
    unless kokoro, consent *and* a transposer were all present; the code checked
    only the first two, so the stage could report singing on an image where
    per-note pitch was impossible. All three are checked now, and the tone stage
    skips on a missing transposer rather than reporting *"per-syllable pitch did
    not move as the plan says"* — a confident wrong answer, since the plan was
    never attempted.
  - **An empty style is a regression, not a limitation.** If `soothing` resolves
    but asks for nothing, the stage says FAIL, not SKIP: a SKIP would be the
    absence-shaped green this repo keeps being bitten by, printing the same line
    for a slot with no style and for a slot whose style silently stopped
    applying.

  The stage carries its own negative control in-band: the same measurement is
  re-run with the **opposite** preset (`bright`, +2.56 dB at 3500 Hz) and has to
  move 3500 Hz the other way. Without it, "the bands moved" could just mean SoX
  ran.

  Verified live on `@blue` (`shanios-20260925-gnome`, Chronoa overlaid, kokoro +
  soundstretch + sox present): **4 pass, 0 fail**, with
  `low180=1.28x high3500=0.87x control3500=1.40x` — the same class of numbers the
  presets ask for.

  `tests/chronoa-singing-results.sh` proves those assertions can fail, against a
  stubbed slot with the *real* package on `PYTHONPATH` (24 pass, 0 fail). It is
  the second half of `chronoa-speech-results.sh`'s argument: a pass proves the
  check ran, not that it can say no. Scenarios: a pass-through sox and an
  exit-0-but-writes-nothing sox both go red; the control goes red with them; no
  kokoro, consent off and no transposer each SKIP naming their own cause and emit
  no FAIL (so `cmd_slot_test`'s `pass == 0` rule cannot fire on a stock image);
  and a doctored `voice_style` with a neutralised `soothing` FAILS. Consent is
  read through a **real compiled GSettings schema** (the checkout's own XML with
  one default flipped), not a gsettings stub.

  Two things about writing it, both worth not re-deriving:

  - **sox is stubbed, and the stub has to be faithful in a way that is easy to
    get wrong.** The `equalizer` stub is a forward FFT, a Gaussian band gain of
    width f0/Q, and an inverse FFT. It was a biquad first, written from the
    cookbook, and it produced **−39 dB at 30 Hz** for a "peaking" EQ at 180 Hz —
    a high-pass. The stage then reported the soothing style as ineffective at
    180 Hz: true of the stub, false of the product. It also has to preserve
    *duration* (resample **plus** overlap-add time-stretch), because the tone
    stage measures each note at the time it was asked for and a shortening stub
    reads the last note of a rising run as −19 semitones against a +6 plan.
  - **A missing tool in the harness reads exactly like a broken product.** The
    first version's `TOOLS` list omitted `tail`, which the slot-test pipes its
    stage output through, and every stage reported an empty verdict and four
    FAILs that had nothing to do with the stub under test. Same family as the
    `usage` heredoc that once ran `pacstrap` on the host.

  ### Two harness-rot failures found by the self-test on 2026-10-02 — FIXED

  `tests/chronoa-speech-results.sh` (the file whose whole job is proving
  `slot-tests/chronoa-speech.sh` can fail) went red at **76 pass, 4 fail**.
  Neither failure was a Chronoa defect; both were the harness asserting
  against literals that upstream had legitimately moved on from, which is the
  same rot as the hardcoded sense count in `chronoa-senses.sh`.

  - **`shani_chronoa/app.py` became the package `shani_chronoa/app/`**
    (`application.py` inside it). The slot-test still grepped
    `${CHRONOA_LIB}/shani_chronoa/app.py` for the STT warning string, so it
    reported the string **ABSENT on a checkout that still contained it** — a
    harness bug wearing a product bug's clothes, and the most expensive kind
    to debug because every layer above it reads as a Chronoa regression. It
    now resolves the module with `importlib.util.find_spec` and searches the
    package directory (`submodule_search_locations`, since a package's
    `origin` is only its `__init__.py` — searching that alone is the same bug
    one level down). `find_spec` rather than an import, because importing
    `shani_chronoa.app` needs PyGObject, which is why `app-imports-clean` is
    in `HOST_ONLY` in the first place. **The pacman `-Qql` stub was updated
    to the real layout too** — it was advertising a fictional `app.py`, which
    is what let the hardcoded path look right in the self-test and be wrong in
    a real slot.
  - **The espeak-ng stub assertion pinned the whole argv literal**
    (`espeak-ng --stdin -v en-us -w`). Upstream `tts.py` added the female
    voice variant and the rate flag, so the real call is
    `espeak-ng --stdin -v en-us+f3 -s 175 -w <out>` and the pinned literal
    reported "the stub was never invoked" about a stub that had just run.
    Asserted by **shape** now (`--stdin`, a `-v` voice, `-w` out), which is
    what the WAV assertions actually depend on and survives a voice or rate
    change.

  **Both fixes were run against their controls, not just observed passing.**
  Reintroducing the hardcoded path turns the new guard red *and names the
  line* (`426: app_src="${CHRONOA_LIB}/shani_chronoa/app.py"`) while the STT
  check itself goes red again; restoring the pinned espeak literal reproduces
  its failure with the true argv printed in the reason. Against a doctored
  copy of the package with the warning string genuinely removed, the resolved
  location correctly yields no match — so the assertion is not a rubber stamp.

  Three permanent checks were added to the self-test for the class itself, not
  just this instance: **no `CHRONOA_LIB}/shani_chronoa/<file>.py` literal may
  appear in the slot-test** (resolve it with `find_spec` or `pacq -Qql`);
  `find_spec` must resolve `shani_chronoa.app` to something real on the
  current checkout; and the warning string must actually be present where it
  says the module lives. The second and third are the control for the first —
  without them, a slot-test that resolved nothing at all would satisfy it.
  Suite **83/83** with them; the whole floor (`run-app-actions` 30/30,
  `run-web-client` 95/95, `run-chronoa-ui` 12/12, `gate-flow`,
  `iso-install-runner`, `serve-port-guard`, `suite-summary`, `chronoa-overlay`
  9/9, `update-check`) green.

  **The generalisable lesson, and it is the second time this repo has paid
  it:** a check that names a *file* inside a package its neighbours refactor
  will fail as a false product bug, and a check that pins a *whole command
  line* will fail when a flag is added. Resolve by import system or package
  manager, and assert on the shape of an interface rather than its exact text.
  Neither failure was loud in the way this repo's rules care about — both
  reported confident, specific, wrong verdicts.

  ### Running it for real (verified 2026-09-27: 15 pass, 0 fail)

  `run_in_container.sh` has no flag for the extra mount and no flag for
  tesseract, so the passing run drives the same container itself. This is
  the whole invocation; only the two `-v` lines and the `--local-pkg` set
  are specific to chronoa, the rest mirrors `run_in_container.sh` verbatim:

  ```bash
  cd ../shani-install-media
  PKG=/var/cache/pacman/pkg
  docker run --rm --privileged --network=host --cgroupns=host \
    --tmpfs /tmp --tmpfs /run/lock --tmpfs /run \
    --cap-add SYS_ADMIN --security-opt apparmor:unconfined \
    --security-opt seccomp:unconfined \
    -v /sys/fs/cgroup:/sys/fs/cgroup -v /lib/modules:/lib/modules:ro -v /dev:/dev \
    -v "$PWD:/home/builduser/build" \
    -v "$PWD/cache/pacman_cache:/var/cache/pacman" \
    -v ../shani-testbed:/opt/shani-testbed:ro \
    -v ../shani-pkgbuilds:/opt/shani-pkgbuilds:ro \
    -v ../shani-chronoa:/opt/shani-chronoa:ro \
    -e SHANIOS_TEST_CHRONOA_SRC=/opt/shani-chronoa -e SHANIOS_NO_PULL=1 \
    -w /home/builduser/build shrinivasvkumbhar/shani-builder:latest \
    bash -c '/opt/shani-testbed/testbed slot-test blue chronoa-senses \
      --local-src-chronoa=/opt/shani-chronoa \
      --local-pkg='"$PKG"'/tesseract-5.5.3-1-x86_64.pkg.tar.zst \
      --local-pkg='"$PKG"'/tesseract-data-eng-2:4.1.0-5-any.pkg.tar.zst \
      --local-pkg='"$PKG"'/leptonica-1.87.0-2-x86_64.pkg.tar.zst \
      --timeout=300 --settle=10'
  ```

  Three things this run proved that a passing assertion alone would not:

  - **Without `--local-pkg` the test fails 4 assertions, and the failure is
    the finding, not a broken test.** tesseract is genuinely absent from the
    image; the test names both causes rather than skipping. Supplying the
    three packages turns those 4 into passes. That is the difference between
    "the ocr sense has unit tests" and "the ocr sense reads a real PNG".
  - **The consent refusal is real, not simulated.** `run ocr` with the key
    off exits 4 and says `refusing to run sense 'ocr': the ocr sense is
    turned off` — the negative control runs *before* the positive one, which
    is what makes the positive result mean anything.
  - **The overlay's schema step is verified through the running system.**
    All five `*-sense-enabled` keys are read back out of
    `GSETTINGS_SCHEMA_DIR` in the booted slot, not out of the XML — the
    failure mode where `glib-compile-schemas` exits 0 having written nothing
    is invisible otherwise.

  Without tesseract the 4 failures are `tesseract-binary-present`,
  `tesseract-eng-data`, `ocr-text-recognized` and `ocr-word-boxes`. Note
  `ocr-negative-control` passes *vacuously* in that state — both images
  return the same "not installed" error, so the first string's tokens are
  trivially absent. Do not read that pass as evidence the control works; it
  only means something once tesseract is present.

### `chronoa-driver-tools`: a capture that measured nothing must not print a verdict (2026-10-10)

Added with the Chronoa driver-development skills, because their design rests on
facts about this platform that had only been read out of the image *matrices*.
**A matrix is a package list.** It cannot tell you whether
`/sys/kernel/security/lockdown` exists or what it reads, whether the SecureBoot
efivar is readable, what `/var` is mounted as, or who owns `/dev/i2c-*` — and
those are exactly the facts `driver_status` turns on. The lockdown one is the
sharpest: it reads `[none] integrity confidentiality`, the enforced mode is the
**bracketed** token, and a parser that read the whole line called an unlocked
machine "locked down". Measured on a dev box; asserted here on the real image.

**Three states everywhere, and the third one is the lesson.** The presence
checks were first written `present() { [[ ! -f "$WORK/have-$1.absent" ]]; }`,
which is **true when nothing was measured at all** — so an emptied capture
directory produced **11 PASSes**, in the file whose entire job is reporting
what is on an image. `tests/chronoa-driver-tools-results.sh`'s empty-capture
scenario found it, then found two more: a FAIL for "we did not look" is the same
confident wrong verdict as a PASS for it. Every check now distinguishes
*measured-present*, *measured-absent*, and *not measured*, and only the second
may assert.

**The self-test's own assertion was wrong twice before it was right.** It first
demanded **zero** RESULT lines for an unmeasured capture; the honest answer is
one SKIP per assertion, each naming what it did not measure. And its
toolchain-present scenario re-created `have-gcc.absent` right after writing the
presence file, so the slot-test correctly kept reporting "not on this image" and
the fixture failed for its own reason — the shape this file already records for
the espeak argv and the hardcoded module path, in a third place.

Four of its eight scenarios are doctored captures of **the real defects and the
real environment** this work hit: lockdown read without its bracket, an image
that *does* have a toolchain (where `driver_status`'s refusal is the stale
claim), kmod's `insmod` missing, and a world-writable `/dev/i2c` node. The
toolchain scenario is the one worth keeping — it is the only thing that notices
when the "no compiler on any desktop profile" claim in shani-chronoa's own
AGENTS.md goes stale.

**22 host checks, no slot and no docker. 3 mutations confirmed to fail:**
`present()` back to its broken form, the bracket requirement dropped, and the
kmod-absence FAIL neutered. Floor unaffected: `bash -n` over every
`testbed`/`lib/*.sh`/`slot-tests/*.sh`/`tests/*.sh` file, `py_compile` clean, and
`chronoa-cli-formats-results.sh` still 15/15.

Not yet run on a real slot — that needs `slot-test blue chronoa-driver-tools`
on a bootstrapped image, and the SecureBoot-efivar line is the measurement worth
having: it settles, on a root slot, the fact a desktop user cannot read and
`driver_status` therefore reports as UNKNOWN rather than guessing.

### Run for real on `@blue` (2026-10-10): 13 pass, 0 fail, rc=0 — and it found two more of mine

`slot-test blue chronoa-driver-tools` on a bootstrapped slot. The claims it
settles come out of the image's own pacman database, not a matrix: **no
`linux-headers` package**, no gcc/make/dkms, `kmod` present, image kernel
`7.2.6.arch2-1`, `fusermount3` + `/dev/fuse` + one real `fusectl` mount, and
`v4l2-ctl` exiting 0 with zero devices.

**`uname -r` in a slot is the HOST's kernel, and it bit the check itself.**
Measured: the slot ran `7.0.0-38-generic` while the image's own kernel is
`7.2.6.arch2-1` — `systemd-nspawn` shares the host kernel, which this file
already records for `audit-rules-loaded`. So `kernel-build-tree` was reporting
the *development machine's* headers while claiming to report the image's: a fact
about the wrong machine wearing the right clothes, and it read as a clean PASS.
The check now reads the image's kernel from pacman and prints a
`kernel-boot-source` line naming which kernel every `uname`-derived fact
describes. **Generalises: any `uname`-derived fact in a slot test describes the
host, and a check that does not say so is reporting the wrong machine.**

**Then the printed output exposed a second one.** pacman says
`7.2.6.arch2-1`; a booted kernel says `7.2.6-arch2-1`, because Arch's pkgver `.`
becomes `-` in `KERNELRELEASE`. Compared literally they do not match, so a boot
running the image's own kernel would read as a *host* kernel — attaching the
"this is your dev machine" caveat to a real boot and hiding a real build tree.
Both sides are compared with separators folded away, and the printed pair is
itself a test case. **Reading what a run printed, rather than only that it
passed, is what found this.**

**A third shape worth keeping: the decision had to become a function.** The
host-vs-image comparison was inline in the capture phase, and a mutation of it
survived the self-test completely — the replay path reads a doctored
`kernelsource` file and never executes the capture code, so no assertion over
RESULT lines could ever cover it. Extracted as `kernel_source()`, the mutation
fails 1 check, and the "unknown version must not claim a match" direction fails
2. **30 host checks, 5 mutations confirmed to fail** (the three earlier ones plus
these two).

`/usr/lib/modules` is writable in a slot — that is the overlay, not the real
blue/green layout — so the line reports both rather than appearing to contradict
the read-only claim. And two SKIPs are honest and environmental: no
`/sys/kernel/security/lockdown` and no SecureBoot efivar under nspawn. **The
SecureBoot one is the fact worth having** and nspawn cannot settle it; it needs
a `vmspawn`/`iso-install` boot of the image's own kernel.

### `chronoa-driver-skills` on the real slot: 16 pass, 0 fail — and a product bug the first run could not see (2026-10-10, later)

Same slot-test, re-run after `chronoa-driver-skills-results.sh` found that **two
of the six original assertions could not distinguish the refusals they claimed to
separate**, and after driving the five skills end to end on a dev box with a real
toolchain exposed a defect the slot had no way to surface.

**The defect: `verification` reads ONE `POST_CONDITION` per module**, so
`driver_scaffold` and `driver_status` inherited `driver_dev`'s `.ko` freshness
check. The scaffold replied *"Scaffolded the module 'probe' ... (VERIFICATION
FAILED: no .ko file is in ...)"* about a call whose own last line is *"This is
source, not a built module."* — a correct action reported as a failed one, on the
one machine class where the build path actually runs. The fix is the tool name
`verification._call` already passes to any two-argument check.

`driver-scaffold-is-not-verified-as-a-build` is the new assertion, and two of my
own bugs while writing it are worth the space because both looked like product
failures:

- **The mutation does nothing unless the scaffold call carries a `path`.** The
  first version drove the pathless `driver_scaffold({"name": "probe"})` from the
  clobber check; a post-condition that cannot resolve the directory answers
  `None` => UNVERIFIED, so the assertion passed against the mutated product. Same
  shape as the empty-capture scenario in `chronoa-driver-tools-results`: **a
  check driven by a call the check cannot see is a check that cannot fail.**
- **`d` was used before it was defined** when I moved the `path=` argument up,
  which killed every RESULT line after it — 9 pass / 13 fail reading exactly like
  thirteen broken assertions and being one Python `NameError`. Extracting the
  heredoc body and `compile()`-ing it before the run is what told the two apart
  in seconds, and is worth doing before any edit to a slot-test's python body.

**The SKIP that was not an SKIP.** `device-i2c-denylist-is-its-own-refusal` had
reported SKIP with *"could not grant i2c-write-enabled in this slot"* since it was
written. The cause was **a method that does not exist**: the check called
`cfg.set_bool(...)`, `ChronoaConfig`'s setter is `set(key, "true")`, and the bare
`except Exception` turned the resulting `AttributeError` into a sentence about the
environment. A SKIP whose cause is invented is worse than one that fails, because
nothing sends you to look.

Fixing it exposed the real reason the grant could not persist, and it is
environmental rather than a product defect: **`dbus-run-session`'s private bus has
no activatable `ca.desrt.dconf`**, so both `ChronoaConfig.set()` and the
`gsettings set` CLI return rc=0, read back `true` **in the writing process**, and
leave nothing on disk — a child reads `false`. That is this file's own *"gsettings
writes silently no-op"* failure reached from the opposite direction: the parent
sees it and the child cannot. It matters here more than anywhere else in the
suite because **every gated skill runs in a sandboxed child**, so a grant that
does not persist is indistinguishable from one never made — and the denylist, the
guard that stops an EEPROM's calibration being erased, stayed unreachable through
the skill on the one platform that matters.

**`GSETTINGS_BACKEND=keyfile` is what closes it**: both writers then put the
value in a real file, which `sandbox/executor.py:741/743` carries to the child
along with `XDG_CONFIG_HOME`. With it the three unreachable branches run for real
— the denylist's own refusal, the gate actually opening, and the write crossing a
process boundary, each verified against the file on disk.

**And the trap that cost two runs, worth knowing before anyone debugs with
`gsettings`:** the two keyfile backends write **different group names into the
same file**. `ChronoaConfig`'s explicit backend writes `[org.shani.chronoa]`; the
default backend the CLI uses writes `[org/shani/chronoa]`. So **`gsettings get`
reports `false` for a value the app wrote as `true`** — the switch says on, the
skill refuses, and the CLI insists it is off. The first version of the crossing
check used the CLI as its second process, measured "parent true, child false", and
spent two runs on a bug that was a property of the reader. The second process has
to read through the backend the skill uses.

**24 host checks, 5 mutations confirmed to fail**, including the new control (e):
a gate that refuses *when granted* must fail the denylist check — which (d), the
ungating mutation, cannot cover, because it opens the gate unconditionally and
leaves that check green. **A mutation that leaves a check green is not a control
for it.** No control is offered for the process-crossing check and that is stated
rather than papered over: its failure mode is environmental and `mutate` here can
only reach `skills/`. What it has instead is the observed red, quoted in the file.

On `@blue`: **19 pass, 0 fail, rc=0** — no SKIP anywhere, the denylist's own
refusal read through the real dispatch path for the first time.

### The branch nobody had run: consent ON, toolchain absent (2026-10-10, later still)

`driver-build-gated` proved the key-**off** path. The branch a person who flips
the switch in Settings takes — gate open, toolchain check reached, refusal naming
`base-devel` and `linux-headers` — had **never executed anywhere**. It is the only
place the missing-toolchain branch of `_run_build` runs, and it is the code that
runs on no other distribution.

Two things decided where the check could go, both of which would have made it
assert the wrong sentence:

- **It has to be after the scaffold.** `_run_build` answers *"the .c does not
  exist"* before it ever reaches the toolchain, so a check driven in section 4
  asserts that sentence instead of the one it is about.
- **It cannot demand PASS on both machines.** This box has gcc, make and a kernel
  build tree, so it builds rather than refusing. Demanding green everywhere would
  make the assertion a rubber stamp on whichever machine ignored it, so it is
  asserted as **machine-tracking** — red here, green on the slot where the packages
  are genuinely absent, exactly as `driver-status-refuses-here` already is. **A
  check that passes everywhere is not evidence of the thing it names; it is
  evidence the check has no opinion.**

Control (f) is a build gate stuck shut, which makes the check fail by *consent*
even with the grant made — the switch silently doing nothing. (d) and (e) cannot
reach it: **a mutation aimed at a different gate leaves a check green, which is
the same as having no control for it.**

**26 host checks, 6 mutations confirmed to fail.** On `@blue`: **20 pass, 0
fail, rc=0**, with *"PASS (gate open: refuses naming both packages)"* — that
branch's first-ever execution on the platform it ships to.

### Two flag traps in `iso-install --boot-only --console-exec`, both hit on the first try (2026-10-10)

Running a command against the **image's own kernel** is the only way to measure
anything `uname`-derived in a slot (nspawn shares the host kernel — see the
`chronoa-driver-tools` entry above), so this is the invocation, with the two
things that cost a run each:

```bash
cd ../shani-install-media
SHANIOS_NO_PULL=1 ./run_in_container.sh build.sh test iso-install -p gnome \
  --boot-only --iso=iso-latest \
  --console-put=/opt/shani-testbed/boot-probes/driver-boot-facts.sh:/tmp/driver-facts.sh \
  --console-exec="bash /tmp/driver-facts.sh" --boot-timeout=900
```

- **`-p <profile>` is required even for `--boot-only`.** The first attempt left it
  off and got the usage line and a non-zero exit. `--iso=` is still only there to
  satisfy the parser (the fetch lives in the non-`--boot-only` branch, so
  `--iso=iso-latest` downloads nothing) — recorded here because both flags read as
  optional for a boot that installs nothing.
- **`--console-put` resolves its SOURCE inside the builder container.** Its
  `/tmp` is a `--tmpfs /tmp`, so a host path under `/tmp` does not exist in there
  and the run died with `console-put: no /tmp/...` and **rc=95 — after the boot
  had already succeeded**. `/opt/shani-testbed/...` is mounted read-only and is
  the path to use. The failure mode is expensive: the guest had booted (126 s)
  and the error names a file the caller can plainly see on the host.

An installed boot reaches `login:` in **126 s** under TCG on this host, so this is
a minutes-long measurement rather than an afternoon. `--boot-timeout=`, not
`--timeout` — the latter is the slot-test flag.

`boot-probes/driver-boot-facts.sh` is the measurement itself, kept in the harness
rather than a scratchpad for the reason above. It prints `DRIVERFACT key=value`
lines so the parser matches on a **key**: pinning prose is the trap this file
already records for the espeak argv and the hardcoded module path, and a
measurement whose output format is a sentence cannot be asserted on safely.

### `driver-boot-verify`: a claim written down is a claim that rots silently (2026-10-10)

`boot-probes/driver-boot-facts.sh` measures the driver environment inside a firmware
boot. **Measuring is not checking** — so this pair of files closes the loop:
`boot-probes/driver-boot-verify.sh` turns the `DRIVERFACT key=value` stream into
PASS/FAIL/SKIP, and `tests/driver-boot-verify-results.sh` proves it can say no
before any boot is trusted to say yes.

That ordering is `boot-probes/audit-boot-proof.sh`'s practice restated: the audit script
was dry-run against a stub kernel in both directions first, so the boot was
confirming a check already known to discriminate. **A checker whose first ever
run is a real boot has not been shown it can say no** — and this one exists to
police claims already written down, so a checker that only ever says PASS is
worse than none: it reads as the platform still being measured when nothing is.

**Every verdict is about the DOCUMENTED claim, not about the machine.** A future
image may legitimately gain `linux-headers`; when it does this reports FAIL and
says the refusal in `driver_status` has become a lie by omission. That is the
whole point: eight of its nine checks are staleness detectors.

**Three defects of mine, found by the self-test rather than by reading:**

- **`grep -qE '^-rw'` could never match a device node.** A node's mode is
  `crw-rw----+`, so it begins `crw-`, not `rw-` — the check existed only in the
  source, the same shape as the EEPROM denylist in shani-chronoa's own
  `user_driver`. It now asks the actual question: the others-READ bit, index 7 of
  the mode field.
- **That fix was then off by two.** Index 9 is the others-EXECUTE bit, so
  `crw-rw-rw-` still read as *not* world-readable and the doctored stream still
  passed. Found by the same self-test, immediately after the fix.
- **`kernel_source` was not in the required-key list**, though every other fact is
  attributed by it — so the incomplete-stream scenario deleted that very key and
  was answered with a full set of PASSes. Without it, "these facts describe the
  image" is an assumption.

**And one structural defect, from running the verifier against the live boot:**
a superseded `case` block sat beside the `if/elif` chain that replaced it, so
`module-dir-readonly` was emitted **twice** — a PASS and a leftover PASS, which
reads as one strong result. Two new checks pin it: no check may report twice, and
the verifier emits exactly nine verdicts. **Every other check here is about a
verdict being right; this one is about there being exactly one of it.**

The `case` statements were rewritten as `if`/`elif` because `bash -n` refused to
parse the `*)` branch of one — "syntax error near unexpected token `)`" — while
every minimal reconstruction of that exact line parsed. Ten minutes went into
that; the `if/elif` form says the same thing and parses, which is the whole
argument for it.

**26 host checks, 3 mutations confirmed to fail** (the impossible `^-rw`, the
un-required attribution key, and a completeness guard that never fires). Run
against the real 2026-10-10 boot stream: **9 verdicts, all PASS or a named SKIP,
exit 0**. Floor unaffected — `bash -n` across every harness file, `py_compile`
clean, and `chronoa-driver-tools-results` 30/30 and
`chronoa-cli-formats-results` 15/15.

Two facts that boot settled, both recorded in shani-chronoa's AGENTS.md: the
image's kernel is `7.2.6-arch2-1` while **pacman calls the same package
`7.2.6.arch2-1`**, so the two sides of that comparison must be compared with
separators folded away; and `/sys/kernel/security/lockdown` **enforces `none`**
with no SecureBoot efivar present, so an unsigned module is *not* refused for its
signature here and the signing story in the driver skills had to be corrected.

### `boot-counting`: systemd-boot's tries and the login-screen gate, in firmware boots (2026-11-19)

`boot-probes/boot-counting.sh` measures whether systemd-boot counts a ShaniOS
entry and whether a counted (trial) boot is blessed only once the login screen
is up. One firmware boot per phase: `setup KEY [break-dm|fix-dm]` arms the
NEXT boot (a fresh `+3-0` entry written with `uki` or `efi`, files console-put
as `/tmp/bc_<name>` installed into the booted slot, the display manager broken
or fixed through an `/etc` drop-in); `verify` prints `RESULT` lines for THIS
boot. What it settled on the plasma install (systemd 262-1):

- `efi` key: `LoaderBootCountPath` absent, entry stays `+3-0` (systemd#40405);
  `uki` key: `+3-0 → +2-1`, `LoaderBootCountPath` set.
- login screen up → `shani-desktop-health` PASS, `bless-boot` seals the entry;
  display manager broken → FAIL, no `/data/boot-ok`, entry left counting.

Three traps, each cost a boot:

- **`console-put` cannot create directories** — `/tmp/bc/x` fails; the probe
  reads flat `/tmp/bc_<name>` files.
- **An installed slot is a received subvolume** (`received_uuid` set):
  `btrfs property set -ts … ro false` refuses without `-f`, and the copies then
  fail silently. The probe uses `-f` (as shani-deploy does) and `cmp`s every
  file it installed.
- **A check that reboots a failed trial boot loops forever here.** With
  `default shanios-blue.conf` named explicitly, systemd-boot keeps picking the
  entry after its tries run out; the VM rebooted ~every 160 s until the run's
  timeout. To recover a disk stuck like that, stop the unit for one boot first:
  `--console-exec="systemctl mask --runtime --now <unit>; bash /tmp/bc.sh setup …"`.

### Suspend in a firmware boot: what wakes the VM (2026-12-18)

`boot-probes/suspend-facts.sh` (run with `iso-install --acpi-s3 --wake-after=75`)
sleeps the image's own kernel with `rtcwake`. Measured on q35 + OVMF + TCG,
image 20261204, kernel 7.3.6-arch1-2, four boots:

- **The RTC alarm wakes S3, never s2idle.** `rtc_cmos.use_acpi_alarm` already
  reads `N`, so that is not the cause; a PS/2 key (QMP `input-send-event`) does
  not wake s2idle either. The ACPI power button does, and the kernel reports a
  waking press as `KEY_WAKEUP`, so logind does not power off.
- **So an s2idle probe without `--wake-after` sleeps until the console timeout**,
  when `_isovm_stop`'s own power button wakes it: run 1 "slept 1501 s of 45 s"
  and the probe went on into the next sleep. `suspend-verify.sh` FAILs a sleep
  that ran past its alarm by more than 60 s, and a first version that only had
  a lower bound would have PASSed it.
- **`--wake-after` presses only for a sleep without `TESTBED_AWAKE`**: a press on
  a running guest powers it off. Both branches ran in the fourth boot (S3 woke on
  its own alarm, no press; s2idle needed the press).
- `Linux version` is below ShaniOS's `loglevel=3` and never reaches the serial
  log; count `Kernel command line:` to tell a reset from a hang.

Result of that boot, all PASS: S3 and s2idle, hardware watchdog (`iTCO_wdt`)
off and at the shipped 30 s, each sleep longer than the watchdog's timeout,
every resume in the same boot. A VM has no laptop embedded controller.

### `arpwatch@eth0.service`: a real product failure, not an nspawn artifact (2026-11-28)

Gate run 45031981783 (niri image, candidate 20261121 over stable 20261031)
failed `upgrade:slot-tests`. The pre-fix `shani-tools-network` package enabled
`arpwatch@eth0.service`; Arch ships only the `arpwatch@.service` template, so
`eth0` is the instance name. The gate's journal tail showed only
`status=1/FAILURE`. Reproduced by enabling that instance in the blue overlay
and probing a real nspawn boot:

    arpwatch: warning: SIOCGIFADDR: eth0: No such device
    pcap open eth0: eth0: No such device exists (No such device exists)
    arpwatch@eth0.service: Main process exited, code=exited, status=1/FAILURE

State and privileges were not the cause: `/var/lib/arpwatch` is writable, the
unit sets `WorkingDirectory=/var/lib/arpwatch`, the image's fstab binds
`/data/varlib/arpwatch` over it, and nspawn runs with `--capability=all`
(`cap_net_raw` in the bounding set). The daemon fails because `eth0` is not an
interface in either environment.

**A real firmware boot fails too.** `iso-install -p niri --iso=installed
--boot-only --console-exec=...` on the installed disk showed `enp0s4` and no
`eth0`; starting the instance gave `ActiveState=failed`, `Result=exit-code`,
`ExecMainStatus=1` and the same `pcap open eth0` journal. The CI firmware
console line `[ OK ] Started Watch ARP on interface eth0.` is the fork of a
`Type=forking` service, not proof the daemon stayed up.

So **do not** add `arpwatch@eth0` to `EXPECTED` in
`slot-tests/boot-health.sh`, and do not glob `arpwatch@*`: the allowlist would
hide a failure real machines see. Fresh install passed in the same gate because
the stale enable came from the old stable image; `/etc` is an overlay in
`/data/overlay/etc/upper`, so it survives an A/B `shani-deploy` upgrade even
though the candidate's package scriptlet never runs there.

Product fix: `shani-pkgbuilds` `ace996b` (shani-tools-network 1.2-24) stopped
enabling the instance and drops the old wants symlink when no `eth0` exists.
Residual gap: cleanup runs only in the pacman scriptlet, so a machine that A/B
deploys straight from an older image keeps the symlink until it gets a package
upgrade. That is a product change, not a harness one.

## Shared architecture (all repos)

One implementation per capability, logic out of UI code, every UI and the
assistant built on the same services: the plan is `../shani-shell/docs/SHARED-ARCHITECTURE.md`, and this
repo's part is `docs/SHARED-PLAN.md`. Read both before changing a backend, a
CLI, a device engine or a settings page, and do as much of this repo's part
as your task allows.
### The by-label links ARE the host's own disk on a ShaniOS host (2026-11-18; fixed)

The harness was built on an Ubuntu dev box, where `/dev/disk/by-label/shani_boot`
and `shani_root` did not exist and `cmd_disk` created them by hand — so the
unconditional `ln -sf` in `_ensure_install_by_label_symlinks` and clean's
unconditional `rm -f` were harmless. **On a host that runs ShaniOS itself
(e.g. the 2026-11-18 machine), those links are udev's for the host's own ESP
and LUKS root — the same labels the test image carries**, and
`run_in_container.sh` mounts `/dev` read-write, so even container runs
repointed the host's real labels and left them dangling at `clean`.

Worse: `_ensure_install_by_label_symlinks` trusted the bare existence of
`/dev/mapper/shani_root` and pointed `shani_root` at it — on a ShaniOS host
that mapper is the HOST's real root, so every slot command would have
operated on the running machine's `@blue`/`@green`, and a native `rollback`
would have rolled the host back. `_labels_are_ours` (the verify path) had the
cryptsetup-on-our-partition check; the write path did not.

Now: `_mapper_is_ours` gates the mapper link on it actually sitting on this
test image's partition; `_assert_labels_repointable` refuses to repoint links
that resolve to a real (non-loop) device — `SHANIOS_TEST_ALLOW_HOST_LABELS=1`
is the escape for a dedicated test machine; `clean` removes only ours
(loop-backed or dangling). `_ensure_luks_open` dies when an encrypted test
disk needs the mapper name the host already uses. Self-test:
`tests/host-label-guard.sh` (10 checks, no root) — live-asserts the guard
fires on a host whose real links are present, and two mutations (guard call
removed, detection always-false) both go red. On the 2026-11-18 ShaniOS host
the guard fires against the real `/dev/disk/by-label` immediately — **disk
commands on that machine now refuse by design**; host-only commands
(`qemu`, `iso`, `watch`, `status`) and the `tests/` self-tests are unaffected.

**Container runs on the same machine (2026-11-18):** the harness's own
assumption is that a fresh container starts with an empty
`/dev/disk/by-label` — true on the Ubuntu dev box, false wherever `/dev` is
bind-mounted from a ShaniOS host. Two layers now:

- `run_in_container.sh` binds an empty, invoker-owned temp dir over
  `/dev/disk/by-label` inside the container (created per invocation, removed
  at EXIT), so the harness creates its own links and the host's are never
  touched — under rootless podman (which the docker shim here is: container
  root is mapped, the host's links show as nobody-owned, `losetup` cannot
  attach loop devices at all) and under rootful docker/podman alike.
  Verified: `build.sh test status` inside the container reports
  `shani_root: none / shani_boot: none` and the host's links are unchanged.
- The `_assert_labels_repointable` guard in `lib/disk.sh` remains as the
  second layer for every other path (native runs, rootful runtimes without
  the overlay).

**Rootless podman cannot run the disk-touching flow at all** (measured:
`losetup --find --show` → `Permission denied`; the lock file in the
root-owned `test-env/disk` also fails to create). Rootful (e.g.
`sudo ./run_in_container.sh ...`) is required: real root can attach loops,
and `test-env/disk` stays root-owned.

**The working invocation on the 2026-11-18 ShaniOS host is pkexec + rootful
podman** (the docker shim here is rootless podman, which cannot attach loop
devices): `pkexec env SHANIOS_NO_PULL=1 ./run_in_container.sh build.sh test
<cmd>`. Verified end to end: `enter blue cat /etc/shani-version` →
`20260518` — lock, loop attach, btrfs mount, overlay mount, nspawn entry.
Note the slot is a stale local build (Sept bootstrap); upgrade tests against
it should use `--from-r2` per the `bootstrap -d latest` rule below.

**Two fixes that run surfaced, both real:**

- **A stale `trusted.overlay.origin` on the overlay upper's root ESTALEs the
  next mount** (2026-11-18; fixed). The Sept 21 upper carried an origin from
  a lower that has since changed (the loop re-attached; @blue may have been
  re-created by a deploy). The mount died with `fsconfig() failed: Stale
  file handle` and dmesg said `failed to verify upper root origin`. A fresh
  image + fresh dirs mounts fine, so it read as flaky when it was state.
  `_overlay_clear_stale_origin` (lib/nspawn.sh) now drops the origin xattr
  from both overlay uppers before mounting; the upper's files are kept.
- **On a ShaniOS host, host udevd gives the test loops the by-label links
  while they are attached** (2026-11-18; accepted, user's call). Loop
  devices are kernel-global and the test image's filesystems genuinely carry
  `shani_boot`/`shani_root`, so the host's udev moves
  `/dev/disk/by-label/{shani_boot,shani_root}` to the test loops during any
  disk-touching run — and this host's fstab mounts `/`, `/home`, `/data` by
  `LABEL=shani_root`. While the loops are attached, a systemd re-trigger of
  those units would try to mount the test image's subvolumes over the host's
  real mounts. `clean` detaches the loops and udev restores the host's links
  (verified: back to `sda1`/`dm-0`, `/data` and `/home` intact, the host's
  LUKS mapper untouched). The standard permanent fix — a udev rule giving
  loops `link_priority=-100` for those labels — was **declined by the user**
  for now; the exposure window is exactly the duration of a disk-touching
  run, and until the rule exists this host has no safe idle-with-loops
  state.

**`clean`'s LUKS-mapper close was also unguarded** (2026-11-18; fixed).
`_close_stale_shani_root_mapper` closed `shani_root` by name — the name
install.sh uses, and the name of the HOST's own root mapper on a ShaniOS
host. It survived only because the host's mapper is always in use and
`|| true` swallowed the failure. It now closes only a mapper whose
`cryptsetup status` shows it sitting on a test loop partition. Both guards
are covered by `tests/host-label-guard.sh` (13 checks; the sda-backed
"close skipped" check and the no-misleading-log check go red when the guard
is removed).
