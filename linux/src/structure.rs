//! The data of the Structure editor (docs/structure-view-plan.md), apart from its widgets (structure_view.rs): the
//! parts of the sidecar's messageStructure as the Outline shows them, their line of the golden files
//! (shell/fixtures/structure), what a screen reader says for each, the count of the Problems lane, and the
//! BODYSTRUCTURE of Wire mode laid out from the sidecar's `list`, one part per block, with its inlay hints and where
//! each part starts and ends. Nothing here parses IMAP: the sidecar sends the structure as data.

use std::collections::HashSet;

use serde_json::Value;

use crate::forms::plural;
use crate::generated::{STRUCTURE_PROBLEMS, structure_hints as hints, words};

/// A problem of a part: its id, its level (info or warning) and its detail
#[derive(Clone, Debug, PartialEq)]
pub struct Problem {
    pub id: String,
    pub level: String,
    pub detail: Option<String>,
}

impl Problem {
    pub fn warning(&self) -> bool {
        self.level == "warning"
    }

    /// The words of the problem (shell/ui.toml), with its detail
    pub fn text(&self) -> String {
        let words = STRUCTURE_PROBLEMS
            .iter()
            .find(|problem| problem.id == self.id)
            .map_or(self.id.as_str(), |problem| problem.text);
        match &self.detail {
            Some(detail) => format!("{words}: {detail}"),
            None => words.to_string(),
        }
    }

    /// "Warning" or "Info"
    pub fn level_word(&self) -> &'static str {
        if self.warning() {
            words::PROBLEM_WARNING
        } else {
            words::PROBLEM_INFO
        }
    }
}

/// A part of the message, as the sidecar's `flat` list gives it
#[derive(Clone, Debug, PartialEq)]
pub struct Part {
    /// the section number, "" for a multipart that is the body of a message
    pub number: String,
    /// the section messagePart and the command take
    pub section: String,
    pub depth: usize,
    pub kind: String,
    pub encoding: Option<String>,
    pub size: Option<u64>,
    pub lines: Option<u64>,
    pub disposition: Option<String>,
    pub filename: Option<String>,
    pub id: Option<String>,
    pub details: String,
    pub fetch: Vec<String>,
    pub command: Option<String>,
    /// the ENVELOPE of an embedded message: label and value (None for NIL)
    pub envelope: Vec<(String, Option<String>)>,
    pub problems: Vec<Problem>,
    pub list_path: Vec<usize>,
    /// the part's slice of the BODYSTRUCTURE, what Mod+C copies
    pub wire: Option<String>,
}

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).map(str::to_string)
}

