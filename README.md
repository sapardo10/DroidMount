# DroidMount

DroidMount shows your Android phone as a drive in Finder on your Mac. You can open,
copy, rename and delete files on the phone, the same way you work with files on your
Mac. It is free. It works over a USB cable.

<!-- screenshot: Finder window showing the DroidMount folder with phone files -->

## Install

Your Mac needs macOS 13 or later.

### With Homebrew (available after the first signed release)

```bash
brew install --cask sapardo10/tap/droidmount
```

This installs DroidMount and FUSE-T. The FUSE-T installer asks for your Mac password.
Then open DroidMount from Applications and continue with
[Get your phone ready](#get-your-phone-ready).

### Direct download

1. **Download DroidMount.** Go to the
   [latest release](https://github.com/sapardo10/DroidMount/releases/latest). Download
   the file named `DroidMount-v<version>.dmg`, then open it.
2. **Move DroidMount to Applications.** In the window that opens, drag **DroidMount**
   onto the **Applications** folder. Then open DroidMount from Applications. A phone
   icon appears in the menu bar, at the top of your screen.
   Signed releases open normally. If the release notes say the build is unsigned and
   macOS blocks it, see [Troubleshooting](docs/TROUBLESHOOTING.md#macos-blocks-droidmount).
3. **Install FUSE-T.** FUSE-T lets DroidMount show the phone in Finder. Click the
   phone icon, then click **Setup Guide…**. Click **Get FUSE-T**, and install FUSE-T
   from its website. The installer can ask for your Mac password. The Setup Guide
   shows a green tick when FUSE-T is ready.

<!-- screenshot: Welcome to DroidMount window with the three checks -->

### Get your phone ready

- On the phone, open **Settings → About phone**. Tap **Build number** seven times.
  Then open **Developer options** and turn on **USB debugging**. Menu names can differ
  on some phones.
- Connect the phone to your Mac with a USB cable. Use a cable that carries data.
  Some cables only charge the phone.
- Unlock the phone. Tap **Allow** on the **Allow USB debugging?** prompt.

<!-- screenshot: Allow USB debugging prompt on the phone -->

## First use

1. Keep the phone connected and unlocked. DroidMount connects it on its own. A
   notification says the phone is ready in Finder.
2. In Finder, open your home folder, then open the **DroidMount** folder.
3. The folder shows the files in your phone's main storage, such as **DCIM** and
   **Download**. You can open, copy, rename and delete files here.
4. When you finish, click the phone icon and choose **Eject**. DroidMount removes the
   phone from Finder.

<!-- screenshot: DroidMount menu-bar icon with the menu open -->

## Copy many files quickly

Copying many photos or videos through Finder can be slow. Use **Copy Selected Files…**
instead:

1. In Finder, select the files you want to copy. They can be on the phone, in the
   DroidMount folder, or in a folder on your Mac.
2. Click the phone icon and choose **Copy Selected Files…**.
3. Choose where the files go. Pick a Mac folder when you copy from the phone. Pick a
   phone folder, such as **Download** or **DCIM**, when you copy to the phone.
4. A progress window shows how far the copy has come. Click **Cancel** to stop it.

The first time, macOS asks whether DroidMount can control Finder. DroidMount needs
this permission to read the files you selected. Click **OK**. If you clicked
**Don't Allow**, turn it on in **System Settings → Privacy & Security → Automation**,
under DroidMount.

## Menu

Click the phone icon in the menu bar to open the menu.

| Item | What it does |
| --- | --- |
| Phone name, **Show in Finder** | Shows the phone in the DroidMount folder. |
| **Eject** | Disconnects the phone from Finder. |
| **Copy Selected Files…** | Copies the files you selected in Finder to or from the phone. |
| **Settings…** | Turns on or off: connect the phone automatically, open DroidMount at login, show the phone in Finder after it connects. |
| **Setup Guide…** | Checks FUSE-T, the phone link and your phone, and shows what to do next. |
| **Help** | Opens this guide in your web browser. |
| **Show Log** | Shows the log file in Finder. Send it when you ask for support. |
| **Check for Updates…** | Checks for a newer version. Signed releases with automatic updates can download and install it for you, and also check once a day. Other builds open the download page when you click **Download**. |
| **About DroidMount** | Shows the version, the website and the license. |
| **Quit DroidMount** | Disconnects the phone from Finder, then closes DroidMount. |

The phone icon in the menu bar changes to show the state:

- No phone is connected.
- The phone is ready.
- The phone is in Finder.
- DroidMount is working.
- Something needs your attention. The menu shows the next step.

DroidMount asks once if it can show notifications. If you say no, the same messages
appear in the menu.

## Limits

- DroidMount works only over a USB cable. Wireless connection is not supported.
- DroidMount shows only the phone's main storage. Android does not allow access to the
  rest of the phone.
- Until the first signed release, release builds are unsigned. If macOS blocks the
  app, follow the steps in [Troubleshooting](docs/TROUBLESHOOTING.md#macos-blocks-droidmount).
- Updating from version 1.2.0 or earlier: turn on **Open DroidMount when I log in** in Settings again.
  macOS asks again for permission to show notifications and to control Finder.

## Help

If something does not work, see [Troubleshooting](docs/TROUBLESHOOTING.md). It covers
the most common problems and what to do about each one.

Developers who build DroidMount from source: see [Developing](docs/DEVELOPING.md).
