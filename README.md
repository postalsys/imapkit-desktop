# ImapKit Desktop

A desktop mock mail server for testing email clients, for Windows, the Mac and Linux. It runs [ImapKit](https://imapkit.com) for IMAP and an SMTP server that delivers into the same mailboxes, and shows what clients do in a native app: the sessions and every line they send, the mail in the mailboxes, and how IMAP describes each message.

The user guide is the [ImapKit Desktop page](https://imapkit.com/docs/apps/desktop) of imapkit.com.

## Download

Every download is on the [latest release](https://github.com/postalsys/imapkit-desktop/releases/latest), and `https://github.com/postalsys/imapkit-desktop/releases/latest/download/<name>` always gets the newest one. `hashes.txt` there lists the SHA-256 of every file, signed with the Postalsys release GPG key. Help > Check for updates looks up the latest release and offers the download of the platform it runs on.

| Platform | Download                                                                                               | Runs on                                                    |
| -------- | ------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------- |
| Windows  | `ImapKitDesktop-Setup.exe`                                                                             | Windows 10 1809 or newer, Windows 11, x64                  |
| Mac      | `ImapKitDesktop.dmg`                                                                                   | macOS 26 or newer, Apple silicon                           |
| Linux    | `ImapKitDesktop-amd64.deb`, `ImapKitDesktop-arm64.deb`                                                 | Debian 13, Ubuntu 26.04 and newer, x86_64 and arm64        |
| Linux    | `ImapKitDesktop-linux-x86_64.tar.gz`, `ImapKitDesktop-linux-arm64.tar.gz`, installed with `install.sh` | other distributions with GTK 4, libadwaita and WebKitGTK 6 |

Every package brings its own Node.js for the sidecar, the user's own Node.js is never used.

### Windows

Run `ImapKitDesktop-Setup.exe`. It installs for the current user, no administrator rights needed, to `%LOCALAPPDATA%\Programs\ImapKit Desktop`, with a Start menu shortcut and an entry in Installed apps. The setup, the app and the uninstaller are signed by Postal Systems OÜ.

Running the setup of a newer version updates the installed one in place: a running copy is closed first (it saves its mailboxes), and the mailboxes and settings in `%APPDATA%\ImapKitDesktop` are kept. An older version asks before it replaces a newer one. `/S` installs silently; uninstalling asks whether to remove the mailboxes too (a silent uninstall keeps them).

While the server listens, closing the window keeps the app running in the notification area: click its icon to open the window, right-click it to start or stop the server or exit. File > Exit quits.

### Mac

Open `ImapKitDesktop.dmg` and drag ImapKit Desktop to Applications. The app is signed with the Developer ID of Postal Systems OÜ and notarized by Apple, so it opens without warnings. The mailboxes and settings are kept in `~/Library/Application Support/ImapKit Desktop`; a newer version replaces the app in Applications and keeps them. Closing the window leaves the app and the server running in the Dock until Quit.

### Linux

- **The .deb**, for Debian 13, Ubuntu 26.04 and newer: `sudo apt install ./ImapKitDesktop-amd64.deb` (or `-arm64.deb`) installs the app to `/usr/lib/imapkit-desktop` with the libraries it needs. Installing a newer .deb updates it.
- **The tarball**, without administrator rights: unpack it and run `install.sh`, which installs to `~/.local` (or `$PREFIX`) with a menu entry. When GTK 4, libadwaita or WebKitGTK 6 is missing it installs nothing and names the packages to install (apt, dnf, pacman, zypper). `~/.local/lib/imapkit-desktop/uninstall.sh` removes it.

The mailboxes and settings are kept in `$XDG_DATA_HOME/imapkit-desktop` (`~/.local/share/imapkit-desktop`). Closing the window quits the app and stops the server.

## The app

One window, a sidebar on the left with the server's state and Start or Stop at the top, and three groups of sections ([docs/design.md](docs/design.md)):

- **Server**
    - **Overview**: the settings to copy into an email client (each with Copy, and Copy all) and where the server listens (IMAP with STARTTLS, IMAPS, SMTP).
    - **Accounts**: the test accounts, each with mailboxes of its own.
    - **Extensions**: the IMAP capabilities to advertise, with search and Restore defaults.
    - **Limits & ID**: largest message, quota, messages per command, largest literal, and the server's answer to ID.
    - **Faults**: quirk presets that behave like a known server, and script rules for scripted faults.
    - **SMTP**: require a login, a size limit, rejected recipients with the reply code to answer.
    - **OAuth**: a test OAuth 2.0 / OpenID Connect provider, so clients sign in through the browser and log in with its tokens; the outcome of sign-ins, the clients, and the tokens to expire or revoke.
    - **REST API**: ImapKit's REST API, for tests that change the mailboxes while a client runs.
- **Activity**
    - **Connections**: the IMAP and SMTP sessions, the IMAP counters, and the protocol log (plaintext also over TLS and COMPRESS) with filter, copy and save. Sessions can be disconnected, and IMAP sessions sent raw data, like an `* OK [ALERT]`.
    - **Messages**: the mail view, below.
- **Tools**
    - **Client**: a plaintext client like telnet or `openssl s_client`, for typing IMAP or SMTP commands by hand, with TLS from the start or STARTTLS, and the TLS details in the session.

Changed settings that need a restart show a bar with Restart and Discard. The File menu (Linux: the main menu) imports, exports and resets the mailboxes. Ctrl+1 to Ctrl+4 (the Mac: Command) select Overview, Connections, Messages and Client.

### Messages

Three panes: the folders (the account picker, the account's mailboxes with their unread counts, and the Outbox), the message list (sortable, with a search field and flags edited in the list) and the reading pane. The layout follows the width of the section: below 1000 px the folders fold into a picker over the list, below 700 px one pane shows at a time. View > Reading pane puts it on the right, at the bottom or off, View > Show folders hides the folders, and Focus on message gives the reading pane the whole width.

Mail that a client sends through the SMTP server after logging in lands in the Outbox with its SMTP envelope (Bcc recipients included) and is delivered nowhere. Mail sent without a login is incoming mail and goes to the Inbox of the account a recipient names (its user name, or the part of the address before @), else of the first account.

The preview is locked down: no scripts run, pictures from the internet load only after the bar above the message is clicked, and quoted reply history is folded. Messages can be marked, flagged, moved, deleted, saved as `.eml`, imported from `.eml` files (also by drag and drop) and written with New message; attachments can be saved. Changes clients make show up right away.

A switcher at the top of the reading pane shows the open message three ways: **Message**, **Structure** and **Source** (the raw message with line numbers).

### The Structure editor

Structure shows the message the way IMAP describes it to a client ([docs/structure-view-plan.md](docs/structure-view-plan.md)):

- **Outline**: one row per part with its section number in the gutter, type, encoding, size (with a bar scaled to the message) and details, colored by media type.
- **Wire**: the BODYSTRUCTURE pretty-printed, with syntax colors and dim inlay hints for the positional fields (`size:`, `encoding:`), which a toggle turns off. Copy BODYSTRUCTURE copies the plain list.
- **Headers**: the header fields in their order.

Both modes fold, filter by type, file name or Content-ID, and expand or collapse all. The inspector under the editor shows the FETCH names of the selected part and a ready `UID FETCH` command, each with Copy, and the part's content raw or decoded. The Problems lane flags what clients trip over, like a `cid:` reference no part matches or a part with an unknown encoding. Messages > Import sample messages, on the folder menu, adds a set of sample messages with tricky structures.

### Appearance

System (the default), Light or Dark, applied right away and saved: View > Appearance on Windows, the three buttons at the top of the main menu on Linux, Settings on the Mac. Message previews follow the app's appearance; View > Show messages as sent shows them in their own colors.

## Layout

| Path         | What                                                                                                                                                       |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `sidecar/`   | the Node.js process that runs ImapKit and the SMTP server, controlled over stdio, see [docs/protocol.md](docs/protocol.md)                                 |
| `host-win/`  | the Windows app: C++, Win32 and Common Controls 6 drawn in the Windows 11 look, WebView2 for message bodies                                                |
| `mac/`       | the Mac app: a Swift package with AppKit, WKWebView for message bodies                                                                                     |
| `linux/`     | the Linux app: Rust with gtk4-rs and libadwaita, WebKitGTK 6 for message bodies                                                                            |
| `shell/`     | the tables the three apps share (sections, commands, settings, words, colors), which `scripts/gen-shells.mjs` generates into each, and the sample messages |
| `installer/` | the NSIS script of the Windows setup                                                                                                                       |
| `scripts/`   | build, package, test and release scripts                                                                                                                   |

[docs/cross-platform-plan.md](docs/cross-platform-plan.md) is the plan the three platforms were built by.

## Building

**Windows**, on Windows with Visual Studio 2022 Build Tools (C++ workload) and Node.js 22 or newer:

```
scripts\win-build.cmd      :: npm install for the sidecar, then CMake + Ninja, gives build\ImapKitDesktop.exe
scripts\win-package.cmd    :: dist\ImapKitDesktop with the exe, the sidecar and a pinned, checksum-verified node.exe
```

From the Mac, `scripts/win-build.sh` copies the sources to the Windows build machine (`WIN_HOST` and `WIN_DIR`, see `scripts/win-env.sh`) and builds there. `scripts/build-installer.sh` builds and stages the app there, signs the exe with Azure Artifact Signing (`scripts/sign-win.sh`, enabled by `SIGN_WIN_ACCOUNT` and `SIGN_WIN_PROFILE`), and builds `dist/ImapKitDesktop-Setup.exe` with NSIS (`brew install makensis`), signing the uninstaller and the setup on the way.

**Mac**, with Xcode's command line tools, Node.js and librsvg (`brew install librsvg`):

```
scripts/mac-build.sh                  # build/mac/ImapKit Desktop.app, signed ad hoc to run here
scripts/mac-package.sh                # dist/ImapKitDesktop.dmg, Developer ID, notarized and stapled
UNSIGNED=yes scripts/mac-package.sh   # the same, signed ad hoc and not notarized
```

`scripts/mac-package.sh` needs the certificate and the notarytool profile of `scripts/mac-env.sh`.

**Linux**, with Docker; everything builds in the Debian 13 container of `linux/Dockerfile`:

```
scripts/linux-build.sh [arm64|amd64]     # build/linux/<arch>/, laid out as it is installed
scripts/linux-package.sh [arm64|amd64]   # the .deb and the tarball in dist/, both architectures when none is given
```

arm64 is native on Apple silicon, amd64 is emulated. `scripts/linux-package.sh` installs each package in clean containers and starts it with `--version`: the .deb on Debian 13 and Ubuntu 26.04, the tarball with `install.sh` on Debian 13, Fedora and Arch (amd64 only, Arch has no arm64 image). `NO_BOOT_TEST=1` skips that.

The version comes from `package.json`; `sidecar/package.json` has to match it. CI builds all three on every push to `next` and master (pull requests run the platforms whose files they touch), with the unsigned setup, the unsigned DMG and the Linux packages as artifacts of the run.

## Releasing

Commits use Conventional Commit messages (`feat:`, `fix:` ...), and release-please keeps a release PR up to date on master (`release-please-config.json`, `.github/workflows/release.yaml`). Merging the PR bumps the version in `package.json`, `sidecar/package.json`, `linux/Cargo.toml`, `linux/Cargo.lock` and the AppStream metainfo, writes the changelog, pushes the `v<version>` tag and drafts the release.

Everything after that is automatic: once CI of the merge has passed, `.github/workflows/binaries.yml` builds, signs and tests every asset, uploads them to the draft with `hashes.txt`, and the release is published. When a job fails the release stays a draft, and "Re-run failed jobs" continues it.

| Platform | Assets                                                                                                                                                                                                                                |
| -------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Windows  | `ImapKitDesktop-Setup.exe`: the exe, the uninstaller and the setup signed with Azure Artifact Signing (`scripts/build-installer.sh`), then installed, started and uninstalled (`scripts/win-check.ps1`)                               |
| Mac      | `ImapKitDesktop.dmg`: the app signed with the Developer ID and the hardened runtime, notarized and stapled, in a signed, notarized image (`scripts/mac-package.sh`), then checked and started from the image (`scripts/mac-check.sh`) |
| Linux    | `ImapKitDesktop-amd64.deb`, `ImapKitDesktop-arm64.deb`, `ImapKitDesktop-linux-x86_64.tar.gz`, `ImapKitDesktop-linux-arm64.tar.gz` (`scripts/linux-package.sh`), each installed and started in clean containers                        |

The signing credentials are in the `release-signing` environment of the repository, which only master can use; `setup-github-signing.sh` of emailengine-api fills it. Only the jobs that sign see them, and those run nothing from npm.

`scripts/release.sh` does the same from the release Mac, with the Windows build machine, for when GitHub Actions can not: check out the tag and run it. It writes `hashes.txt` over every asset, signed with the release GPG key, uploads everything to the draft and publishes it only when it has every asset. The names carry no version, they are the ones `downloadName()` in `sidecar/src/update.js` gives. `PLATFORMS=mac` (any of `windows`, `mac`, `linux`, comma separated) builds only those and takes the others from the draft, to finish a release whose build failed on one platform. `BUILD_ONLY=yes` builds, signs and checks without uploading, and needs no tag.

## Testing

**The sidecar:**

```
cd sidecar && npm install && npm test
```

The tests run the sidecar over stdio and talk to it with Nodemailer and ImapFlow. `scripts/smoke-client.mjs` does the same against a running app.

**The golden Structure tests.** Each sample message in `shell/fixtures/structure/` has a golden file, `<name>.outline.txt`, with the Outline rows it must give ([its README](shell/fixtures/structure/README.md)). The sidecar test checks the sidecar's data against them, and each app's unit tests check that its own rows give the same text, from the structures `scripts/structure-json.mjs` writes: `host-win/tests/structure_test.cpp` (run by `scripts/win-build.cmd`), `mac/Tests/StructureTests.swift` and the tests of `linux/src/structure.rs`. After a change that alters the rows on purpose, run `npm run update-golden` in `sidecar/` and review the diff.

**Unit tests per platform:**

```
scripts\win-build.cmd                                                       :: Windows: the look's colors and the Structure rows
node scripts/structure-json.mjs build/structure-json
STRUCTURE_JSON=$PWD/build/structure-json swift test --package-path mac      # Mac
scripts/linux-test.sh [arm64|amd64]                                         # Linux: rustfmt, clippy and the unit tests
```

**Formatting**, checked by CI on every change: Prettier for JavaScript, Markdown, YAML and JSON (`.prettierrc.json`), clang-format for the Windows app's C++ (`host-win/.clang-format`, without the generated header and `host-win/src/v05`), swift-format for the Mac app (`mac/.swift-format`, the generated tables carry `swift-format-ignore-file`) and rustfmt and clippy for the Linux app (`scripts/linux-test.sh`). CI pins clang-format to 23.1.5, use the same version (`pip install clang-format==23.1.5`) so the result matches:

```
npm install && npm run format    # Prettier
npm run format:cpp               # clang-format
npm run format:swift             # swift-format
```

Each has a `:check` form (`npm run format:check` ...) that only checks, as CI does.

**The UI tests** drive the built app with a throwaway data directory on free ports, through every section, once light and once dark, and save a picture of each step:

| Platform | Run                                                                                                        | Pictures                            |
| -------- | ---------------------------------------------------------------------------------------------------------- | ----------------------------------- |
| Windows  | `scripts/win-ui-e2e.sh` (`scripts/ui-e2e.ps1` with UI Automation on the build machine's desktop)           | `build/ui-e2e-win`, `win-*.png`     |
| Mac      | `scripts/mac-ui-e2e.sh` (a second executable in the bundle drives the app from inside)                     | `build/ui-e2e-mac`, `mac-*.png`     |
| Linux    | `scripts/linux-ui-e2e.sh [arm64\|amd64]` (an `e2e` build drives the app from inside, under Xvfb in Docker) | `build/ui-e2e-linux`, `linux-*.png` |

The Windows test needs a logged in, unlocked desktop session on the build machine at 100 percent scaling (build first with `scripts/win-build.sh`); the Mac and Linux tests need no permission and no desktop. Each test fails when a check does not hold, and CI runs all three.

Every feature has its screenshots in `shell/features.json`, and CI runs `node scripts/feature-map.mjs <win|mac|linux> <folder>` after each UI test, which fails when a feature's screenshot is missing. A pull request that changes `shell/*.toml`, `docs/protocol.md` or `shell/features.json` has to change all three apps, or carry the `shells: partial` label (`scripts/check-shells.sh`).

```
scripts/review-shots.sh build/review messages structure   # the three runs' pictures of the views named, for the UX review
scripts/docs-screenshots.sh [folder]                       # the pictures of the imapkit.com page, into ../imapkit/docs/static/img/desktop
```

`scripts/review-shots.sh` takes the pictures from `build/ui-e2e-win`, `build/ui-e2e-win-150` (Windows at 150%), `build/ui-e2e-mac` and `build/ui-e2e-linux` (or `WIN_SHOTS`, `WIN150_SHOTS`, `MAC_SHOTS`, `LINUX_SHOTS`) and names them `<platform>-<theme>[-<scale>]-<view>.png` for `.claude/agents/ux-reviewer.md`; without view words it takes every view. `scripts/docs-screenshots.sh` takes the same folders; it needs the wide Messages window, which the Windows test takes only on a screen of 1460 by 920 or more (the build machine, not CI), and scales the Mac's Retina pictures down to 1600 pixels wide.

## Licenses

ImapKit Desktop is MIT licensed, see [LICENSE](LICENSE). Every package also ships Node.js and the npm packages of the sidecar; the Windows exe has nlohmann/json and the WebView2 loader compiled in, the Linux binary its Rust crates. All are under permissive licenses. `scripts/notices.mjs` collects their license texts into `THIRD-PARTY-NOTICES.txt` when the app is packaged: next to the exe on Windows, in the app's Resources on the Mac, in `/usr/lib/imapkit-desktop` and `/usr/share/doc/imapkit-desktop` on Linux. Help > Third-party notices opens it.
