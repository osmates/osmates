---
status: accepted
date: 2026-12-26
---

# ADR-0289: An idle machine of an agent's suspends by itself, and one with a time limit is turned off and deleted

- Builds on [ADR-0064](0064-hypervisor-memory-and-suspend.md) for suspended machines,
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for whose machine it is and
  [ADR-0158](0158-watchdog-restarts-unresponsive-machines.md) for the actor, port and record this copies.

## Context

Agents make machines, finish and leave them running. Each holds its memory and, on a Mac with 16 or 24 GB, keeps the
next machine from starting. A throwaway run's clone goes when it ends, but a machine from `vm_create` or `vm_clone` stays
until somebody notices it.

A suspend loses nothing. A deletion loses everything, and the person may have moved into a machine an agent made. The
guest is untrusted: it must not outlast a limit, nor have another machine suspended or stopped.

## Decision

1. **Idle.** `suspendsAfterIdle` in `config.json` is minutes, 5 to 1440; without it nothing suspends. A machine an agent
   makes has 30 unless the agent asks for another time or never. A person's machine has none until the person sets it.
   `osmatesd` looks each minute, and a machine is in use while one of these holds:

   | Use | Seen by |
   |---|---|
   | a call to the guest or its screen, a start, a job on the machine | `osmatesd` |
   | a lease the person paused, or one longer than the default | `osmatesd` |
   | a view on another device | `osmatesd` |
   | an open window; one only an agent's start opened, while some of it shows on a screen | the worker |
   | an app's window in the apps-only view ([ADR-0249](0249-windows-apps-in-mac-windows.md)) | the worker |
   | an open connection of a forward or of ssh | the worker |
   | a program started through OSMates that still runs | the worker, from the guest agent |
   | a recording, the Mac's microphone or camera in use | the worker |

   A look at the guest's ports ([ADR-0285](0285-listening-ports-of-a-guest.md)) is no use, nor is an open Console window
   ([ADR-0288](0288-console-float-screens-and-force-quit.md)), nor a forward nobody connects to, whether it was made
   with the machine or later. The minutes count from the last use on a clock that stands still while the Mac sleeps, and
   begin again with `osmatesd`. A worker that gives no answer leaves its machine in use. `osmatesd` asks itself again as
   the last step before the suspend.
2. **What can't suspend goes on.** One event a run says why, and it is tried again after as many minutes. It is never
   stopped instead.
3. **It comes back by itself.** `config.json` keeps which suspension was `osmatesd`'s own. An agent's call that needs
   the guest or its screen resumes that one without a window, with the permission a start needs, and goes on. A list, a
   description, events, logs, ports and thumbnails don't. A machine the person or an agent suspended stays suspended
   (ADR-0064).
4. **The time limit is set once.** `time_limit_hours`, 1 to 720, goes with an agent's `vm_create` or `vm_clone`, and
   without it there is none. No request adds or moves one later. A duplicate, a clone, the temporary copy of a start
   without saving ([ADR-0286](0286-a-start-without-saving-changes.md)), an image and an export don't take it along.
5. **Counted, not dated.** The hours count on the Mac's continuous clock, sleep included, in `time-limits.json` beside
   `osmatesd`'s other records. A restarted `osmatesd` adds what the clock moved. A clock behind its record means the Mac
   restarted, and then only the new boot's time counts. The date changes nothing. A lost record counts from zero.
6. **At the limit** the machine is asked to shut down and turned off past the stop's bound, whatever its guest does; a
   Windows at work on updates keeps [ADR-0060](0060-stops-wait-for-windows-servicing.md)'s 2 hours at most. A suspended
   one stays suspended. The person gets a notification, the trail an entry, and agents can't use the machine again.
7. **Deleted a day later,** once the Mac was awake for 24 more hours, and only if all of this holds:
   - an agent made it, with the limit, so no machine from before this version is touched;
   - no person used it since. Use is a start or a change they or their paired device asked for, a tag included; a
     duplicate or a temporary copy of it; its unfinished creation resumed; its window opened from the library; an app or
     a Mac file opened, a paste, Quit or Force Quit through a launcher; a click, a key or a menu command in its window.
     The first of these removes the limit for good, before the request acts. A launcher the view opened for a window the
     guest made isn't theirs;
   - every run of it is accounted for. A start marks the machine, and only the worker's last report that nobody used the
     window clears the mark. After a crash the mark stays, and so does the machine, turned off;
   - it is off, not busy, no template, not roaming, and holds no workspace.

   `osmatesd` checks for a person's use once more after its last wait. A temporary machine goes as it stops, as always,
   and Keep This Machine removes the limit in the same write that makes it stay.
8. **The person sees it.** Machine Settings has Suspend When Idle, and for a limited machine the time left and Keep This
   Machine. `osmates vm set` has `--suspend-when-idle` and `--no-time-limit`. Both are free.
9. **Updates.** While `osmatesd` drains, nothing is suspended, stopped or deleted, and the next one goes on. An
   `osmatesd` whose app was replaced suspends nothing, since it could not resume it.

## Consequences

- An idle agent machine gives its memory back within half an hour, and the agent notices only a slower next call.
- A guest can keep itself from being suspended, with a program that never ends. It can't touch the limit, and none of
  its signals names another machine.
- Work that began inside the guest, and connections to the guest's own address, aren't seen. A long job started at the
  guest's own console is suspended with the machine, and goes on when it resumes.
- Every doubt is towards more time or a kept machine. A machine that crashed at its limit has to be deleted by hand.
- An agent that uses the person's `osmates` counts as the person.
- An older version ignores the keys, and drops them when it changes the machine, which keeps the machine.

## Alternatives

- **A date to end at:** one wrong clock would delete machines.
- **Deleting at the limit itself:** after a weekend asleep the person never had a chance to keep it.
- **A limit for every agent machine:** people ask agents to make the machines they then use.
- **Little CPU use as idle:** an idle Windows takes 15% of a core, and a waiting build takes none.
- **Any open window as use:** `vm_start` opens one, so no agent machine with a display would ever be idle.
- **Suspending at the limit:** some machines can't, and the limit has to hold for each.
