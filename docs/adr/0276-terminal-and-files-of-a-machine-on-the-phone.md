---
status: proposed
date: 2026-12-24
---

# ADR-0276: A device's terminal is SSH with its own key, and its files go through the guest agent

## Context

- The remote API has a terminal and the files of a machine
  ([ADR-0262](0262-one-remote-api-from-an-openapi-document.md)). The protocol says what crosses, not whose account it
  is, when a key goes away, or what the app runs on.
- A guest is not trusted. It writes the terminal's output, its file names and what is behind them, and it can answer SSH
  in the place of the machine the person knew.
- The guest agent runs as root or LocalSystem. A path that a device sends must not reach what the account can't.
- A shell ends with its connection, and iOS ends an app's connections soon after the person leaves the app.
- swift-nio-ssh wants a channel of its own under it, and signs only with CryptoKit's keys.

## Decision

1. **The Mac carries SSH and reads none of it.** `osmatesd` opens the stream to the machine's port 22 and hands it to
   the helper, which puts it in the socket. The device checks the host key and signs in. Nothing in the socket names
   another port or machine.
2. **The terminal's account is the machine's.** Without one it is the account signed in, and without both the answer is
   `sshOff`. Files use the account at the screen, and in a system without a desktop the machine's. A desktop nobody is
   signed in to has no files: the agent would have to act as root.
3. **A device's key is written down before it is in a machine.** The list of devices holds which machines have it. A
   removed device's lines go at once from the machines that run, and from the others when their agent next connects. A
   revert or a clone can bring a line back, and so can a machine moved to another Mac.
4. **No host key is pinned that may still change.** A terminal waits up to 15 seconds for the machine's first setup,
   then is refused. The pins are those of `osmates ssh`, so a person accepts new keys once, with Face ID, Touch ID or
   the passcode.
5. **The agent opens every path below the home folder, as the account.** It goes folder by folder without following a
   link out, so that a link swapped in between leads nowhere. A link that leaves is listed as a link. Hidden files and
   names that aren't Unicode aren't listed. A name that is taken gets a number, as in Finder: nothing is overwritten.
6. **The trail has a file's name, size and direction,** never its folder. No log has any of them.
7. **The emulator is SwiftTerm, the client swift-nio-ssh.** SwiftTerm is MIT, maintained, has a view for iOS with
   VoiceOver, and its 1.21.0 bounds what a guest's output can make it do. swift-nio-ssh is Apple's, under Apache 2.0,
   and takes a key of the Secure Enclave. Both are pinned exactly. SSH stands in a module of its own,
   `OSMatesMobileTerminal`.
8. **A shell stays until the person closes it,** also while another page is open or the window changes its width. It
   belongs to its window. When the app goes to the background, open shells and files under way keep the connection for
   the half minute iOS gives.
9. **A lost shell isn't replaced by itself.** What ran in it has ended, and a new prompt would hide that. The output
   stays with why it ended, and a button starts a new shell. Only a shell that never opened is tried again when the Mac
   comes back.
10. **The guest gets nothing of the device.** Programs in the machine can neither read nor set its clipboard. A paste
    can't end its own brackets. A link opens after a question that shows the whole address.
11. **Files go one at a time for each Mac.** A download goes on where it stopped while the file is the same. An upload
    starts again, with the same key when no answer came, so the machine gets it once. A file that arrived stays in the
    app's temporary folder until it is shared or removed.
12. **The app words an error by its code.** The Mac's own sentence isn't shown on these pages, and a code the app
    doesn't know has a general sentence.

## Consequences

- On a Mac machine, macOS can refuse the agent Desktop, Documents and Downloads. The app then says that the account
  isn't allowed.
- FreeBSD has no agent, so it has neither.
- SwiftTerm's package brings a build plugin and a Metal shader. A build has to trust the plugin and needs Xcode's Metal
  Toolchain, though the app doesn't use that renderer.
- The demo has an SSH server in the app, so its terminal goes the same way as a real one.
- What the resumable upload draft would save, a phone sends again after a broken connection.

## Alternatives

- **A shell through the guest agent.** It would run as root's child, and its bytes would be readable on the Mac.
- **The Mac's SSH key for every device.** Removing a device wouldn't take its way in.
- **libssh2.** It has no Swift types for the enclave's keys, and brings its own cryptography.
- **A web terminal in a web view.** It is slower, and VoiceOver, the hardware keyboard and Dynamic Type would be ours to
  build.
- **Ending the shell with its page.** A look at the files, or a swipe by accident, would end the person's work.

## Amendments

- Amended by [ADR-0283](0283-files-open-on-both-sides-of-a-windows-machine.md) on 2026-12-26: the Windows agent adds `home/folder`, `home/remove` and `home/replace`,
  the last two only while the file is the version the host names.
