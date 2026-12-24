# shani-testbed — the ShaniOS test harness

Install, boot, update, roll back and GUI-test real ShaniOS images, on real
Btrfs slots, with real `systemd-nspawn`, and (for firmware-level checks) real
UEFI boots — plus an MCP server so an AI agent can drive GUI apps inside a
slot the way Claude in Chrome drives a web app.

**Where it sits.** This repo is the tool; `shani-install-media` is what it
tests. It reads that repo's `config/config.sh`, `image_profiles/` and
`cache/output/`, keeps its state in `shani-install-media/test-env/disk/`, and
runs inside that repo's builder container:

```bash
# normal use — from shani-install-media, unchanged from before the split:
cd ../shani-install-media
./run_in_container.sh build.sh test <command> [options]
# HOST-ONLY commands (qemu, gui, iso, watch, vmspawn):
../shani-testbed/testbed <command> [options]
```

`shani-install-media/run_in_container.sh` mounts this checkout read-only at
`/opt/shani-testbed`, and `shani-install-media/test-env/test.sh` is a small
shim that execs `testbed`, so every documented `build.sh test ...`
invocation across the ecosystem keeps working. Checkouts are expected side
by side; override with `SHANI_INSTALL_MEDIA` (image repo) or
`SHANI_TESTBED` (this repo, for the shim).


This is a *piece* of the build pipeline, not a separate tool bolted on next
to it: it installs, boots, updates, and rolls back a real Shani OS image or
ISO **built by this repo** (`./build.sh`), on loop-mounted disks — without
needing a spare machine or a real UEFI install. It's invoked the exact same
way as every other operation in this repo:

```bash
./run_in_container.sh build.sh test <command> [options]
```

There is no separate `test-env/run_in_container.sh` or `test-env/Dockerfile`.
This reuses the **same** `../run_in_container.sh` wrapper and the **same**
published builder image (`docker.io/shrinivasvkumbhar/shani-builder`) as
`./build.sh image`, `./build.sh iso`, etc. — the same Arch base the actual
built OS uses, already carrying `btrfs-progs`, `systemd` (which is where
`systemd-nspawn` comes from), `util-linux`, `mtools`. That wrapper already
bind-mounts the whole repo and sets every privilege flag (`--privileged`,
`--cap-add SYS_ADMIN`, `-v /sys/fs/cgroup:ro`, `-v /lib/modules:ro`, ...) this
needs — nothing extra to build or maintain.

Every script here also `source`s the repo's own `config/config.sh` — the
same file `build-base-image.sh`/`build-iso.sh`/`upload.sh` use — and reuses
its `log`/`warn`/`die`, `OUTPUT_DIR`, `OS_NAME`, and even `setup_btrfs_image()`
(the exact helper `build-base-image.sh` uses for `base.img`, reused here
verbatim for `root.img`). `config.sh` gained one new function for this,
`check_dependencies_test()`, alongside its three existing
`check_dependencies*` variants — same pattern, not a parallel one.

This lives in `shani-install-media` (not `shani-deploy`) because it's a test
ground for **this repo's build output** — the `.zst` image and, eventually,
the ISO — not a home for the deploy/update scripts themselves. `shani-deploy`
ships as a real pacman package baked into every profile image (see
`image_profiles/*/package-list.txt`); this harness exercises exactly that
packaged binary, unmodified, from inside a real received image. Nothing here
vendors or patches `shani-deploy`/`gen-efi`.

## What it does

`build.sh test <command>` (its dispatch table just execs `test-env/test.sh`,
same as every other `build.sh` subcommand execs a script under `scripts/`).
The entire rig is this one file — every command is a function called
directly by the dispatcher at the bottom:

| `build.sh test` command | Implemented by | What it does |
|---|---|---|
| `disk` | `test.sh`'s `cmd_disk` | Creates two sparse loop-backed images standing in for the real GPT disk (`esp.img` FAT32, `root.img` Btrfs — see `os-installer-config/bits/part.sfdisk`). A faster, fabricate-only pair — **`bootstrap` no longer uses this** (it creates its own `install.img` via the real `install.sh` instead); only relevant if you specifically want a pre-partitioned pair for something else. Both images are created **empty** and nothing in the supported install+configure/bootstrap flow ever populates them — `qemu`/`gui` fall back to this pair (with a warning) only when `install.img` is absent, and `iso` attaches it as a blank install target. Auto-installs `dosfstools` first if `mkfs.fat` is missing from the builder image — see "Requirements" below. Self-heals stale/duplicate loop-device attachments left over from a previous `run_in_container.sh` session before recreating both images — see "Loop-device robustness" below |
| `ca [extra-host ...]` | `test.sh`'s `cmd_ca` | Generates a throwaway CA + a leaf cert for `downloads.shani.dev`, plus one more per extra hostname given — see "The local mirror" below |
| `bootstrap -p <profile> [-d latest\|stable\|<date>] [--encrypted]` | `test.sh`'s `cmd_bootstrap` | Runs the REAL `install.sh`+`configure.sh` (calls `cmd_install`/`cmd_configure` directly — real partitioning, optional LUKS, Btrfs subvolumes, image extraction, UKI generation/signing, boot-entry write), then one genuinely test-only step: trust-anchoring this session's throwaway CA into both `@blue`/`@green` slots. Requires `ca` to have been run first. As a side effect of its real install+configure pass it produces `disk/install.img` — the bootable whole-disk image `qemu`/`gui` prefer |
| `serve [port] [docroot] [cert-host]` | `test.sh`'s `cmd_serve` | Serves a docroot (default `OUTPUT_DIR`) as-is over real HTTPS as a stand-in for a CA'd hostname (default `downloads.shani.dev`) — see "The local mirror" below for standing up a second instance for a second hostname |
| `enter <blue\|green> [--boot] [--local-src=<dir>]` | `test.sh`'s `cmd_enter` | Enters a slot via `systemd-nspawn`, looking exactly like a booted ShaniOS system to the deploy and system tools. `--local-src=/opt/shani-deploy/scripts` overlays the sibling `shani-deploy` checkout's CURRENT scripts (and its `systemd/{system,user}/` units) over the package-installed ones — see "Testing edited scripts" below |
| `verify-boot [blue\|green] [seconds] [--local-src=<dir>]` | `test.sh`'s `cmd_verifyboot` | Headless boot smoke test: full `systemd --boot`, console captured to `disk/boot-<slot>-console.log`, then reports whether the target/failed units look healthy. No display or TTY needed — CI-friendly. `--local-src` works exactly as it does for `enter` — **use it whenever verifying a unit-file change**, since a bootstrapped image's baked-in units can be stale relative to the repo's current working tree otherwise |
| `install -p <profile> [-d latest\|stable\|<date>] [--encrypted] [--label-clash=foreign\|target]` | `test.sh`'s `cmd_install` | Runs the REAL, unmodified `os-installer-config/scripts/install.sh` against a fresh whole-disk loop image (partitioning, optional LUKS, Btrfs subvolumes, image extraction) — see "install / configure" below. Writes `disk/install.img` (default 32G, override with `INSTALL_DISK_SIZE`): the only layout `install.sh` can produce (it partitions a whole disk itself) and the only one that's actually bootable via OVMF, since `qemu`/`gui` prefer it |
| `configure -p <profile> [--encrypted]` | `test.sh`'s `cmd_configure` | Runs the REAL, unmodified `os-installer-config/scripts/configure.sh` (locale/hostname/user/Secure Boot/UKI) against `install`'s result — see "install / configure" below. Populates `disk/install.img`'s ESP with the signed UKI and boot entries (`gen-efi.sh`/`finalize_boot_entries`) — what makes `install.img` bootable for `qemu`/`gui` |
| `upgrade [--local-src=<dir>] [extra shani-deploy args]` | `test.sh`'s `cmd_upgrade` | Calls `shani-deploy` **directly** (`--force --channel latest --skip-self-update`) — a real, complete deploy: download, SHA256+GPG verify, extract, `gen-efi` UKI generation/signing, boot-entry write. |
| `update-check [--local-src=<dir>]` | `test.sh`'s `cmd_updatecheck` | Compatibility smoke check for the replacement update path: runs the read-only `shani-deploy --status --check --json` contract consumed by Shani Cassini and its update agent. It does not install, switch slots, run the notification agent, or change state; use `upgrade` or `rollback` for those operations |
| `reboot` | `test.sh`'s `cmd_reboot` | Re-enters whichever slot `/data/current-slot` now points at |
| `rollback [--local-src=<dir>]` | `test.sh`'s `cmd_rollback` | Calls `shani-deploy --rollback` directly, same direct-call reasoning as `upgrade` |
| `cycle -p <profile>` | `test.sh`'s inline `cycle` case | `ca` (if missing) → `bootstrap` → `serve` (background) → `upgrade` → `reboot` in one go |
| `qemu [--vnc[=port]]` | `test.sh`'s `cmd_qemu` | A genuine UEFI boot (via OVMF) of the real bootloader/kernel/UKI `shani-deploy` produced — **host-only**, run `test-env/test.sh qemu` directly, not through `build.sh test`. Which image it boots is resolved by `_resolve_qemu_boot_drives` (env `SHANIOS_TEST_QEMU_DISK`, default `auto`): prefers `disk/install.img` (produced by `install`+`configure`/`bootstrap` — the only bootable layout), falling back to the empty `disk/root.img`+`disk/esp.img` pair with a warning. Also wires up a virtio-serial channel for `qemu-guest-agent` (every profile ships it via `shani-video-guest`), matching what a real libvirt-managed VM provides. `--vnc[=port]` (default 5700) serves the real framebuffer over VNC-over-websocket instead of opening a local GTK window — confirmed live: QEMU's own `websocket=` vnc suboption opens both raw VNC (5900) and the websocket bridge, no separate `websockify` needed — open it via `watch`'s Desktop panel, or any VNC client at `localhost:5900` |
| `watch [--port=N]` | `test.sh`'s `cmd_watch` | **Host-only** local dashboard (default `http://127.0.0.1:8090/`) to actually *see* a boot instead of grepping log files afterward: live-tails whichever `*-console.log` is newest (from `desktop` or `verify-boot`), plus a noVNC panel for a `qemu --vnc` session. Pure stdlib `python3 http.server`, nothing leaves `127.0.0.1` |
| `iso -p <profile> [-d latest\|stable\|<date>]` | `test.sh`'s `cmd_iso` | A genuine UEFI boot (via OVMF) of a real, unmodified installer ISO from `OUTPUT_DIR` — **host-only**, run `test-env/test.sh iso -p <profile>` directly. Boots to the real live-installer `systemd-boot` menu; the GUI installer itself is interactive and not automated. `cmd_iso` is the one caller that still uses `disk/root.img`+`disk/esp.img` as blank install targets only — it never resolves them via `_resolve_qemu_boot_drives`, and the empty pair is fine here since the live installer writes its own target |
| `clean` | `test.sh`'s `cmd_clean` | Unmounts everything (nspawn overlays, the ESP, the top-level Btrfs mount) and detaches root.img/esp.img's loop devices. Leaves the images themselves in place |
| `verify` | `test.sh`'s `cmd_verify` | Runs integrity checks against the built image — verifies checksums, signatures, and package consistency |
| `pacstrap -p <profile> [pkg ...]` | `test.sh`'s `cmd_pacstrap` | Real `pacstrap` smoke test against a throwaway root using that profile's actual `image_profiles/<profile>/pacman.conf` — proves the builder's keyring genuinely satisfies that profile's `SigLevel` (e.g. `Required DatabaseOptional`) against real packages and real signatures, not just that the config file parses. Defaults to `base`; pass extra package names to pull in more of a profile's real dependency set (`shani-core`, `flatpak`, `podman`, etc.) for a deeper check. This is the standard way to verify any `pacman.conf`/signing change before trusting it — see "What this does NOT simulate" below for why it's the right layer for that, instead of driving each shipped runtime directly |

