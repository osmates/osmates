---
status: accepted
date: 2026-12-26
---

# ADR-0290: A Linux guest's clipboard carries images and files, through a helper that owns it

## Context

- [ADR-0045](0045-clipboard.md) point 12 gave Linux plain text, through `wl-paste`, `wl-copy` and `xclip`, which the
  agent ran for each poll and set. Each of those offers one type for a copy. Files need two: file managers read
  `text/uri-list` or `x-special/gnome-copied-files`, and Thunar pastes only the second.
- X11 and Wayland keep a copy only while the program that made it runs and answers for it.
- Wayland gives the clipboard to the window with the keyboard. `ext-data-control-v1`, in wayland-protocols' staging, and
  the older `wlr-data-control-unstable-v1` give it to a program without a window. Hyprland, Sway and KWin have them.
  Mutter 51 has neither.
- Mutter joins Xwayland's CLIPBOARD selection to its own both ways, with every type and without asking which window has
  the keyboard. On GNOME `wl-copy` opens a window that takes the keyboard for a moment.
- Under X11 a program owns CLIPBOARD and answers requests for its types (ICCCM 2.0), and XFIXES tells when the owner
  changes. A large answer goes in parts (INCR).
- `/tmp` is in memory on Fedora and Debian 13, at half the machine's.
- Any program of the desktop can offer any list of paths, also of files it cannot open.

## Decision

1. **A helper owns the clipboard.** The agent starts `osmates-agent session clipboard x11|wayland`, its own executable, as
   the user at the screen, over a socket pair, as the accessibility helper is
   ([ADR-0146](0146-linux-accessibility-through-user-session-helper.md)). It is a process of its own, so an app that
   hangs AT-SPI leaves the clipboard alone. It stays while it owns the clipboard, and otherwise ends after 10 idle
   minutes. No tool of the guest is run, and the desktop templates install none for it.
2. **What each desktop gives it.** On Wayland the helper takes `ext-data-control-v1`, else
   `wlr-data-control-unstable-v1`, else the X server, as on GNOME. On X11 it takes CLIPBOARD. A desktop with none of them
   answers `-32007`, and ⌘V is the guest's again.
3. **One Service for macOS and Linux.** The sequence, the parts with their digests, the walk of the files, the staging
   folder and what a set describes are `clipboard/service.rs`, over a `Pasteboard` that AppKit or the helper's
   Wayland or X11 client implements. Protocol 2 does not change.
4. **Types.**
   - Text: `text/plain;charset=utf-8`, `UTF8_STRING` and `text/plain`, only as UTF-8.
   - An image: `image/png`. The helper checks the header against the limits, decodes it as the user and sends BGRA, so
     the Mac reads no image file a guest made. A set offers the PNG the Mac encoded, or one the helper encodes when that
     is over 64 MiB.
   - Files: `text/uri-list` and `x-special/gnome-copied-files`. Files go alone, as Nautilus takes an image before a
     list of files. A cut is a copy. A list with an entry that is no `file:` address of this machine is not files.
   - `x-kde-passwordManagerHint` conceals, both ways. `application/vnd.osmates.clipboard.from-host` and `.from-mac` say
     what the host put. A clipboard manager that takes the Mac's text over drops them, so the helper keeps the marks of
     the last text it put while the clipboard's text is still that.
5. **Files to the guest** unpack as the user into `$XDG_CACHE_HOME/OSMates Clipboard`, else
   `~/.cache/OSMates Clipboard`, mode 0700, with the names and the links the Mac has. The next set deletes the older
   folders. The helper offers a path only once it is there.
6. **Files to the Mac** are packed as the user and unpacked as every guest's are
   ([ADR-0129](0129-quarantining-files-transferred-from-guests.md)). Listed links and special files are left out, and
   the rest crosses. Names that are not UTF-8 or hold a line end are not listed. Two names in one folder that differ
   only in case are refused, with both, since a Mac keeps one.
7. **No path from a Linux guest names a place on the Mac.** A file in a shared folder is copied like any other, where
   Windows and macOS guests' files cross as their paths there ([ADR-0043](0043-shared-folders.md)). To the guest a
   share's file still goes as its path, which the Mac chose.
8. **The rest is ADR-0045's**: the setting, ⌘V as the only way to the guest, the window that must be in front for the
   way to the Mac, the limits, the pause while an agent drives, and what is withheld from agents.
9. **A desktop program's copy outlives it.** Before the agent ends a group that still runs, the helper reads the copy,
   an image or files too, unless it is concealed. Once the group has ended, the helper owns that copy if nobody else
   has the clipboard for 250 ms. GNOME takes a copy over itself, and an offer in that moment left the clipboard with
   neither in 19 of 60 tries on GNOME 48.

## Consequences

- Text, images and files cross both ways between the Mac and Ubuntu's, Fedora's, Debian's and Omarchy's desktops, and
  through MCP and the CLI.
- The agent for Linux gains `png`, `wayland-client`, `wayland-protocols` and `wayland-protocols-wlr`, all MIT or
  Apache-2.0, and no C library.
- GNOME needs Xwayland, which Ubuntu and Fedora install with it.
- An app in a sandbox, such as a Flatpak or a snap, may not open a file pasted from the user's cache. The portal's own
  type for that keeps each file open through a service of the session, and is not offered.
- A program that offers an image in other formats alone, without a PNG, shares none.
- A large file in a shared folder costs a copy on its way to the Mac.
- `agent_clipboard_files` and `agent_clipboard_png` fuzz the lists and the PNG.

## Alternatives

- **The tools of before, with more types.** `xclip` and `wl-copy` offer one type for a copy, and polling starts a process
  several times a second.
- **The RemoteDesktop portal's clipboard.** It asks the person at each start and shows an indicator while it lasts.
- **Mutter's own D-Bus interface, or an extension of GNOME Shell.** The first is private to GNOME. The second is code in
  the person's shell that each GNOME release can break.
- **Fetching the guest's files at the Mac's paste.** Finder does not paste file promises. A pasteboard provider blocks
  the app that pastes while up to 1 GiB copies, and programs that keep a history read at once anyway.
- **One helper for accessibility and the clipboard.** Its thread waits for apps, and it ends when one hangs.
- **Decoding JPEG, WebP or TIFF too.** More parsers of untrusted bytes, for apps that also offer PNG.
