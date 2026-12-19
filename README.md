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
| `Helper/install-helper.sh` | **new** — installs the daemon into `/Library/LaunchDaemons` + `/Library/PrivilegedHelperTools`, copies the kext into a root-owned application-support directory, and bootstraps it. Runs as root once, from the app. |
| `Helper/uninstall-helper.sh` | **new** — `sudo Helper/uninstall-helper.sh` unloads the kext and removes the daemon and its installed resources. |
| `Turbo Boost Disabler/HelperClient.{h,m}` | **new** — the app side: socket client, install-if-needed, CPU frequency. |
| `SystemCommands.m` | privileged operations go through the helper first; the old authorization code is kept as a fallback for builds without the helper payload. `getModulePath:` also accepts kexts inside the bundle. |
| `AppDelegate.m` | `refreshAuthRef` only creates the reference now; it no longer asks for the execute right up front. That call was the source of the repeated dialogs. |
| `CheckUpdatesHelper.m` | upstream update check disabled — installing the upstream free build would overwrite this fork and remove the helper. |
| `build.sh` | **new** — builds the helper + the app and packages a zip. |
| `Turbo Boost Switcher.xcodeproj` | `HelperClient.m` added to the app target. |

Everything else (sensors, charts, hotkeys, status item, translations,
"Open at Login", the Pro nag, the kexts themselves) is untouched.

### 2.12.2 / helper 1.2 — Faster, responsive toggles

The toggle used to recursively `chown` the full kernel-extension bundle on
every disable operation and ran verbose `kextutil`/`kextunload` commands. The
installer now keeps a protected copy under `/Library/Application Support`,
sets ownership during install/reinstall, and uses quiet command output. Manual
menu toggles run off the UI thread, keeping the status menu responsive while
macOS loads or unloads the extension. Helper PINGs now share one status read
per toggle and time out promptly when the daemon is unavailable.

The helper previously trusted a kext path inside `/Applications`, where the
console user owned the containing resource folder. It now loads only a
root-owned bundle from its protected application-support directory, and the
uninstaller unloads the kext before removing its files.

### 2.12.1 / helper 1.1 — "Turbo Boost won't turn back on" fix

Intermittent failures to re-enable Turbo Boost were traced to the
toggle path, not the kext (which loaded/unloaded reliably when driven
directly): the helper served clients serially, so a slow `powermetrics`
FREQ made the app's 2 s PING time out, the app then tried to reinstall
the helper (password prompt) mid-toggle and silently gave up when that
was cancelled; UNLOAD also required the on-disk kext file to validate
and unloaded by path. Fixes:

- Helper forks per client, so FREQ can never block PING/LOAD/UNLOAD.
- LOAD/UNLOAD are idempotent and verified against actual kernel state
  (`KextManagerCopyLoadedKextInfo`), with retries for transient
  failures (e.g. right after wake).
- UNLOAD uses `kextunload -b com.rugarciap.DisableTurboBoost` and does
  not depend on the kext file existing at the pinned path.
- The app only reinstalls the helper on a definite version/path
  mismatch, always tries a responding helper first, resolves the kext
  path canonically (`/Applications/tbswitcher_resources` on the
  reference Mac) regardless of which app copy was launched, and reports
  toggle failures instead of discarding them.
- legacy authorization path returns real success/failure;
  `SMC` connection is opened once; on MacBookPro16,1 (i7-9750H) CPU
  temperature is the average of the per-core `TC1C..TC6C` sensors.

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
3. Start the app. The first toggle with helper 1.2 shows the admin dialog to
   upgrade the helper and securely copy the kernel extension into
   `/Library/Application Support/Turbo Boost Switcher`. It also installs
   `/Library/LaunchDaemons/com.github.tbswitcher.helper.plist` and
   `/Library/PrivilegedHelperTools/com.github.tbswitcher.helper`.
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
  install-time copying/ownership of the bundled kext, `kextutil <kext>`,
  `kextunload <kext>` and `powermetrics`. The kext path comes from the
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
