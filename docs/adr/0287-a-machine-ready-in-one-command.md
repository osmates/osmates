---
status: accepted
date: 2026-12-26
---

# ADR-0287: `osmates vm create` takes a machine's shares, forwards, network and nested virtualization, and the shells complete names

## Context

- A new machine got its shared folders, port forwards, network and nested virtualization from `osmates vm set` after
  its creation. Network and nested virtualization change only while a machine is shut down, so `--start` came too early
  for them. `MachineRequest` already carried shares, for the app's creator ([ADR-0201](0201-setup-assistant-on-apples-on-device-model.md)).
- A creation boots the machine itself: a desktop's set-up, an installer, macOS and its sealing. Those boots download
  packages, which a host-only network can't reach.
- ArgumentParser generates completion scripts for zsh, bash and fish, and asks the command for candidates. Its bash
  script hands them to `compgen -W`, which expands its words: bash 3.2 runs a candidate's `$(...)`. Agents name
  snapshots.
- launchd starts `osmatesd` on the first message to it.
- Homebrew's cask links files of the app. `generate_completions_from_executable` writes copies, which go stale in an
  app that updates itself.

## Decision

1. **The options** are `vm set`'s: `--share` with `--read-only` and `--no-events`, `--forward`, `--network` and
   `--nested-virtualization`. `--address` and `--interface` stay with `vm set`: they belong to the network, and change
   only while nothing runs on it, which nobody knows at the end of a long creation.
2. **Where they go.** `MachineRequest` carries `forwards`, `network` and `nestedVirtualization` beside `shares`, all
   optional. `osmatesd` writes them with the machine's configuration through `MachineSettingChange.apply(to:)`, as
   `vm set` does. A resume keeps what the first command asked, so it takes none of them. `vm list --json` and `vm_list`
   show them in an unfinished creation's request, the network as
   [ADR-0169](0169-api-shapes-before-version-one.md) writes a case: `"nat"` or `{"shared":{"name":"lab"}}`.
3. **The creation's own boots** run on private NAT with the machine's MAC address, without the shares, forwards and
   nested virtualization, which count from the first start.
4. **Refusals** come before anything is recorded. Domain has the rules of `vm set`, and refuses all four where the
   creation ends as a template. `osmatesd` refuses a network name of the other kind, a Mac port a running machine
   forwards, and one a program has, which it finds by binding the port for a moment as the worker does. It holds no
   port: one taken later shows in `vm info`, as [ADR-0084](0084-port-forwards-through-the-guest-agent.md) has it. The command
   refuses a folder that isn't there; `osmatesd` opens no share ([ADR-0043](0043-shared-folders.md)). An organization
   that forbids shares forbids them at a creation too.
5. **Agents** can't set any of them on a new machine: `AgentGate` refuses the request, as it did for shares.
   `vm_forward` still asks for a forward. The audit trail records each.
6. **Names.** Tab offers machines and templates by host name, and a machine's snapshots. `NameCompletion` asks
   `osmatesd` only when launchd runs it already, for at most a second, and offers nothing on any failure. A candidate has
   only ASCII letters, digits, `.`, `_` and `-`, and doesn't start with `-`. A snapshot with another name is offered by
   identifier, and zsh and fish show its name beside it. Credentials, devices, keys and accounts are never offered.
7. **The scripts** are written into the app at build time, `Contents/Resources/Completions`, by the `osmates` in it. The
   cask links them, so they follow Sparkle's updates. The guide gives one line per shell to link them by hand. Neither
   the app nor `osmates` writes them anywhere.

## Consequences

- One command makes a machine that is ready, and no setting can fail once the machine exists.
- A port can be taken between the check and the first start.
- Between the look for `osmatesd` and the message, it could end, and Tab would start it. It ends only for an update or
  at logout.
- `vm start` completes machines and no longer the names of spec files.
- Homebrew's own cask gets the three links only through a change in its repository.

## Alternatives

- The command running `vm set` after the creation: refused for a machine that runs already, lost on Control-C, and a
  refusal leaves a half-made machine.
- Applying the settings to the creation's own boots: an installer on a host-only network has no packages, and a
  half-installed system would have a folder of the Mac.
- Escaping candidates for each shell: the scripts are ArgumentParser's, and a word that needs no escape is safe in all
  three.
- Completing from the library's files: a second reader of the library, which sees no running state and needs its own
  rules for offline volumes.
- A subcommand or a switch in Settings that installs the scripts: the first repeats ADR-0127 point 7, and the second is
  a window change of its own.