impl Part {
    pub fn from_value(value: &Value) -> Part {
        let strings = |key: &str| -> Vec<String> {
            value
                .get(key)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|item| item.as_str().map(str::to_string))
                .collect()
        };
        Part {
            number: text(value, "part").unwrap_or_default(),
            section: text(value, "section").unwrap_or_default(),
            depth: value.get("depth").and_then(Value::as_u64).unwrap_or(0) as usize,
            kind: text(value, "type").unwrap_or_default(),
            encoding: text(value, "encoding"),
            size: value.get("size").and_then(Value::as_u64),
            lines: value.get("lines").and_then(Value::as_u64),
            disposition: text(value, "disposition"),
            filename: text(value, "filename"),
            id: text(value, "id"),
            details: text(value, "details").unwrap_or_default(),
            fetch: strings("fetch"),
            command: text(value, "command"),
            envelope: value
                .get("envelope")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|field| (text(field, "label").unwrap_or_default(), text(field, "value")))
                .collect(),
            problems: value
                .get("problems")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|problem| Problem {
                    id: text(problem, "id").unwrap_or_default(),
                    level: text(problem, "level").unwrap_or_default(),
                    detail: text(problem, "detail"),
                })
                .collect(),
            list_path: value
                .get("listPath")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|index| index.as_u64().map(|index| index as usize))
                .collect(),
            wire: text(value, "wire"),
        }
    }

    pub fn multipart(&self) -> bool {
        self.kind.starts_with("multipart/")
    }

    /// An embedded message, which folds like a multipart and has an envelope
    pub fn message(&self) -> bool {
        self.kind == "message/rfc822" || self.kind == "message/global"
    }

    /// The color of its type (shell/ui.toml, [colors.structure])
    pub fn color(&self) -> TypeColor {
        TypeColor::of(&self.kind)
    }

    /// Its line of the golden files: number, depth, type, encoding, size, lines, details, problems
    pub fn outline_line(&self) -> String {
        let field = |value: Option<String>| value.filter(|value| !value.is_empty()).unwrap_or_else(|| "-".into());
        let problems = self
            .problems
            .iter()
            .map(|problem| problem.id.clone())
            .collect::<Vec<_>>()
            .join(",");
        [
            field(Some(self.number.clone())),
            self.depth.to_string(),
            field(Some(self.kind.clone())),
            field(self.encoding.clone()),
            field(self.size.map(|size| size.to_string())),
            field(self.lines.map(|lines| lines.to_string())),
            field(Some(self.details.clone())),
            field(Some(problems)),
        ]
        .join(" | ")
    }

    /// What a screen reader says: "1.2.2, image/png, inline, logo.png, 12 bytes, base64", then its problems
    pub fn spoken(&self) -> String {
        let mut words = vec![
            if self.number.is_empty() {
                "body".to_string()
            } else {
                self.number.clone()
            },
            self.kind.clone(),
        ];
        words.extend(self.disposition.clone());
        words.extend(self.filename.clone());
        if let Some(size) = self.size {
            words.push(plural(size, "byte"));
        }
        words.extend(self.encoding.clone().filter(|_| !self.multipart()));
        words.extend(
            self.problems
                .iter()
                .map(|problem| format!("{}: {}", problem.level_word(), problem.text())),
        );
        words.join(", ")
    }

    /// Whether the filter finds it: its type, file name or Content-ID, any case
    pub fn matches(&self, filter: &str) -> bool {
        let needle = filter.trim().to_lowercase();
        needle.is_empty()
            || [Some(&self.kind), self.filename.as_ref(), self.id.as_ref()]
                .into_iter()
                .flatten()
                .any(|field| field.to_lowercase().contains(&needle))
    }
}

/// The parts of a messageStructure answer, in tree order
pub fn parts(structure: &Value) -> Vec<Part> {
    structure
        .get("flat")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(Part::from_value)
        .collect()
}

/// The golden file of a structure: a line per part, each ending with LF
#[cfg(test)]
pub fn outline_text(parts: &[Part]) -> String {
    parts.iter().map(|part| part.outline_line() + "\n").collect()
}

/// The parts under `index`: those after it that are deeper, up to the next one that is not
pub fn descendants(parts: &[Part], index: usize) -> std::ops::Range<usize> {
    let depth = parts[index].depth;
    let end = parts[index + 1..]
        .iter()
        .position(|part| part.depth <= depth)
        .map_or(parts.len(), |at| index + 1 + at);
    index + 1..end
}

/// The part `index` is under, None for the top
pub fn parent(parts: &[Part], index: usize) -> Option<usize> {
    let depth = parts[index].depth;
    (0..index).rev().find(|at| parts[*at].depth < depth)
}

/// The octets the size bars are scaled to: the parts with a size that no part with a size holds
pub fn total_size(parts: &[Part]) -> u64 {
    parts
        .iter()
        .enumerate()
        .filter(|(index, part)| {
            part.size.is_some() && {
                let mut at = parent(parts, *index);
                let mut outer = false;
                while let Some(up) = at {
                    outer |= parts[up].size.is_some();
                    at = parent(parts, up);
                }
                !outer
            }
        })
        .filter_map(|(_, part)| part.size)
        .sum::<u64>()
        .max(1)
}

