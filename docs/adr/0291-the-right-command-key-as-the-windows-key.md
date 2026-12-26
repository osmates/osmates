---
status: accepted
date: 2026-12-26
---

# ADR-0291: The right Command key can be the Windows key beside Mac Style's shortcuts

- Builds on [ADR-0054](0054-keyboard-shortcuts-and-layouts.md) for the styles and the rule that no key stays held, and
  on [ADR-0249](0249-windows-apps-in-mac-windows.md) for the keys of app windows.

## Context

- In Mac Style both Command keys make shortcuts: ⌘C is Ctrl+C. The Windows key is a tap by ⌘Space, or an entry of
  Send Keys, so Win+E, Win+L or a held Super on Hyprland can't be typed. PC Style has them and loses ⌘C.
- `NSEvent.keyCode` tells the two Command keys apart (`kVK_Command`, `kVK_RightCommand`), and so do the device flags
  of `IOLLEvent.h`. A PC keyboard's Windows keys arrive as the Command key of their side. macOS applies the person's
  modifier changes in System Settings before an app sees the key.
- Mac laptops have two Command keys. Some small keyboards have one.
- The menus of an app window's host take ⌘Q, ⌘H, ⌥⌘H, ⌘M, ⌘` and ⌘V before the worker's router sees them.

## Decision

1. **Setting.** A Windows or Linux machine has `rightCommand` in `config.json` and its spec: `shortcuts`, the same as
   the left key, or `windows`. Absent is `shortcuts`, which is not written, so a machine keeps what it did. macOS
   machines refuse it as they refuse a style. It changes live: I/O > Keyboard Shortcuts and the end of the Keys toolbar
   menu have a checkmark under the two styles, and `osmates vm set` has `--right-command`. `vm info` and `vm_info` say
   when it is on. No MCP tool sets it.
2. **In Mac Style** the right Command then waits for the next event, as each Command does in PC Style. A key, a click
   or a scroll finds the Windows key held, and it stays down until the right Command goes up. Pressed alone it taps the
   Windows key on release. It is the left Windows key, as ⌘Space sends.
3. **Its combinations are the guest's.** The right key's ⌘V is Win+V and not the Mac's paste, and ⌘Q, ⌘Space, ⌘Tab,
   ⌃⌘P and ⌃⌘A have their Mac Style meaning on the left key alone. With both held each keeps its part: both and D are
   Ctrl+Win+D.
4. **In PC Style** nothing changes, as the right Command is the Windows key of its side there. The menu shows the item
   checked and dimmed.
5. **No key stays held.** `KeyRouter` keeps for each held Command which guest key it is, decided when it went down. A
   changed setting applies once no Command is held, so what goes up is what went down. The end of capture, a menu or a
   window drag, a release elsewhere and an agent that takes over let go of it as of every modifier. One that never
   reached the guest is dropped without a tap.
6. **App windows.** The worker tells each host whether the right Command is the guest's (`rightCommandIsTheGuests`). A
   host then leaves every combination with it to the worker's router.
7. **Unchanged:** agents' keys, `osmates vm key` and Send Keys name the guest's key. A window on another Mac and the
   browser get Mac Style without the machine's choice, as for PC Style. The iPhone and iPad app sends both Command keys
   as the Windows key already. macOS keeps its system shortcuts for both keys unless ADR-0054 point 7 gives them to the
   machine.

## Consequences

- Win+E and Ctrl+C work in one style.
- Who turns it on loses right-hand ⌘C, ⌘V and ⌘Tab shortcuts in that machine.
- A lone press opens Start on release, also after a long one, as in PC Style.
- A keyboard with one Command key gains nothing.

## Alternatives

- On by default: people who press ⌘C with the right hand would lose copy without a choice.
- One setting for the app: the style is the machine's, and the two would contradict each other.
- A third style: it would be Mac Style with one key changed.
- Tap for the Windows key and hold for Control: the time of a press would decide what a key means.
- The right Windows key: some releases of GNOME open the overview on the left one alone.
- An editor for all keys: nothing asked for more than this key.
- The guest's typing language following the Mac's input source: Windows 11 26H2 has no public interface that does it.
  `ITfInputProcessorProfileMgr::ActivateProfile` for the session returned `S_OK` for the US and German layouts, and the
  app in front went on typing with the input method before, so a guest would stay in Vietnamese after the Mac went back
  to ABC. It switched between input methods in one app and not in another. GNOME has no interface for it. Xfce and
  Hyprland, not tried, have one for layouts alone and none for input methods.
