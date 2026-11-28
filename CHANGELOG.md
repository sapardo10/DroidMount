# Changelog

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
