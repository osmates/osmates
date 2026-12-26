---
status: accepted
date: 2026-12-26
---

# ADR-0288: The console in a window of the app, Float on Top, the screens of full screen on all displays, and Force Quit for a Windows app

- Builds on [ADR-0048](0048-the-machine-window.md) for the machine window, [ADR-0226](0226-displays-extend-one-desktop.md)
  for full screen on all displays and [ADR-0249](0249-windows-apps-in-mac-windows.md) for the apps-only view.

## Context

- `osmatesd` keeps each run's console log ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)), which only
  `osmates vm logs`, agents and diagnostics could read. A machine that stops before its display shows anything has its
  cause there.
- A machine window goes behind the app the person works in, also when it is there to be watched.
- Full screen on all displays took every screen of the Mac.
- An app of Windows that hangs doesn't take its launcher's Quit. Only the desktop and Task Manager ended it.

Measured on Windows 11 26H2 (2026-12-26):

- 20 s after an app's window thread stopped, `IsHungAppWindow` is true of its window, which stays visible in
  `GetTopWindow`'s chain. Once the person clicks it, dwm.exe draws a window of its own right above, at the same rectangle, and that one
  is the foreground.
- ApplicationFrameHost.exe holds the frame windows of all packaged apps. The window of class
  `Windows.UI.Core.CoreWindow` in a frame is the app's own process's. While the frame is minimized that window is a
  top-level one, and its process has the frame's AppUserModelID.
- A process at the person's medium integrity ends a hung app and the process of a packaged app's core window, whose
  frame goes with it while another app's stays. It cannot open dwm.exe.

## Decision

1. **Console.** Machine > Show Console, in the library and in the machine window's menu, opens one window for each
   machine in `OSMates.app`, by `osmates://machine/<id>/console` from the worker. It shows the last 256 KiB of the
   console log, asks `osmatesd` for them once a second, and is read-only. It works while the machine is off, failed or
   has no window. A macOS machine writes no log, so the command is off there. It is for one machine, off with several
   selected.
2. **Console text** is the guest's. `TerminalText`, the parser of a recording's output, drops escape and control
   sequences and spells out hidden characters. A log that was cut starts at its second line, so half a sequence does
   not show. The view finds no links or data in it. When the machine is deleted, as a temporary copy
   ([ADR-0286](0286-a-start-without-saving-changes.md)) is when it stops, the window keeps what it wrote last until it
   is closed.
3. **Float on Top** is in the View menu, as in QuickTime Player. It gives the machine's window and those of its other
   displays the floating level, and is kept for each machine in the worker's defaults. A window in full screen has the
   normal level. The item is off in full screen and in the apps-only view, whose windows stay at the normal level. A
   copy, as one started without saving changes, is another machine and starts without it.
4. **View > Displays for Full Screen** lists the Mac's screens left to right with checkmarks. The worker's defaults
   keep the UUIDs of those turned off, for every machine. A new screen is on, and one unplugged keeps its choice. Two
   always stay on. A change while the mode is on counts as the screen plugged in or unplugged. Display 1 goes to the
   menu bar's screen, or the first one left in ADR-0226's order when that is off.
5. **Gaps.** Screens left over may not touch, and some desktops, as GNOME's, refuse displays with a gap between them.
   `ScreenGaps` moves each group that touches the shortest way that ends against a screen of Display 1's group and over
   no other.
6. **Force Quit** is under Quit in a launcher's menu, and in the worker's for an app whose windows the worker shows. It
   asks in the Mac's words, and no button takes Return. A launcher sends `forceQuit` without a name: the worker takes it
   for that session's app. File Explorer has none, as it runs the desktop.
7. **In the guest** `windows/act` takes `end` with the `process` the list named. The desktop helper, at the person's
   medium integrity, opens that process, checks that the window is still its, and calls `TerminateProcess`. For a frame
   of ApplicationFrameHost.exe it ends the core window's process, found in the frame or by the frame's id, and refuses
   without one. It never ends the shell's process or its own. Windows keeps programs run as administrator out of its
   reach.
8. **The window over a hung one.** A window of dwm.exe that hangs, at the rectangle of another that hangs, is listed as
   that one's program, which is then not listed itself. So it shows with the app's windows and can be force quit.
9. **When nothing ended**, as the agent refused, is gone or does not know `end`, an alert says so and names Show Desktop
   and Task Manager. It holds no words of the guest but the app's name, escaped and cut as in the menus.

## Consequences

- The console window shows no colors, and a program that draws a whole screen on the console shows as lines.
- Of more than four screens turned on, the first four in ADR-0226's order are used, as before.
- Force Quit ends every process that has a window of the app, and not its processes without one.

## Alternatives

- **The console in the worker's window:** a machine that is off or has no window has none, and it needs the log most.
- **A terminal on the console:** more code on guest bytes, to read a log.
- **See-through or click-through floating windows:** input meant for the guest would reach another app.
- **The screens chosen in a sheet before each full screen, or for each machine:** the choice is about the desk, and it
  stays.
- **A launcher ended by the Mac's Force Quit ends its app too:** a launcher that crashes would then cost unsaved work.
- **Ending programs as LocalSystem:** it would reach more than the person can.
- **The class name of the window over a hung one:** Windows does not document it.
