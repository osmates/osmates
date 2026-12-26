---
status: proposed
date: 2026-12-26
---

# ADR-0284: The library duplicates a machine, tags machines, and acts on several at once

- Builds on [ADR-0033](0033-clones-and-runs.md) for what a clone resets, [ADR-0155](0155-library-window-and-shared-engine.md)
  for the library window and its engine, and [ADR-0260](0260-one-machine-on-several-macs.md) for the TPM of a copy and
  what a checkpoint carries.

## Context

`osmates vm clone` and `vm_clone` make a copy of a machine, and the app had no way to. A library of twenty machines had
one search field over names, systems and states, and nothing to say which machines belong together. The sidebar selected
one row, so shutting down five machines was five times the same work.

Deleting a machine can't be undone, and a selection of many is one keystroke away.

## Decision

1. **Duplicate is the clone, under the Mac's word.** The app says Duplicate, with ⌘D, in the Machine menu and a row's
   context menu. The CLI and MCP keep `clone`. The copy is named "X copy", then "X copy 2", within a name's length.
2. **It asks only where the copy differs from what the person sees.** A Windows machine's TPM is copied or new, with no
   default answer (ADR-0260 point 17). A running, paused or suspended machine's copy has what its disk has and starts
   from off. Any other machine duplicates at once. The copy is selected if the selection hasn't moved.
3. **Not duplicated:** a template, whose machines come from New Machine from Template; a temporary machine; a machine
   from a spec file; a machine whose disks something else holds. A roaming machine duplicates on the Mac that has it,
   into one that doesn't roam.
4. **A tag is text in config.json,** `tags`, absent when there are none, with no new version of the file. It has at
   most 64 characters, no comma and no hidden character, and a machine has at most 20. Tags that differ only in case are
   one, spelled as the library first spelled it. The library keeps no list: a tag no machine has is gone.
5. **Only the person tags,** at any time, on every machine of the library. It never reaches a worker. An agent reads tags
   in `vm_list` and `vm_info` and has no tool that changes them.
6. **What tags follow:**

   | | Tags |
   |---|---|
   | Duplicate, or the person's `vm clone` | kept |
   | an agent's clone, a throwaway clone, a machine made from a template | none |
   | Make Template and back, a move to another volume, a revert | kept |
   | a checkpoint to another Mac | the newest checkpoint's |
   | an image pushed or pulled, diagnostics | never there |

   A checkpoint always has the list, `[]` for none, so one without it comes from 0.9.0 and leaves the Mac's tags. A Mac
   takes at most a machine's tags from a checkpoint, and drops what isn't a tag.
7. **Search matches a tag like the row's other words,** and a tag token matches the whole tag. Two tokens mean both.
   `vm list --tag` does the same.
8. **The sidebar selects several machines, and only machines.** Overview's place shows how many, each with its state, and
   what they take together. `LibraryModel.selection` is nil unless exactly one is selected, so a command, sheet or view
   of one machine keeps its rule. Several aren't restored after a quit.
9. **Several take Start, Suspend, Shut Down, Take Snapshots, Tags and Delete.** A button says how many it acts on. They
   run one after another, in the sidebar's order. One that fails doesn't stop the next, and one alert at the end names
   each with its reason.
10. **Delete of several is all or none.** It is off when one of them runs or roams. Its question names every machine and
    has no default button. ⌘⌫ does nothing with several selected. Force Stop is for one machine.

## Consequences

- An app before this decision reads the same config.json, and drops the tags of a machine whose settings it changes.
- A tag's name is in config.json on every Mac the machine roams to, and in its checkpoints in the person's store.
- Snapshots of several running machines take each one's memory where one alone would, so they take as long as that many
  snapshots do.
- The Machine menu keeps every item with several selected, off where it is for one machine only.

## Alternatives

- **Finder tags on the bundle.** They are extended attributes. A checkpoint and a copy to a volume without them lose
  them, and a machine whose volume is away has none.
- **Colors for tags.** In the sidebar a color says a state.
- **Folders.** A machine is in one folder, and the need was to find machines by more than one.
- **A name field before duplicating.** Rename does it after, in place.
- **Duplicating several.** Each Windows and each running machine has a question of its own.
- **Force Stop for several.** It cuts the power of machines the person may not have looked at.
- **Running the machines side by side.** Machines that start together compete for the memory each start checks.
- **Commands for several in the CLI and MCP.** A loop over `vm list --tag work --json` does it.
