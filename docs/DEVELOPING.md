# Developing DroidMount

This page is for people who build DroidMount from source. End users: see the
[user guide](../README.md).

## What you need

- A Mac running macOS 13 or later.
- Xcode Command Line Tools (provides `swiftc`): `xcode-select --install`
- pkg-config: `brew install pkg-config`
- FUSE-T, the drive component (needs an admin password):
  `brew install macos-fuse-t/homebrew-cask/fuse-t`
- Android platform-tools (`adb`). A system `adb` is used when found on the PATH,
  in `~/Library/Android/sdk/platform-tools`, or in the Homebrew locations. Local
  builds copy that `adb` into the app. Release builds bundle Google's platform-tools.
- Go 1.26 is needed only for the Plan B fallback (`vendor/_adbfs-go-fallback`).

## Build and run

```bash
./build.sh            # builds the daemon: bin/adbfs (against FUSE-T)
./app/build_app.sh    # builds build/DroidMount.app (embeds bin/adbfs, and adb when found)
open build/DroidMount.app
```

Without the app, mount from the command line:

```bash
scripts/mount.sh                 # mounts the one attached phone at /tmp/DroidMount
scripts/mount.sh <serial> <dir>  # explicit phone and mountpoint
umount /tmp/DroidMount           # unmount
```

## Local CI (the merge gate)

`tool/ci.sh` runs on a committed, clean tree. It runs `./build.sh`,
`./app/build_app.sh`, and compiles the headless harness `tests/dmtest.swift`.
It needs FUSE-T and pkg-config. The release workflow runs the same script before it
publishes.

## Tests

There is no test framework. Checks are in three places:

- **Pure logic, no device:** `dmtest --selftest`. Build the harness the way
  `tool/ci.sh` does, then run it:
  ```bash
  T=$(mktemp -d)
  cp app/Sources/BulkTransfer.swift app/Sources/MountController.swift app/Sources/SetupCheck.swift \
     app/Sources/MenuText.swift app/Sources/DeviceMonitor.swift app/Sources/MountError.swift \
     app/Sources/UpdateChecker.swift app/Sources/PrefsMigration.swift $T/
  cp tests/dmtest.swift $T/main.swift
  swiftc -O -framework AppKit -o $T/dmtest $T/*.swift
  $T/dmtest --selftest
  ```
- **Transfer engine, with a phone or emulator:** the same `dmtest` binary runs the real
  bulk-transfer code:
  ```bash
  $T/dmtest <serial> phoneToMac <macDestDir> <devicePaths...>
  $T/dmtest <serial> macToPhone <deviceDestDir> <localPaths...>
  ```
  It prints progress and exits non-zero on failure. Good checks: flat files in both
  directions (compare bytes with `cmp`), a folder (lands under its own name), and a
  missing path (clean error naming the failing batch).
- **Mount, end to end:** `ANDROID_SERIAL=emulator-<n> tests/smoke.sh` mounts the
  emulator's `/sdcard` through `bin/adbfs`, creates, reads back, renames and deletes
  a small and a 20 MB file, checks each with `adb`, checks free space, and unmounts.
  It refuses a serial that is not `emulator-<n>` unless `SMOKE_ALLOW_DEVICE=1` is set.
  It is not part of `tool/ci.sh`.

Setup checks can be faked for testing: `DM_FAKE_NO_FUSET=1` and `DM_FAKE_NO_ADB=1`
make the matching check fail.

When you change the daemon, verify on a device or emulator with `adb` as ground truth:
mount, create / modify / rename / delete through the mount, confirm each with
`adb shell ls` and `cat`, check that `df -h <mount>` shows real `/sdcard` space, and
unmount cleanly (`mount | grep DroidMount` prints nothing).

## Architecture

```
DroidMount.app (AppKit menu-bar agent, no Dock icon)
   │ launches & supervises (Process)
   ▼
adbfs  (C++ libfuse daemon, vendored and patched)  ──(adb shell / pull / push)──► phone /sdcard
   │
   ▼
FUSE-T (userspace NFS, no kernel extension)  ──►  folder ~/DroidMount
```

- **FUSE-T**, not macFUSE: no kernel extension, no Recovery-mode step, no reboot.
- **adbfs-rootless** (C++ libfuse), vendored in `vendor/adbfs-rootless`, pinned to
  upstream commit `277c088`. Our changes are in `patches/adbfs-rootless-fuse-t.patch`.
- **App** (`app/Sources/`): menu-bar UI, setup checks, mount lifecycle, bulk transfer.

## Layout

