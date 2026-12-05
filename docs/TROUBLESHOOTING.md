# Troubleshooting

Find your problem below. Each section names the message you can see and what to do.

## macOS blocks DroidMount

Some releases are not signed by Apple. macOS blocks these the first time you open
them. The release notes say whether your build is signed.

**Signed builds** open normally. Open DroidMount from Applications.

**Unsigned builds:**

1. Open DroidMount from Applications. macOS says it cannot be opened. Click **Done**.
2. Open **System Settings → Privacy & Security**. Scroll to **Security**.
3. Click **Open Anyway** next to DroidMount. Enter your Mac password.
4. In the next prompt, click **Open**.

You do this only once.

## The Setup Guide says FUSE-T is missing

**Message:** "DroidMount needs FUSE-T to show your phone in Finder."

1. Click the phone icon, then **Setup Guide…**.
2. Click **Get FUSE-T**. Install FUSE-T from its website. The installer can ask for
   your Mac password.
3. Keep the Setup Guide open. The check turns green when FUSE-T is ready. You do not
   need to restart DroidMount.

## The Setup Guide says adb is missing

**Message:** "DroidMount needs Android platform-tools (adb)."

1. Click **How to Install** in the Setup Guide. It opens Google's platform-tools page.
2. If you use Homebrew, run `brew install android-platform-tools` in Terminal.
3. The check turns green when DroidMount finds adb.

If this message still appears after the install, open **Show Log** and report the
problem. See [Where the log is](#where-the-log-is).

## The phone does not appear

Check the Setup Guide. Its **Your phone** row shows the problem.

**No phone connected.** Plug the phone in with a USB cable. Use a cable that carries
data. Turn on USB debugging. The Setup Guide shows the four steps to do this.

**"Unlock your phone and tap Allow on the 'Allow USB debugging?' prompt."** Unlock the
phone. Tap **Allow**. If the prompt does not appear, unplug the cable and plug it in
again.

**"Unplug the cable and plug it in again."** The phone link is not ready. Unplug the
cable, wait a few seconds, and plug it in again.

**"Your phone is connected but this Mac cannot use it."** Unplug the cable and plug it
in again. On the phone, choose **File Transfer** in the USB notification.

The Setup Guide checks again every 2 seconds. You do not need to restart DroidMount.

## The Allow USB debugging prompt does not appear

1. Unplug the cable from the phone and the Mac.
2. Check that USB debugging is on under **Developer options** on the phone.
3. Plug the cable in again. Unlock the phone. Watch for the prompt.

## "DroidMount couldn't show your phone in Finder"

The phone link stopped or did not answer.

1. Unplug the cable, and plug it in again.
2. Unlock the phone.
3. Click the phone icon, then **Show in Finder**.

If it happens again, open **Show Log** and see [Where the log is](#where-the-log-is).

## A copy did not finish

**Message:** "The copy didn't finish. Make sure the phone is unlocked and has free
space, then try again."

1. Unlock the phone and keep it connected.
2. Check that the phone has enough free space.
3. Try the copy again.

## Finder permission for Copy Selected Files

macOS asks whether DroidMount can control Finder. DroidMount needs this to read the
files you selected. Click **OK**.

If you clicked **Don't Allow** and the copy fails, turn the permission on:

1. Open **System Settings → Privacy & Security → Automation**.
2. Under **DroidMount**, turn on **Finder**.
3. Try the copy again.

## Notifications are off

DroidMount shows its messages as notifications. If they are off, the same messages
appear at the top of the menu.

To turn notifications on, open **System Settings → Notifications**, then find
**DroidMount** and turn on **Allow notifications**.

## Where the log is

The log file is:

```
~/Library/Logs/DroidMount/daemon.log
```

To open it, click the phone icon and choose **Show Log**. The log is replaced each time
DroidMount shows a phone in Finder. If DroidMount has not shown a phone yet, Show Log
says that there is no log yet.

Send this file when you ask for help. It can contain technical text that is not shown
in the menu.

## Check for Updates cannot check

**Message:** "Couldn't check for updates. Check your internet connection."

Check that your Mac is connected to the internet, then try again.

In builds with automatic updates, Sparkle shows its own message. If it says the update
feed cannot be loaded, the newest release may not support automatic updates yet.
Download the newest version from the releases page.

## After an update, DroidMount does not open at login or macOS asks for permissions again

Versions after 1.2.0 use a new app id. Your settings move over automatically, but
macOS treats DroidMount as a new app:

1. Click the phone icon, then **Settings…**. Turn on **Open DroidMount when I log in** again.
2. Allow notifications and Finder control again when macOS asks.
3. If an old DroidMount entry stays in **System Settings → General → Login Items**,
   turn it off there.

## Still stuck

Open **Show Log**, send the log file with a short note about what you did, and report
the problem on the DroidMount page on GitHub.