**Run `clean` when you're done testing.** Loop-device attachment doesn't
survive across separate `run_in_container.sh` invocations (each is a fresh
`--rm`'d container), so every `disk`/`bootstrap`/`enter`/`cycle` call
re-attaches or reuses root.img/esp.img's loop devices on the *host* —
nothing ever detaches them again on its own. Across a long testing session
this accumulates loop devices indefinitely; only `clean`, a manual
`losetup -d`, or a reboot releases them.

### One disk: `install.img`

`test-env/disk/install.img` (default 24 GB, sparse) is a whole GPT disk,
exactly what the real `install.sh` writes to on hardware:

| Partition | Label | Contents |
|---|---|---|
| p1 | `shani_boot` | FAT32 ESP: shim, systemd-boot and the signed UKIs (`configure.sh`'s gen-efi) |
| p2 | `shani_root` | Btrfs: `@blue`, `@green`, `@data`, `@home`, ... |

`bootstrap` (`install` + `configure`) creates and populates it. Every slot
command, `suite`, `vmspawn`, `qemu` and `gui` use it, and OVMF boots it like
firmware boots a laptop disk, so no separate ESP image is needed. The old
`root.img` + `esp.img` pair, from the `disk` command, was never populated by
anything and only ever booted to OVMF's PXE fallback. It was removed on
2026-09-24. `disk` is kept for compatibility: it creates `/dev/disk/by-label`
and deletes a leftover pair. `iso` attaches `install.img` as the install
target only with `SHANIOS_TEST_ISO_INSTALL_TARGET=1`, because the live
installer then overwrites the slots.

**Slot overlays.** `enter`/`--boot` run each slot through an overlay
(`disk/nspawn-overlay-<slot>/`), whose upper layer keeps a session's
writes. `install`/`bootstrap` resets both, since upper-layer files from
an earlier install would shadow the new slot's own. Their contents must
stay root-owned; `run_in_container.sh` hands the rest of `test-env/disk`
back to your user but never recurses into them.

### Loop-device robustness

The flip side of loop devices persisting across containers: it's possible to
end up with **more than one** loop device attached to the same backing file
at once — e.g. an interrupted `disk`/`enter`/`bootstrap` from an earlier
session, or a second `losetup --find --show` racing the first before
`.root_loop`/`.esp_loop` got written. This used to require noticing
`losetup -a` showing two devices for one image and manually
`losetup -d`-ing the stale one before `disk`/`bootstrap` would work reliably
again. `test.sh` now self-heals this instead:

- `_loops_for_image` / `_detach_all_loops` / `_ensure_single_loop` (shared
  helpers near the top of `test.sh`) detect however many loop devices are
  currently bound to a given image and either detach all of them (`disk`,
  which is about to wipe and reformat the image anyway) or collapse
  duplicates down to exactly one clean attachment and reuse it
  (`_ensure_disk_attached`, used by `bootstrap`/`enter`/`cycle` re-attaching
  to an *existing* image across a fresh container).
- `cmd_disk` calls `_detach_all_loops` on both `root.img` and `esp.img`
  before doing anything else, so a stale or duplicate attachment from a
  previous session is torn down automatically rather than surfacing as a
  confusing "why does `losetup` show two devices for the same file" the next
  time someone runs `disk`.
- `cmd_install`'s whole-disk image (`install.img`, see "install / configure"
  below) gets the same treatment.

Nothing about `/dev/disk/by-label/*` needs separate handling here — it's
always re-`ln -sf`'d to whatever loop device this run just resolved, so a
dangling symlink from a dead loop device is simply overwritten, never left
stale.

### Testing edited scripts

Testing an unreleased fix to `shani-deploy`/`gen-efi`/
`check-boot-failure` no longer means manually `cp`-ing edited files into a
running `nspawn` session and remembering that it only "sticks" because the
overlay's upper layer persists across `enter` calls. `enter <slot>
--local-src=<dir>` does it as part of entering:

```bash
./run_in_container.sh build.sh test enter blue --local-src=/opt/shani-deploy/scripts
```

`run_in_container.sh` bind-mounts the sibling `shani-deploy` checkout
read-only at `/opt/shani-deploy` (same optional, sibling-dir convention as
`os-installer-config` at `/opt/os-installer-config` — a no-op if that
checkout isn't present; override with `SHANIOS_TEST_DEPLOY_HOST_DIR`), so
`--local-src` always overlays whatever is currently on disk in that
checkout — no separate copy to keep in sync by hand. Don't stage a manual
copy of these scripts anywhere under this repo instead; it will silently
drift from the real checkout the moment either one changes.

Naming convention: `<dir>/<name>.sh`, where `<name>` matches exactly what
`shani-pkgbuilds/shani-deploy/PKGBUILD`'s `package()` installs at
`/usr/local/bin/<name>` (it strips the `.sh` extension at package time) —
so `shani-deploy.sh` overlays `/usr/local/bin/shani-deploy`, `gen-efi.sh`
overlays `/usr/local/bin/gen-efi`, and `check-boot-failure.sh` overlays
`/usr/local/bin/check-boot-failure`. Any other `*.sh` file is applied the
same way if a same-named file already exists under `/usr/local/bin` in the
slot; anything that doesn't match is skipped with a warning rather than
silently ignored.

This lands in the `nspawn` overlay's upper layer — exactly like any other
write made from inside a session — never in `@blue`/`@green` itself and
never in `<dir>` on the host. It's a plain `cp -f`, so running `enter
--local-src=...` again (or against a different slot, or after editing the
source file further) just re-copies: no doubling, no error, nothing to
reset in between.

### Testing an unpackaged app: `--local-src-chronoa`

The same idea, for an app that is not a set of shell scripts: `shani-chronoa`
is a Python GTK4 assistant whose `senses/` layer is new and not yet shipped in
any published image. `--local-src-chronoa=<dir>` overlays the checkout's own
`usr/` tree (the same layout the Arch PKGBUILD copies out of it) over the
package-installed one, so the harness can drive the real
`/usr/bin/shani-chronoa-sense` from a working tree today:

```bash
./run_in_container.sh build.sh test slot-test blue chronoa-senses \
    --local-src-chronoa=/opt/shani-chronoa \
    --local-pkg=/opt/shani-pkgbuilds/cache/pacman_cache/pkg/tesseract-5.5.3-1-x86_64.pkg.tar.zst,...
```

The overlay is reverted at the start of the next run, exactly like
`--local-src`. Two things this overlay has to do that a script overlay does
not:

- **It recompiles the GSettings schema.** The image's
  `/usr/share/glib-2.0/schemas/gschemas.compiled` is a binary blob baked at
  package-install time; dropping a new `.xml` next to it changes nothing, and
  the CLI asks `Gio.SettingsSchemaSource`, which reads the compiled blob, so
  every consent key in the new XML is inert. `glib-compile-schemas` is
  all-or-nothing (one invalid XML discards the whole directory and still exits
  0 — chronoa's own `AGENTS.md` records losing every setting silently once),
  so the compile here is checked, not assumed, and
  `slot-tests/chronoa-senses.sh` independently re-reads the compiled schema's
  keys rather than trusting the XML.
- **It strips bytecode.** A `.pyc` from a developer's machine must never reach
  the slot — a different-Python build is ignored, but a stale one wins over the
  `.py` just overlaid. Both source-side `__pycache__` and image-era bytecode
  are removed, and every path written is recorded for revert.

`--local-src-chronoa` is accepted by `app`, `slot-test`, `enter`, `probe` and
`desktop`, and may also be set as the env var `SHANIOS_TEST_CHRONOA_SRC`.

**`run_in_container.sh` does mount the chronoa checkout**, at
`/opt/shani-chronoa:ro` — `run_in_container.sh:316` loops over the sibling app
repos (`shani-cassini shani-chronoa shani-backup shani-docs shani-blog
shani-website shani-wiki`) and bind-mounts each one that exists. This paragraph
used to say the opposite, and the hand-rolled `docker run` that followed it
existed only because of that false claim; the plain invocation is enough:

```bash
cd ../shani-install-media
SHANIOS_NO_PULL=1 ./run_in_container.sh build.sh test slot-test blue chronoa-speech \
  --local-src-chronoa=/opt/shani-chronoa --timeout=300 --settle=10
```

Verified 2026-10-01: **11 pass, 0 fail** on `@blue`. Set
`SHANIOS_TEST_CHRONOA_SRC=<dir>` only to point at a different tree. The
resolution order is explicit path → `$SHANIOS_TEST_CHRONOA_SRC` →
`/opt/shani-chronoa` → `../shani-chronoa` next to this repo, and an explicit
path is authoritative — a typo'd `--local-src-chronoa` used to silently fall
through to the real sibling checkout.

`slot-tests/chronoa-senses.sh` is the acceptance test for the senses layer.

**A second test disk** (e.g. the Plasma image beside GNOME) lives in its own data
dir: `SHANIOS_TEST_DATA=/home/builduser/build/test-env/disk-plasma` before `ca`,
`bootstrap -p plasma -d latest`, `enter`, `slot-test`. Both root filesystems are
labelled `shani_root`; `_mount_root` now checks the by-label links point at
*this* data dir's `install.img` (`_labels_are_ours`) and repoints them otherwise -
before 2026-10-01 a link left by the other disk made `enter blue` in the Plasma
dir boot the GNOME image.

`slot-tests/chronoa-matrix.sh` runs shani-chronoa's `tools/cli_matrix.py` in the
booted slot (the `--local-src-chronoa` overlay copies the unpackaged tool to
`/usr/lib/shani-chronoa-tools/`; without it the test SKIPs). It fails if a
Chronoa tool or sense runs a command the image does not ship without checking
for it first, and prints how well the matrix's heuristics agree with Chronoa's
own modules:

```bash
./run_in_container.sh build.sh test slot-test blue chronoa-matrix --local-src-chronoa=/opt/shani-chronoa
```

Verified 2026-10-01 on `@blue`: PASS (17 tools/senses need a missing command,
all check first; calibration safety 84%, sense recall 61%). Negative control: a
temporary skill running an absent binary unguarded made it FAIL naming exactly
that skill.

`slot-tests/chronoa-matrix-skills.sh` runs the twenty skills built from that
matrix's shortlist through Chronoa's real dispatch on the booted slot. It fails
if a skill reports a binary as missing that the image ships, if `shani-deploy
--status --json` is present but not read, if a real poppler merge does not come
back VERIFIED, or if a gated "set" path does not refuse naming its key; its
control hides `fc-list` and requires the reply to name the Arch package
(`fontconfig`):

```bash
./run_in_container.sh build.sh test slot-test blue chronoa-matrix-skills --local-src-chronoa=/opt/shani-chronoa
```

Verified 2026-10-07 on `@blue` (`shanios-20261006-plasma`): 29 PASS, 0 FAIL.

**Why `--local-pkg` is still needed today.** `shani-pkgbuilds`'s
`shani-chronoa/PKGBUILD` did not declare `tesseract`, so no published image
carries the binary — only `shani-install-media`'s profile pins
`tesseract-data-eng`, which supplies the language data and nothing else, so
the binary only ever arrived transitively through that `depends` list. The
slot test therefore fails four assertions (`tesseract-binary-present`,
`tesseract-eng-data`, `ocr-text-recognized`, `ocr-word-boxes`) on an image
built before the fix, and passes once the three cached packages are supplied.
That PKGBUILD has since been repinned to declare both halves, so
`--local-pkg` should become unnecessary once an image is rebuilt from it.

One caveat when reading a failing run: `ocr-negative-control` passes
*vacuously* while tesseract is missing, because both images return the same
"not installed" error and the expected tokens are trivially absent from it.
It only becomes evidence once tesseract is present.

It drives the real CLI against real senses inside a real booted slot, and its
OCR half is the part that cannot run anywhere else: Ubuntu has no tesseract,
so the ocr sense's own unit tests can only ever mock the subprocess. Here a
real PNG is generated with known text, the real tesseract reads it through the
real sense, and the words that come back are asserted — with a second, different
image as a negative control, so a stub or a cached result cannot pass.

**Systemd unit files are overlaid too, automatically.** If `<dir>`'s
parent directory has a sibling `systemd/system/` and/or `systemd/user/`
(shani-deploy's actual real layout: `scripts/` and `systemd/` side by
side under the repo root), any `*.service`/`*.timer`/`*.path` file there
whose name already exists under `/usr/lib/systemd/{system,user}` in the
slot gets overlaid the same way — no separate flag needed, passing
`--local-src=.../shani-deploy/scripts` picks up edited units from
`.../shani-deploy/systemd/` for free. This matters because `verify-boot`
and `enter --boot` read units from disk fresh at `--boot` time — a unit
file edit with **no** matching script edit (a new hardening directive, a
changed `Requires=`) previously had no way to be exercised by either
command at all; only a same-day rebuilt image would reflect it. Also
works with `verify-boot` (not just `enter`), added at the same time as
this note.

### Layout: `test.sh` + `lib/` modules

`testbed` only locates the image repo, loads the modules and dispatches; each area lives in its own
file under `lib/` (it used to be one 3,500-line file with the same logic
copy-pasted between commands):

| module | contents |
|---|---|
| `lib/common.sh` | paths/state (`DATA_DIR`, `MNT`, image paths), argument helpers (`_take_local_src`, `_take_encrypted`, `_leaf_cert_paths`, `_require_slot`), container prerequisites (machine-id, dbus, sudo) |
| `lib/disk.sh` | loop-device self-healing, `root.img`/`esp.img`/`install.img`, `disk`, `clean` |
| `lib/pki.sh` | throwaway CA + leaf certs (`ca`), local HTTPS mirror (`serve`), the slot's hosts file |
| `lib/install.sh` | real `install.sh`/`configure.sh` (`install`, `configure`, `bootstrap`), `pacstrap` |
| `lib/nspawn.sh` | slot overlay, `--local-src` overlay **and its automatic revert**, nspawn args, the shared background-boot lifecycle (`_prepare_boot`, `_boot_bg_start`/`_boot_bg_stop` with graceful poweroff, `_wait_for_leader`, `_boot_reached`) |
| `lib/boot.sh` | `enter`, `verify-boot`, `probe`, `desktop` |
| `lib/deploy.sh` | `upgrade`, `update-check`, `rollback`, `reboot`, `cycle` |
| `lib/app.sh` | `app` — GUI app testing (below) |
| `lib/chronoa.sh` | the Chronoa **source** overlay (`--local-src-chronoa=<dir>`): overlays a checkout's `usr/bin` launchers, the Python package and the gsettings schema (recompiled in place with `glib-compile-schemas`) over the image's own, so `app`/`slot-test`/`probe`/`desktop`/`enter` can drive the real `/usr/bin/shani-chronoa-sense` from a working tree |
| `lib/qemu.sh`, `lib/gui.sh`, `lib/qmp_client.py` | OVMF boots (`qemu`, `iso`, `watch`, `gui`); one shared QMP/QGA client |
| `lib/vmspawn.sh` | `vmspawn` — UEFI + TPM boot without KVM |
| `lib/suite.sh` | `suite`, `status` |
| `lib/gate.sh` | `gate` — the promote-stable release gate |
| `lib/isoinstall.sh` | `iso-install` — ISO booted under UEFI, its own installer, firmware boot of the result |
| `lib/a11y_client.py` | AT-SPI accessibility-tree client used by `app` |
| `mcp/shani_harness_mcp.py` | MCP server exposing `app` and harness commands to AI agents |

Where each kind of file lives:

| directory | holds | runs |
|---|---|---|
| `lib/` | the harness commands | via `testbed <command>` |
| `slot-tests/` | checks that run **inside a slot** (`RESULT <name> PASS\|FAIL\|SKIP`) | `slot-test <slot> <name>` |
| `boot-probes/` | scripts run **inside a firmware boot** of an install (facts, proofs, UKI rebuilds) and the host-side verifiers of their output | `iso-install --boot-only --console-put=boot-probes/<x>.sh:... --console-exec=...` |
| `app-scripts/` | walks through a real app (`.actions`) | `app ... --script=` |
| `powercut/` | the power-cut scenario runner, its hook, the scenarios and their state log | `powercut/scenario.sh` |
| `tests/` | tests **of the harness itself** (parsers, verdicts, option handling, MCP parity, the negative controls of slot-tests and boot-probes) | on the host, most in CI |
| `tools/` | maintenance: `gen_readme.py`, `mutate.py` + `mutations/` | by hand |
| `docs/` | measured results that are not the README | - |

A test of a product's own code belongs in that product's repo, not here: shani-deploy's
decision and boot-entry tests are in `shani-deploy/tests/`, the dracut module's
dependency check in `shani-install-media/tests/`. They still run from a checkout
next to this one, and `tools/mutate.py` mutates them by relative path.

`slot-tests/backup-snapshots.sh` drives `shani-backup`'s own `btrfs.py` against a
real filesystem inside the slot, because six claims about its snapshot code decide
what its fix has to be: a plain directory cannot be snapshotted, a snapshot cannot
cross a filesystem, the tool names each subvolume relative to the subvolume
*containing* the queried path (so a path built by joining onto the mount point is
wrong in both directions - it returned 27 subvolumes at paths that did not exist),
and a `--readonly` snapshot is deletable after all. It prefers a throwaway
loopback image and **falls back to a scratch subvolume on the slot's own root**,
because the slot has no loop devices at all (`/dev/loop-control` is absent, and
`mount -o loop` exits 32); the scratch subvolume is removed on exit and no
existing subvolume is touched.

`slot-tests/` holds the in-slot function tests (`sign-efi-binary-test.sh`,
`finalize-boot-entries-test.sh`, ...); every slot sees this repo read-only at
`/mnt/testbed`, so run them as `enter blue -- /mnt/testbed/slot-tests/<name>.sh`.
Files with a `# slot-test-mode: boot` header run inside one shared boot via
`slot-test <slot> <name|all>`. Some read their measurements from a capture
directory variable rather than probing inline — `chronoa-driver-tools.sh` from
`$DRIVER_TOOLS_CAPTURE_DIR`, `chronoa-cli-formats.sh` from
`$CLI_FORMATS_CAPTURE_DIR` — which is what lets the matching
`tests/<name>-results.sh` drive the same assertions on the host against
doctored captures, including ones that must FAIL. A capture that measured
nothing must produce a SKIP naming what it did not measure, never a PASS: an
absence-shaped green is a pass that examined nothing. `driver-boot-facts.sh` goes
one step further and runs inside a real firmware boot (`iso-install --boot-only
--console-exec`), printing `DRIVERFACT key=value` lines that
`driver-boot-verify.sh` turns into PASS/FAIL/SKIP about the **claims recorded in
the repos' AGENTS.md** — so a claim that goes stale goes red rather than quietly
becoming wrong. `tests/driver-boot-verify-results.sh` proves that checker can say
no before a boot is trusted to say yes. `pad-pointer-facts.sh` makes shani-shell's
game-controller pointer (a uinput mouse: the right stick, LB + stick as a wheel,
RT's click) in a firmware boot and reads it back through evdev - the one place it
is safe to, since a uinput device made under nspawn or the shell's dev container
belongs to the host's kernel and moves the developer's pointer. The builder
mounts shani-shell at `/opt/shani-shell` for its `--console-put`;
`pad-pointer-verify.sh` judges the log, `tests/pad-pointer-verify-results.sh`
proves it can say no. `suspend-facts.sh` suspends a firmware boot's own kernel
with `rtcwake` - s2idle, and S3 when `iso-install --acpi-s3` offers it - first
with the hardware watchdog off (the control: does this VM sleep at all), then as
shani-settings ships it (`RuntimeWatchdogSec=30s`), each sleep longer than the
watchdog's timeout. A sleep counts only when the kernel's own suspend counter
moved and the machine came back in the same boot; one that never reports back
is a FAIL that `suspend-verify.sh` names RESET or HUNG from the serial log. The
VM's RTC alarm wakes S3 but never s2idle, and a PS/2 key does not wake s2idle
either (measured 2026-12-18), so `iso-install --wake-after=S` presses the ACPI
power button S seconds after each `TESTBED_SLEEPING` line, unless the guest has
printed `TESTBED_AWAKE` since (a press on a running guest powers it off).
`tests/suspend-verify-results.sh` proves it can say no. A VM has no laptop
embedded controller: this answers "does this kernel and our watchdog setting
suspend and resume", not "does a given laptop".
`fresh-user` is the "what a new install gives a
new person" check: it creates a user from `/etc/skel` as the installer does, then
checks that user's first zsh/bash/fish (no errors, fastfetch greeting, starship),
that every tool the shipped shell/git configs call is installed, `/etc/tmux.conf`
and the delta pager, the Nerd Font on desktop profiles, and that every key in
every shipped `*.gschema.override` exists in the image (with a negative control).
`tests/` holds this repo's own tests (e.g. `tests/app-actions.sh`, the real
Xvfb + GTK test of the `app` action layer).

The `systemd-inhibit` stub is still generated at runtime
(`_ensure_inhibit_stub` writes `disk/.systemd-inhibit-stub.sh`), because it
is bind-mounted by path.

### `--local-src` overlays are reverted automatically

`--local-src` copies scripts/units into the slot's persistent overlay upper
layer. They used to stay there, so a later run *without* `--local-src`
silently kept booting the old overlaid copies. Every overlaid path is now
recorded in `disk/nspawn-overlay-<slot>/.local-src-overlaid` and removed from
the upper layer at the start of the next run, before the overlay is mounted,
so each run sees exactly the overlays it asked for and nothing else. `status`
shows how many are pending revert.

### `suite` and `status`

`suite` runs the mandatory sequence (`clean → ca → bootstrap → upgrade →
rollback → clean`) in one invocation, with per-step timing, a PASS/FAIL
summary and `disk/suite-<epoch>.json`. A failing step stops the sequence but
the final `clean` still runs. `--local-src` defaults to
`/opt/shani-deploy/scripts` when that checkout is mounted.

```bash
./run_in_container.sh build.sh test suite -p gnome
./run_in_container.sh build.sh test status      # read-only: images, loops, slots, overlays
```

### `gate`: only tested builds become stable - image and ISO separately

`gate -p <profile>` tests the **published** candidates the way users get them
(SHA-256 + GPG against the pinned fingerprint, the self-updated
shani-deploy, updates run like the timer runs them: a channel, no `--force`,
so an older remote is "no update needed", never a downgrade). The base image
(`latest.txt`) and the ISO (`iso-latest.txt`) are separate artifacts, built
on different days, and get separate results:

| phase | journey | steps | counts for |
|---|---|---|---|
| iso | a new user installing the candidate ISO | `iso-install` → identity → checks (+launchers) → first update on the **stable** channel → identity → (if it updated) checks → rollback | `gate-<profile>.iso.passed` |
| fresh | a new user reaching the candidate image | on the iso phase's machine (or an `iso-stable` install if that ISO failed): update on the **latest** channel → identity → checks (+launchers) → rollback | `gate-<profile>.image.passed` (with upgrade) |
| upgrade | an existing user on stable | stable image → update to the candidate → identity → checks → rollback | `gate-<profile>.image.passed` (with fresh) |

checks = verify-boot, slot-tests (`boot-health`, `fresh-user` - features
newer than the image's packages report `SKIP` - and `launchers` where the
Flatpak layer exists, i.e. ISO installs) and a desktop screenshot. identity
reads `/etc/shani-version`, so a build published mid-gate fails instead of
being promoted untested. `promote-stable.sh --only=image --expect=<file>`
and `--only=iso --expect-iso=<date>` promote each one only from its marker;
`promote-stable.yml` runs both steps independently. `--skip=iso,fresh,
upgrade,desktop`, `--keep`, `--reuse-install` (local iteration: boots the
last iso-install instead of reinstalling; never writes markers). Downloads
use a public-only keyring, so CI needs no secrets for the gate.

```bash
./run_in_container.sh build.sh test gate -p plasma
```

### `iso-install`: install the way a user does

The fresh phase's install is not the fast bind-mount path
(`bootstrap --from-iso`, which runs the ISO's scripts in the builder
container). `iso-install -p <profile> --iso=<iso-latest|iso-stable|date|file>`:

1. boots the ISO under OVMF with a software TPM and `install.img` as a
   blank virtio disk - firmware, the ISO's bootloader, kernel, initramfs,
   live root;
2. in the live session, through the ISO's own qemu-guest-agent, runs the
   installer exactly as os-installer does (read from its source): `/bin/bash
   /etc/os-installer/scripts/<step>.sh` for prepare, install, configure, as
   the live user, in a pty, cwd `/`, with only that step's `OSI_*`
   variables - so the ISO's own tools and kernel do the install;
3. boots the installed disk through the same NVRAM and TPM (the boot entry
   configure.sh wrote) to a login prompt; its console reaches
   `disk/iso-install-boot-console.log` through systemd-stub's SMBIOS
   kernel-cmdline-extra (`console=ttyS0`, the only change to the system).

`--first-screen=FILE.ppm[:SECS[:MIN_SPREAD]]` (with `--boot-only`) keeps what a
person sees on the first switch-on: screendumps until the picture settles and
its pixel spread exceeds MIN_SPREAD (default 16), saved as FILE. A boot splash
or two lines of console text also "draws something" (niri/greetd logs measured
spread 34), so pair it with `--console-exec` waiting for that desktop's first
setup process and raise MIN_SPREAD when the frame must show the UI - `gate` does
the process wait (`iso:first-screen`: `qs -c shani-setup`,
`gnome-initial-setup`, `plasma-setup`), before any check adds an account.

Not covered: clicking the os-installer GUI pages (they only collect the
`OSI_*` values), and Secure Boot (MOK enrollment needs MokManager).
`--boot-only` firmware-boots whatever `install.img` holds: with the last
iso-install's NVRAM and TPM when it is still that disk, or with fresh ones
when `bootstrap`/`install` has re-created it since (a new inode) - so a
bootstrap disk gets a real UEFI + TPM boot and `--console-exec` too.
`--reset-firmware` forces fresh NVRAM and TPM.
`--disk-bus=virtio|usb|uas|ehci` attaches the target disk on another bus
(default virtio): `usb` is usb-storage on xHCI, `uas` USB Attached SCSI on
xHCI (most SSD enclosures), `ehci` usb-storage on USB 2. `--boot-disk-bus=`
boots the installed disk on a different one (default: the install bus) - the
same disk on another port or controller. This is how a USB-SSD install was
found to hang in the dracut initqueue (2026-10-08: `uas`/`usb_storage` are
modules on the Arch kernel and the hostonly initramfs had neither), which
virtio could never show: `virtio_blk` is built in. OVMF has no UAS driver, so a
`uas` disk installs but cannot firmware-boot ("No bootable option or device
was found"); boot it with `--boot-only --boot-disk-bus=usb`.
With `--console-exec`, this is
how a check sees what only a real boot shows: `systemd.volatile=state`'s
empty `/var`, the real kernel, the TPM. `--console-get=REMOTE:LOCAL` brings a
file back out of that same boot (base64 over hvc0), which is how to capture a
real Wayland compositor's own screenshot: QMP screendump sees the VGA console,
not the DRM framebuffer niri paints. Under TCG keep the host otherwise
idle: a loaded host stalls the guest kernel in timer calibration
(`tsc: Unable to calibrate against PIT`). Uses KVM when present; under
TCG (this host) the live boot takes ~80 s, the install ~23 min, the
installed boot ~95 s. `tests/iso-install-runner.sh` checks the in-guest
runner against os-installer's contract in a container.

```bash
./run_in_container.sh build.sh test iso-install -p plasma --iso=iso-latest
```

### Any published release: `--from-r2`

`bootstrap`, `install` and `suite` take `--from-r2`: instead of a local
build under `cache/output/`, they install a **published** release from
Cloudflare R2's public endpoint (`$R2_PUBLIC_BASE`, default
`https://downloads.shani.dev`, the layout `scripts/build-iso.sh --from-r2`
uses): `<profile>/latest.txt` or `stable.txt`, then
`<profile>/<date>/<image>.zst` plus `.sha256` and `.asc`, and
`flatpakfs`/`snapfs` layers when published. Each file must pass SHA-256
and a GPG signature by `GPG_KEY_ID` or it is deleted and the command dies.
Downloads resume (`curl -C -` into `<file>.part`), log their size every
30 s, and abandon any transfer slower than 100 KB/s for 60 s. No
credentials are needed; the pointer falls back to the `r2:` rclone remote
when `R2_BUCKET` is set.

```bash
./run_in_container.sh build.sh test bootstrap -p plasma --from-r2
./run_in_container.sh build.sh test suite -p cosmic --from-r2
```

### Unpublished packages in a real slot: `--local-pkg`

`desktop` and `probe` take `--local-pkg=<name|file.pkg.tar.zst>`, repeatable
(or `SHANIOS_TEST_LOCAL_PKGS=a,b` for every command). The package's files
are extracted over the slot's overlay before it boots, recorded with the
`--local-src` overlays, and reverted on the next run without it. A bare
name resolves to the newest build under `/opt/shani-pkgbuilds/<name>/`
(`run_in_container.sh` mounts the sibling `shani-pkgbuilds` read-only). It is
a file overlay, not a pacman install: the `.install` scriptlet does not run,
and files a newer version deletes stay present.

### `desktop` for Plasma

On a Plasma slot, `desktop` logs in a **fresh user created from
`/etc/skel`**, applying its global theme the way `startplasma` does on a first
login. It then runs `kwin_wayland` nested on an X11 display with
`plasmashell`, and captures the X side with `import`. KWin's own
`ScreenShot2` API is not used: on a headless virtual output every capture
either came back `Cancelled` (QPainter) or never returned (OpenGL). The GPU
render node is bound in when the host has one.

```bash
# headless, on a private Xvfb; screenshot -> test-env/shots/
./run_in_container.sh build.sh test desktop blue
# the unpublished package, before publishing it
./run_in_container.sh build.sh test desktop blue --local-pkg=shani-desktop-plasma
# on YOUR screen, usable for 10 minutes (run `xhost +local:` on the host first)
./run_in_container.sh build.sh test desktop blue --display=host --hold=600
```

### `desktop --tour`: every shell surface, not one screenshot

On Niri, `desktop` runs the session from the installed image with a fresh
account and a private nested display. It checks the requested output size,
opens Launcher, Settings and Layout Switcher, evaluates a calculation,
creates a folder in Files, opens the keyboard's emoji picker, and opens
Chronoa with its bridge connected.
Each surface must produce a Wayland screenshot that differs from the
desktop. Use `--size=390x844` for a phone-sized output and
`--size=820x1180` for a tablet-sized output.

The Niri ISO gate also runs through greetd in the firmware-booted guest.
It uses a VirGL display backed by a private Xvfb and captures the setup,
first desktop and returning login screen from their own Wayland outputs.
The setup probe submits a disposable account through the same setup
validation, account creation and PAM session launch used by the UI.

`boot-probes/niri-first-login.sh` tells two no-screenshot cases apart. A
broken first boot (missing greetd, niri or `qs`, no login target, a failed
login unit, or setup stuck on a live output) prints `RESULT ... FAIL` and
fails the gate. A guest that exposes no Wayland output (`niri msg -j outputs`
is `{}` and `grim` says `no wl_output`, even with a connected DRM connector)
prints `RESULT niri-first-login SKIP (...)` with the observed reason and exits
77. The gate marks that step `SKIP(blocked)` and writes no `.passed` marker,
so promotion stays blocked instead of a SKIP quietly counting as a pass. A
console-text file, an empty file or a truncated PNG is never a UI frame.
`tests/niri-first-login-results.sh` covers both outcomes on the host.

`desktop <slot> --tour` opens each real surface of the image's desktop in
turn and requires it to *change the screen* - more than 0.5 % of its pixels
against the desktop shot - because a screenshot that merely exists proves
nothing. GNOME runs `gnome-shell --unsafe-mode` and drives it with
`org.gnome.Shell.Eval` (overview, app grid, calendar, quick settings, a
notification, the lock screen); Plasma drives plasmashell/KRunner over D-Bus
and launches Dolphin, Konsole, System Settings and the real lock-screen
greeter (`kscreenlocker_greet --testing`). Ported from shani-pkgbuilds'
`shani-desktop-plasma/tests/plasma-session.sh`, which does this for the theme
in a hand-assembled container; here it is the shipped image.

### `vmspawn`: UEFI + TPM boots without KVM (host-only)

`systemd-vmspawn` boots OVMF → systemd-boot → the UKI with a software TPM
(swtpm), and works with `--kvm=no`: the real `shanios-gnome` ISO reached its
login prompt in about 4 minutes on this no-KVM host. The image is booted
through a qcow2 overlay inside a throwaway systemd container, so nothing is
written to it and no new files appear in `disk/` apart from the console log.

```bash
../shani-testbed/testbed vmspawn                                   # disk/install.img
../shani-testbed/testbed vmspawn --iso=cache/output/gnome/<date>/<name>.iso --timeout=900
```

It is the tool for what nspawn can't show: boot-entry selection and the
`+3-0` hard-failure fallback, TPM2 enrollment/unlock, and booting a rebuilt ISO.

#### Capture the guest framebuffer

```bash
../shani-testbed/testbed vmspawn --tpm=no --until='login:|Reached target Graphical Interface' \
    --screenshot=/tmp/niri.ppm --screenshot-delay=35
```

Screenshot mode keeps the serial console and adds a VirtIO GPU and a private
QMP socket to the QEMU process started by vmspawn. It installs both VirtIO
display packages in the throwaway builder container. The delay (20 seconds
by default) gives the graphical session time to start after the boot marker.
The PPM is checked before success is reported: a frame of VGA text (a handful
of glyph colours on a nearly black screen) FAILS the command rather than being
passed off as the greeter. `visual_progress.py ui` is the discriminator.

QMP cannot show the compositor's own output on this guest: fbcon holds the
virtio-vga scanout even while niri runs. For the real first screen, capture it
inside the boot with niri's own Wayland socket and bring the PNG out over hvc0:

```bash
cd ../shani-install-media
./run_in_container.sh build.sh test iso-install -p gnome --boot-only --iso=iso-latest \
  --boot-gpu=virtio \
  --console-put=/opt/shani-testbed/boot-probes/greeter-screen.sh:/tmp/gs.sh \
  --console-exec="bash /tmp/gs.sh /tmp/greeter.png" \
  --console-get=/tmp/greeter.png:$HOME/greeter.png --boot-timeout=900
```

**SPICE desktop (`--boot-gpu=spice`).** virtio-vga on a SPICE socket with the
`com.redhat.spice.0` channel, as virt-manager sets up a desktop VM, and a real
`remote-viewer` connected from a private Xvfb. `boot-probes/spice-resize.sh`
prints `TESTBED_RESIZE WxH`, the testbed resizes the viewer's window, and the
probe reports what the virtual GPU offers and what niri uses, first as shipped
and then with `spice-vdagentd` started. Measured 2026-12-24 under TCG: the
viewer window was resized each time, but the guest's `Virtual-1` stayed
1280x800 in both cases, and niri listed no output (the limit below). Packages
the builder's aged sync database names but the mirrors dropped come from the
Arch Linux Archive.

`--boot-gpu=virtio` matters: the default `-vga std` gives a DRM card but **no
render node**, and measured boots then showed niri with no Wayland socket at
all. `boot-probes/greeter-screen.sh` finds the greeter user's `XDG_RUNTIME_DIR`
and `WAYLAND_DISPLAY` (bare `grim` in the debug shell says `no wl_output`
because it has neither), waits for the socket (the serial login prompt comes
first under TCG), reads `niri msg -j outputs`, and exits non-zero unless `grim`
wrote a substantial PNG. `tests/greeter-screen-results.sh` proves both
directions without a boot. No nested compositor or Weston is involved; this is
the greeter niri started through greetd.

**Measured limit (2026-11-27).** On this QEMU host even with a render node and
a connected `Virtual-1`, the real greetd niri has a Wayland socket and
`qs -c shani-setup`, but `niri msg -j outputs` stays `{}` and `grim` answers
`no wl_output`. VNC scanout and an explicit `debug.render-drm-device` did not
change it. So the probe FAILs and no UI PNG is returned: that is the honest
answer, not a console frame renamed as a greeter screenshot. The guest's
compositor-side reason is still open; a VM with working DRM output should let
this same command capture the real setup screen.

#### `--commit`: keep the guest's writes (opt-in)

The qcow2 overlay is **discarded on exit by default**, so the guest's writes
never reach the image. That's the right default — a boot must not scribble on
`install.img` — but it silently makes an entire class of question unanswerable:
anything where the boot is *supposed* to change the disk.

```bash
../shani-testbed/testbed vmspawn --commit              # commit the guest's writes into install.img
```

Those tests don't fail; they read the pre-boot state, which is indistinguishable
from the boot having done nothing. The give-away is a guest that **deletes** a
file, reboots, and finds the file still there. Use `--commit` for anything that
asserts a boot *changed* something — a dracut hook rewriting `loader.conf`, a
service clearing a marker, a deploy flipping a slot. It mutates the image, hence
opt-in. `tests/vmspawn-args.sh` covers the flag, and every run logs which way it
went.

## The local mirror

`shani-deploy.sh` hardcodes `R2_BASE_URL="https://downloads.shani.dev"` with
no override hook, and this harness deliberately does not patch that (that
would mean testing a modified binary, not what actually ships). Instead:

- `../run_in_container.sh` passes `--add-host=downloads.shani.dev:127.0.0.1`
  to `test` commands, so the domain resolves to the container's own
  loopback — except `test gate`, anything with `--from-r2`, and
  `SHANIOS_TEST_REAL_R2=1`, which must reach the real R2 (with the mapping
  and no `serve` running, every download fails "after 0 ms")
- `cmd_ca` mints a CA + leaf cert for that exact CN
- `cmd_bootstrap` trust-anchors the CA **inside `@blue`/`@green`**
  (Arch/p11-kit: `trust anchor` + `trust extract-compat`) at receive time
- `cmd_enter` bind-mounts a hosts file into the slot so DNS resolution
  matches, and swaps in the `systemd-inhibit` stub script (there's no
  logind session in a one-shot `nspawn` invocation)

Net effect: the real, unmodified `shani-deploy` binary already inside the
received image hits `https://downloads.shani.dev` exactly as it would in
production, and lands on `cmd_serve` instead — real HTTPS, real cert
validation, zero code changes anywhere.

The on-disk layout of `OUTPUT_DIR` and the real R2/SourceForge remote are
**identical** (compare `scripts/upload.sh`'s `R2_SUBPATH="${PROFILE}/${RESOLVED_DATE}"`
against `shani-deploy.sh`'s `r2_image_path="${REMOTE_PROFILE}/${REMOTE_VERSION}/${IMAGE_NAME}"`),
so `cmd_serve` serves `OUTPUT_DIR` completely as-is — nothing is
staged, copied, or reshaped.

**Important:** none of this ever touches the original `.zst` or any repo
other than the received `@blue`/`@green` subvolumes on `test-env/disk/root.img`
(persisted on the host, like everything else `../run_in_container.sh` mounts
— re-running `bootstrap` deliberately wipes and re-receives them from
scratch, same as `disk` wipes and recreates both loop images). The CA anchor
is the one deliberate, documented on-disk change made to a received image;
the hosts file and `systemd-inhibit` are bind-mounted in transiently, per
`nspawn` invocation, never written to `@blue`/`@green`.

### Beyond `downloads.shani.dev`: any external host

Some fixes call out to a hardcoded URL that **isn't** `downloads.shani.dev`
— e.g. the self-update path's `raw.githubusercontent.com` — and testing them
used to mean hand-rolling this exact CA/hosts/serve pattern from scratch in a
one-off script (see `test-env/self-update-test.sh`'s own comments for what
that looked like). `cmd_ca` and `cmd_enter` generalize it:

- `cmd_ca [extra-host ...]` mints one more leaf cert per extra hostname,
  signed by the **same** test CA (`downloads.shani.dev` keeps its historical
  `server.crt`/`server.key`; every other host gets `<host>.crt`/`<host>.key`
  under `test-env/disk/ca/`). Since a slot only ever needs to trust the CA
  once (at `bootstrap` time), it automatically trusts every leaf cert minted
  under it afterward too — no additional `bootstrap` or per-host trust step:

  ```bash
  ./run_in_container.sh build.sh test ca raw.githubusercontent.com
  ```

- `cmd_enter` (and `verify-boot`) build the slot's `/etc/hosts` from the
  host's own hosts file plus one `127.0.0.1 <host>` line per extra hostname
  `cmd_ca` has a leaf cert for (`_ensure_test_hosts_file`, scanning
  `test-env/disk/ca/*.crt`) — regenerated on every `enter`, so a host `ca`'d
  after the slot was last entered is picked up on the next one, with no
  manual `/etc/hosts` editing anywhere.

- To serve genuinely different content for the second hostname (rather than
  reusing `OUTPUT_DIR`), run a second, independent `serve` in its own
  session on a different port with that hostname's own docroot/cert-host:

  ```bash
  ./run_in_container.sh build.sh test serve 8443 /some/other/docroot raw.githubusercontent.com &
  ```

  `cmd_serve`'s default arguments (port 443, `OUTPUT_DIR`,
  `downloads.shani.dev`) are unchanged, so every existing call site keeps
  working untouched — `docroot`/`cert-host` are purely additive.

Verified live: a second `serve` instance standing in for
`raw.githubusercontent.com` on port 8443 was reachable from inside `enter`
via plain `curl https://raw.githubusercontent.com:8443/...` — no `--cacert`
needed, since the slot already trusts the whole CA from `bootstrap`.

## install / configure

`cmd_install` and `cmd_configure` run the real, unmodified
`os-installer-config/scripts/install.sh`/`configure.sh`, driven purely by
the `OSI_*` environment variables the real `os-installer` GUI sets — no GUI
involved or needed, same principle as this harness exercising the real
`shani-deploy` binary unmodified. **`cmd_bootstrap` now
calls these two directly** (this used to be a separate, faster
fabricate-only path — `btrfs receive` + snapshot + a manual `gen-efi
configure` call, skipping install.sh/configure.sh entirely — since
replaced with real calls to `cmd_install`/`cmd_configure`, plus one
genuinely test-only step: trust-anchoring this session's throwaway CA into
both slots), so `./run_in_container.sh build.sh test bootstrap -p <profile>`
is real install+configure coverage on every run, not just when `install`/
`configure` are invoked directly.

```bash
./run_in_container.sh build.sh test install -p plasma              # or --encrypted
./run_in_container.sh build.sh test configure -p plasma            # match --encrypted if used
```

- **`install`** creates a fresh, blank, loop-backed **whole-disk** image
  (`test-env/disk/install.img`, default 32G, override with
  `INSTALL_DISK_SIZE`) — deliberately **not** `cmd_disk`'s pre-partitioned
  ESP+Btrfs pair, since `install.sh` does its own GPT partitioning via
  `bits/part.sfdisk` (`sfdisk`) against a whole device. `--encrypted` sets
  `OSI_USE_ENCRYPTION=1` and a test LUKS passphrase (default
  `shanios-test-passphrase`, override with `SHANIOS_TEST_LUKS_PIN`);
  omitted, the install is plain unencrypted Btrfs.
- **`configure`** re-attaches `install.img` (works across a separate
  `run_in_container.sh` invocation — same loop/LUKS-persistence principle as
  `root.img`/`esp.img`, see "Loop-device robustness" above) and runs
  `configure.sh` with a realistic `OSI_USER_*`/locale/keyboard/timezone
  environment (`testuser`/"Test User", `en_US.UTF-8`, `UTC`, `us` keyboard —
  every value overridable via `SHANIOS_TEST_OSI_*`, see `test.sh -h`).

Both scripts run **fully unmodified** — every `OSI_DEVICE_*`/`OSI_USER_*`/
`OSI_ENCRYPTION_PIN`/locale variable they read was found by reading
`install.sh`/`configure.sh` in full, not guessed. Getting there against a
loop device instead of real hardware needed a few harness-side
accommodations (documented at length in `test.sh` itself, right above
`cmd_install`/`cmd_configure`):

- `install.sh`'s `ROOTFSZST_SOURCE`/`FLATPAKFS_SOURCE`/`SNAPFS_SOURCE` are
  hardcoded to `/run/archiso/bootmnt/<os>/x86_64/*.zst` (the live ISO's own
  mount point) — `cmd_install` bind-mounts the real files from `OUTPUT_DIR`
  there (a symlink doesn't work: `install.sh`'s `zstd -d` refuses to follow
  one and silently extracts an empty stream instead — confirmed live).
- `install.sh`'s partition-prefix logic only special-cases `nvme*`/`mmcblk*`
  device names; a loop device's real kernel-assigned partitions
  (`/dev/loopNp1`/`p2`) don't match what it computes for anything else
  (`/dev/loopN1`/`N2`) — bridged with compatibility symlinks rather than
  patching the script (`_make_loop_partition_compat`).
- This container has no live `udevd`, so `/dev/disk/by-label/*` (which both
  scripts mount through exclusively) is created by hand
  (`_ensure_install_by_label_symlinks`) instead of relying on one — same
  principle `cmd_disk` already uses for `root.img`/`esp.img`'s labels.
- `configure.sh` calls `hostnamectl`/`localectl`/`timedatectl` from inside a
  plain `chroot` — on a real install this works because the live ISO's own
  already-booted systemd/D-Bus gets `rbind`-mounted into the target along
  with `/run`. `_ensure_systemd_target_services` fakes the same shape here
  (a `/run/systemd/system` marker plus the standalone `systemd-hostnamed`/
  `systemd-localed`/`systemd-timedated` binaries, not a full boot) so those
  calls succeed instead of aborting `configure.sh` outright.

Verified live end-to-end, both encrypted and unencrypted, with independent
inspection afterward (not just reading `configure.sh`'s own success log):
real GPT partitioning + `mkfs.btrfs`/`mkfs.fat`, real subvolume creation,
real `rootfs.zst`+`flatpakfs.zst` extraction, `testuser` present in
`/etc/passwd`/`/etc/shadow` with a password hash and `wheel` membership,
hostname/machine-id/locale/current-slot all set, real `dracut`+`sbsign` UKI
generation — and, for `--encrypted`, the resulting LUKS2 volume rejects the
wrong passphrase and unlocks cleanly with the configured one
(`cryptsetup open --test-passphrase`).

Needs the sibling `os-installer-config` checkout present on the host (next
to this repo, i.e. `../os-installer-config`) — `run_in_container.sh`
bind-mounts it read-only automatically if found (override the host-side path
with `SHANIOS_TEST_OSI_HOST_DIR`, or the in-container path with
`SHANIOS_TEST_OSI_ROOT`). `check_dependencies_install` (config.sh)
auto-installs whatever `install.sh`/`configure.sh` themselves need that the
builder image doesn't already carry (`sudo`, `parted`, `cryptsetup`,
`firewalld`, `dracut`, ...), same pattern as `cmd_disk` auto-installing
`dosfstools`.

## Quick start

```bash
# from the shani-install-media repo root:
./build.sh image -p plasma            # or whatever profile you're testing
./build.sh release -p plasma latest   # writes cache/output/plasma/latest.txt

./run_in_container.sh build.sh test ca
./run_in_container.sh build.sh test bootstrap -p plasma

# in a separate terminal (blocks in the foreground):
./run_in_container.sh build.sh test serve

# after building + releasing a NEWER image to cache/output — calls
# shani-deploy directly for a real, complete deploy (--channel latest by
# default; add --local-src=/opt/shani-deploy/scripts to test your current
# shani-deploy checkout instead of whatever's baked into the image):
./run_in_container.sh build.sh test upgrade
./run_in_container.sh build.sh test reboot
./run_in_container.sh build.sh test rollback   # if you want to test the recovery path

# to smoke-test the read-only status contract used by Shani Cassini's
# update agent (it does not install or change system state):
./run_in_container.sh build.sh test update-check --local-src=/opt/shani-deploy/scripts

# or all of the above in one go:
./run_in_container.sh build.sh test cycle -p plasma

# the real, unmodified install.sh/configure.sh, driven by OSI_* env vars:
./run_in_container.sh build.sh test install -p plasma
./run_in_container.sh build.sh test configure -p plasma

# on the HOST, not through run_in_container.sh:
test-env/test.sh qemu

# when you're done — releases loop devices, leaves root.img/esp.img in place:
./run_in_container.sh build.sh test clean
```

## What this does NOT simulate

**Container/sandbox runtimes shipped by the OS** (podman, distrobox,
apptainer, lxc/lxd, flatpak, snapd, waydroid, nix) — this harness
deliberately does not drive any of them directly (e.g. actually creating a
distrobox container or launching a Flatpak app inside a test slot). Those
are real upstream projects with their own test suites; what's actually in
Shanios's scope to verify is that a profile's real `package-list.txt` pulls
each one in correctly and its packaged systemd units/hooks install cleanly —
that's exactly what `cmd_pacstrap` (real signature-verified `pacstrap` runs)
plus each package's own `.install` `post_install`/`post_upgrade` hooks
already cover, not a reason to add per-runtime driving code here. `docker`/
`podman` themselves are already load-bearing as the **outer** layer
(`run_in_container.sh`'s runtime detection, "prefer docker, fall back to
podman"); `systemd-nspawn` (`cmd_enter`) and `qemu`/OVMF (`cmd_qemu`,
`cmd_iso`) are the two *inner* execution layers this harness is actually
built around, and both already have real, live-tested coverage above.
AppImage isn't a systemd-managed package at all — nothing at the OS-assembly
layer to verify.

**Kiosk profile:** The `kiosk` profile (`image_profiles/kiosk/`) is configured for single-purpose deployments with a locked-down user session. See `image_profiles/kiosk/package-list.txt` for the package list.

**Profiles:** This repo ships 6 image profiles: `cosmic`, `gnome`, `kiosk`, `plasma`, `server`, and `shared`. Each profile has its own package list and configuration under `image_profiles/<profile>/`.

- `/etc` and `/var` as overlayfs mounts **on a `cmd_bootstrap`-produced
  slot** (real ShaniOS overlays them from `@data`; `cmd_bootstrap` leaves
  them as plain parts of the slot subvolume — fine for deploy/rollback/slot
  logic, not a full persistence test). `cmd_install`+`cmd_configure` set
  these overlays up for real, since that's `install.sh`/`configure.sh`'s own
  job — see "install / configure" above.
- GPG signature verification is only as good as whatever `.asc` file sits
  next to your build output — `./build.sh` should already produce one
- The GUI itself: `os-installer`'s GTK4 frontend is not driven by anything
  here — `cmd_install`/`cmd_configure` run its two backing scripts directly
  via the same `OSI_*` environment variables the GUI would set, which is a
  genuine, complete exercise of the install/configure logic, just without
  clicking through pages. `cmd_iso` gets you to the real, interactive
  installer GUI (see below) if you want to verify the GUI itself, or the
  full disk-selection/encryption-prompt/user-entry flow end to end by hand.

~~The real install flow (`os-installer-config/scripts/install.sh`,
`configure.sh`) itself~~ — **closed**: `cmd_install`/`cmd_configure` now run
both, unmodified, against a real loop-backed whole-disk image (partitioning,
optional LUKS, Btrfs subvolumes, locale/hostname/user/Secure Boot/UKI all
included) — see "install / configure" above for what's verified and how.

`cmd_qemu` (via OVMF) IS a genuine, complete UEFI boot of what
`cmd_bootstrap` sets up — firmware → shim → systemd-boot → the real UKI →
kernel → systemd → GDM, all unmodified. `cmd_bootstrap` used to leave the
ESP completely empty (no bootloader, no UKI — `cmd_qemu` would just fall
through firmware to a PXE attempt), and used a minimal
`@data`/`@swap`/`@etc`/`@var` subvolume set that was enough for the plain
`cmd_enter` overlay (which never reads `/etc/fstab`) but left a real boot
dropping into emergency mode the instant systemd tried to mount anything
`/etc/fstab` references that this set didn't have — `@cache` first, but
every other production subvolume was equally missing. Both are now handled
by `cmd_bootstrap` itself, using the exact subvolume list and per-slot
`gen-efi configure` call a real install performs, so `cmd_qemu` works
against any freshly bootstrapped disk with no manual setup.

`cmd_iso` (via OVMF) is a genuine boot of a real, unmodified installer
ISO — firmware → shim → systemd-boot, presenting the actual live-installer
boot menu ("Shani OS installer (x86_64, UEFI)", the nomodeset variant, EFI
Shell, Reboot Into Firmware Interface) — confirmed live. It's the one part
of the pipeline this harness previously had zero coverage of at all:
`build.sh iso`/`iso-only`/`repack` only build and upload the ISO, with no
boot-test step anywhere. `cmd_iso` doesn't drive the GUI installer itself
(it's interactive by design), but it does give an automated, repeatable
answer to "does the ISO you just built actually boot" — the most common
way an ISO silently breaks (a bad shim/MOK signature, a corrupt hybrid
GPT/El Torito image, a missing kernel module in the live squashfs) shows
up right here, before a human ever needs to sit through it.

Two more gaps found via an actual booted-to-GDM run and fixed to match
production/real-hypervisor behavior instead of leaving the harness to
paper over them:

- `cmd_bootstrap` also creates `@swap/swapfile` now (via
  `btrfs filesystem mkswapfile`, sized to available RAM, skipped if disk
  space is short) — the shipped image's `/etc/fstab` already has a
  `/swap/swapfile none swap defaults` entry, matching
  `install.sh`'s `create_swapfile()`; without the file present a real boot
  fails with "Failed to activate swap /swap/swapfile". Unlike
  `install.sh`, this never calls `swapon` — that would activate swap on the
  *builder host*, not the guest being assembled.
- `cmd_qemu` now passes a virtio-serial channel + `virtserialport` for
  `org.qemu.guest_agent.0`. Every profile (`gnome`/`plasma`/`cosmic`) ships
  `shani-video-guest` → `qemu-guest-agent`, enabled by default; a real
  libvirt-managed VM always provides this channel, and without it the boot
  blocked on "Timed out waiting for device
  /dev/virtio-ports/org.qemu.guest_agent.0".

## Running GUI apps from the test harness (X11/Wayland forwarding)

`cmd_enter`/`cmd_desktop` boot a slot headlessly; there is no desktop to see.
To actually *render* a GTK app (for example, Shani Cassini's Updates page)
against the host's real display, the harness forwards the host's X11 or
Wayland socket through both layers:

1. **Docker layer** (`run_in_container.sh`) — `X11_FORWARD_ARGS` /
   `WAYLAND_FORWARD_ARGS`, conditional on the host actually having a socket
   (`$DISPLAY` / `$WAYLAND_DISPLAY`). Binds `/tmp/.X11-unix` (X11) or just
   the one Wayland file (not the whole `$XDG_RUNTIME_DIR`) into the
   container.
2. **nspawn layer** (`test.sh` `_nspawn_binds()`) — builds `X11_BIND` /
   `WAYLAND_BIND` and wires them into `NSPAWN_ENTER_ARGS` and
   `NSPAWN_FULL_BOOT_ARGS`, so the socket reaches the booted slot too.

This is the standard, long-established way to run a container GUI on the
host's real display (see systemd/systemd#12671). It needs no GPU/EGL for a
plain 2D dialog, and required no changes to any real (non-test) code.

### Prerequisites (host-side, one-time)

- X11 only: run `xhost +local:` on the host **before** starting the
  harness. This is a host-wide access-control change — restore with
  `xhost -` when you're done.
- A real session on the host with MIT-MAGIC-COOKIE auth (e.g. Xorg on a
  vt, `$XAUTHORITY` set). The harness reads it from the env as usual.
- No Wayland here — `WAYLAND_DISPLAY` unset, so the Wayland path is a no-op.

### Running a GUI app inside a slot

```bash
# --local-src overlays the sibling shani-deploy checkout's current scripts
# onto the slot's /usr/local/bin, so you're testing the real edited code.
./run_in_container.sh build.sh test enter blue \
    --local-src=/opt/shani-deploy/scripts \
    -- bash -c '(shani-cassini --section=updates &); sleep 25'
```

To *see* the result, screenshot it from inside the slot — ImageMagick's
`import` is already in the image:

```bash
import -window root /data/screenshot.png
```

`/data` is bind-mounted out through the existing `SHANIOS_TEST_EXTRA_BINDS`
mechanism, so the PNG appears on the host. Bind your own scratch scripts the
same way:

```bash
SHANIOS_TEST_EXTRA_BINDS="/host/path/my-script.sh:/usr/local/bin/my-script.sh"
```

### What this harness proved (and the bugs it caught)

Rendering real dialogs end-to-end is the only way to find yad bugs — reading
`show_dialog()`'s source cannot. Confirmed live against the real yad 15.0
build in the slot:

- **`--image-on-top` was never a yad flag.** Every yad invocation failed to
  parse its command line ("Unknown option --image-on-top", exit 255) *before*
  ever opening a display, and the backend-detection logic treated rc=255 as a
  "bad backend, try next" — so every update dialog had **never actually
  rendered via yad, on any real system, ever**, silently falling through to
  notify-send. Removed; `--image=`/`--on-top` already provide the functionality.
- **Three yad icon crashes** (broken SVG rasterizer via glycin-svg bwrap
  child exits 1 → `gtkiconhelper.c:495` assertion → SIGABRT):
  `show_dialog`'s `--window-icon`, `_run_gui_progress`'s
  `--window-icon="software-update-available"`, and `_run_tray`'s
  `--image="software-update-available"`. Removed all three; `--image=`
  survives where it's needed.
- **`_acquire_lock` failed in headless slots** — `mkdir "$LOCK_FILE"` died when
  `$XDG_RUNTIME_DIR` didn't exist. Added `mkdir -p "${LOCK_FILE%/*}"`.
- **`gnome-terminal --wait` needs a D-Bus session bus** — launches fine, then
  exits ~1s later once activation fails. `_launch_terminal_tail` now waits
  1.5s and checks the terminal PID is still alive; `_run_gui_progress`
  re-shows the graphical view on a failed launch.

### Reusable GUI-verification helper

`test-env/.verify-bin/` holds scratch scripts used for empirical verification
(`alert-fallback-unit.sh`, `termargs3.sh`, `yadaudit.sh`, …). They are bound
into slots via `SHANIOS_TEST_EXTRA_BINDS` exactly like any other script.
`alert-fallback-unit.sh` is a host-side, deterministic unit test of
`show_alert`/`show_dialog`'s fallback paths (stubbed yad + notify-send, clean
minimal PATH so the host's own `/usr/bin/zenity` can't leak in and give a
false rc=1) — the full nspawn harness is flaky in this environment, and the
*positive* paths (real yad dialog rendering) were already verified live.

### Did a GUI step change the screen? `lib/visual_progress.py`

A click that misses, a keystroke into an unfocused window, or a hung app all
leave the framebuffer unchanged, and until now `gui`/`app` called the step done
anyway — the same absence-shaped green this harness keeps paying for. The idea is
AIYantra **Extra**'s `extra_soul_wait` / stall-breaker (a perceptual-hash diff
plus a pixel-change fraction), reimplemented in the standard library so it needs
no Pillow, numpy or imagehash — a test VM is fully ours, so there is no
screen-capture consent to weigh.

It compares two **P6 PPM** frames — exactly what `qmp_client.py screendump` and
`gui --screenshot=FILE` already write — and says whether the screen actually
changed. A cursor blink or a one-pixel jitter stays `same`; a window opening is
`changed`. No new `gui` flag is needed, because `--screenshot=FILE` is an action
you can place *more than once in one boot*:

```bash
# capture before, click, capture after — in one firmware boot
testbed gui --screenshot=before.ppm --click=640,400 --screenshot=after.ppm
# then assert the click did something (exit 0 changed, 2 same, 65 bad input)
python3 lib/visual_progress.py assert-changed before.ppm after.ppm
```

`compare` prints a JSON verdict (`hamming`, `changed_cells`, `changed_fraction`)
and **where** it changed — `region` is the `[x0, y0, x1, y1]` pixel bounding box
of the change and `center` its midpoint, so a slot-test can assert not just that
a click did something but that it opened something *where it should* (a menu to
the right of the click, a dialog in the middle). `assert-changed` turns the
verdict into an exit code a slot-test can gate on.

`settled` is the adaptive wait (Extra's `extra_soul_wait`): instead of a fixed
`--sleep`, screendump a few frames and ask where the animation stopped —

```bash
testbed gui --screenshot=f0.ppm --sleep=0.2 --screenshot=f1.ppm \
            --sleep=0.2 --screenshot=f2.ppm --sleep=0.2 --screenshot=f3.ppm
python3 lib/visual_progress.py settled f0.ppm f1.ppm f2.ppm f3.ppm   # exit 0 settled, 2 never
```

so a slow dialog is waited out and a fast one is not waited on needlessly. The host
self-test `tests/visual-progress-results.sh` proves the verdict goes both ways —
`same` for an identical frame **and** for a cursor-sized dot, `changed` for a
window-sized block — so a check that always said one thing can't hide here.

## Testing GUI apps: `app`

`app` runs any GUI program **inside a slot** (the real installed userspace,
with `--local-src` overlays) and drives it the way a user would: it can wait
for windows, click, type, press keys, scroll, drag, take screenshots and read
the app's accessibility tree, then report the app's stdout and exit code.

- **Display.** `--display=virtual` (default) starts a private Xvfb in the
  builder container. Its socket in `/tmp/.X11-unix` reaches the slot through
  the same `X11_BIND` the host-forwarding path uses, so injected input can
  never land on your real desktop. `--display=host` uses the host display
  `run_in_container.sh` forwards (needs `xhost +local:`), to watch the app on
  your real screen; injected input then goes to your real X session too.
- **Toolkits** are pinned to X11 (`GDK_BACKEND=x11`, `QT_QPA_PLATFORM=xcb`)
  with software rendering. Native-Wayland input injection would need a
  virtual-pointer compositor the image doesn't ship.
- **Accessibility tree.** The app gets a private session bus and runtime dir
  at the same path in the builder container and the slot, so
  `lib/a11y_client.py` can read its AT-SPI tree: role, name, text value,
  states and on-screen box of every widget. This is the native-app analogue of
  a browser DOM: `find=button:^OK$` and `click-element=button:^OK$` work by
  name instead of pixels. Role names are at-spi2-core's current ones
  (`button`, `text`, `frame`, `check box`, ...); run `tree` to see them.
  **GTK4 reports no screen position** (its AT-SPI `SCREEN` extents are always
  `0,0`; only `WINDOW` extents are real), so for a GTK4 app - Shani Cassini,
  Chronoa - `a11y_client.py` maps window coordinates through the X window's
  origin. Before 2026-10-01 every `click-element` on a GTK4 app landed at the
  window's top-left corner; the GTK3 dialog the self-test used to drive hid it.
- **Focus.** The virtual display runs no window manager, so `type`/`key`
  first focus the app's newest window if none of its windows has focus
  (`focus=REGEX` does it explicitly).

```bash
# the harness's own GTK4/libadwaita fixture (the widgets Cassini is built from),
# from the read-only testbed bind every slot has:
./run_in_container.sh build.sh test app blue \
  --run="python3 /mnt/testbed/tests/fixtures/adw_fixture.py entry Demo" \
  --wait-window=Demo:30 --screenshot --type="hello" --click-element='button:^OK$' --wait-exit=10
# -> app exit 0, stdout "hello"

# every Shani Cassini page, like a user: open, require a visible change,
# accessibility lint, then a clean log and 40 seeded random clicks
./run_in_container.sh build.sh test app blue --run=shani-cassini --strict \
  --script=/opt/shani-testbed/app-scripts/cassini-tour.actions
```

Actions (full list in `lib/app.sh`): `wait-window=RE[:S]`, `expect-window=RE`,
`expect-gone=RE[:S]`, `windows`, `click`/`doubleclick`/`rightclick`/`move`
`=X,Y` or `=@WINDOW-RE:X,Y`, `drag=X1,Y1:X2,Y2`, `scroll=up|down|left|right[:N]`,
`type=TEXT`, `key=COMBO` (X keysyms: `Return`, `ctrl+a`), `focus=RE`,
`screenshot[=FILE]`, `tree[=DEPTH]`, `find=QUERY`, `click-element=QUERY[#N]`,
`sleep=S`, `wait-exit[=S]`, `status`, `quit`, and the assertions:

| action | fails when | why it exists |
|---|---|---|
| `a11y-lint` | an on-screen control (button, entry, check box, menu item, ...) has no accessible name | a screen reader announces it as just "button" |
| `expect-changed=REF[:PCT]` | no more than PCT % (default 0.5) of pixels differ from REF | a non-empty screenshot proves nothing: `import -window root` always captures *something* (lesson from shani-pkgbuilds' `plasma-session.sh`) |
| `expect-same=REF[:PCT]` | more than PCT % differ (fuzz 3 %, so anti-aliasing is not a difference) | visual regression against a saved shot |
| `mask=X,Y,WxH` | - | blanks a region (a clock, a spinner) in every later comparison; `mask=` clears |
| `expect-text=REGEX` | tesseract does not read REGEX on screen | "the dialog says X" without knowing where |
| `monkey=N[:SEED]` | the app exits during N random clicks on enabled controls from the accessibility tree | robustness; the seed is printed, so a failure replays |
| `expect-clean-log[=IGNORE]` | app.stderr has GLib/GTK/Qt CRITICAL or WARNING lines not matching IGNORE | name each accepted warning, never all of them |

`--strict` runs the app with `G_DEBUG=fatal-criticals`, so the first critical
aborts it. Any file argument may be written `@out/NAME` (a file in the run's
output directory), so a `--script` can save a shot and compare against it later
(`app-scripts/cassini-tour.actions` does). The same words (without `--`)
work in a `--script=FILE`, on stdin with `--interactive`, and over
`--control=DIR` (one `<id> <action>` line per command on `DIR/cmd.fifo`,
answered in `DIR/reply.<id>.json`).

## Testing web pages: `web`

`web` checks a page or a whole static site in a **real headless Chromium**,
driven over the DevTools protocol by `lib/web_client.py` - standard-library
Python only (`--remote-debugging-pipe` speaks CDP as NUL-delimited JSON on fds
3 and 4), no Node, Playwright or bundled browser. `--site=DIR` serves a
checkout the way **GitHub Pages** serves the four ShaniOS sites
(`lib/web_serve.py`: `404.html` with status 404 for an unknown path - the
SPA-redirect hop shani-blog's `/bookmarks` relies on). Each check prints a
`RESULT` line:

| check | fails when |
|---|---|
| `errors` | an uncaught exception, `console.error`, an HTTP >= 400 response, a failed load, a Chrome issue report (mixed content, CSP, cookies, ...) or a CSP violation event |
| `egress` | the page contacted a host that is neither its own nor `--allow-host` |
| `title` / `lang` | empty `<title>` / no `lang` on `<html>` |
| `a11y-names` | an interactive or image node in the browser's accessibility tree has no name |
| `expect SEL` | the selector matches nothing |
| `errors` / `overflow` / `tap-targets` *per device* | every run checks the three built-in devices - **desktop** 1280x800, **tablet** 820x1180 (touch, 2x), **mobile** 390x844 (touch, 3x); `--devices=` narrows or adds `WxH` - each with a fresh load under its own emulation (errors only that device hits), no horizontal scroll (the innermost unclipped culprits printed as selectors), and on touch devices every control at least 24x24 px (WCAG 2.2 2.5.8; links inside text exempt) |
| `perf` | LCP / CLS exceed `--budget-lcp` / `--budget-cls`; above CLS 0.1 the elements that shifted are printed |
| `offline` | (`--offline`) the service worker does not take control and serve the page with the network cut |
| `spa-fallback` | (`--spa=/path`) an unknown route does not render the app |
| `no-js` | with scripts disabled, nothing readable is on screen, or one element covers 90 %+ of it and no text shows (a full-screen loader only script removes — shani-blog's covered even its own `<noscript>` notice). A `<noscript>` notice is enough to pass |
| `crawl` | (`--crawl=N`) a same-origin page linked from the start page has any of the errors above; judged on the document the browser ends on, so a working SPA redirect is not a broken page. **Crawling zero pages is a FAIL, not a pass** — it is reached when the start page has neither a same-origin `<a href>` page nor a `sitemap.xml` naming one, and reporting "0/0 clean" would be a green check with nothing behind it. Where the only links are `onclick` buttons, the sitemap is used instead and the result says so; if neither exists, the detail names the cause rather than just going red |

**Features, used like a visitor uses them** (`lib/web_features.py`, on every
device, on the start page and one inner page - found from its links or the
site's own `sitemap.xml`). Each is found by role and convention, operated with
real input events, judged by its visible effect, and a new exception or
console error while operating it is a FAIL; a feature the page does not have
is SKIP:

| feature | passes when |
|---|---|
| menu (touch devices) | the hamburger/nav toggle opens the navigation and Escape or a second tap closes it |
| search, search-shortcut | a word from the page typed into the box (opened by its toggle if hidden) produces results; the `/` or Ctrl+K the placeholder advertises focuses it |
| theme, theme-persists, color-scheme | the toggle changes the page's colours and back; the choice survives a reload; with no saved choice the page follows the OS light/dark setting |
| disclosure, dialog | an accordion/disclosure expands and collapses (aria-expanded + its panel); a dialog traps focus, closes on Escape and returns focus to its trigger |
| breadcrumbs, toc, back-to-top, reading-progress | the current crumb is marked `aria-current`; contents links land below the sticky header; back-to-top returns to the top; the progress bar follows the scroll |
| copy-code | the code block's copy button puts that code on the clipboard (read back for real) |
| skip-link, focus-visible, focus-not-obscured, keyboard-trap | the first Tab stop skips to an existing target; every Tab stop shows a focus indicator (WCAG 2.4.7) and is not covered by sticky UI (2.4.11); focus never gets stuck (2.1.2) |
| print | print media keeps the heading visible and a PDF renders |
| contrast | text meets 4.5:1 (3:1 large) in light AND dark, each as a first visit (WCAG 1.4.3) |
| reflow-320, text-spacing, reduced-motion | no horizontal scroll at 320 CSS px (1.4.10); the WCAG text-spacing overrides clip nothing (1.4.12); no long animation with reduced motion requested |
| landmarks, headings, ids, forms, media, head-meta, meta, anchors, images, new-tab-links, site-files | one main, distinct nav labels; one h1, no skipped levels; unique ids and resolvable aria-* references; labelled fields (not placeholder-only); titled iframes, captioned videos; favicon, Open Graph, canonical, parseable JSON-LD; viewport + description; every #anchor has a target; no broken image; target=_blank has rel=noopener; robots.txt, a valid sitemap.xml and a real 404 for an unknown path |

`--no-features` turns them off. Their first run found, on shani-docs: the home
page rendering as bare unstyled HTML in production since 2026-08-29 (the
prerender removed the element the app renders into), the phone layout's card
grid cut off, light-mode code colours at 1.96-3.47:1, the OS dark-mode
setting ignored after the first visit, breadcrumbs without `aria-current`,
two `<h1>` on every doc page, and an undersized, low-contrast top-bar link.

A full-page screenshot per device x mode (light, dark) and a JSON report go to
`disk/web-<epoch>/`. run_in_container.sh mounts the sibling site checkouts at
`/opt/<repo>`:

```bash
./run_in_container.sh build.sh test web --site=/opt/shani-docs --offline --crawl=20 \
  --allow-host=cdn.jsdelivr.net --allow-host=cdnjs.cloudflare.com --allow-host=fonts.googleapis.com
```

The same client runs in CI for all four sites (`shani-ci-commons`
`web-check.yml`, called by each site's `.github/workflows/web-check.yml`).
Its first run found, and these were fixed: shani-blog's CLS of 0.913 (the hero
reflowing 460px behind the loader), an `img-src` CSP gap blocking AdSense's
own pixel, 22 Cloudflare-obfuscated `[email protected]` strings baked into
shani-wiki's code examples, and the wiki's desktop-width horizontal scroll.
The self-test is `tests/run-web-client.sh` (a clean fixture site must pass
every check; a broken one must fail each check it plants a fault for). Each
feature check operates controls by role and by real input events, so the
coordinates it clicks are measured, not assumed: a page that is still
smooth-scrolling when a control is measured (`scroll-behavior: smooth`) moves
the target out from under them, and the click lands on whatever took its
place. `click()` therefore re-measures and waits for the scroll position to
hold still first - the `smooth-scroll` fixture fails the check without that
and passes with it.

## The boot splash: `splash`

`splash` renders shani-splash's theme (`../shani-splash`) the way a boot
draws it, without booting. It generates the theme with the real helper, runs
the real `plymouthd` with its x11 renderer under Xvfb, and draws labels with the
initramfs's freetype plugin and Inter (pango is deleted from the throwaway
container). It then drives every scene: boot, the passphrase prompt, real
keystrokes, the on-screen keyboard and its Shift relabel, key-press feedback,
updates mode, and fresh `--mode=shutdown` and `--mode=reboot` daemons, as
`plymouth-poweroff.service` starts them.

Checks: the script loads with no error, every frame has content, each scene
changes the screen, and Plymouth hands back the typed passphrase. With no
artwork the frames are blank and every check fails, which is the negative
control. Frames and the debug log land in `disk/splash/`. Real input in a real
initramfs is `iso-install --encrypted --boot-only --osk-robot`.

`--osk-robot` does not tap on a timer: it polls QMP screendumps until the OSK
button is drawn (the theme shows it only at the passphrase prompt), then opens
the keyboard and taps the passphrase. A timed robot once typed all 23
characters before the prompt existed (TCG plus the 5 s boot menu) and the boot
waited out its whole timeout. The real frames it saw - `prompt.ppm`,
`keyboard.ppm`, `typed.ppm` - are kept in `disk/isovm/osk-frames/`.
`tests/osk-robot-wait.sh` proves the detector says no to a black splash, a
stray pixel and an empty card.

<img src="docs/screenshots/osk-robot-typed.webp" alt="The robot typing the passphrase on the boot on-screen keyboard" width="640">

*`typed.ppm` from a real encrypted niri install: the robot has opened the
keyboard and typed the passphrase; Enter comes next.*

## What an upgrade changes: `slot-diff`

`slot-diff [--from=SLOT] [--to=SLOT] [--json=FILE]` compares the two
read-only roots on disk (nothing boots): packages added / removed / changed
(each slot's own pacman database), shared libraries that disappear, systemd
units added / removed and their enablement, default `/etc` files whose
content changed, and kernel versions. By default it is current -> other slot,
i.e. after `upgrade` exactly what the next reboot changes. Adapted from
shani-builder's `pkg/checkpkg.sh`, which asks the same questions of one
package before it is published. A report, not a gate.

## Slot tests that only a real image can answer

Besides the earlier ones, `slot-tests/` now has:

- `post-reset-setup` - the state a factory reset leaves behind and the one hook
  that has to clean it up. `shani-reset` wipes `/data`, which takes the `/etc`
  overlay upper layer with it, so **every user account goes** - `/etc/passwd`
  only ever lived there - and so does the root password set at install time. It
  writes `/data/user-setup-needed` on the way out, and `shani-user-setup.path`
  watches that marker, which makes `shani-user-setup.service` the only thing
  that runs on the next boot and has to make the system usable again. Two
  things it now has to get right, and did not until 2026-10-16:
  (a) the reset's own output must name `plasma-setup`, the unit that actually
  creates the account, and not `plasma-welcome` - an in-session tips app that
  is installed and never enabled, and which the message named until then;
  (b) `/etc/skel` must be seeded into a home that already exists, because
  `useradd -m` only copies skel when it *creates* a home, and after a reset the
  home survives in `@home` while the account is created onto it. The seeding is
  add-only: a file the user edited is never reverted, and the first-login pair
  (`.bashrc_shani` plus the autostart entry that `mv`s it over `.bashrc`) is
  never seeded into a home that already has a `.bashrc`, because that would
  replace it on the next graphical login. Negative control: removing the
  never-overwrite guard from the live script really does clobber the user's
  file, and the script is asserted restored afterwards - without that control
  the "is never reverted" check passes just as well when the seeding never runs
  at all, which is what the first version of this test did. A real
  `shani-reset` is deliberately **not** run here: it ends in `systemctl reboot`
  and the harness session has no real PID 1 to reboot, so the messaging is
  driven through `--dry-run --yes` (the same code path, no wipe) and the
  behaviour through the real service reacting to the real marker;
- `unit-verify` - `systemd-analyze verify` over every unit ShaniOS ships
  (shani-* packages and image overlays), unstubbed, plus every load-time
  complaint PID 1 logged this boot;
- `initramfs-drivers` - every `shanios-*.efi` on the ESP carries the drivers a
  root disk can need (uas, usb_storage, thunderbolt, SD/eMMC, NVMe/VMD,
  ata_piix, Hyper-V, dm_crypt, an I2C keyboard), read from the UKI itself with
  `lsinitrd`. A driver built into the kernel passes. A hostonly initramfs left
  uas/usb_storage out of a USB-SSD install and it hung in the initqueue; the VMs
  boot from built-in virtio_blk, so no boot test could have seen it. Negative
  control: the same listing with uas removed must be flagged;
- `config-validators` - visudo, udevadm verify, testparm, `sshd -t`, polkitd's
  own rule compilation, tmpfiles/sysusers dry runs, `firewall-offline-cmd
  --check-config` and `dconf compile` against the INSTALLED `/etc`, each with a
  deliberately broken negative control;
- `sysctl-hardening` - the kernel values the shipped `sysctl.d` files ask for,
  read back from `/proc/sys`, each compared against what those files actually
  resolve to. `config-validators` proves every key *parses and exists*; this
  proves it is *in effect*, which is the question that matters - a later file,
  a service re-running `sysctl` after boot, or NetworkManager rewriting
  per-interface values all produce a green repo check and an unhardened machine.
  Its four negative controls deliberately expect wrong values for keys the
  config really sets, and the run FAILS if any control does not fail, so a
  comparison that stopped comparing cannot read as a pass. Verified 2026-10-07
  against a privileged Arch container with real `systemd-sysctl` 262 applying
  the real files: 30 pass / 0 fail, and both directions of regression were
  proven detectable (a rogue drop-in re-setting `rp_filter=1` and a config
  regressed to `use_tempaddr=0` each produced a FAIL naming the key).

  Its comparisons are also proven **from this host**, which a slot-test usually
  cannot be: `SYSCTL_TEST_PROC_SYS` / `SYSCTL_TEST_CONF_DIRS` point the real
  script at fixtures (they default to the real paths, so a slot is unaffected),
  and `tests/sysctl-hardening-results.sh` runs it against a fake `/proc/sys` and
  a fake `sysctl.d`, requiring each check to go red when its value is wrong -
  drift between kernel and config, a config regressed in step with the kernel, an
  absent key reporting SKIP, and no config files at all. 19/19, and each of
  three deliberately-broken copies of the script fails it. **It also asserts the
  aggregator's own contract**, which is the bug that made the first version
  worthless: see below.

  **The first version of this slot-test could not have failed a run.** Its rows
  read `RESULT <name> net.ipv4... = 0 (config agrees)` and
  `RESULT <name> kernel has '0', config resolves to '2'` — **neither contains
  the word `PASS` or `FAIL`**, and `lib/boot.sh` decides a slot-test's outcome
  with `grep -c '^RESULT .* PASS'` / `FAIL`. On a machine with a real drift the
  harness therefore counted **3 pass, 0 fail** and would have reported
  `slot-test PASSED`. Measured after the fix on the same drift (a rogue later
  file re-setting `rp_filter=1`): **38 PASS, 3 FAIL → slot-test FAILS**, which
  is the whole point of the test. Found only by counting the rows the harness
  would actually match, which is why `tests/sysctl-hardening-results.sh` now
  asserts that count in both states rather than only the row text. `res()`
  stays for SKIP and informational rows; `pass_()` / `fail()` put the verdict
  word in the message, and a broken control is reported through `fail()` so the
  mechanism cannot itself go unobserved.

  What that does **not** prove is that real `systemd-sysctl` applies the real
  files; that remains the slot run's job;
- `service-start` - every opt-in service a user can turn on (Samba, NFS,
  libvirt, sshd, cups, avahi, caddy, fail2ban) must actually start; on failure
  the package-owned `/var` paths that are missing are printed. It found that
  smb/nmb/winbind, rpc-statd, libvirtd **and AppArmor** failed on every fresh
  install: `/var` is a tmpfs (`systemd.volatile=state`) and the `/data/varlib`
  binds start empty, so directories packages ship under `/var` never existed.
  Fixed in shani-install-media by `scripts/gen-var-tmpfiles.sh` (tmpfiles.d
  entries generated from pacman's mtree at image build) and verified on a
  real UEFI boot;
- `repo-pytest` - Shani Cassini's, Chronoa's and Backup's own test suites on
  the image's Python/PyGObject/GTK/libadwaita (pytest fetched into /tmp with a
  copy of the pacman db, widgets on GTK's Broadway backend - nothing is
  installed into the slot);
- `disk-layout` additionally checks every fstab mount is live and both slots
  have a UKI or loader entry on the ESP.

`slot-test --volatile` boots the slot with `/var` an empty tmpfs
(`systemd-nspawn --tmpfs=/var` - not `--volatile=state`, which would also make
`/etc` read-only, unlike ShaniOS's writable `/etc` overlay), as on real hardware. Plain nspawn boots see the image's
whole `/var`, which is how the `/var` failures above stayed invisible to every
earlier slot-test. Slot-tests that ask pacman read the slot's database from its
read-only subvolume (`slot-tests/_pacdb.sh`), since a real boot has none.

## One harness run at a time

Every command that touches the disk takes `disk/.testbed.lock` (flock; works
across separate `run_in_container.sh` containers). A second run fails at once
naming the holder instead of corrupting shared state - two overlapping
`iso-install` runs once left swtpm's state unreadable. Read-only commands
(`status`, `serve` - which runs beside `upgrade` by design -, `web`, `slot-diff`, `watch`, help) do not take it.

## AI agents: the MCP server

`mcp/shani_harness_mcp.py` is a stdio MCP server (Python stdlib
only) that gives an AI agent the same loop Claude in Chrome gives it for web
apps: look (`app_screenshot` returns an image, `app_tree` the accessibility
tree), act (`app_click_element`, `app_click`, `app_type`, `app_key`,
`app_scroll`, `app_drag`, ...), look again, and finally `app_stop` for the
app's stdout/stderr/exit code. `harness_run` runs an allow-listed harness
command (`status`, `verify-boot`, `probe`, `upgrade`, `rollback`, `suite`,
`vmspawn`, ...). One app session at a time; it runs through
`run_in_container.sh app --control=disk/mcp-session`.

```bash
claude mcp add shani-harness -- python3 /path/to/shani-testbed/mcp/shani_harness_mcp.py
```

Typical agent prompt: *"Start `shani-cassini` in the blue slot, walk through every
tab, and report UI/UX problems with screenshots."*

## Reference (generated from the code)

These tables are rebuilt by `tools/gen_readme.py` from the dispatcher in
`testbed`, `lib/usage.sh`, `mcp/shani_harness_mcp.py` and `slot-tests/`, and
`tests/readme-generated.sh` fails when they are stale - so unlike the prose
above, they cannot describe a command that no longer exists. Do not edit
between the markers; edit the source and rerun the generator.

### Commands

<!-- BEGIN GENERATED: commands -->
| command | arguments | what it does (lib/usage.sh) | runs | via MCP |
|---|---|---|---|---|
| `disk` |  | Kept for compatibility: ensures /dev/disk/by-label exists and removes the legacy root.img/esp.img pair | container (lib/disk.sh) | `harness_run` |
| `pacstrap` | `-p <profile> [pkg ...]` | Real signature-verification smoke test: runs an actual `pacstrap` against that profile's real pacman.conf into a throwaway target (removed on success), using the builder container's real, already-populated pacman keyring | container (lib/install.sh) | `harness_run` |
| `ca` | `[extra-host ...]` | Generate a throwaway CA + a leaf server cert for downloads.shani.dev, plus one more per extra hostname given (e.g. ca raw.githubusercontent.com) | container (lib/pki.sh) | `harness_run` |
| `bootstrap` | `-p <profile> [-d latest\|stable\|<date>] [--encrypted] [--from-r2]` | Runs the REAL install.sh+configure.sh (calls cmd_install/cmd_configure directly) to produce @blue/@green, plus one genuinely test-only step: trust-anchoring this session's throwaway CA into both slots | container (lib/install.sh) | `harness_run` |
| `serve` | `[port] [docroot] [cert-host]` | Serve a docroot as an HTTPS stand-in for cert-host (default: cache/output as downloads.shani.dev) | container (lib/pki.sh) | `harness_start` |
| `enter` |  | Enter a slot via systemd-nspawn (requires <blue\|green> [--boot] [--local-src=<dir>] [--local-pkg=<name\|file>] [--repo-pkg=<name,...>] [cmd...]) | container (lib/boot.sh) | `harness_run` |
| `verify-boot` |  | **no line in lib/usage.sh** - `testbed --help` does not list it | container (lib/boot.sh) | `harness_run` |
| `desktop` | `<blue\|green> [--de=auto\|gnome\|plasma\|niri] [--display=virtual\|host] [--size=WxH] [--hold=SECONDS] [--local-pkg=<name\|file>] [--exec="cmd"] [--out=<file.png>] [--timeout=N] [--settle=N] [--local-src=<dir>]` | Real desktop verification via nspawn -- no VM | container (lib/boot.sh) | `harness_run` |
| `probe` | `<blue\|green> --exec="cmd" [--timeout=N] [--settle=N] [--local-src=<dir>] [--local-src-chronoa=<dir>] [--timeout=N] [--settle=N] [--local-pkg=<name\|file>]` | Generic live-boot diagnostic: boots the slot for real (--boot), nsenter's in once a Multi-User/Graphical target is reached, runs any command (e.g. `systemctl status <unit> --no-pager -l`), prints its output | container (lib/boot.sh) | `harness_run` |
| `slot-test` |  | **no line in lib/usage.sh** - `testbed --help` does not list it | container (lib/boot.sh) | `harness_run` |
| `app` | `<blue\|green> --run="cmd" [--local-src=<dir>] [--local-pkg=<name\|file>] [--display=virtual\|host] [--size=WxH] [ACTIONS...\|--script=F\|--interactive\|--control=DIR]` | Run a GUI app inside the slot on a private virtual display and drive it: wait-window, windows, click/doubleclick/rightclick/ move (X,Y or @WINDOW-REGEX:X,Y), drag, scroll, type, key, focus, screenshot, tree / find / click-element (accessibility tree | container (lib/app.sh) | `app_*` tools |
| `install` | `-p <profile> [-d latest\|stable\|<date>] [--encrypted] [--label-clash=foreign\|target]` | Runs the REAL os-installer-config install.sh (partitioning, LUKS, subvolumes, image extraction) against a fresh whole-disk image | container (lib/install.sh) | `harness_run` |
| `configure` | `-p <profile> [--encrypted]` | Runs the REAL os-installer-config configure.sh (locale/hostname/user/Secure Boot/UKI) against install's result | container (lib/install.sh) | `harness_run` |
| `upgrade` | `[--local-src=<dir>] [extra shani-deploy args...]` | Real deploy: calls shani-deploy directly (--force --channel latest --skip-self-update) | container (lib/deploy.sh) | `harness_run` |
| `update-check` |  | **no line in lib/usage.sh** - `testbed --help` does not list it | container (lib/deploy.sh) | `harness_run` |
| `reboot` |  | Simulate a reboot (re-enters whichever slot is now current) | container (lib/deploy.sh) | `harness_run` |
| `rollback` | `[--local-src=<dir>]` | Real rollback: calls shani-deploy --rollback directly (as upgrade does) | container (lib/deploy.sh) | `harness_run` |
| `cycle` |  | -p <profile> [--local-src=<dir>] ca (if missing) → bootstrap → serve (background) → upgrade → reboot | container (lib/deploy.sh) | `harness_run` |
| `suite` | `[-p <profile>] [-d <sel>] [--local-src=<dir>] [--keep] [--encrypted]` | The mandatory verification sequence (clean → ca → bootstrap → upgrade → rollback → clean) as one command, with per-step timing and a PASS/FAIL summary (disk/suite-<epoch>.json) | container (lib/suite.sh) | `harness_run` |
| `gate` | `-p <profile> [--candidate=<file.zst>] [--skip=iso,fresh,upgrade,desktop] [--keep] [--reuse-install]` | Release gate for promote-stable, the image and the ISO separately: iso = the candidate ISO via iso-install, first update on the stable channel; fresh = a new user updated to the candidate; upgrade = stable updated to the candidate | container (lib/gate.sh) | `harness_run` |
| `iso-install` |  | **no line in lib/usage.sh** - `testbed --help` does not list it | container (lib/isoinstall.sh) | `harness_run` |
| `status` |  | Read-only view: images, loop attachments, by-label links, slots, overlays (incl. --local-src files pending revert) | container (lib/suite.sh) | `harness_run` |
| `qemu` |  | Genuine UEFI boot via OVMF | host (lib/qemu.sh) | `harness_start` |
| `gui` |  | Headless real-desktop check via OVMF+QMP+guest-agent | host (lib/gui.sh) | `harness_start` |
| `watch` | `[--port=N] [--vnc-port=N]` | HOST-ONLY local page (default http://127.0.0.1:8090/) with a noVNC viewer for `qemu --vnc` | host (lib/qemu.sh) | `harness_start` |
| `iso` |  | Boot a real installer ISO via OVMF | host (lib/qemu.sh) | `harness_run` |
| `vmspawn` | `[--image=PATH\|--iso=PATH] [--timeout=S] [--until=RE] [--fail=RE] [--tpm=yes\|no] [--secure-boot=no\|yes] [--force]` | HOST-ONLY real UEFI boot (OVMF + systemd-boot + swtpm TPM) under systemd-vmspawn; works WITHOUT /dev/kvm | host (lib/vmspawn.sh) | `harness_run` |
| `web` | `<--url=URL \| --site=DIR [--path=/sub/]> [--expect=SEL] [--allow-host=H]... [--offline] [--spa=/path] [--crawl=N] [--devices=desktop,tablet,mobile] [--schemes=light,dark] [--budget-lcp=MS] [--budget-cls=N] [--ignore=RE] [--resolve=RULES]` | Real headless Chromium over the DevTools protocol (lib/web_client.py, stdlib Python): exceptions, console errors, failed loads, Chrome issues, CSP violations, egress allowlist, title/lang, accessible names, LCP/CLS, and on EVERY device (desktop 1280x800, tablet 820x1180 touch, mobile 390x844 touch - built in, default all three): its own load + errors, horizontal overflow, tap targets >= 24x24 px, full-page shots in light and dark - and the page's FEATURES used for real on each device (lib/web_features.py): hamburger menu, search + its shortcut, theme toggle + persistence + OS colour scheme, disclosures, dialogs, breadcrumbs, contents links, copy-code, back-to-top, reading progress, skip link, focus visibility / obscuring / traps, print, contrast in light and dark, reflow at 320 px, text spacing, reduced motion, landmarks, headings, ids, labels, head metadata, robots/sitemap/404 (--no-features: off) | container (lib/web.sh) | `harness_run` |
| `splash` |  | [--layout=XKB] [--size=WxH] [--osk-src=FILE.c\|--osk-bin=PATH] [--out=DIR] render shani-splash's generated Plymouth theme in the real plymouthd (x11 renderer, freetype labels as in the initramfs) under Xvfb: boot, prompt, typing, OSK, shift, key press, updates, shutdown, reboot | container (lib/splash.sh) | **not exposed** |
| `slot-diff` | `[--from=blue\|green] [--to=blue\|green] [--json=FILE]` | What moving between the slots changes, from the two roots on disk: packages (+/-/~), sonames that disappear, units and their enablement, changed /etc defaults, kernel | container (lib/slotdiff.sh) | `harness_run` |
| `clean` |  | Unmount everything and detach install.img's loop device | container (lib/disk.sh) | `harness_run` |
<!-- END GENERATED: commands -->

### MCP tools

<!-- BEGIN GENERATED: mcp-tools -->
| tool | what it does |
|---|---|
| `app_start` | Start a GUI app inside a ShaniOS slot on a private virtual display (safe: never touches the real screen). Waits until ready. First run installs Xvfb/xdotool into the builder container. |
| `app_screenshot` | Screenshot of the whole virtual display (PNG image). |
| `app_tree` | Accessibility tree of the app (AT-SPI): [ref] role 'name' =value [states] @x,y wxh — the native-app DOM. |
| `app_find` | Find on-screen elements. query: regex on name/role, or ROLE:NAME-REGEX like 'button:^OK$'. |
| `app_click_element` | Click the centre of the Nth element matching query (see app_find). |
| `app_click` | Click at pixel coordinates. |
| `app_double_click` | Double-click at pixel coordinates. |
| `app_move` | Move the pointer (hover). |
| `app_drag` | Press at (x1,y1), move to (x2,y2), release. |
| `app_scroll` | Scroll the wheel. |
| `app_type` | Type literal text into the focused widget. |
| `app_key` | Press a key or combo (X keysyms): Return, Escape, Tab, ctrl+a, alt+F4, BackSpace. |
| `app_windows` | List visible windows: id, position, size, title. |
| `app_wait_window` | Wait until a window whose title matches the regex is visible. |
| `app_focus` | Give keyboard focus to the window matching the title regex. |
| `app_status` | Is the app still running (or its exit code)? |
| `app_stop` | Stop the session; returns the app's stdout, stderr and exit code. |
| `app_wait_element` | Wait until an element matching query (see app_find) is on screen. |
| `app_expect_absent` | Fail if an element matching query appears at any point within secs. |
| `app_expect_window` | Fail unless a window whose title matches the regex exists now. |
| `app_expect_gone` | Wait until no window matches the title regex. |
| `app_wait_exit` | Wait for the app to exit and report its exit code. |
| `app_a11y_lint` | Fail if any on-screen control has no accessible name (what a screen reader would announce as just 'button'). |
| `app_expect_text` | OCR the display (tesseract) and fail unless the regex is found. |
| `app_mask` | Blank a region in every later app_expect_same/app_expect_changed comparison (clock, spinner). |
| `app_expect_same` | Fail if more than pct % of the display differs from a reference PNG (visual regression). |
| `app_expect_changed` | Fail unless more than pct % of the display differs from a reference PNG - 'the click did something'. |
| `app_monkey` | N random clicks on enabled on-screen controls from the accessibility tree; fails if the app exits. The seed is printed so failures replay. |
| `app_log` | Show the app's stderr so far. |
| `app_expect_clean_log` | Fail if the app's stderr has GLib/GTK/Qt warnings or criticals (optional ignore regex). |
| `app_voice` | (voice sessions) pick the espeak-ng voice for app_say, e.g. en-us. |
| `app_say` | (voice sessions) speak text into the app's virtual microphone. |
| `app_play` | (voice sessions) play a WAV file into the app's virtual microphone. |
| `app_heard_mark` | (voice sessions) start app_expect_heard afresh from now. |
| `app_expect_heard` | (voice sessions) transcribe what the app played on its virtual speaker and fail unless the regex is heard (or, with negate, fail if it is). |
| `app_observe` | Numbered view of what the app shows: window title, focused element, selected rows, then '[N] role name' for every usable control. Cheaper than app_tree; pick a control by number with app_click_control. |
| `app_click_control` | Click control [n] as numbered by the last app_observe. The reply says which controls appeared or disappeared. |
| `app_expect_field` | Fail unless the focused text field's content matches the regex - verifies app_type actually landed (catches dropped keystrokes). |
| `app_click_text` | Click visible text found by OCR (word boxes) - for windows with no accessibility tree. nth picks among several matches. |
| `app_wait_settle` | Wait until the display stops changing for `quiet` seconds (at most `timeout`) - instead of a fixed sleep. |
| `app_sleep` | Pause inside the session (let an animation or async load settle). |
| `app_action` | Escape hatch: send any raw lib/app.sh action string (e.g. 'sleep=2'). Prefer the typed tools. |
| `harness_start` | Start a long-running harness command in the background (serve, watch, qemu, gui, or anything slow). Returns a job id. |
| `harness_job` | Status and output tail of a background harness job. |
| `harness_stop` | Stop a background harness job (SIGTERM to its process group). |
| `harness_run` | Run a harness command to completion and return exit code + output tail. Any testbed command except app: status, clean, disk, ca, bootstrap, verify-boot, probe, enter, desktop, slot-test, slot-diff, upgrade, rollback, update-check, reboot, cycle, pacstrap, suite, gate, install, configure, iso-install, web (container) and vmspawn, iso (host). Use harness_start for serve, watch, qemu, gui. |
<!-- END GENERATED: mcp-tools -->

### Slot tests

<!-- BEGIN GENERATED: slot-tests -->
| slot-test | mode | what it checks |
|---|---|---|
| `apparmor` | boot | every shipped profile parses |
| `backup-snapshots` | boot | what `shani_backup.btrfs` actually does on a REAL btrfs filesystem, measured rather than reasoned about, driving the repo's own module (/mnt/src/shani-backup, the live checkout, read-only) instead of a copy of it |
| `boot-health` | boot | every unit that failed in this boot is either on the list of failures systemd-nspawn itself causes (each with the evidence that proved it), or it is reported as a real failure |
| `boot-safety-onfailure` | boot | shani-deploy's OnFailure= wiring on the boot-safety units (shani-boot-safety-failed@.service) and shani-health --boot's "Safety units" / "Kernel crash" rows, in a real booted slot |
| `chronoa-binary-hardening` | boot | the `binary_hardening` skill, driven on the REAL image through the REAL dispatch path (`tools.execute_tool_outcome`, which runs the handler in the sandboxed child a model's tool call would use) |
| `chronoa-cli-formats` | boot | the output shapes shani-chronoa's CLI parsers depend on, measured on the REAL image, because the dev boxes they were written on cannot run half of these binaries |
| `chronoa-demo` | boot | one boot, the whole story, measured |
| `chronoa-disk-layout` | boot | the `disk_layout` skill, driven on the REAL image through the REAL dispatch path (`tools.execute_tool_outcome`, which runs the handler in the sandboxed child a model's tool call would use) |
| `chronoa-distill` | boot | distil the real local model into a routing student, on a booted ShaniOS slot, and report what it actually learned |
| `chronoa-driver-skills` | boot | the five driver-development skills, driven on the REAL image through the REAL dispatch path (`tools.execute_tool_outcome`, which runs each handler in the sandboxed child a model's tool call would use) |
| `chronoa-driver-tools` | boot | the environment a Linux driver needs, measured on the REAL ShaniOS image |
| `chronoa-eval` | boot | Chronoa's task eval (tools/task_eval.py) against the real local model on a booted ShaniOS slot |
| `chronoa-extras` | boot | the setup window's optional extras done for real in a booted ShaniOS slot, each through setup_wizard's own step function and then USED |
| `chronoa-integration` | boot | Exercises the installed D-Bus activation file and clients on the slot's private session bus |
| `chronoa-machine-state` | boot | acceptance coverage for the machine-state senses on a REAL booted ShaniOS slot, driven through the REAL installed /usr/bin/shani-chronoa-sense |
| `chronoa-matrix-skills` | boot | the twenty skills shani-chronoa built from the cli_matrix shortlist (2026-10-07), run on a REAL booted ShaniOS slot through the REAL dispatch path (`tools.execute_tool_outcome`, which runs each handler in a sandboxed child), against the image's own binaries |
| `chronoa-matrix` | boot | shani-chronoa's tools/cli_matrix.py run against a REAL installed image |
| `chronoa-presence` | boot | does releasing the model actually release it? |
| `chronoa-senses` | boot | acceptance coverage for shani-chronoa's senses/ layer, driven through the REAL installed entry point /usr/bin/shani-chronoa-sense inside a REAL booted slot |
| `chronoa-setup` | boot | shani-chronoa's first-run setup (setup_wizard.py) done for real in a booted ShaniOS slot |
| `chronoa-singing` | boot | does the pitch contour actually bend a real voice on a real installed Shanios, and what is missing when it does not |
| `chronoa-speech` | boot | acceptance coverage for shani-chronoa's SPEECH stack (whisper.cpp STT + Piper/RHVoice/espeak-ng TTS) inside a REAL booted ShaniOS slot |
| `chronoa-state` | boot | does Chronoa's state land somewhere that survives, on the immutable layout this image actually boots? |
| `chronoa-whisper-prompt` | boot | does whisper.cpp's `--prompt` help this system's vocabulary, measured on the REAL ShaniOS image |
| `config-validators` | boot | every security/system config in the INSTALLED image checked by its own real validator, after every package, overlay and configure.sh step has touched it |
| `deploy-status` | boot | `shani-deploy --status [--check] --json`, what Shani Cassini reads |
| `disk-layout` | boot | the Btrfs top level holds only the installed layout |
| `dnscrypt-enable` | boot | Does enabling dnscrypt-proxy break the machine's networking? |
| `first-boot` | boot | what a new install shows when it is switched on |
| `fresh-user` | boot | what a person gets on a fresh install |
| `guest-account` | boot | the guest account of a classroom board or a shared computer (shani-shell's Settings > Users > Guest, made by bridge/shani-admin.py; shani-desktop-niri's guest-reset, run by a user-runtime-dir@.service drop-in), in a really booted slot |
| `home-snapshots` | boot | `shani_backup.home` (daily snapshots of people's homes in /home/.snapshots, the idea of NAZY-OS/btrfs-home-user-snapshots) on a real btrfs, in the real image, driving the live checkout (/mnt/src/shani-backup) |
| `initramfs-drivers` | boot | every UKI on the ESP carries the drivers its root disk can need, so the initqueue can find root=UUID= on more than a virtio disk |
| `launchers` | boot | what the shipped desktop pins is really there |
| `nut-stack` | boot | does the NUT stack START from systemd on a real Shanios boot, with the config shani-settings ships and NO UPS attached? |
| `pam-wiring` | boot | every PAM module referenced by a shipped PAM service is actually installed, and Shanios' own system-auth override still resolves |
| `post-reset-setup` | boot | the state a factory reset leaves behind, and the one hook that has to clean it up |
| `repo-pytest` | boot | run the GUI apps' OWN test suites (shani-cassini, shani-chronoa, shani-backup) against the Python, PyGObject, GTK and libadwaita this image ships, not the CI runner's |
| `service-start` | boot | every opt-in service ShaniOS ships disabled must actually START on a fresh install the moment a user turns it on (Cassini's Sharing / Remote Access / Virtualization pages, or `systemctl enable --now`) |
| `sysctl-hardening` | boot | the kernel values shani-settings' sysctl.d files ASK for, read back from /proc/sys on a booted system, and compared against what those files actually say |
| `systemd-report-signing` | boot | Can systemd 262 sign a fleet report with the TPM2 on this machine? |
| `unit-verify` | boot | `systemd-analyze verify` over every unit ShaniOS itself ships, in the installed image, plus every load-time complaint PID 1 logged this boot |
| `user-setup-path` | boot | shani-user-setup.path stays active after boot (no trigger-limit-hit); the /data/user-setup-needed marker and useradd still trigger shani-user-setup.service; a sync that fixes several users at once converges with the path unit alive (missing shells repaired); another spelling of the same zsh is not rewritten; a shell a user chose (bash) is kept - no forced zsh; re-adding the old PathExists= line reproduces the failure (negative control); shani-health --security's "Unit Sandboxing" works |
| `var-state-coverage` | boot | every /var place the IMAGE could write state to is either kept by /etc/fstab or declared '# ram:' there |
<!-- END GENERATED: slot-tests -->

## Requirements

Whatever `../run_in_container.sh` already needs for a normal build — nothing
extra to install on the host. Inside the container, `check_dependencies_test()`
(`config/config.sh`) verifies `btrfs`, `mkfs.btrfs`, `mkfs.fat`, `losetup`,
`mount`, `umount`, `blkid`, `zstd`, `systemd-nspawn`, `openssl`, `chroot` are
present before `bootstrap` runs, and fails fast with the exact `pacman -S`
package name for anything missing. The one plausible gap in the published
builder image (built for image/ISO assembly, not this harness) is
`dosfstools` for `mkfs.fat` — `disk` auto-installs it if missing, using the
same persistent pacman cache `../run_in_container.sh` already bind-mounts, so
it's only a real download on the very first run.

`install`/`configure` additionally need `check_dependencies_install()`
(`config/config.sh`, a superset of `check_dependencies_test()` plus
`sudo`/`parted`/`partprobe`/`cryptsetup`/`firewall-offline-cmd`/`dracut`/
`sbsign`/`sbverify`/`mokutil` — everything `install.sh`/`configure.sh`
themselves shell out to) and the sibling `os-installer-config` checkout
(`../os-installer-config` next to this repo) — see "install / configure"
above.

Host, for `test-env/test.sh qemu` only: `qemu-system-x86` + OVMF
(`apt install qemu-system-x86 ovmf` / `pacman -S qemu-full edk2-ovmf`).
