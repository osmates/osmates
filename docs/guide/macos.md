# Install and use macOS

OSMates downloads macOS from Apple and sets up its account, and up to two macOS machines run at once.

## Install macOS

1. Choose **File > New Machine**.
2. Select **macOS from Apple**, then click **Continue**.
3. Enter a name, then a **Password** and **Verify** for the account.
4. Check **Language & Region** and **Resources**, then click **Create**. OSMates downloads the newest restore image your Mac supports.
5. Start the machine when creation finishes.

For macOS 27 or later, creation starts the machine once to set up the account and the guest agent. The account then signs in by itself.

To create the machine in Terminal, with the password in `$PASSWORD`:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create mac --image macos --password-stdin
osmates vm start mac
```

Add `--ipsw` with the path of a restore image you have, and `--remote-login` to turn on Remote Login. To bring a machine from another app, see [Move a machine from another app](import-machine.md#move-macos-from-another-app).

### Set the language and keyboard

The form starts with your Mac's languages, region, time zone, and keyboard layouts. To set them in Terminal:

```sh
printf '%s\n' "$PASSWORD" | osmates vm create mac --image macos --password-stdin \
    --language en-US,en-GB --region GB --time-zone Europe/London --keyboard Dvorak
```

`--keyboard` takes up to 8 Apple layouts, such as `Dvorak` or `com.apple.keylayout.French`, and selects the first.

## Install an older macOS

Before macOS 27, Setup Assistant asks for the language and account, and you install the guest agent.

1. Choose **File > New Machine**, select **macOS from an IPSW File**, then click **Continue**.
2. Choose the restore image, then click **Create**.
3. Start the machine and finish Setup Assistant.
4. In the guest, open `/Volumes/My Shared Files` and install `OSMates Agent.pkg`.

macOS 12 doesn't mount that folder. Copy `OSMates Agent.pkg` from `OSMates.app/Contents/Resources/MacGuestTools` into the guest instead, for example with AirDrop.

## Run two macOS machines at once

Apple allows two running macOS machines, counting every app on your Mac. [OSMates Free](editions.md) also runs two machines at most. A third start is refused with the names of the running ones.

To wait for a place, click **Wait to Start**, or run:

```sh
osmates vm start mac3 --queue
```

The machine starts when a running one stops. To leave the queue, click **Cancel Start** or run `osmates vm stop mac3`. A stopped machine with an open window doesn't count.

## Sign in and run programs

macOS doesn't report a locked screen. When the machine shows it, sign in with:

```sh
osmates vm sign-in mac --locked
```

`osmates vm exec mac --desktop -- <program>` runs a program as the user at the screen.

## Let agents read the controls

1. In the machine, choose **Apple menu > System Settings**, then click **Privacy & Security** in the sidebar.
2. Click **Device Control and Data Access**, or **Accessibility** before macOS 27.
3. Turn on **OSMates Agent**.

Then `osmates vm elements` and the `screen_elements` tool read the controls. Clones keep this, and AI agents can't turn it on for you.

## Use iCloud

Sign in to your Apple Account yourself, in the machine. iCloud works in machines installed from macOS 15 or later. You sign in again when the machine gets a new identity:

- You clone it.
- You copy it to another Mac.
- You start it on another Mac from a [drive you can unplug](volumes.md#move-a-machine).
- Two copies run at once. The second gets the new identity.

A clone that [keeps the machine identifier](macos-xcode.md#keep-the-machine-identifier) is a copy, so only one of them runs at a time. Apple explains its [iCloud rules for macOS machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines).

A machine starts only on a Mac that supports its hardware model.

## Update macOS inside a machine

1. Start the machine.
2. Select it in the library, then choose **Machine > Update macOS**.
3. Check the update, then click **Update**. If you see a password field, enter the account's password.

OSMates first saves a `Before macOS <version>` snapshot, and installs nothing without it. The install takes 30 minutes or more. In Terminal, save the password with `osmates vm password mac`, then run `osmates vm update-macos mac`.

To undo it, [revert](snapshots.md#take-and-revert-snapshots) to the snapshot. To stay there, turn off automatic updates in the machine. If the screen stays black, see [macOS machine breaks after an update](known-issues.md#macos-machine-breaks-after-an-update).

While Software Update offers an update, OSMates also saves the machine every 6 hours on the first day, then daily. A new major version installs only from System Settings in the machine.
