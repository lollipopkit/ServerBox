---
title: Desk Apps
description: Install third-party apps in the Monitor panel's desk
---

The [Monitor](/docs/advanced/monitor-agent/)'s web panel is a desk with
apps in windows. Besides its own apps, you can install third-party apps from `.fsba` packages. These are different from
[Monitor Apps](/docs/advanced/monitor-apps/), which deploy Docker Compose
services on the server. For cross-platform WebAssembly plugins that run natively in both the Flutter App and Monitor, see [Plugins](/docs/advanced/plugins/).

An installed app runs in a sandboxed frame of the panel. It has no network
access and cannot use the Monitor's API. It reaches the desk only through what
its permissions allow: its window, notifications, and storage of its own. An
app of the `wasm` kind also has a backend that the Monitor runs, which can read
the server's status, run programs, or run scripts as root when its
permissions allow. Before anything runs as root the desk shows its own dialog,
naming the app and what it says it does, and asks for sudo's password; the
password goes to the Monitor with that request, never to the app.

## Install an app

The **App Store** lists the desk apps the Monitor offers, those ServerBox signed
marked **ServerBox** and others **Unknown publisher**. **Install** shows what
the app asks for and installs and approves it with your password.

A package from elsewhere:

1. Open **Settings → Apps** in the panel.
2. Under **Installed**, select **Install…** and choose the `.fsba` package.
   The Monitor checks the package and refuses it when the check fails, for
   example a manifest with an unknown field or an entry outside the package.
3. The app is listed as **Waiting**. Select **Approve**, read what it asks
   for, and enter your password.

After approval the app appears in **All Apps**. Other open desks see it the
next time they start.

Every new package waits for approval again, including a newer version of an
approved app, even when it asks for the same permissions. The row shows the
version and the first characters of the package's SHA-256, so you can compare
it with what the publisher lists.

## Permissions

| Permission | Allows |
|---|---|
| `notifications` | Showing notifications on the desk |
| `background` | Running while its window is hidden |
| `status` | `wasm` only: reading the server's `core.*` status metrics |
| `metrics` | `wasm` only: publishing custom server metrics |
| `process` | `wasm` only: running programs as the Monitor's system account |
| `exec-argv` | `wasm` only: running the programs the app lists, directly and without a shell |
| `root` | `wasm` only: running scripts as root, each time after you confirm in the desk's dialog with sudo's password (it can be remembered for 15 minutes) |
| `providers` | `wasm` only: accessing Agent mode's configured AI providers and their API keys |
| `network` | `wasm` only: making outbound HTTP requests and verified downloads from the host |
| `events` | `wasm` only: being told when containers and web apps change and when alert rules fire |
| `guard` | `wasm` only: being asked before containers, web apps, files or power are acted on, and refusing |

What a backend may do is bounded by the permissions the app was approved with
and by the Monitor's transport rule: `process`, `root`, `providers`, and `network` need HTTPS or a
caller on the same host, as the rest of the Monitor does. They reach what the
system account the Monitor runs as can reach; see
[Access](/docs/advanced/monitor-agent/#access).

An approved app can read whatever its permissions allow. The sandbox blocks its network requests, but it
cannot stop an app from sending what it has read elsewhere by navigating its
frame. Install apps only from publishers you trust.

## Use and remove an app

Each app has a page under **Settings → Apps → All apps**: whether it is in the
dock, whether it keeps running while hidden (when it has the `background`
permission), the permissions it was approved with, and the CPU time, memory and
calls its backend used since the Monitor loaded it.

**Remove** under **Installed** removes the app, together with what was stored
in it.

An app that crashes, runs out of memory or CPU time, or times out 5 times in a
row is stopped: the desk is notified, and none of its calls, probes, hooks or
schedules run. **Resume** under **Installed** starts it again; so does approving
an update or restarting the Monitor.

An update keeps the approved version it replaced when it is still eligible and
not withdrawn. **Go back to …** under
**Installed** puts it back with the permissions approved for it, and asks for the
Monitor's password; the Monitor does not install the version you left again on its
own.

ServerBox can withdraw a malicious or dangerously broken version through its
signed catalog. The app is then blocked with the reason under **Installed**, and
a notification says so; an approved version that is not withdrawn runs again.

## Build an app

See [Developing Desk Apps](/docs/development/desk-apps/).
