# Structure view plan

Messages > Structure shows a message the way IMAP describes it to a client. Today it has three tabs: Parts (a table), Headers, and BODYSTRUCTURE (one long line). The tree and the wire format each show half of the story and nothing links them, so a complex message (mixed > alternative > related, an attachment, a forwarded message) is hard to read. This plan turns Structure into one IDE-style editor. It ships in ImapKit Desktop 1.0, on all three platforms, after Phase 2 merges and before the Phase 3 polish.

## Decisions (2026-12-07)

1. **One editor, two modes.** Structure has **Outline** (one row per part, for reading) and **Wire** (the BODYSTRUCTURE pretty-printed, for checking what a client parses). Both modes share the gutter, folding, the selection and the inspector. **Headers** stays a separate tab next to the two modes. The current Parts and BODYSTRUCTURE tabs go away.
2. **Colors: both kinds, one palette.**
    - Every media type has a color: text, image, audio and video, application, message, multipart. It shows as a chip and a size bar in Outline and as the type token in Wire.
    - Wire colors the syntax as well: strings, numbers, NIL dimmed, brackets.
    - The pair of brackets around the caret or the selected part is highlighted.
    - The palette is defined once (in `shell/ui.toml`) with light and dark values, each at least WCAG AA on its background.
    - Color is never the only signal: the type is always written out.
3. **Inlay hints in Wire, on by default, with a toggle.** The positional fields get dim labels before their values (`size: 15`, `lines: 1`, `encoding: "BASE64"`, `md5:`, `disposition:`, `language:`, `location:`). The toggle sits in the editor bar and is remembered. Copy always copies the plain list, without the hints.
4. **Each shell builds the editor itself**, natively: NSTextView or NSOutlineView on the Mac, GtkTextView or GtkListView on Linux, and the Windows 11 look controls with DirectWrite on Windows. What keeps the three in step:
    - The sidecar sends the structure already parsed, as data, so no shell parses IMAP.
    - The palette, the hint names and the words come from the shared tables; the text composed from them (Wire lines, the spoken labels, the problem words, the inspector caption) comes from the sidecar, which reads the same tables.
    - A shared set of fixture messages has golden expectations that each shell's tests check.
5. **The inspector sits under the editor.** It is resizable and can be closed, and its height is remembered. For the selected part it shows:
    - its FETCH names with Copy;
    - a ready command with Copy;
    - the part's content as Raw (as `BODY[n]` gives it) and Decoded (as `BINARY[n]` gives it), with text as text, images as images, and anything else as hex.
6. **Size bars.** In Outline, each part has a thin bar scaled to the whole message, so big attachments stand out. Wire shows numbers only.
7. **Interactions in scope:**
    - the FETCH command for a part;
    - a part's content;
    - links with the Message view: selecting an image or attachment in Structure highlights it in Message, and the other way round;
    - folding (multiparts and envelopes, Expand all, Collapse all);
    - search, a filter by type, file name or Content-ID.
8. **Also in scope:**
    - the ENVELOPE of an embedded message, shown as labeled rows and folded by default;
    - a Problems lane;
    - a set of fixture messages that users can import.
9. **Not in scope:** switching Wire to the shorter BODY form or to message/global sessions. That can come later.

## What it looks like

```
[Outline] [Wire]  Headers                         [Hints] [Expand all] [Copy BODYSTRUCTURE]
      ▾ multipart/mixed                     boundary m
1     │ ▾ multipart/alternative             boundary a
1.1   │ │   text/plain    quoted-printable  15 B ▏      charset utf-8
1.2   │ │ ▾ multipart/related               boundary r
1.2.1 │ │ │   text/html   7bit              32 B ▏      charset utf-8
1.2.2 │ │ │   image/png   base64            12 B ▏      inline "logo.png" <logo@x>
2     │     application/pdf  base64         12 B ▏      attachment "invoice.pdf"
3     │ ▸ message/rfc822  7bit              81 B ▎      Forwarded, from b@example.com
───────────────────────────────────────────────────────────────────────── inspector ──
1.2.2  image/png, inline "logo.png"
BODY[1.2.2]  BODY[1.2.2.MIME]                                       [Copy]
UID FETCH 12 (BODY.PEEK[1.2.2])                                     [Copy]
[Raw] [Decoded]   (the picture, 1 x 1 px, 67 bytes decoded)
```