/// The count of the Problems lane: "2 warnings, 1 note", empty without problems
pub fn problems_count(parts: &[Part]) -> String {
    let all = parts.iter().flat_map(|part| part.problems.iter());
    let warnings = all.clone().filter(|problem| problem.warning()).count();
    let infos = all.filter(|problem| !problem.warning()).count();
    let count = |count: usize, one: &str, many: &str| match count {
        0 => None,
        1 => Some(one.to_string()),
        count => Some(many.replace("{n}", &count.to_string())),
    };
    let out: Vec<String> = [
        count(warnings, words::PROBLEMS_WARNING_ONE, words::PROBLEMS_WARNINGS),
        count(infos, words::PROBLEMS_INFO_ONE, words::PROBLEMS_INFOS),
    ]
    .into_iter()
    .flatten()
    .collect();
    if out.is_empty() {
        words::PROBLEMS_NONE.to_string()
    } else {
        out.join(", ")
    }
}

/// The inspector's caption of a part's content: "BINARY[2], 70 bytes, image/png, 1 × 1 px"
pub fn inspector_caption(fetch: &str, size: u64, kind: &str, image: Option<(i32, i32)>) -> String {
    let caption = words::INSPECTOR_CAPTION
        .replace("{fetch}", fetch)
        .replace("{size}", &plural(size, "byte"))
        .replace("{type}", kind);
    match image {
        Some((width, height)) => format!(
            "{caption}, {}",
            words::INSPECTOR_IMAGE_SIZE
                .replace("{width}", &width.to_string())
                .replace("{height}", &height.to_string())
        ),
        None => caption,
    }
}

/// The problems of the parts as the Problems list shows them: the part's index, its number and the problem
pub fn problem_list(parts: &[Part]) -> Vec<(usize, String, &Problem)> {
    parts
        .iter()
        .enumerate()
        .flat_map(|(index, part)| {
            let number = if part.number.is_empty() {
                part.section.clone()
            } else {
                part.number.clone()
            };
            part.problems
                .iter()
                .map(move |problem| (index, number.clone(), problem))
        })
        .collect()
}

/// The colors of the media types
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TypeColor {
    Text,
    Image,
    AudioVideo,
    Application,
    Message,
    Multipart,
}

impl TypeColor {
    pub fn of(kind: &str) -> TypeColor {
        match kind.split('/').next().unwrap_or("").to_ascii_lowercase().as_str() {
            "text" => TypeColor::Text,
            "image" => TypeColor::Image,
            "audio" | "video" => TypeColor::AudioVideo,
            "message" => TypeColor::Message,
            "multipart" => TypeColor::Multipart,
            _ => TypeColor::Application,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            TypeColor::Text => "text",
            TypeColor::Image => "image",
            TypeColor::AudioVideo => "audio-video",
            TypeColor::Application => "application",
            TypeColor::Message => "message",
            TypeColor::Multipart => "multipart",
        }
    }

    pub const ALL: [TypeColor; 6] = [
        TypeColor::Text,
        TypeColor::Image,
        TypeColor::AudioVideo,
        TypeColor::Application,
        TypeColor::Message,
        TypeColor::Multipart,
    ];
}

/// What a run of Wire text is, for its color
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Token {
    Plain,
    Bracket,
    Number,
    Nil,
    /// a type or subtype, in the color of the part's type
    Type(TypeColor),
    /// an inlay hint, which copying leaves out
    Hint,
}

/// A part's place in the Wire text: its index in the parts, the char offsets of its opening and closing brackets,
/// and the line of its opening bracket
#[derive(Clone, Debug, PartialEq)]
pub struct WirePart {
    pub part: usize,
    pub open: usize,
    pub close: usize,
    pub line: usize,
}

/// The BODYSTRUCTURE of Wire mode: its runs of text, and where each part is
#[derive(Default, Debug)]
pub struct WireDoc {
    pub runs: Vec<(String, Token)>,
    pub parts: Vec<WirePart>,
    chars: usize,
    line: usize,
}