```
build.sh                    # builds the daemon against FUSE-T
scripts/mount.sh            # command-line mount helper
app/                        # menu-bar app sources, Info.plist, build_app.sh, icon
  Sources/main.swift        # AppDelegate, menu, transfer handlers
  Sources/MountController.swift  # adb and adbfs lookup, mount / unmount, recovery
  Sources/DeviceMonitor.swift   # polls adb devices -l every 2 s
  Sources/SetupCheck.swift      # FUSE-T and adb checks, phone states
  Sources/SetupWindow.swift     # "Welcome to DroidMount" window
  Sources/SettingsWindow.swift  # Settings window and launch-at-login
  Sources/AboutWindow.swift     # About window
  Sources/UpdateChecker.swift   # latest-release check (GitHub API)
  Sources/PrefsMigration.swift  # one-time settings copy from the old bundle id
  Sources/AppUpdater.swift      # Sparkle 2 auto-update (only in Sparkle builds)
  Sources/MenuText.swift        # menu and notification text, icon states
  Sources/MountError.swift      # mount failures and retry policy
  Sources/BulkTransfer.swift    # Finder selection, direction, adb pull / push engine
  Sources/ProgressWindow.swift  # transfer progress window
  Sources/Notifier.swift        # notifications
vendor/adbfs-rootless/      # vendored C++ daemon source
patches/                    # FUSE-T patch for the daemon
tests/dmtest.swift          # headless harness (selftest and transfer engine)
tests/smoke.sh              # emulator mount smoke test
tool/ci.sh                  # local CI
tool/make_dmg.sh            # builds the drag-to-Applications DMG
tool/sign_app.sh            # Developer ID signing, inside-out (release CI)
tool/notarize.sh            # notarytool submit + status check (release CI)
tool/fetch_sparkle.sh       # pinned, checksum-checked Sparkle 2 download
tool/make_appcast.sh        # writes the Sparkle appcast for a release
tool/update_cask.sh         # writes the Homebrew cask for a release
packaging/homebrew/         # Homebrew cask template (for sapardo10/homebrew-tap)
app/sparkle-public-ed-key.txt  # Sparkle public EdDSA key (placeholder = no Sparkle)
tool/*.entitlements         # adbfs and app entitlements
tool/make_icon.swift        # builds the app icon
vendor/_adbfs-go-fallback/  # Plan B: Go adbfs (macFUSE only)
docs/                       # user troubleshooting and this page
```

## Modifying the vendored daemon

`vendor/adbfs-rootless/adbfs.cpp` is edited in place. It is plain tracked files (there
is no nested `.git`), so `git -C vendor/adbfs-rootless diff` diffs the outer repo. Do
not use it. Regenerate the patch against the pristine upstream file (commit `636377f`,
blob `018e535`) through a temp file, and check the round trip:

```bash
B=$(mktemp -d) && git show 636377f:vendor/adbfs-rootless/adbfs.cpp > $B/orig.cpp \
  && (cd vendor/adbfs-rootless && diff -u --label a/adbfs.cpp --label b/adbfs.cpp $B/orig.cpp adbfs.cpp) > $B/p.patch \
  ; cp $B/orig.cpp $B/adbfs.cpp && patch -s $B/adbfs.cpp < $B/p.patch \
  && cmp $B/adbfs.cpp vendor/adbfs-rootless/adbfs.cpp && mv $B/p.patch patches/adbfs-rootless-fuse-t.patch
./build.sh && ./app/build_app.sh
```

## Gotchas

1. **Pure-Go go-fuse cannot use FUSE-T.** It opens the kernel FUSE device. FUSE-T only
   offers the libfuse (C) API, so the daemon must be a libfuse C/C++ filesystem.
2. **FUSE-T needs two handlers that macFUSE does not.** `create` (new files fail with
   EACCES without it) and `statfs`. `statfs` must report `/sdcard`, not the mount root.
   Without it, Finder sees 0 bytes free and refuses copies into the phone. The result
   is cached for 5 seconds.
3. **Build flags:** the FUSE-T pkg-config module is `fuse-t` (fallback `fuse`). It needs
   `-D_FILE_OFFSET_BITS=64`. `build.sh` sets both.
4. **Device selection needs no daemon change.** The daemon runs bare `adb`. The launcher
   exports `ANDROID_SERIAL=<serial>` and puts platform-tools on the PATH.
5. **Bulk transfer bypasses the mount.** Finder drag-and-drop through FUSE is much
   slower for many files. "Copy Selected Files…" runs `adb pull -a` or `adb push`
   directly. It picks the direction from where the Finder selection lives.
6. **Finder compatibility no-ops.** `._*` sidecars created through the mount are kept
   in memory only and are never sent to the phone. Real `._*` files on the phone behave
   normally. chmod, chown, chflags, set*time, setxattr and removexattr succeed as
   no-ops, because Android has no owners, modes or xattrs.
7. **SourceKit warnings** such as "cannot find X in scope" across files are artifacts.
   `swiftc` compiles all sources together. Trust the build.

## Release flow

