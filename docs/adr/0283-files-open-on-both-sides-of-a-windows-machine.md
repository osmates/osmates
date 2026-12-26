---
status: accepted
date: 2026-12-26
---

# ADR-0283: A Mac's file opens in a Windows app, and a file in Windows in a Mac app

## Context

- Each app of a Windows machine has a launcher on the Mac ([ADR-0249](0249-windows-apps-in-mac-windows.md)). It opens
  its app and takes no file, so a document reaches a Windows app only by a drop on the machine's window
  ([ADR-0043](0043-shared-folders.md)) and comes back the same way.
- macOS gives the files a person opens with an app to that app's process: the launcher, never the worker or `osmatesd`.
- `LSHandlerRank` Alternate puts an app in Open With and never makes it a type's default while an owner or a default
  app is there. None leaves only drops on its icon.
- The agent reads and writes the home folder of the account at the screen as that account, by versions
  ([ADR-0276](0276-terminal-and-files-of-a-machine-on-the-phone.md)), and programs in the guest reach the host over
  the agent's local pipe ([ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md)).
- In Windows, `SHAssocEnumHandlers` lists the apps Windows suggests for an extension, `AssocQueryString` names its
  default, and `IAssocHandler::Invoke` opens a file with one. A key below `*\shell` adds a verb to every file.
- The guest is untrusted. It names the types, the files and their content, and any program in it can run the verb.

## Decision

1. **Whose files.** A library machine with Windows on the engine, whose agent answers. Both ways follow the machine's
   Drag and Drop switch and the organization's `AllowDragAndDrop`, as both cross the same line. Files of 1 GB at most,
   64 at once, 256 open on both sides.
2. **From the Mac.** Choosing the launcher in Open With, or dropping files on its icon, is the person's agreement for
   those files. The launcher opens each file, for reading and writing where the Mac allows it, and hands its descriptor
   to the worker with the message `open`. It asks `osmatesd` for the view as it does without files, so a machine that is
   off or suspended starts and one signed out shows its sign-in screen; the files wait in the worker until the desktop
   is there.
3. **What the guest gets.** A file in a folder the machine shares opens where it is. Any other is copied into
   `Opened from Mac` in the home folder of the account at the screen: its name and its bytes, nothing of its folder or
   its path. `apps/open` takes `file`, a place in the home folder or a path on the shares' drive, and the helper opens
   it with the handler of that app for the type.
4. **Saves in Windows.** The worker lists `Opened from Mac` every 2 seconds, and every 15 once no file was opened or
   saved for an hour. A copy whose size or date changed and looks the same at the next look is read whole. When its
   SHA-256 is another, it is written into the Mac's file through the descriptor, in place, so the file keeps its tags
   and permissions. Free room is checked first and the end is cut last. Mac apps save by putting a new file in the old
   one's place, which the descriptor does not follow: the worker then opens the file at that path.
5. **Nothing is lost silently.** When the Mac's file changed too, an alert offers Save a Copy, Replace and Don't Save.
   When it is read-only, gone or could not be written, it offers Save a Copy and Don't Save. What is not saved stays in
   Windows, and OSMates does not remove it. Other files' saves go on while a question shows. One left unanswered when
   the machine stops is asked again at its next start.
6. **From Windows.** The agent's installer adds the verb Open on Mac to every file, which runs
   `osmates-agent open <file>`. The program's manifest asks for no console (`consoleAllocationPolicy`, from Windows 11
   24H2). It sends `open` over the local pipe with a place in the caller's home folder or a path on the shares' drive.
   `open` is taken from the account at the screen without its being an administrator, as it changes nothing.
7. **The person decides on the Mac.** The worker answers `open` itself, and `osmatesd` has no part. It refuses it while
   no window of the machine is in front, while a question shows, and for 30 seconds after Don't Open. It refuses files
   the Mac runs, installs, mounts or follows elsewhere: by a list of extensions, by the Mac's own type of the name, and
   for a file in a share also by its permissions. Else it asks, with the file's name and the machine's; Return answers
   nothing and Escape is Don't Open.
8. **What the Mac opens.** A file of the home folder is read into the machine's bundle, `opened-files/<id>/<name>`,
   quarantined as every file from a guest is
   ([ADR-0129](0129-quarantining-files-transferred-from-guests.md)), and opened with the Mac's app for it, never with
   a launcher. A file in a share opens as the Mac's own.
9. **Saves on the Mac.** The copy is looked at with the same rhythm, and a change is sent as an upload that takes the
   file's place in Windows only while that file is the version last seen (`home/replace`). Else it goes beside it under
   a numbered name, and an alert says so.
10. **Types.** `apps/list` answers `types`: at most 1,024 extensions of 1 to 16 lowercase letters, digits and hyphens,
    each with at most 3 apps of the list, Windows' default first. The host refuses anything else as a protocol
    violation. The first app of a type claims it as Alternate and the others as None, so Open With gets one entry a type
    and machine and no Mac app loses a type. A type the Mac does not know is declared as
    `com.osmates.OSMates.file.<extension>`; packages and folders are left out. Until the types come, each launcher
    keeps those it has, so a start signs none twice.
11. **Records.** `opened-files/records.json` in the bundle holds each file's two places, versions and SHA-256, so a
    suspend, a restart or an update of OSMates goes on where it was. Only a build that reads it uses it. A copy of the
    machine, duplicated or started without saving changes, gets none: what is saved in its `Opened from Mac` stays in
    it. After a revert the records go: the guest's copies are older ones and no saves. A copy unused for 7 days goes
    once both sides have the same content. A copy on the Mac whose record went is removed when the machine next starts,
    once unchanged for 7 days.
12. **The agent's methods.** `home/folder` makes one folder, `home/remove` and `home/replace` act on a file only while
    it is the version named. They run as the account, with the paths and refusals of ADR-0276.

## Consequences

- A document double-clicked on the Mac still opens in a Mac app; the Windows app is one Open With away.
- The guest can read every file the person opens in it, for as long as its copy is there, and its saves change that
  one file. It gets no folder and no other file.
- A program in the guest can make the question show while the machine is in front, at most once in 30 seconds when
  refused. It opens nothing by itself. A file the person agrees to is parsed by a Mac app, as a dragged one is.
- A save reaches the other side 2 to 4 seconds after it is written. Two people editing both copies are asked, not merged.
- An app that keeps its file open without sharing its reading, as some do, is read once it lets go.
- A launcher is written and signed again when its types change, at most every 30 seconds a machine.
- On Windows before 24H2 a console window shows for a moment when Open on Mac runs.

## Alternatives

- **Share the file's folder.** The guest would read everything beside the file.
- **A share of that one file.** Apps save by writing a new file and renaming it over the old one, which such a share
  cannot take.
- **Rename a new file over the Mac's.** It drops tags and permissions and needs the folder's access, which macOS did
  not give the launcher.
- **Watch the folder with ReadDirectoryChangesW.** One more parked request for each machine to save a short list
  every 2 seconds.
- **Open on the Mac without asking, or an Always Allow.** Any program in the guest could start Mac apps on files it made.
- **Files anywhere on the guest's disks.** The agent's file methods stop at the home folder and the shares.
- **A second program without a console for the verb.** One more file to sign, update and trust.
- **A switch of its own.** It would allow what Drag and Drop refuses, or the other way round, for the same files.