impl WireDoc {
    fn push(&mut self, text: &str, token: Token) {
        self.chars += text.chars().count();
        self.line += text.matches('\n').count();
        match self.runs.last_mut() {
            Some((last, kind)) if *kind == token => last.push_str(text),
            _ => self.runs.push((text.to_string(), token)),
        }
    }

    fn newline(&mut self, indent: usize) {
        self.push(&format!("\n{}", " ".repeat(indent)), Token::Plain);
    }

    /// A hint, held to the value after it by a word joiner, so a line never breaks between them
    fn hint(&mut self, name: &str, with_hints: bool) {
        if with_hints {
            self.push(&format!("{name}:{NO_BREAK_SPACE}"), Token::Hint);
        }
    }

    /// The text without its hints, what a copy of the whole gives
    #[cfg(test)]
    pub fn plain(&self) -> String {
        without_joiners(
            &self
                .runs
                .iter()
                .filter(|(_, token)| *token != Token::Hint)
                .map(|(text, _)| text.as_str())
                .collect::<String>(),
        )
    }

    /// The text as it shows, the word joiners out (the tests read it)
    #[cfg(test)]
    pub fn text(&self) -> String {
        without_joiners(&self.runs.iter().map(|(text, _)| text.as_str()).collect::<String>())
    }
}

/// A space that no line breaks at: a space and a word joiner (U+2060), which copying takes out again
pub const NO_BREAK_SPACE: &str = " \u{2060}";

/// The text as a client reads it: without the word joiners that keep units on one line
pub fn without_joiners(text: &str) -> String {
    text.replace('\u{2060}', "")
}

/// A value of the list in its IMAP form: a quoted string, a number, NIL or a list. A string is one unit, a line
/// breaks only between units
fn value(doc: &mut WireDoc, value: &Value, token: Token) {
    match value {
        Value::Null => doc.push("NIL", Token::Nil),
        Value::Number(number) => doc.push(&number.to_string(), Token::Number),
        Value::String(text) => {
            let quoted = format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\""));
            // every character joined to the next, so no line breaks inside the string
            let joined: String = quoted
                .chars()
                .enumerate()
                .flat_map(|(at, c)| {
                    let joiner = (at + 1 < quoted.chars().count()).then_some('\u{2060}');
                    std::iter::once(c).chain(joiner)
                })
                .collect();
            doc.push(&joined, if token == Token::Plain { Token::Plain } else { token });
        }
        Value::Array(items) => {
            doc.push("(", Token::Bracket);
            for (at, item) in items.iter().enumerate() {
                if at > 0 {
                    doc.push(" ", Token::Plain);
                }
                self::value(doc, item, Token::Plain);
            }
            doc.push(")", Token::Bracket);
        }
        other => doc.push(&other.to_string(), Token::Plain),
    }
}

/// The hints of a leaf part's fields from the fourth on, by its kind
fn leaf_hints(kind: TypeColor, message: bool) -> Vec<&'static str> {
    let mut names = vec![hints::ID, hints::DESCRIPTION, hints::ENCODING, hints::SIZE];
    if message {
        names.extend([hints::ENVELOPE, hints::BODY, hints::LINES]);
    } else if kind == TypeColor::Text {
        names.push(hints::LINES);
    }
    names.extend([hints::MD5, hints::DISPOSITION, hints::LANGUAGE, hints::LOCATION]);
    names
}

/// Lays out the BODYSTRUCTURE `list`, one part per block: a multipart opens, its parts follow indented, and its
/// subtype and extension data close it; a leaf part is one line (an embedded message holds its body as a block)
pub fn wire_doc(list: &Value, parts: &[Part], with_hints: bool, folded: &HashSet<usize>) -> WireDoc {
    let mut doc = WireDoc::default();
    let mut path = Vec::new();
    let wiring = Wiring {
        parts,
        with_hints,
        folded,
    };
    wire_part(&mut doc, list, &wiring, &mut path, 0);
    doc
}

