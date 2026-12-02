# Start, pause, and stop machines

Start and stop machines, and choose what they do when you quit, sleep, log out, or restart your Mac.

## Start a machine

Select the machine in the library, then click **Start**.

```sh
osmates vm start dev
```

Add `--no-window` to start without a window. Its Dock icon opens the window later.

[OSMates Free](editions.md) runs two machines at once. A third start offers Wait to Start, or waits with `--queue`.

## Stop a machine

In the machine's window, choose **Machine > Shut Down**. The guest decides whether to turn off. To cut the power instead, choose **Machine > Force Stop**, which loses unsaved work.

```sh
osmates vm stop dev
```

`vm stop` also asks the guest agent to close apps in Windows and macOS. Windows updates can delay a shutdown, as [Stop Windows](windows-use.md#stop-windows) explains.

Command-Q in a machine's window offers to suspend or shut it down. To answer once for every machine, set **When you quit a machine** in General settings. Quitting OSMates leaves machines running.

When you log out or restart your Mac, machines that can suspend do, and the rest shut down. If you chose to shut down in General settings, every machine shuts down.

## Pause or suspend a machine

Pause stops the machine and its clock, and it takes no input, commands, or files. Suspend saves its memory to disk and turns it off. The machine resumes where it was, even after your Mac restarts.

1. Choose **Machine > Pause** or **Machine > Suspend**.
2. To continue, click **Resume**.

```sh
osmates vm suspend dev
osmates vm start dev
```

Suspend needs free space equal to the machine's memory plus 1 GiB. A machine with a [USB device](usb.md) attached can't suspend, nor can Linux with [3D](linux-graphics.md) on. `vm suspend` says why it refuses. To discard saved memory and start from disk, run `osmates vm stop dev --discard`.

When your Mac sleeps, running machines pause. They continue when it wakes, with their clocks reset.

## Keep a machine running while you're away

Requires [OSMates Pro](editions.md#what-pro-adds).

1. Select the machine, choose **Machine > Machine Settings**, then click **Power**.
2. Turn on **Keep This Mac Awake While It Runs**, or run `osmates vm set dev --keep-awake`.

Closing the lid, choosing Sleep, or a low battery still puts your Mac to sleep. Clones keep the setting.

## Start a machine when you log in

Requires [OSMates Pro](editions.md#what-pro-adds).

1. Select the machine, choose **Machine > Machine Settings**, then click **Power**.
2. Turn on **Start at Login**, or run `osmates vm set dev --start-at-login`. If you see **Register**, click it.

Machines start one at a time, in name order, without a window. A notification says why OSMates skipped one. It skips one that would leave under 4 GiB of memory, would be a third macOS machine, or failed twice.

With FileVault on, your Mac waits at the login screen after a restart. Without it, automatic login and `sudo pmset -a autorestart 1` bring machines back after a power cut.

## Restart a machine that stops responding

Requires [OSMates Pro](editions.md#what-pro-adds).

1. Select the machine, choose **Machine > Machine Settings**, then click **Power**.
2. Turn on **Restart When Not Responding**, or run `osmates vm set dev --watchdog`.

OSMates restarts the machine when the guest agent doesn't answer for 3 minutes, not counting pauses and sleep. After 3 restarts in an hour, the machine stays stopped. `osmates vm events` lists each restart.

Clones don't keep Start at Login or Restart When Not Responding. Temporary machines can't use them, and agents can't change them.
