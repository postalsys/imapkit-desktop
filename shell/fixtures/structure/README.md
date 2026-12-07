# Structure fixtures

Sample messages for the Structure view of Messages (docs/structure-view-plan.md). Each `<name>.eml` has a golden file `<name>.outline.txt`: the Outline rows the sidecar gives for it (`messageStructure`), which the sidecar test (`sidecar/test/structure-fixtures.test.js`) checks and which each shell's rows must give as well. The app imports the messages with Messages > Import sample messages (the sidecar's `importSamples`).

| Fixture                     | What it shows                                                                                       |
| --------------------------- | --------------------------------------------------------------------------------------------------- |
| `mixed-alternative-related` | multipart/mixed > alternative > related, an inline image referred to by `cid:` and a PDF attachment |
| `forward-chain`             | a message/rfc822 forwarded three levels deep, a group address in the header                         |
| `smime-signed`              | multipart/signed with application/pkcs7-signature (a dummy signature)                               |
| `pgp-signed`                | multipart/signed with application/pgp-signature (a dummy signature)                                 |
| `pgp-encrypted`             | multipart/encrypted with application/pgp-encrypted (dummy data)                                     |
| `calendar-invite`           | text/calendar inside multipart/alternative                                                          |
| `delivery-report`           | multipart/report with message/delivery-status and the returned message                              |
| `utf8-headers`              | 8-bit UTF-8 header fields, encoded words, an ISO-8859-1 part and an RFC 2231 file name              |
| `missing-boundary`          | a multipart without its closing boundary                                                            |
| `deep-nesting`              | multiparts nested 12 levels deep                                                                    |
| `empty-part`                | an empty part, a text part without a charset and a multipart with a single part                     |
| `unmatched-cid`             | a `cid:` reference nothing matches, a Content-ID nothing refers to, an inline image without one     |
| `unknown-encoding`          | a part with `Content-Transfer-Encoding: x-uuencode`, which BINARY refuses                           |

The `.eml` files have CRLF line breaks and are kept octet for octet (`.gitattributes`).

## The golden format

One line per part, in tree order (the `flat` list of `messageStructure`), each ending with LF. The fields are joined with `" | "` (space, vertical bar, space), and a field without a value is `-`:

```
<number> | <depth> | <type> | <encoding> | <size> | <lines> | <details> | <problems>
```

- `number`: the section number of the part (`part`), `-` for a multipart that is the body of a message (the message itself or an embedded message), which has none.
- `depth`: 0 for the top, one more per level, the body of an embedded message one level under the message part.
- `type`: the media type, lower case (`text/plain`).
- `encoding`: the Content-Transfer-Encoding, lower case, `-` for a multipart.
- `size`: the size in octets as the BODYSTRUCTURE gives it (encoded), `-` for a multipart.
- `lines`: the lines of a text part or an embedded message, `-` for the rest.
- `details`: the `details` of the part: the disposition, the file name in curly quotes, the charset, the boundary and the Content-ID, joined with `", "`.
- `problems`: the problem ids of the part joined with `,` (no spaces), in the order the sidecar gives them.

For example:

```
- | 0 | multipart/mixed | - | - | - | boundary m | -
1.2.2 | 3 | image/png | base64 | 96 | - | inline, “logo.png”, Content-ID <logo@example.com> | -
2 | 1 | application/octet-stream | x-uuencode | 33 | - | “data.bin” | name_only,unknown_encoding
```

After a change that alters the rows on purpose, run `npm run update-golden` in `sidecar/` and review the diff.
