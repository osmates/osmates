# Install OSMates

Install the app, start its background service, and add the `osmates` command to Terminal.

Requires macOS 27 or later on a Mac with Apple silicon. See [Requirements](requirements.md).

## Download OSMates

During the beta, download `OSMates-<version>.dmg` through your [beta invite](beta.md#accept-the-invite).

## Open OSMates the first time

1. Open the disk image. In its window, drag **OSMates** onto **Applications**.
2. Open OSMates from **Applications**.
3. If you see a warning about an app downloaded from the internet, click **Open**.
4. In the welcome window, click **Create Debian Machine**, or **Choose Another System** to open [New Machine](create-machine.md).

The Debian machine has no desktop. Sign in from Terminal with your Mac account name and the keys in `~/.ssh`. Nothing downloads until you click the button.

Crash reports and usage statistics stay off until you turn them on in the welcome window. To open that window again, choose **Help > Welcome to OSMates**.

## Start the background service

The background service keeps machines running after you quit OSMates. If the welcome window shows **Register**, click it. If it shows **Open Login Items Settings**:

1. Click **Open Login Items Settings**.
2. Turn on **OSMates**.
3. Return to OSMates.

To check the service later, choose **OSMates > Settings**, then click **General**. Background Service shows its status and version.

## Add the command line

1. Choose **OSMates > Settings**, then click **Command Line**.
2. Turn on **osmates in Terminal**.
3. Turn on **Add ~/.local/bin to the PATH**, unless your shell already searches that folder.
4. Open a new Terminal window and run `osmates status`. It shows whether the background service runs.

The first switch links `~/.local/bin/osmates` to the command inside the app, without an administrator password. If you move the app, open it once to repair the link.

The second switch backs up your login shell's startup file, then adds two lines to it:

| Shell | File |
|---|---|
| zsh | `~/.zprofile` |
| bash | The first of `~/.bash_profile`, `~/.bash_login`, and `~/.profile` that exists, or a new `~/.bash_profile` |
| fish | `~/.config/fish/conf.d/osmates.fish` |

If OSMates can't edit the file, Command Line settings show the lines with a **Copy** button. With another shell, `ZDOTDIR`, or `XDG_CONFIG_HOME`, add `~/.local/bin` to your PATH yourself. Turning a switch off removes only what it added.

To install the command for every account on this Mac instead:

```sh
sudo mkdir -p /usr/local/bin && sudo ln -sfn /Applications/OSMates.app/Contents/Helpers/osmates /usr/local/bin/osmates
```

Commands to try next are in [Use the command line](cli.md).

## Connect your beta account

During the beta, updates come only to a Mac connected with your Discord account. See [Join the beta](beta.md#connect-your-beta-account).

## Finish an update with machines running

See [Finish an update with machines running](update.md#finish-an-update-with-machines-running) in Update OSMates.

## Uninstall OSMates

1. Shut down every machine.
2. For each AI agent you connected, run `osmates mcp uninstall <client>`, with a name from `osmates mcp clients`.
3. If you set up ssh by name, run `osmates ssh-config uninstall`.
4. Choose **OSMates > Settings**, click **Command Line**, then turn off both switches.
5. If you signed in to an account, [sign out](account.md#sign-out) and remove this Mac to free its place.
6. Click **General**, then click **Unregister**.
7. Quit OSMates and move it to the Trash.

A link you made with `sudo` stays. Remove it with `sudo rm /usr/local/bin/osmates`.

Your machines, agent permissions, SSH keys, audit trail, and recordings stay in `~/Library/Application Support/OSMates`. Downloaded images stay in `~/Library/Caches/OSMates`, or in the folder you chose in General settings. To delete both folders, which you can't undo:

```sh
chflags -R nouchg,nouappnd ~/Library/Application\ Support/OSMates/Audit
rm -rf ~/Library/Application\ Support/OSMates ~/Library/Caches/OSMates
```

## If OSMates says to move it

A copy opened from the disk image, or a temporary copy macOS made, can't run the background service or install updates.

1. Click **Show in Finder**. OSMates quits, and Finder shows it.
2. Drag **OSMates** to the **Applications** folder.
3. Open OSMates from **Applications**.

Move it with Finder. A copy made in Terminal shows the alert again.
