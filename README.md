# ImapKit Desktop

A desktop mock mail server for testing email clients. It runs [ImapKit](https://imapkit.com) for IMAP and an SMTP server that delivers into the same mailboxes, and shows what clients do in a native GUI:

- **Server**: a status banner with Start/Stop and Apply Changes, where the server listens (IMAP with STARTTLS, IMAPS, SMTP), the test accounts, and the settings to copy into an email client. The advanced tools are on six tabs: **Extensions** (the IMAP capabilities to advertise), **Limits & ID** (largest message, quota, messages per command, largest literal, and the server's answer to ID instead of `ID NIL`), **Faults** (quirk presets that make it behave like a known server, and script rules for scripted faults), **SMTP** (require a login, a size limit, rejected recipients with the reply code to answer, in a table edited in place), **OAuth** (a test OAuth 2.0 / OpenID Connect provider: email clients sign in through the browser without a password and log in to IMAP and SMTP with its tokens; the default outcome of a sign-in, the token lifetime, the clients, the outcome of the next sign-in only, and the issued tokens to expire or revoke) and **REST API**. The File menu imports, exports and resets the mailboxes.
- **Connections**: IMAP and SMTP sessions, closed ones grayed out, the IMAP counters of ImapKit (commands by result, latency, logins, traffic), and the protocol log of the selected session or of all of them (plaintext also over TLS and COMPRESS). Log lines can be filtered, copied (all of a line or the protocol data only) and saved; sessions can be disconnected and IMAP sessions sent raw data, like an `* OK [ALERT]`.
- **Messages**: an Outlook Express style mail view with the mailboxes under Local Folders and an Outbox. Every test account has mailboxes of its own, the Account box above the folders picks the one to show. Mail that a client sends through the SMTP server after logging in lands in the Outbox, with its SMTP envelope (Bcc recipients included), and is delivered nowhere; mail without a login is incoming mail and goes to the Inbox of the account a recipient names (its user name, or the part of the address before @), else of the first account. The view has a folder tree, message list, headers and a sandboxed preview. Changes that clients make show up right away. Messages can be marked, flagged, moved, deleted, saved as `.eml`, imported from `.eml` files (also by drag and drop) and written with a New Mail form; attachments, embedded images included, can be saved one by one or all at once from the Attach line of the preview, quoted reply history and forwarded messages are folded behind a Show quoted text button (found with [@postalsys/email-content](https://github.com/postalsys/email-content)), pictures from the internet are blocked until the yellow bar above the message is clicked, and folders can be created, renamed and deleted.
- **Client**: a plaintext client like telnet or `openssl s_client`, for typing IMAP or SMTP commands by hand. It connects to any host and port, this app's servers are presets, with TLS from the start (any certificate is accepted, and the chain, verification result, protocol and cipher are shown) or in plaintext, where `STARTTLS` upgrades the connection once the server agrees. Typed lines are blue, server output black; Up and Down recall earlier lines and the session can be saved.

While the server listens, closing the window keeps ImapKit Desktop running in the notification area, like a service: click its icon to open the window, right-click it to start or stop the server or exit. File > Exit quits. Starting the app again opens the running copy.

The mailboxes are kept in memory by ImapKit and saved to `%APPDATA%\ImapKitDesktop`, so they survive restarts.

## Layout

| Path        | What                                                                                                                   |
| ----------- | ---------------------------------------------------------------------------------------------------------------------- |
| `sidecar/`  | Node.js process that runs ImapKit and the SMTP server, controlled over stdio, see [docs/protocol.md](docs/protocol.md) |
| `host-win/` | the Win32 GUI (C++, common controls without visual styles for the classic look, WebView2 for message bodies)           |
| `scripts/`  | build, run and screenshot helpers for the Windows build machine, and a smoke test client                               |

A macOS GUI can reuse the sidecar and its protocol as it is.

## Installing

Every download is on the [latest release](https://github.com/postalsys/imapkit-desktop/releases/latest), and `https://github.com/postalsys/imapkit-desktop/releases/latest/download/<name>` always gets the newest one. `hashes.txt` there lists the SHA-256 of every file, signed with the Postalsys release GPG key. Help > Check for Updates looks up the latest release and offers the download of the platform it runs on.

### Windows

Run `ImapKitDesktop-Setup.exe` (Windows 10 1809 or newer, Windows 11). It installs for the current user, no administrator rights needed, to `%LOCALAPPDATA%\Programs\ImapKit Desktop`, with a Start menu shortcut and an entry in Installed apps. The setup, the app and the uninstaller are signed by Postal Systems OÜ.

Running the setup of a newer version updates the installed one in place: a running copy is closed first (it saves its mailboxes), and the mailboxes and settings in `%APPDATA%\ImapKitDesktop` are kept. An older version asks before it replaces a newer one. `/S` installs silently; uninstalling asks whether to remove the mailboxes too (a silent uninstall keeps them).

### Mac

Open `ImapKitDesktop.dmg` (macOS 26 or newer, Apple silicon) and drag ImapKit Desktop to Applications. The app is signed with the Developer ID of Postal Systems OÜ and notarized by Apple, so it opens without warnings. The mailboxes and settings are kept in `~/Library/Application Support/ImapKit Desktop`; a newer version replaces the app in Applications and keeps them. Closing the window leaves the server running in the Dock until Quit.

### Linux

For Debian 13, Ubuntu 26.04 and newer (GTK 4, libadwaita and WebKitGTK 6 come from the distribution), on x86_64 and arm64:

- `ImapKitDesktop-amd64.deb` or `ImapKitDesktop-arm64.deb`: `sudo apt install ./ImapKitDesktop-amd64.deb` installs the app to `/usr/lib/imapkit-desktop` with the libraries it needs. Installing a newer .deb updates it.
- `ImapKitDesktop-linux-x86_64.tar.gz` or `ImapKitDesktop-linux-arm64.tar.gz`, without administrator rights: unpack it and run `install.sh`, which installs to `~/.local` (or `$PREFIX`) with a menu entry, or names the system packages to install first when a library is missing. `~/.local/lib/imapkit-desktop/uninstall.sh` removes it.

The mailboxes and settings are kept in `$XDG_DATA_HOME/imapkit-desktop` (`~/.local/share/imapkit-desktop`).

## Licenses

ImapKit Desktop is MIT licensed. Every package also ships Node.js and the npm packages of the sidecar; the Windows exe has nlohmann/json and the WebView2 loader compiled in, the Linux binary its Rust crates. All are under permissive licenses. `scripts/notices.mjs` collects their license texts into `THIRD-PARTY-NOTICES.txt` when the app is packaged: next to the exe on Windows, in the app's Resources on the Mac, in `/usr/lib/imapkit-desktop` and `/usr/share/doc/imapkit-desktop` on Linux. Help > Third-party notices opens it.

## Building

On Windows with Visual Studio 2022 Build Tools (C++ workload) and Node.js 22 or newer:

```
scripts\win-build.cmd      :: npm install for the sidecar, then CMake + Ninja, gives build\ImapKitDesktop.exe
scripts\win-package.cmd    :: dist\ImapKitDesktop with the exe, the sidecar and a pinned, checksum-verified node.exe
```

The installer is built from the Mac with `scripts/build-installer.sh`: it builds and stages the app on the Windows build machine (`WIN_HOST` and `WIN_DIR`, see `scripts/win-env.sh`), copies the staging folder back, signs the exe with Azure Artifact Signing (`scripts/sign-win.sh`, the same setup as EmailEngine releases, enabled by `SIGN_WIN_ACCOUNT` and `SIGN_WIN_PROFILE`), and builds `dist/ImapKitDesktop-Setup.exe` with NSIS (`brew install makensis`), signing the uninstaller and the setup on the way. The version comes from `package.json`; `sidecar/package.json` has to match it.

`scripts/win-run.sh` starts a development build on the desktop of the build machine and `scripts/win-screenshot.sh out.png` takes a screenshot of it (`PAGE=0|1|2|3` picks Overview, Connections, Messages or Client).

The screenshots of the [imapkit.com page](https://imapkit.com/docs/apps/desktop-windows) come from `scripts/docs-screenshots.sh`, which writes them into `../imapkit/docs/static/img/desktop`. It runs the app with `--data-dir` on the fixed demo data of `scripts/screenshots/demo` (made by `scripts/screenshots/make-demo.mjs`) and drives it with `scripts/ui-steps.ps1`, so every run gives the same pictures; edit the steps in the script to change them. It needs an active desktop session on the build machine.

CI builds the app, a portable zip and an unsigned installer on every push to master, they are the `ImapKitDesktop-win-x64` artifact of the CI run.

## Releasing

Releases follow EmailEngine's flow. Commits use Conventional Commit messages (`feat:`, `fix:` ...), and release-please keeps a release PR up to date on master (`release-please-config.json`, `.github/workflows/release.yaml`). Merging the PR bumps the version in `package.json` and `sidecar/package.json`, writes the changelog, pushes the `v<version>` tag and drafts the release.

Then, on the release Mac, check out the tag and run `scripts/release.sh`. It checks that CI passed for the tag and that every signing tool is there, then builds every package and starts each one once as its boot test (`--version`):

| Platform | Built by                                                   | Assets                                                                                                                                                                                              |
| -------- | ---------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Windows  | `scripts/build-installer.sh`, on the Windows build machine | `ImapKitDesktop-Setup.exe`: the exe, the uninstaller and the setup signed with Azure Artifact Signing; the signed exe is started on the build machine                                               |
| Mac      | `scripts/mac-package.sh`, here                             | `ImapKitDesktop.dmg`: the app signed with the Developer ID of Postal Systems OÜ and the hardened runtime, notarized and stapled, in a signed, notarized image; the app is started from the image    |
| Linux    | `scripts/linux-package.sh`, in Docker here                 | `ImapKitDesktop-amd64.deb`, `ImapKitDesktop-arm64.deb`, `ImapKitDesktop-linux-x86_64.tar.gz`, `ImapKitDesktop-linux-arm64.tar.gz`, each installed and started in clean Debian and Ubuntu containers |

Then it writes `hashes.txt` over every asset, signed with the release GPG key, uploads everything to the draft and publishes it only when it has every asset. The names carry no version, they are the ones `sidecar/src/update.js` looks for. `PLATFORMS=mac` (any of `windows`, `mac`, `linux`, comma separated) builds only those and takes the others from the draft, to finish a release whose build failed on one platform. `BUILD_ONLY=yes` builds, signs and checks without uploading, and needs no tag.

release-please also bumps the version in `linux/Cargo.toml`, in the app's entry of `linux/Cargo.lock` and in the newest release of the AppStream metainfo; `scripts/linux-package.sh` writes that entry's version and date when it packages. Windows and the Mac take the version from `package.json` when they build.

Help > Check for Updates in the app looks up the latest published release, and the installer of a newer version updates an installed one in place.

## Testing

```
cd sidecar && npm install && npm test
```

The tests run the sidecar over stdio and talk to it with Nodemailer and ImapFlow. `scripts/smoke-client.mjs` does the same against a running app.

`scripts/win-build.cmd` also runs the unit test of the Windows look's colors (`host-win/tests/look_test.cpp`).

GUI tests drive the built app on the Windows build machine (`scripts/win-build.sh` first, a logged in and unlocked desktop session there at 100 percent scaling):

```
scripts/win-ui-e2e.sh
scripts/win-ui-test.sh accounts
```

`scripts/win-ui-e2e.sh` runs `scripts/ui-e2e.ps1` there (it also runs on its own on any Windows desktop): the app starts with a throwaway data directory on free ports, once light and once dark (`preferences.json`), the test checks the sidebar; changes a port and restarts with the restart bar, turns on SEARCHRES and discards it, adds a test account (a taken name refused first), logs a client in and finds its session and its LOGIN in Connections; clicks every section, the menus, the keys (Ctrl+1 to Ctrl+4, the arrows, F6), Stop and Start, and copies a picture of the window for each into `build/ui-e2e-win` (`win-<light|dark>-<section id>.png`, `win-light-stopped.png`, the menus and the focus).

A test is a pair of files in `scripts/ui-tests`: `<name>.json`, the settings the app starts with in a throwaway data directory (the user's own data on that machine is not touched), and `<name>.steps`, the steps of `scripts/ui-steps.ps1` (`section`, `skip`, `select`, `click`, `text`, `keys`, `smtp`, `wait` and `expect <control id> <text>`, which fails unless the text of the control contains the text). The script prints `PASS` or the step that failed, with the text the control had, and exits non-zero on a failure. `accounts` checks the mailboxes per test account: the Account box, incoming mail for one account, the IMAP counters; it waits for the Messages and Connections sections of Phase 2 and skips itself until then.

## License

MIT
