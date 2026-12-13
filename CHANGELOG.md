# Changelog

## 1.3.1
- Release: the release workflow now checks the version format, stops when only some signing secrets are set, and limits the signing key to codesign. No app changes.

## 1.3.0
- New: automatic updates with Sparkle in signed releases. DroidMount checks once a day and "Check for Updates…" can download, install and relaunch. Builds without Sparkle keep the old check, which opens the download page.
- Release: signing is ready for Developer ID. The daemon and the app now have separate entitlements, the DMG is signed too, and a rejected notarization fails the release with Apple's log.
- Change: the bundle id is now `com.iziapps.droidmount` (was `com.local.droidmount`). On first launch DroidMount copies your old settings (auto-mount, Show in Finder, blocked phones, last phone, setup done) to the new id.
- Note for people who update from 1.2.0 or earlier: macOS treats the new id as a new app. Turn on "Open DroidMount when I log in" again in Settings. macOS asks again for permission to show notifications and to control Finder (Copy Selected Files…). If the old login item stays in System Settings > General > Login Items, remove it there.

## 1.2.0
- New: first-run Setup Guide checks FUSE-T, adb and the phone, with one fix button per problem.
- New: Settings, Help, Show Log, Check for Updates and About in the menu.
- New: menu-bar icon shows five states; plain wording, phone model names, several phones at once.
- New: automatic recovery when a mount fails or the cable is reconnected; clear error messages.
- New: honest copy results (cancelled, phone unplugged, Finder permission denied); safe quit during a copy.
- New: DMG release, optional signing and notarization, bundled adb fallback (Apache 2.0 NOTICE included).
- Fix: a file can be read back right after it was written.
- Fix: copying with Finder or `cp` no longer fails with "could not copy extended attributes".
- Fix: a cancelled or failed copy never deletes a file that was already at the destination.
- Known limit: if you copy over a file with the same name and cancel, the old file may be partly replaced or removed by adb. Copy to a new name if the old file matters.
- Docs: end-user README, troubleshooting guide, developer notes in docs/DEVELOPING.md.

## 1.1.1
- Fix: Finder copies to the phone no longer abort with -43 (macOS `._` sidecar files are swallowed; real `._` files on the phone stay visible and deletable).
- Fix: chmod/chown/chflags/set*time are accepted as no-ops, so Finder copies do not fail on SETATTR.
- Fix: metadata operations are serialized and "not found" is never cached, which removes 0-byte stub files and "already exists" errors on Replace.
- Fix: stat cache is invalidated by one shared key, so names with an apostrophe no longer show stale entries.
- Fix: large copies no longer freeze Finder browsing (flush/truncate no longer hold the global lock during adb transfers).
- Known limit: file names containing a double quote (`"`) cannot be created through the mount.
- Docs: corrected the patch regeneration command.

## 1.1.0
- Previous release.
