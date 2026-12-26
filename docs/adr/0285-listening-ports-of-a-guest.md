---
status: accepted
date: 2026-12-26
---

# ADR-0285: The guest agent lists the guest's listening ports when asked, and a forward still starts only by request

## Context

A forward needs a port number, and OSMates gave none: a person looked it up in the guest, and typed the forward in the
`osmates` command, since the app only listed forwards ([ADR-0084](0084-port-forwards-through-the-guest-agent.md)).

The guest is not trusted. What it says of its ports and programs is a claim, and a port on the Mac's localhost that
opens because a program in the guest listens would put the guest's code where Mac programs may trust it.

## Decision

1. **One request.** The agent's protocol gains `ports/listening`, without parameters. It answers `listeners`, each an
   `address`, a `port`, a `program` when known and `system`, and `truncated`. It lists TCP only: a bound UDP socket
   does not say whether it serves.
2. **Documented sources.**
   - Linux: `/proc/net/tcp` and `tcp6` (proc_pid_net(5)). The program is the holder of the socket's inode in
     `/proc/<pid>/fd`, another than pid 1 where there is one, since systemd holds the sockets it starts services for.
     The search ends after a second, and what it did not reach has no name.
   - Windows: `GetExtendedTcpTable` with `TCP_TABLE_OWNER_PID_LISTENER` for both families.
   - macOS: `/usr/sbin/lsof` with its output for other programs (lsof(8)). libproc.h calls its own socket calls
     private.
3. **Only when asked.** The agent keeps no watch and pushes nothing. osmatesd passes a request on when the Network pane
   shows for a running machine, every 5 seconds and each once the one before was answered, when a person runs
   `osmates vm ports`, and when an agent lists forwards. An agent that does not serve yet answers at once with why: the
   request waits for neither its start nor its update.
4. **Bounds.** The agent sends 256 listeners at most, those of the system last so that a cut takes them first, and 64
   characters of a program's name. The host closes the connection on more, on an address that does not parse and on
   port 0. A name loses its control characters, is marked as the guest's for agents
   ([ADR-0102](0102-guest-content-is-marked-and-bounded.md)) and is escaped elsewhere. No rule reads it.
5. **`system`** folds a row in the app and orders the list, nothing else, so a false one hides nothing for good. It is
   a program in the Windows folder, or the kernel on a port Windows' own services use; a program on macOS' system
   volume; and never set on Linux, where nothing tells a distribution's service from the person's.
6. **Seeing opens nothing.** A forward starts when a person adds it, or an agent asks and the person's answer allows
   it, as before. The app offers a forward to `localhost` for a port on every address, 127.0.0.1 or ::1, and to the
   address otherwise; one on an IPv6 link-local address gets none. It offers the same port on the Mac, 8000 above one
   below 1024, and the next this machine does not forward. The person sees it before anything binds.
7. **A change adds before it removes.** `changeForwards` makes additions first, so a Mac port the worker cannot bind
   leaves the forward it was to replace. A removal goes before them when the same request adds its port again, or when
   the machine would hold more than 32 on the way.
8. **Surfaces.**
   - The app: the Network pane adds, changes and removes forwards, and lists the open ports, each with a button that
     fills in the sheet. A Mac port in use leaves the sheet open with the reason.
   - CLI: `osmates vm ports`.
   - MCP: `vm_forward` with neither `add` nor `remove` gives the ports as `listening`. A guest that does not answer
     leaves it out, with why in the text. It needs `observe`, as the listing did. There is no new tool.
   - A FreeBSD machine has no guest agent, and its pane shows neither.

## Consequences

- An idle machine pays nothing. While the pane shows, a read costs the guest a walk of `/proc` or one `lsof`.
- A port that opens shows up to 5 seconds later.
- A guest can name a port or a program that is not there. It gains a row, and a forward the person adds to it reaches
  the guest only.
- UDP forwards are still added by their number.
- A request that moves a forward holds both Mac ports for a moment.

## Alternatives

- **Forwarding what listens by itself.** It puts guest code on a localhost port nobody asked for.
- **A watch in the agent, or a notification for each new port.** It costs while nobody looks, and the guest sets its
  rate.
- **`NETLINK_SOCK_DIAG` on Linux.** It needs a kernel option, and gives nothing more here.
- **`sysctl net.inet.tcp.pcblist` or `netstat` on macOS.** The first's structures are not documented, the second's
  output is for people.
- **Names such as `machine.local`.** They reach a machine only on a network the Mac shares with it, and a server on the
  guest's loopback not at all.
