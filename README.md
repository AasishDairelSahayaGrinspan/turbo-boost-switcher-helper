# Turbo Boost Switcher — with a privileged helper

An **unofficial GPL-2.0 fork** of [rugarciap/Turbo-Boost-Switcher](https://github.com/rugarciap/Turbo-Boost-Switcher)
(the free, open-source build) that adds the one thing the free build is missing:
a **privileged helper daemon**.

Result: the app asks for the admin password **once**, when the helper is installed,
and never again — not at login, not after sleep/wake, not when toggling Turbo
Boost, not when the chart window is open. All the other behaviour of the free
build is unchanged.

> This is not the Pro version and it does not bypass any license check.
> The free app already ships its full source under GPL-2.0; this fork simply
> implements the helper design the Pro build uses.

---

## Why the password prompt exists (and why it repeats)

Disabling Turbo Boost means loading a kernel extension, which needs root.
In the free build `SystemCommands.m` runs `chown` + `kextutil` / `kextunload`
through `AuthorizationExecuteWithPrivileges()`, and `AppDelegate.m` calls
`AuthorizationCopyRights(..., kAuthorizationFlagInteractionAllowed ...)` before
every operation.

macOS only keeps that authorization for the **current login session** and drops
it at login and after some sleep/wake cycles, so the dialog comes back:

* `Disable TB at Launch` enabled → prompt at every login
* "Restore Turbo Boost on Exit" / toggling → prompt when the cache expired
* chart window open → `powermetrics` needs root → prompt every refresh
  (this is the "asks every few minutes" report)

## What this fork changes

| file | change |
| --- | --- |
| `Helper/tbswitcher-helper.c` | **new** — root daemon listening on a unix socket. Only `LOAD`, `UNLOAD`, `FREQ` and `PING` exist; no shell, no arbitrary paths. Every peer is authenticated with `getpeereid()` (root, the console user, or a member of `admin`), and the kext path is validated to be `com.rugarciap.DisableTurboBoost` before it is loaded. |
| `Helper/install-helper.sh` | **new** — installs the daemon into `/Library/LaunchDaemons` + `/Library/PrivilegedHelperTools`, fixes kext ownership, bootstraps it. Runs as root once, from the app. |
| `Helper/uninstall-helper.sh` | **new** — `sudo Helper/uninstall-helper.sh` removes it completely. |
| `Turbo Boost Disabler/HelperClient.{h,m}` | **new** — the app side: socket client, install-if-needed, CPU frequency. |
| `SystemCommands.m` | privileged operations go through the helper first; the old authorization code is kept as a fallback for builds without the helper payload. `getModulePath:` also accepts kexts inside the bundle. |
| `AppDelegate.m` | `refreshAuthRef` only creates the reference now; it no longer asks for the execute right up front. That call was the source of the repeated dialogs. |
| `CheckUpdatesHelper.m` | upstream update check disabled — installing the upstream free build would overwrite this fork and remove the helper. |
| `build.sh` | **new** — builds the helper + the app and packages a zip. |
| `Turbo Boost Switcher.xcodeproj` | `HelperClient.m` added to the app target. |

Everything else (sensors, charts, hotkeys, status item, translations,
"Open at Login", the Pro nag, the kexts themselves) is untouched.

## Build

Requires Xcode (tested with Xcode 26 on macOS 15.7.7, Intel).

```bash
./build.sh
```

Output:

```
dist/Turbo Boost Switcher Helper/Turbo Boost Switcher.app
dist/Turbo Boost Switcher Helper/tbswitcher_resources/
Turbo-Boost-Switcher-Helper.zip
```

The app is ad-hoc signed — fine for your own Mac. Shipping it to another Mac
needs a Developer ID and notarization.

## Install

1. Quit Turbo Boost Switcher from its menu.
2. Replace `/Applications/Turbo Boost Switcher.app` and
   `/Applications/tbswitcher_resources` with the versions from `dist/`.
3. Start the app. The **first** time it needs root it shows the usual admin
   dialog; that installs `/Library/LaunchDaemons/com.github.tbswitcher.helper.plist`
   and `/Library/PrivilegedHelperTools/com.github.tbswitcher.helper`.
4. From then on there are no dialogs. Verify with:

```bash
launchctl print system/com.github.tbswitcher.helper | head
```

If the app is ever moved, the helper is reinstalled automatically (one prompt).

## Uninstall the helper

```bash
sudo Helper/uninstall-helper.sh
```

Then delete the app as usual. The app also keeps working without the helper:
if the daemon is gone, it falls back to the original behaviour.

## Security notes

* The daemon runs as root. That is what makes "no password" possible — the same
  trade-off the Pro build makes, but here the daemon is small and auditable:
  ~400 lines of C in `Helper/tbswitcher-helper.c`.
* It cannot run arbitrary commands: the only privileged operations are
  `chown -R root:wheel <kext>` followed by `kextutil -v <kext>`,
  `kextunload -v <kext>` and `powermetrics`. The kext path comes from the
  root-owned launchd plist, never from the client.
* Requests are accepted only from root, the console user, or members of the
  `admin` group.

## Non-build workaround

`workarounds/` contains the shell-only approach from before this fork existed
(start the unmodified app as root at login via a LaunchAgent). Useful if you
don't want to compile anything.

## Credits & license

Original app and kernel extension: **Rubén García Pérez** (rugarciap.com),
GPL-2.0. This fork keeps the same license (`LICENSE`) and history; upstream
README is preserved as `README.upstream.md`.

Not affiliated with or endorsed by the original author.