/// What Wire lays out with: the parts, the hints or not, the parts folded (their parts show as "…")
struct Wiring<'a> {
    parts: &'a [Part],
    with_hints: bool,
    folded: &'a HashSet<usize>,
}

/// The mark of a folded part's parts, a hint so a copy leaves it out
const FOLDED: &str = "\u{2026}";

fn wire_part(doc: &mut WireDoc, list: &Value, wiring: &Wiring, path: &mut Vec<usize>, indent: usize) {
    let (parts, with_hints) = (wiring.parts, wiring.with_hints);
    let Some(items) = list.as_array() else {
        value(doc, list, Token::Plain);
        return;
    };
    let part = parts.iter().position(|part| part.list_path == *path);
    let folded = part.is_some_and(|part| wiring.folded.contains(&part));
    let open = doc.chars;
    let line = doc.line;
    doc.push("(", Token::Bracket);
    let multipart = items.first().is_some_and(Value::is_array);
    if multipart {
        let count = items.iter().take_while(|item| item.is_array()).count();
        if folded {
            doc.push(FOLDED, Token::Hint);
            doc.push(" ", Token::Plain);
        } else {
            for (at, child) in items[..count].iter().enumerate() {
                doc.newline(indent + 2);
                path.push(at);
                wire_part(doc, child, wiring, path, indent + 2);
                path.pop();
            }
            doc.newline(indent + 2);
        }
        let subtype = TypeColor::Multipart;
        for (at, item) in items[count..].iter().enumerate() {
            if at > 0 {
                doc.push(" ", Token::Plain);
            }
            // the extension data after the subtype: the parameters, the disposition, the language, the location
            match at {
                0 => value(doc, item, Token::Type(subtype)),
                1 if item.is_null() => doc.hint(hints::PARAMS, with_hints),
                2 => doc.hint(hints::DISPOSITION, with_hints),
                3 => doc.hint(hints::LANGUAGE, with_hints),
                4 => doc.hint(hints::LOCATION, with_hints),
                _ => {}
            }
            if at > 0 {
                value(doc, item, Token::Plain);
            }
        }
    } else {
        let kind = TypeColor::of(items.first().and_then(Value::as_str).unwrap_or(""));
        let message =
            items.len() > 8 && items.get(8).is_some_and(Value::is_array) && items.get(7).is_some_and(Value::is_array);
        let names = leaf_hints(kind, message);
        for (at, item) in items.iter().enumerate() {
            if at > 0 {
                doc.push(" ", Token::Plain);
            }
            if at < 2 {
                value(doc, item, Token::Type(kind));
                continue;
            }
            if at >= 3 {
                doc.hint(names.get(at - 3).copied().unwrap_or(""), with_hints);
            } else if item.is_null() {
                // a NIL parameter list is named too, so every positional NIL has its hint
                doc.hint(hints::PARAMS, with_hints);
            }
            if message && at == 8 && folded {
                doc.push(FOLDED, Token::Hint);
                continue;
            }
            if message && at == 8 {
                // the body of the embedded message, as a block of its own
                path.push(8);
                doc.newline(indent + 2);
                wire_part(doc, item, wiring, path, indent + 2);
                path.pop();
                doc.newline(indent + 2);
                continue;
            }
            value(doc, item, Token::Plain);
        }
    }
    let close = doc.chars;
    doc.push(")", Token::Bracket);
    if let Some(part) = part {
        doc.parts.push(WirePart {
            part,
            open,
            close,
            line,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The sidecar's messageStructure of every fixture, which scripts/linux-structure-json.mjs writes before the
    /// tests (scripts/linux-test.sh); without it the golden test has nothing to check
    fn fixtures() -> Vec<(String, Value)> {
        let Some(dir) = std::env::var_os("STRUCTURE_JSON") else {
            eprintln!("STRUCTURE_JSON is not set: run scripts/linux-test.sh for the golden Outline test");
            return Vec::new();
        };
        let mut found: Vec<(String, Value)> = std::fs::read_dir(&dir)
            .expect("the fixtures' structures")
            .filter_map(|entry| {
                let path = entry.ok()?.path();
                let name = path.file_name()?.to_str()?.strip_suffix(".json")?.to_string();
                let data = std::fs::read_to_string(&path).ok()?;
                Some((name, serde_json::from_str(&data).ok()?))
            })
            .collect();
        found.sort_by(|a, b| a.0.cmp(&b.0));
        found
    }

    fn golden(name: &str) -> String {
        let path = format!(
            "{}/../shell/fixtures/structure/{name}.outline.txt",
            env!("CARGO_MANIFEST_DIR")
        );
        std::fs::read_to_string(path).expect("a golden file")
    }

    #[test]
    fn every_fixture_gives_its_golden_outline() {
        let fixtures = fixtures();
        if std::env::var_os("STRUCTURE_JSON").is_some() {
            assert_eq!(fixtures.len(), 13, "the 13 fixtures of shell/fixtures/structure");
        }
        for (name, structure) in fixtures {
            assert_eq!(outline_text(&parts(&structure)), golden(&name), "{name}");
        }
    }

    #[test]
    fn every_fixture_lays_out_in_wire_with_every_part() {
        for (name, structure) in fixtures() {
            let parts = parts(&structure);
            let list = structure.get("list").cloned().unwrap_or(Value::Null);
            let plain = wire_doc(&list, &parts, true, &HashSet::new());
            assert_eq!(
                plain.parts.len(),
                parts.len(),
                "{name}: every part has its place in Wire"
            );
            // without the hints the text is the BODYSTRUCTURE, its spaces and line breaks aside
            let squeeze = |text: &str| text.chars().filter(|c| !c.is_whitespace()).collect::<String>();
            let bodystructure = structure.get("bodystructure").and_then(Value::as_str).unwrap_or("");
            if !bodystructure.contains('{') {
                assert_eq!(squeeze(&plain.plain()), squeeze(bodystructure), "{name}");
            }
        }
    }

    fn sample() -> Value {
        json!({
            "list": [["TEXT", "PLAIN", ["CHARSET", "utf-8"], null, null, "7BIT", 15, 1, null, null, null, null],
                ["IMAGE", "PNG", null, "<logo@x>", null, "BASE64", 12, null, ["INLINE", ["FILENAME", "logo.png"]], null, null],
                "MIXED", ["BOUNDARY", "m"], null, null, null],
            "flat": [
                { "part": "", "section": "TEXT", "depth": 0, "type": "multipart/mixed", "encoding": null, "size": null,
                  "lines": null, "details": "boundary m", "problems": [], "listPath": [] },
                { "part": "1", "section": "1", "depth": 1, "type": "text/plain", "encoding": "7bit", "size": 15, "lines": 1,
                  "details": "charset utf-8", "problems": [], "listPath": [0] },
                { "part": "2", "section": "2", "depth": 1, "type": "image/png", "encoding": "base64", "size": 12,
                  "disposition": "inline", "filename": "logo.png", "id": "<logo@x>",
                  "details": "inline, \u{201c}logo.png\u{201d}, Content-ID <logo@x>",
                  "problems": [{ "id": "unused_cid", "level": "info", "detail": "logo@x" }], "listPath": [1] }
            ]
        })
    }

    #[test]
    fn parts_read_and_say_what_they_are() {
        let parts = parts(&sample());
        assert_eq!(
            parts[2].outline_line(),
            "2 | 1 | image/png | base64 | 12 | - | inline, \u{201c}logo.png\u{201d}, Content-ID <logo@x> | unused_cid"
        );
        assert_eq!(
            parts[0].outline_line(),
            "- | 0 | multipart/mixed | - | - | - | boundary m | -"
        );
        assert_eq!(
            parts[2].spoken(),
            "2, image/png, inline, logo.png, 12 bytes, base64, Info: Content-ID that nothing refers to: logo@x"
        );
        assert_eq!(descendants(&parts, 0), 1..3);
        assert_eq!(parent(&parts, 2), Some(0));
        assert_eq!(total_size(&parts), 27);
        assert_eq!(problems_count(&parts), "1 info");
        assert_eq!(problems_count(&parts[..2]), "No problems");
        assert_eq!(
            inspector_caption("BINARY[2]", 70, "image/png", Some((1, 1))),
            "BINARY[2], 70 bytes, image/png, 1 \u{d7} 1 px"
        );
        assert_eq!(
            inspector_caption("BODY[1]", 1, "text/plain", None),
            "BODY[1], 1 byte, text/plain"
        );
        assert!(parts[2].matches("LOGO") && parts[2].matches("png") && !parts[1].matches("logo"));
    }

    #[test]
    fn wire_lays_out_a_part_per_block_with_hints() {
        let structure = sample();
        let parts = parts(&structure);
        let doc = wire_doc(&structure["list"], &parts, true, &HashSet::new());
        let text = doc.text();
        assert!(text.starts_with("(\n  (\"TEXT\" \"PLAIN\" (\"CHARSET\" \"utf-8\") id: NIL description: NIL"));
        assert!(text.contains("size: 15 lines: 1 md5: NIL"));
        assert!(text.contains("\n  \"MIXED\" (\"BOUNDARY\" \"m\") disposition: NIL language: NIL location: NIL)"));
        assert!(!doc.plain().contains("size:"));
        // the parts: the top opens on line 0, the two leaves on lines 1 and 2
        let lines: Vec<(usize, usize)> = doc.parts.iter().map(|place| (place.part, place.line)).collect();
        assert_eq!(lines, [(1, 1), (2, 2), (0, 0)]);
        // the offsets count the word joiners, as the text view does
        let shown: String = doc.runs.iter().map(|(text, _)| text.as_str()).collect();
        let top = doc.parts.iter().find(|place| place.part == 0).unwrap();
        assert_eq!(shown.chars().nth(top.open), Some('('));
        assert_eq!(shown.chars().nth(top.close), Some(')'));
        // a hint is held to its value and a string is one unit: no break opportunity inside either
        assert!(shown.contains("size: \u{2060}15"));
        assert!(shown.contains("\"\u{2060}u\u{2060}t\u{2060}f\u{2060}-\u{2060}8\u{2060}\""));
        assert!(
            !wire_doc(&structure["list"], &parts, false, &HashSet::new())
                .text()
                .contains("size:")
        );
    }

    #[test]
    fn wire_names_a_nil_parameter_list() {
        let leaf = serde_json::json!(["TEXT", "PLAIN", null, null, null, "7BIT", 3, 1]);
        assert!(
            wire_doc(&leaf, &[], true, &HashSet::new())
                .text()
                .starts_with("(\"TEXT\" \"PLAIN\" params: NIL id: NIL")
        );
        let multipart = serde_json::json!([["TEXT", "PLAIN", null, null, null, "7BIT", 3, 1], "MIXED", null]);
        assert!(
            wire_doc(&multipart, &[], true, &HashSet::new())
                .text()
                .contains("\"MIXED\" params: NIL)")
        );
    }

    #[test]
    fn wire_folds_a_part_to_one_line() {
        let structure = sample();
        let parts = parts(&structure);
        let doc = wire_doc(&structure["list"], &parts, false, &HashSet::from([0]));
        assert_eq!(doc.text(), "(\u{2026} \"MIXED\" (\"BOUNDARY\" \"m\") NIL NIL NIL)");
        // the folded parts leave Wire, and a copy leaves the mark out
        assert_eq!(doc.parts.len(), 1);
        assert!(!doc.plain().contains('\u{2026}'));
    }
}
