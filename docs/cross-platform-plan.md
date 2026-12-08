# ImapKit Desktop on Windows, the Mac and Linux

A plan, written 2026-12-07 against ImapKit Desktop 0.5.0 with the decisions below confirmed the same day (two rounds), for turning the Windows-only app into one that runs on Windows, the Mac and Linux, looks modern and native on each, and has a dark mode that follows the system or is set by hand. It follows how Inbox Classic (`../PostalExpress`) was built: three thin native shells on one shared engine, a UI end-to-end test with screenshots on every platform, and a principal UX review of every change from those screenshots. The overview page `docs/cross-platform-overview.html` summarizes it.

The short version: the engine is already shared. The Node.js sidecar (ImapKit, the SMTP server, the mailboxes, the plaintext client, 2,700 lines) speaks newline-delimited JSON over stdio and knows nothing about Win32. What each platform needs is a shell of about the size of today's Windows one (5,300 lines of C++), a bundled Node.js, a package and a UI test. The Windows shell is rebuilt in the Windows 11 look with Inbox Classic's `look` layer; the Mac gets Swift and AppKit, Linux Rust with GTK 4 and libadwaita. The four tabs become a sidebar of sections, and every view is reworked from screenshots until a principal UX review finds nothing left to improve.

## Decisions, confirmed 2026-12-07