Wire mode, hints on (dim labels). The sidecar lays the lines out (`wireLines`, docs/protocol.md), the shells draw them:

```
      (
1       (
1.1       ("TEXT" "PLAIN" ("CHARSET" "utf-8") id: NIL description: NIL
           encoding: "QUOTED-PRINTABLE" size: 15 lines: 1 md5: NIL disposition: NIL language: NIL)
1.2       (
1.2.1       ("TEXT" "HTML" ...)
1.2.2       ("IMAGE" "PNG" params: NIL id: "<logo@x>" description: NIL encoding: "BASE64" size: 12 md5: NIL disposition: ("INLINE" ("FILENAME" "logo.png")) language: NIL)
            "RELATED" ("BOUNDARY" "r") disposition: NIL language: NIL)
          "ALTERNATIVE" ("BOUNDARY" "a") disposition: NIL language: NIL)
2       ("APPLICATION" "PDF" ...)
3       ("MESSAGE" "RFC822" params: NIL ... size: 81
          envelope: (...)
          body: ("TEXT" "PLAIN" ...)
          lines: 5 md5: NIL disposition: NIL language: NIL)
        "MIXED" ("BOUNDARY" "m") disposition: NIL language: NIL)
```

## The gutter

- The section number of every part, dimmed and right-aligned, works like line numbers in an editor. A multipart that is the body of a message has none (it is the message's TEXT).
- The fold arrows live in the gutter.
- In Wire mode a part's number sits on the line of its opening bracket. The lines that continue the part show no number, but a faint rule on the gutter's edge shows where the part ends.
- When a Problem applies, the gutter shows its icon (an info or warning glyph).
- Indent guides (thin vertical lines per level) join a part with its parent, as in VS Code and Xcode.

## Colors

| Kind              | Light                    | Dark                     | Where                     |
| ----------------- | ------------------------ | ------------------------ | ------------------------- |
| text/*            | #0B62C4                  | #7AB8FF                  | chip, bar, type token     |
| image/*           | #7A3FD1                  | #C59BFF                  | chip, bar, type token     |
| audio/_, video/_  | #0A7A80                  | #4FD1D9                  | chip, bar, type token     |
| application/*     | #B34700                  | #FFA867                  | chip, bar, type token     |
| message/*         | #1C7C3A                  | #5FD483                  | chip, bar, type token     |
| multipart/*       | #5B6470                  | #9AA4B0                  | chip, type token (no bar) |
| strings (Wire)    | ink                      | ink                      |                           |
| numbers (Wire)    | #0B5394                  | #9CC8FF                  |                           |
| NIL (Wire)        | #6A6E75                  | #9EA3AA                  | quiet, still AA           |
| hints             | #6A6E75, italic          | #9EA3AA, italic          | quiet, still AA           |
| matching brackets | accent background at 18% | accent background at 25% |                           |

The values are a starting point. The UX review checks contrast on all three platforms in both themes, and the final values go into `shell/ui.toml` (`[colors.structure]`), so `scripts/gen-shells.mjs` writes them into each shell.

## Sidecar

- `messageStructure` gives `bodystructure` (the wire string), the parts as a `flat` list in tree order and `headers`, and:
    - `list`: the BODYSTRUCTURE as nested JSON (strings, numbers, null, arrays), so that no shell parses IMAP;
    - `wireLines`: Wire mode laid out, lines of colored pieces with the hints, so every shell draws the same;
    - per part, its `fetch` names (`BODY[1.2]`, `BODY[1.2.MIME]`; for message parts `HEADER` and `TEXT`), its `cid` references, its `envelope` (message parts), its `problems` with their words, its place in the tree (`parent`, `children`, `end`), its `share` of the size and the `label` screen readers say;
    - `totalSize` and `problemCounts`, for the size bars and the count of the Problems lane;
    - `uid` and `mailbox`, for the ready command.
- New `messagePart { path, uid, part, decoded }` returns the part's content with the inspector's `caption`. It is capped at 1 MB with `truncated: true`. Text is decoded to UTF-8 with its charset, and an image comes back as base64 with its type. The decoding is ImapKit's own BINARY decoding, so it matches what a client gets.
- Problems are computed once, in the sidecar, with tests:

| Problem                                                            | Level   |
| ------------------------------------------------------------------ | ------- |
| text part without a charset                                        | info    |
| inline part without a Content-ID in a multipart/related            | warning |
| `cid:` reference in the HTML that no part matches                  | warning |
| part with a Content-ID that nothing references                     | info    |
| file name only in the `name` parameter, not in Content-Disposition | info    |
| empty part (size 0)                                                | info    |
| nesting deeper than 10 levels                                      | warning |
| unknown Content-Transfer-Encoding                                  | warning |
| multipart with a single part                                       | info    |

The words of each problem come from `shell/ui.toml`.

## Each shell

|           | Mac                                                                            | Linux                                                    | Windows                                                    |
| --------- | ------------------------------------------------------------------------------ | -------------------------------------------------------- | ---------------------------------------------------------- |
| Outline   | NSOutlineView with a custom row view: gutter, indent guides, chip, size bar    | GtkListView over a GtkTreeListModel, the same row layout | ListView in the look.cpp style, owner-drawn rows           |
| Wire      | NSTextView with attributes; the hints as text attachments that copy as nothing | GtkTextView with tags; the hints in a non-copyable tag   | RichEdit or DirectWrite text, the hints excluded from copy |
| Gutter    | NSRulerView                                                                    | a GtkTextView gutter (`set_gutter`)                      | a drawn margin                                             |
| Inspector | NSSplitView, the lower pane                                                    | GtkPaned                                                 | a splitter                                                 |
| Images    | NSImageView                                                                    | GtkPicture                                               | WIC into a bitmap                                          |

Keyboard, the same on all three:

- Up and Down move between parts.
- Left and Right fold and unfold.
- Return opens the inspector.
- Mod+C copies the selected part's slice of the list.
- Mod+F searches.
- Mod+1 and Mod+2 switch between Outline and Wire.

Screen readers read each part as "1.2.2, image/png, inline, logo.png, 12 bytes, base64".

## Fixture messages

`shell/fixtures/structure/` holds about 12 `.eml` files:

- every pattern above: mixed, alternative and related;
- a forward chain three deep;
- multipart/signed (S/MIME and PGP), and multipart/encrypted;
- a calendar invite (text/calendar inside alternative);
- a delivery report (multipart/report, message/delivery-status);
- 8-bit and UTF-8 headers;
- a missing closing boundary;
- nesting 12 levels deep;
- an empty part;
- a cid: reference that nothing matches.

Messages > Import sample messages (on the folder menu) adds them to a folder. Each fixture has a golden file (`<name>.outline.txt`, the Outline rows as text: number, depth, type, size, details, problems). The sidecar tests check the data, and each shell's unit tests check that its rows give the same text.

## Steps

1. **Sidecar:** `list`, `fetch`, `envelope`, `problems`, `messagePart`, the fixtures and golden files, and tests. Then /simplify and /security-review (messagePart decodes untrusted content).
2. **Tables:** `[colors.structure]`, the hint names, the problem words and the inspector words in `shell/ui.toml`, and their validation in gen-shells (every color in both themes, contrast checked against the background).
3. **The three shells in parallel:** Outline, Wire, the gutter, folding, search, the inspector, links with Message, keyboard and accessibility.
4. **UI tests on all three:** each opens three fixtures (simple, related with an inline image, the forward chain), uses both modes and the inspector, and takes pictures in light and dark.
5. **UX review loop** on the pictures, until nothing is left to improve.
6. /simplify, /security-review and prettier; CI green; merge.

## Risks

- **Three implementations of one editor.** The golden files and a shared picture review keep them together, and the data comes from one place.
- **Decoded content is untrusted.**
    - Text shows as plain text, never as HTML. An HTML part's decoded text is source.
    - Images are decoded natively, only PNG, JPEG, GIF and WebP, and their size is capped.
    - Anything else shows as hex.
- **Big messages:** Outline and Wire draw only what is visible, and messagePart is capped at 1 MB.
