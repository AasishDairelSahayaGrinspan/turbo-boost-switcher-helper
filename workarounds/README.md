# Turbo Boost Switcher (free) — no more password prompt

## What is actually happening

The free version of [TBS](https://github.com/rugarciap/Turbo-Boost-Switcher) does not "log you in".
The dialog you see after every login is **macOS asking for your admin password**, because
disabling Turbo Boost means loading a kernel extension, and that needs root rights.

In the free build the app does this with `AuthorizationExecuteWithPrivileges()`
(`SystemCommands.m` → `runTaskAsAdmin:`). macOS caches that authorization **only for the
current login session**, and the cache is dropped at login and after some sleep/wake cycles.
So the sequence is:

1. `disableAtLaunch = 1` (you have it enabled) →
2. at login the app runs `Disable TB at Launch` →
3. it calls `chown root:wheel` + `kextutil` on the kext →
4. the per-session authorization cache is empty again → password prompt.

This is by design in the free build. The Pro build installs a privileged helper daemon, which
is why it only asks once. The author's own documented workaround for the free build is to
**run the app as root** ([his post](https://www.rugarciap.com/2016/05/one-more-thing/)).

Nothing here is a license or login bypass — no app feature is removed, disabled or patched.
The app just starts with the rights it was going to ask for anyway.

## Fix: start the app as root at login

```bash
bash install.sh      # asks for your password once, in this terminal
```

It sets up:

| what | why |
| --- | --- |
| `/etc/sudoers.d/tbswitcher` — `NOPASSWD` for **only** that one binary | lets the app be started as root without a password |
| `~/Library/LaunchAgents/local.tbswitcher.root.plist` | starts the app as root at every login (replaces the normal login item) |
| copies your current prefs to `/var/root` | so `Disable TB at Launch`, hotkeys, sensor settings, etc. are kept |

Then: no dialog at login, no dialog after sleep/wake, no dialog when you toggle Turbo Boost,
and the CPU/fan/chart/hotkey/status-icon features all keep working.

To undo everything:

```bash
bash uninstall.sh
```

## Things to know

* **Leave "Open at Login" unticked inside the app.** As root it would edit root's login items,
  not yours. The LaunchAgent does the job instead.
* **"Disable TB at Launch" can stay ticked** — it now runs silently before you even notice.
* **Settings now live in root's account** (`/var/root/Library/Preferences/…`). If you change
  settings in the app they are saved there; they survive reboots and updates. `install.sh`
  copies your existing ones over once.
* **Running any GUI app as root is a trade-off.** It is what the author recommends for the free
  version, but a root-owned app is more powerful than it needs to be. If you don't want that,
  the alternatives below avoid it.
* App updates may replace the bundle (the sudoers rule keeps working, it is path-based).
  If you reinstall to a different path, re-run `install.sh`.

## Alternatives

**If you always keep Turbo Boost off** — you never need the app to change anything, so let a
root daemon load the kext at boot and use the app only as a monitor:

```bash
sudo kextutil -v "/Applications/Turbo Boost Switcher.app/Contents/Resources/../tbswitcher_resources/DisableTurboBoost.64bits.kext"
```

Wrap that in a `LaunchDaemon` (`RunAtLoad`, `UserName=root`). On login the app then sees the
kext already loaded, skips `disableTurboBoost`, and therefore never prompts. Toggling would
still ask for the password.

**One-liner variant of the root approach** (setuid instead of sudo + LaunchAgent):

```bash
sudo chown -R root:wheel "/Applications/Turbo Boost Switcher.app"
sudo chmod -R go-w "/Applications/Turbo Boost Switcher.app"
sudo chmod 4755 "/Applications/Turbo Boost Switcher.app/Contents/MacOS/Turbo Boost Switcher"
```

The existing `Open at Login` item then launches it as root. Downside: the binary is modified on
disk (still signed — permissions are not covered by the signature) and it is less visible than
a LaunchAgent. Undo with `sudo chmod 755 …`.

**Pro version** — installs a helper daemon and asks for the password only once at install time.
No root GUI app needed.

## Files

```
install.sh    one-time setup (needs admin)
uninstall.sh  full revert
```
