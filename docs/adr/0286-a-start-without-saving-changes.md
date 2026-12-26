---
status: proposed
date: 2026-12-26
---

# ADR-0286: A start without saving changes runs a temporary copy, and several snapshots are deleted at once

- Builds on [ADR-0033](0033-clones-and-runs.md) for temporary machines, [ADR-0060](0060-stops-wait-for-windows-servicing.md)
  for their forced stop, and [ADR-0079](0079-snapshots-and-machine-settings.md) for snapshots.

## Context

To try something risky in a machine, a person took a snapshot, did it, and reverted. That writes the machine's own disks,
and a step forgotten or a crash in between leaves them written. Temporary machines (ADR-0033) have no such state, but
only `osmates vm clone --ephemeral` and agents made them.

Old snapshots went one at a time, each with its own confirmation.

## Decision

1. **The copy runs, not the machine.** Start Without Saving Changes makes a temporary copy, starts it, and deletes it when
   it stops. The machine's own files are only read, so no ending can leave it changed or half discarded. It is one start
   option, `discardsChanges`, and no new state.
2. **`osmatesd` names the copy,** "X copy", then "X copy 2", within a name's length, in the machine's turn.
3. **Refused:** a machine that runs or waits to, a suspended one, a template, a temporary machine, and one that is on
   another Mac or parked. Also with `queue`, with `installsDrivers`, and with Recovery on a system other than macOS. A
   suspended machine's disk is as a power cut would leave it.
4. **The copy takes the TPM state along,** sealed with its own key, so BitLocker and Windows Hello open. A macOS copy keeps
   the machine identifier, so the two can't run at once ([ADR-0176](0176-macos-clones-that-keep-the-machine-identifier.md)).
5. **Every ending deletes it:** a shut down, a forced stop, a start that fails, a worker's crash. `osmatesd` waits for
   the exit of a temporary machine's worker, which it otherwise noticed at the next request. After a restart of the Mac
   or of `osmatesd`, a copy that no worker rejoins goes at `osmatesd`'s start. It can't suspend.
6. **What stays is said before the start:** files changed in shared folders, files of the Mac opened in a Windows copy
   ([ADR-0283](0283-files-open-on-both-sides-of-a-windows-machine.md)), and what was sent over the network.
7. **Keep This Machine** makes a temporary machine an ordinary one, running or off. It is a setting change, `keep`. It is
   refused for a machine with a controlling process, a run's, or one made from a preset, since those go with their owner,
   and while the machine stops or is being deleted. A deletion reads the mark again once it has begun, so a machine is
   kept or the keep is refused. A kept machine suspends from its next start. The copy has no tags
   ([ADR-0284](0284-duplicate-tags-and-several-machines.md)), and a kept one has none until the person tags it.
8. **Only the person** starts a machine this way or keeps one. An agent has `vm_clone` with `ephemeral`, and gets no new
   right.
9. **Several snapshots are deleted after one confirmation,** which names them, and says what they free at least: the sum
   of what each alone holds. Snapshots have no chain, so each goes by the request there is, one after another. One that
   fails doesn't stop the next, and one alert names each with its reason. `osmates snapshot delete` takes several names,
   and an unknown one deletes none. MCP has no tool that deletes a snapshot, and gets none.

## Consequences

- The copy takes no room at first, then what the run writes. The clone's 6 GiB floor applies.
- The copy is another PC to Windows, which may ask for activation.
- As in every clone, port forwards, USB devices, the camera, the microphone and the security key are off.
- After Keep This Machine there are two machines. Changes don't go back into the first.
- The audit trail still calls a kept machine temporary once it is deleted, as it was when made.

## Alternatives

- **An overlay disk beside the machine's.** It needs a discard at every ending, a mark that survives a crash, and a rule
  for each file beside the disk. Virtualization.framework has no overlay.
- **A snapshot before and a revert after.** It writes the machine's own disks, and a crash leaves them written.
- **A setting that always starts the machine this way.** Forgotten, it loses work. A template does this.
- **Asking at shut down whether to keep.** The guest's own shut down has nobody to ask, and an unanswered question is a
  state between kept and discarded.
- **Merging the copy's changes back.** The machine's disk can have changed since.
- **One request that deletes a set of snapshots.** Without a chain it gains nothing, and a set half deleted needs
  explaining.