1. **Three native shells on the existing sidecar.** Windows stays C++ and Win32, but with Common Controls 6 and drawn in the Windows 11 look (Inbox Classic's `look.h` and `look.cpp`: the palette of roles, one-pixel lines, rounded cards, the navigation pane, the dark uxtheme layer). The Mac is Swift and AppKit, built as a Swift package without an Xcode project. Linux is Rust with gtk4-rs and libadwaita. All three start the same sidecar and speak `docs/protocol.md`; nothing else is shared between them except the generated tables (decision 6).
2. **Appearance: System, Light or Dark.** View > Appearance (Windows and Linux) and Settings > Appearance (the Mac), System by default, applied live and saved. Message previews follow the app's appearance; a **Show messages as sent** toggle shows a message in its own colors, because what a client's mail really looks like is often the point of the test.
3. **Platforms and packages.** Windows x64: the NSIS installer, signed with Azure Artifact Signing, as today. The Mac: Apple silicon, macOS 26 and newer, a DMG with the app signed with the Developer ID and notarized. Linux: x86_64 and arm64, one `.deb` built on Debian 13 (its GTK 4 and WebKitGTK are the oldest), which also installs on Ubuntu 26.04 and newer, and a `.tar.gz` with an install script for `~/.local` for the others; CI installs and runs the `.deb` on Debian 13 and Ubuntu 26.04 and the tarball on Debian 13, Fedora and Arch (Arch on x86_64 only, it has no arm64 image); no apt or dnf repository, no AppImage, no Flatpak in this plan.
4. **All three platforms together, view by view.** The design is made once per view; each view's pull request changes all three shells. No platform is ahead of the others for long.
5. **A grouped sidebar and a free rework.** The four tabs (Server, Connections, Messages, Client) and the six sub-tabs of the Server page become one sidebar in three groups. **Server:** Overview (status, Start and Stop, where it listens, the email client settings), Accounts, Extensions, Limits & ID, Faults, SMTP, OAuth, REST API. **Activity:** Connections, Messages. **Tools:** Client. The UX review may restructure any view.
6. **Shared tables and a shell check.** The sections, commands (menus, shortcuts per platform, toolbar icons), words and colors live in `shell/ui.toml`, the settings (pages, groups, controls) in `shell/settings.toml`; `scripts/gen-shells.mjs` writes them into `host-win/src/generated/ui.h`, `mac/Sources/ImapKitDesktopKit/Generated/UI.swift` and `linux/src/generated/ui.rs` (and `shell/generated/ui.json` for the scripts), all committed, and `sidecar/test/shell-tables.test.js` fails while one does not match the tables. Each shell handles them in one exhaustive switch, so a command added to the table fails the build of a shell that does not handle it. `scripts/check-shells.sh` (CI's "The shells kept in step" job) fails a pull request that changes the tables (`shell/*.toml`), the protocol (`docs/protocol.md`) or the feature list (`shell/features.json`) without changing all three shells (the generated files do not count), and names the shells it did not change, unless it is labelled `shells: partial` and says what is left.
7. **A UI end-to-end test on all three, in CI.** Windows: `ui-steps.ps1` grows into `scripts/ui-e2e.ps1` (UI Automation, as Inbox Classic's). The Mac and Linux: the test is built into the app and drives its windows from inside (the Mac as a second executable in the bundle, Linux with an `e2e` feature under Xvfb), so it needs no accessibility or screen recording permission. Every test takes the same screenshots under the same names (`<platform>-<theme>-<view>.png`), in a light and a dark pass. `shell/features.json` maps every feature to its screenshots, light and dark where the tests take both, and `scripts/feature-map.mjs <win|mac|linux> <folder>`, which CI runs right after each platform's UI test, fails a platform that lacks one and names the features. A view only some platforms take (Windows takes the wide Messages window only on a screen larger than CI's) stays out of the map until all three take it.
8. **Closing the window follows the platform.** Windows keeps today's behavior (the app stays in the notification area while the server listens). On the Mac the app stays running in the Dock when its window closes, and the server with it, until Quit. On Linux closing the window quits the app and stops the server, as GNOME expects.
9. **Node.js is bundled and pinned on every platform,** checksum-verified at build time as `fetch-node.ps1` does now: `node.exe` on Windows, `node` inside the app bundle on the Mac (signed with the hardened runtime and the `allow-jit` entitlement), and `node` under `/usr/lib/imapkit-desktop` in the `.deb` and the tarball. The user's own Node.js is never used.
10. **Updates: Help > Check for Updates on all three,** as on Windows today. `checkUpdate` returns the download of the platform it runs on (the setup, the DMG, the `.deb` or the tarball of the architecture). No Sparkle, no appcast.
11. **Delivered on a `next` branch.** One pull request per step into `next`; master only gets 0.5.x fixes. When all three platforms pass, `next` is merged into master and released as 1.0.0 on all three.
12. **Also in scope:** per-monitor DPI (PerMonitorV2) on Windows, an accessibility pass on all three, imapkit.com's Desktop page per platform, and Mica on Windows 11 and vibrancy on the Mac.
13. **Messages becomes a modern three-pane view with more than today.** It keeps every 0.5 feature (the account picker, folders and their management, the list, the locked-down preview with the remote pictures bar and folded quotes, attachments, New Mail, `.eml` import and export with drag and drop, the Outbox with its SMTP envelope, Source) and adds, in the same pull request and on all three platforms: flags edited in the list, search, and a structure view for client developers (the BODYSTRUCTURE tree, the headers, each part's size and encoding). The sidecar methods come first, with tests.
14. **Windows 10 1809 and newer, and Windows 11.** Mica and rounded corners on 11, a plain backdrop on 10, dark mode on both (the uxtheme calls exist since 1809).
15. **The Linux shell is Rust with gtk4-rs and libadwaita,** borrowing patterns from Inbox Classic's `linux/`.
16. **CI is path-filtered on pull requests,** as Inbox Classic's `scripts/ci-changes.sh`: a pull request runs the platforms whose files it touches, shared changes (the sidecar, the tables, the protocol) run all three, pushes to `next` and master run everything.

## What is shared and what is not

| Part                                           | Windows                             | Mac                                             | Linux                                        |
| ---------------------------------------------- | ----------------------------------- | ----------------------------------------------- | -------------------------------------------- |
| IMAP, SMTP, mailboxes, OAuth, plaintext client | the sidecar (`sidecar/`), unchanged | same                                            | same                                         |
| Strings and values the views show              | from the sidecar (Phase 0)          | same                                            | same                                         |
| Commands, settings, control ids                | `shell/*.toml`, generated header    | generated Swift                                 | generated Rust                               |
| Message previews                               | WebView2, request filter            | WKWebView, content rules                        | WebKitGTK 6, content rules                   |
| Windows, sidebar, lists, dialogs               | Win32 + Common Controls 6, `look`   | AppKit (`NSSplitViewController`)                | GTK 4, libadwaita (`AdwNavigationSplitView`) |
| Appearance                                     | `look` (uxtheme layer, live)        | `NSApp.appearance`                              | `AdwStyleManager`                            |
| Icons                                          | Fluent UI System Icons, as strips   | the same SVGs, template images                  | the same SVGs, symbolic icons                |
| Background                                     | notification area                   | Dock                                            | none, closing quits                          |
| Node.js                                        | `node.exe` next to the exe          | in the bundle, signed                           | `/usr/lib/imapkit-desktop/node`              |
| UI end-to-end test                             | PowerShell + UI Automation          | in-process, second executable                   | in-process, `e2e` feature, Xvfb              |
| Package                                        | NSIS setup, Azure signing           | DMG, Developer ID, notarized                    | `.deb` and `.tar.gz`, x86_64 and arm64       |
| Data folder                                    | `%APPDATA%\ImapKitDesktop`          | `~/Library/Application Support/ImapKit Desktop` | `$XDG_DATA_HOME/imapkit-desktop`             |

## Phase 0: the shared base

Done first, on `next`, so the three shells start from the same base.

1. **This plan** in `docs/`, and the `next` branch with CI running on it.
2. **The sidecar computes, the shells show.** Every string the Windows shell composes from sidecar data today moves into the sidecar: sizes, the email client settings text, the status line, session descriptions, the counters' labels, the extension and quirk help, error sentences. Dates stay with each platform's locale formatter. The protocol gains what the new views need, documented in `docs/protocol.md` with a test each.
3. **The tables:** `shell/ui.toml`, `shell/settings.toml`, `scripts/gen-shells.mjs`, the generated files and the check that they match (`sidecar/test/shell-tables.test.js`); the Windows shell moves its ids onto the generated header.
4. **The preview lockdown once.** The sidecar's preview documents carry a CSP that loads nothing and runs nothing, and Windows turns scripts off in WebView2; the WebKit shells turn JavaScript off as well. The sidecar also returns the WebKit content rules (block every load but the app's own scheme; `http(s)` images only after the user allows remote pictures), which both WebKit shells compile, and a test pins them. Windows keeps its `WebResourceRequested` filter.
5. **Appearance in the settings** (`appearance: system|light|dark`, `messagesAsSent`), and the preview documents in both looks, with dark styles the sidecar adds unless the message is shown as sent.
6. **Node.js per platform:** a fetch script per platform with pinned versions and checksums, one place for the version.
7. **The design:** the sidebar's sections and what moves where, the views as wireframes, and the tokens each platform maps onto its own (spacing, type ramp, the status colors), reviewed by the UX review before any shell is built.
8. **The UX reviewer** as a project agent, `.claude/agents/ux-reviewer.md` (section The UX review), and `scripts/review-shots.sh <folder> [view words...]`, which gathers the screenshots of the three UI tests (`build/ui-e2e-win`, `build/ui-e2e-win-150` for Windows at 150%, `build/ui-e2e-mac`, `build/ui-e2e-linux`) into one folder, only the views whose names contain one of the words when any are given, named as the reviewer reads them: `<platform>-<theme>[-<scale>]-<view>.png`. It names the platforms that had no folder.

## Phase 1: three shells, empty

The window, the sidebar with empty sections, the sidecar's process and its events, the status in the sidebar's header, Start and Stop, Appearance, the background behavior, About and Check for Updates, on all three:

- **Windows:** Common Controls 6 in the manifest; `look` brought over from Inbox Classic (palette, `Frame`, the hooks, the navigation pane, the dark uxtheme layer, the dark menu bar); Mica behind the title bar and the sidebar (DWM `DWMSBT_MAINWINDOW`); per-monitor DPI v2 (`dpiAwareness` PerMonitorV2, every `Scale()` with the window's DPI, `WM_DPICHANGED`); Fluent icons as alpha strips with their dark ink. The tab control and the classic look are removed.
- **The Mac:** `mac/`, a Swift package; `scripts/mac-build.sh` assembles `build/mac/ImapKit Desktop.app` with the sidecar and Node inside; the sidebar with vibrancy; the sidecar's events delivered through run-loop blocks in the common modes (not the main dispatch queue, which stops while a modal window runs).
- **Linux:** `linux/`, a Rust crate on gtk4-rs and libadwaita; `scripts/linux-build.sh`, `linux-test.sh` and `linux-ui-e2e.sh` run in Docker (Ubuntu 26.04; arm64 natively on this Mac, amd64 through Rosetta).
- **The UI tests** of all three take their first screenshots (the empty window, light and dark) and CI runs them: Windows on `windows-latest`, the Mac on `macos-26`, Linux in a `debian:13` container (the `.deb` is built there), path-filtered on pull requests (decision 16).

## Phase 2: the views, one pull request each

Each pull request brings one section to all three shells, with its UI test steps and screenshots, in this order (the parts that set the patterns first):

1. **Overview:** status, Start/Stop, Apply Changes, where it listens, the email client settings with Copy.
2. **Accounts:** the test accounts, add, edit, remove, per-account connection limit.
3. **Extensions:** the capabilities to advertise, with what each does, search, Restore Defaults.
4. **Limits & ID.**
5. **Faults:** quirk presets and script rules.
6. **SMTP:** login, size limit, rejected recipients edited in place.
7. **OAuth:** the provider, the outcome of sign-ins, clients, tokens to expire or revoke.
8. **REST API.**
9. **Connections:** sessions, the protocol log with filter, copy and save, disconnect, raw data, the IMAP counters.
10. **Messages:** the account and folder tree, the list, the reading pane with the locked-down preview and its bars (remote pictures, quoted text), attachments, New Mail, import (also by dropping files), export, `.eml`, folders, the Outbox; new: flags edited in the list, search, the structure view (decision 13).
11. **Client:** the plaintext client with TLS details, STARTTLS, history.
12. **The menus:** File (import, export, reset mailboxes), View, Help (Third-Party Notices, Check for Updates, About), each platform's own conventions (the Mac's app menu and Settings window, the libadwaita primary menu).

## Phase 2b: the Structure editor

The Structure tab of Messages becomes one IDE-style editor (Outline and Wire, the gutter of section numbers, colors, inlay hints, folding, search, the inspector with FETCH commands and part content, links with the Message view, the Problems lane and fixture messages), on all three platforms, as `docs/structure-view-plan.md` describes. It is part of the goal and of 1.0: it starts once Phase 2 is merged into `next`, in its own pull request with the usual loop (tests, the UX review until nothing is left, /simplify, /security-review, prettier, CI green).

## Phase 3: polish and release

1. **Accessibility:** every view used with the keyboard alone, names and roles for screen readers (UI Automation, NSAccessibility, AT-SPI), Windows' high contrast; checked by steps in the UI tests.
2. **The whole-app UX review** (below), view by view on all three, until nothing is left.
3. **Packaging:** `scripts/mac-package.sh` (the DMG, signed with the Developer ID, notarized, stapled), `scripts/linux-package.sh` (the `.deb` and the tarball for both architectures, each installed and started in clean containers as its boot test: the `.deb` on Debian 13 and Ubuntu 26.04, the tarball on Debian 13, Fedora and Arch, Arch on amd64 only), the NSIS setup as today. `--version` on every shell, which the release starts once on every package.
4. **`scripts/release.sh` for three platforms,** from the release Mac as today: Windows on the build machine, the Mac here, Linux in Docker here; one GPG-signed `hashes.txt`; published only when every package exists. `PLATFORMS=mac` rebuilds one platform to finish a release whose build failed.
5. **imapkit.com:** the Desktop page (`docs/apps/desktop-windows` becomes `docs/apps/desktop`, with a redirect) shows the visitor's platform first, with its download and the screenshots of that platform's UI test run; `scripts/docs-screenshots.sh [folder]` copies them from all three runs into `../imapkit/docs/static/img/desktop` (or the folder): for each platform the light Overview, the wide Messages window, Structure's Outline and Wire, and the reading pane in dark, the Mac's scaled down to 1600 pixels wide; it copies nothing while a picture is missing.
6. **README, CHANGELOG, the release notes,** and `next` merged into master: release 1.0.0.

## Every pull request

1. The change on all three shells (or the sidecar), with its tests: sidecar tests for protocol changes, unit tests where a shell has logic, the UI test steps and screenshots on all three, and the feature map.
2. **The UX review loop** on the change's screenshots until the reviewer has nothing left.
3. **/simplify** over the changed code, with the maintainability check.
4. **/security-review** of the branch. Its report is not the end of the step: the findings are fixed and the work continues with the next item.
5. Formatting: Prettier (JS, Markdown, YAML), clang-format (C++), swift-format, rustfmt and clippy with `-D warnings`.
6. Push, CI green on all three platforms, merge into `next`. Anything else that comes up on the way (a bug, a flaky test, a broken script) is fixed too, in the same pull request or the next one.

## The UX review

`.claude/agents/ux-reviewer.md` is a reviewer agent: a principal UX, UI and visual design expert who knows the Windows 11 design guidance (Fluent, File Explorer and Settings as the reference), Apple's Human Interface Guidelines and the GNOME HIG, and what a developer testing an email client needs from a tool like this one. It reads screenshots, not code, so it judges what a user sees.

- **Per change:** the screenshots of the views the change touches on all three platforms, light and dark, Windows also at 150% scaling (forced inside the app under test, since the Windows test box keeps its own display settings), a narrow window, and the keyboard focus states. It returns every issue it sees (layout, hierarchy, spacing, alignment, wording, states, affordances, platform conventions, contrast), most important first. Each issue is fixed or answered with why not; the screenshots are taken again and the reviewer looks again, until it finds nothing to improve.
- **Per view:** once a view exists on all three, a review of the whole view as a user meets it (empty, typical, full, error states), which may restructure it: move things between sections, merge or split them, change what is primary. The same loop until nothing is left.
- **The whole app** at the end of Phase 2 and before 1.0: every section in order, on all three.

## Security

The sidecar stays the only place that parses what clients send: IMAP and SMTP traffic, the messages they deliver, `.eml` and storage files. The shells show values the sidecar has decoded and pass its preview documents (with their CSP) to the web views unchanged; the web views run no script, load nothing remote unless the user allows pictures, and open links in the browser. The sidecar is started by its absolute path inside the install, never through `PATH`. The Mac app is signed with the hardened runtime (only `allow-jit` for Node), the Linux packages install no setuid file and no service. The servers keep listening on 127.0.0.1 unless the user chooses otherwise, as today.

## Risks

- **Three shells are three times the UI work.** The tables, the shell check and the feature map keep them in step; the sidecar carrying the logic keeps each shell thin.
- **The Mac's firewall** asks about the signed `node` when the server listens on every interface. That is the system's own question; the Server view says so next to the setting.
- **The tarball depends on the system's GTK 4, libadwaita and WebKitGTK 6.** `install.sh` checks them and names the packages to install.
- **The undocumented uxtheme calls** of Windows' dark mode are behind a build check with a fallback to light, as in Inbox Classic.
- **Window screenshots on the build machine** need an unlocked desktop session; the Mac and Linux tests need none.

## Not in this plan

Translations and a help system, Sparkle or other in-app updates, apt, dnf or Arch packages, Flatpak, AppImage, Intel Macs and Windows on ARM, a command palette.