- Pushing a tag `v<VERSION>` runs `.github/workflows/release.yml` on a macOS runner.
  It runs `tool/ci.sh`, then builds the app and the DMG, and publishes a GitHub Release
  for that tag. Pushes to `main` publish nothing.
- To release: bump `VERSION` and add a `CHANGELOG.md` entry on `main`, then push the
  tag `v<VERSION>`. The workflow fails if the tag and `VERSION` differ. The `release`
  environment accepts only `v*` tags and needs the owner's approval for each run.
- **adb:** release CI downloads Google platform-tools (`PT_VERSION` in the workflow) from
  the official URL and checks a pinned SHA-256 (`PINNED_SHA256`). The step refuses to
  bundle an unverified `adb`. Local builds never download. A system `adb` is preferred
  at run time.
- **Signing:** when all six secrets exist, the workflow signs with Developer ID and
  notarizes the app and the DMG. When one is missing, the build is ad-hoc signed, the
  release notes say so, and a partial set gives a workflow warning. Put every release
  secret (these six and `SPARKLE_ED_PRIVATE_KEY`) in the GitHub Environment `release`,
  not at repo level: `gh secret set <NAME> --env release`. That environment runs only for
  `v*` tags and waits for the owner's approval on each run. The secrets:

  | Secret | Holds |
  |---|---|
  | `MACOS_CERT_P12_BASE64` | "Developer ID Application" certificate and private key, exported as .p12, base64 |
  | `MACOS_CERT_PASSWORD` | the export password of that .p12 |
  | `APPLE_TEAM_ID` | the 10-character Apple team id; picks the identity from the .p12 |
  | `NOTARY_KEY_P8_BASE64` | App Store Connect API key (.p8, role Developer or higher), base64 |
  | `NOTARY_KEY_ID` | the key id of that API key |
  | `NOTARY_ISSUER_ID` | the issuer id (UUID) of the App Store Connect team |

  `tool/sign_app.sh` signs inside-out with hardened runtime and a secure timestamp:
  Sparkle parts (when embedded), `adbfs` with `tool/adbfs.entitlements`
  (`disable-library-validation`, because it loads the FUSE-T dylib from another team),
  bundled `adb`, then the app with `tool/DroidMount.entitlements` (`apple-events`, for
  the Finder selection). `tool/notarize.sh` submits with `notarytool`, fails unless the
  status is Accepted, and prints the notary log. The workflow staples and checks the
  app and the DMG with `stapler validate` and `spctl`.
  Check the script locally with an ad-hoc identity: `tool/sign_app.sh <copy-of-app> -`.
- **Auto-update (Sparkle 2, MIT):** on only in signed builds that also have the secret
  `SPARKLE_ED_PRIVATE_KEY` (the Sparkle EdDSA private key, exported with
  `generate_keys -x`) and a real public key in `app/sparkle-public-ed-key.txt` (the
  placeholder `SPARKLE_PUBLIC_ED_KEY_NOT_SET` means off). Then:
  - `app/build_app.sh` fetches Sparkle with `tool/fetch_sparkle.sh` (pinned version and
    SHA-256, official GitHub release, cached in `build/cache/`), embeds
    `Contents/Frameworks/Sparkle.framework` without its XPC services (the app is not
    sandboxed), and sets `SUFeedURL`, `SUPublicEDKey` and `SUEnableAutomaticChecks`.
    `DM_SPARKLE=0|1|auto` controls this (default `auto`: on when the key is set).
  - The workflow signs the release zip with `sign_update` and `tool/make_appcast.sh`
    writes `appcast.xml`, uploaded as a release asset.
  - Feed: `https://github.com/sapardo10/DroidMount/releases/latest/download/appcast.xml`.
    It always names the newest release and needs no GitHub Pages. If the newest release
    has no `appcast.xml` (for example an unsigned release), checks fail until a signed
    release exists.
  - "Check for Updates…" uses Sparkle when it is present, else opens the release page
    (`UpdateChecker`). The Sparkle code is in `AppUpdater.swift` behind `#if DM_SPARKLE`.
- **Homebrew:** `packaging/homebrew/droidmount.rb` is the cask for the tap
  `sapardo10/homebrew-tap` (`brew install --cask sapardo10/tap/droidmount`). It depends
  on the official `fuse-t` cask. In signed builds the workflow runs
  `tool/update_cask.sh` (version and zip sha256; drops `auto_updates` when the release
  has no Sparkle) and uploads the result as the workflow artifact `homebrew-cask`.
  Copy that file to `Casks/droidmount.rb` in the tap. The workflow never pushes to the
  tap. Changes under `packaging/homebrew/` do not trigger a release.

## Plan B

If a FUSE-T update breaks the C++ daemon, `vendor/_adbfs-go-fallback` is the Go
`zach-klippenstein/adbfs`. It builds on Go 1.26 but needs macFUSE (a kernel extension)
instead of FUSE-T.
