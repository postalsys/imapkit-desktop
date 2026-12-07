//! The data of the Structure editor (docs/structure-view-plan.md), apart from its widgets (structure_view.rs): the
//! parts of the sidecar's messageStructure as the Outline shows them, their line of the golden files
//! (shell/fixtures/structure), the problem count, and the text of Wire mode put together from the sidecar's
//! `wireLines`, with its folds and its inlay hints and where each part starts and ends. Nothing here parses IMAP or
//! lays the BODYSTRUCTURE out: the sidecar sends both as data.

use std::collections::HashSet;

use serde_json::Value;

use crate::generated::words;

/// A problem of a part: its id, its level (info or warning) and its words (shell/ui.toml, with its detail)
#[derive(Clone, Debug, PartialEq)]
pub struct Problem {
    pub id: String,
    pub level: String,
    pub text: String,
}

impl Problem {
    pub fn warning(&self) -> bool {
        self.level == "warning"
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
    /// the part it is in, None for the top
    pub parent: Option<usize>,
    /// the index after its last descendant: its descendants are the parts from the next one up to it
    pub end: usize,
    /// its size against the whole message, 0 to 1, for the size bar
    pub share: f64,
    /// what a screen reader says for its row, its problems included
    pub label: String,
    /// the part's slice of the BODYSTRUCTURE, what Mod+C copies
    pub wire: Option<String>,
}

fn text(value: &Value, key: &str) -> Option<String> {
    value.get(key).and_then(Value::as_str).map(str::to_string)
}

impl Part {
    pub fn from_value(index: usize, value: &Value) -> Part {
        let strings = |key: &str| -> Vec<String> {
            value
                .get(key)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|item| item.as_str().map(str::to_string))
                .collect()
        };
        let number = |key: &str| value.get(key).and_then(Value::as_u64);
        Part {
            number: text(value, "part").unwrap_or_default(),
            section: text(value, "section").unwrap_or_default(),
            depth: number("depth").unwrap_or(0) as usize,
            kind: text(value, "type").unwrap_or_default(),
            encoding: text(value, "encoding"),
            size: number("size"),
            lines: number("lines"),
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
                    text: text(problem, "text").unwrap_or_default(),
                })
                .collect(),
            parent: number("parent").map(|parent| parent as usize),
            end: number("end").map_or(index + 1, |end| end as usize),
            share: value.get("share").and_then(Value::as_f64).unwrap_or(0.0),
            label: text(value, "label").unwrap_or_default(),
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
        .enumerate()
        .map(|(index, part)| Part::from_value(index, part))
        .collect()
}

/// The golden file of a structure: a line per part, each ending with LF
#[cfg(test)]
pub fn outline_text(parts: &[Part]) -> String {
    parts.iter().map(|part| part.outline_line() + "\n").collect()
}

/// The problem count of the bar from the sidecar's `problemCounts`: "2 warnings, 1 info", or "No problems"
pub fn problems_count(structure: &Value) -> String {
    let count = |key: &str| {
        structure
            .get("problemCounts")
            .and_then(|counts| counts.get(key))
            .and_then(Value::as_u64)
            .unwrap_or(0)
    };
    let words = |count: u64, one: &str, many: &str| match count {
        0 => None,
        1 => Some(one.to_string()),
        count => Some(many.replace("{n}", &count.to_string())),
    };
    let out: Vec<String> = [
        words(count("warning"), words::PROBLEMS_WARNING_ONE, words::PROBLEMS_WARNINGS),
        words(count("info"), words::PROBLEMS_INFO_ONE, words::PROBLEMS_INFOS),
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

/// The inspector's caption: the sidecar's ("BINARY[2], 70 bytes, image/png"), with a picture's size after it
pub fn image_caption(caption: &str, width: i32, height: i32) -> String {
    format!(
        "{caption}, {}",
        words::INSPECTOR_IMAGE_SIZE
            .replace("{width}", &width.to_string())
            .replace("{height}", &height.to_string())
    )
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

/// A line of Wire as the sidecar lays it out (`wireLines`): its indent (in steps of two columns), its part, whether
/// it has the part's opening and closing brackets, and its pieces with the tag of their color
#[derive(Clone, Debug, PartialEq)]
pub struct WireLine {
    pub indent: usize,
    pub part: usize,
    pub opens: bool,
    pub closes: bool,
    pub pieces: Vec<(String, Piece)>,
}

/// What a piece of a Wire line is
#[derive(Clone, Debug, PartialEq)]
pub enum Piece {
    Space,
    Bracket,
    String,
    Number,
    Nil,
    /// a type or subtype in the color of its family (a [colors.structure] key)
    Type(String),
    /// an inlay hint, "<word>: ", which copying leaves out
    Hint,
}

impl Piece {
    /// The text tag of Wire that colors it, if any
    pub fn tag(&self) -> Option<String> {
        match self {
            Piece::Space | Piece::String => None,
            Piece::Bracket => Some("bracket".into()),
            Piece::Number => Some("number".into()),
            Piece::Nil => Some("nil".into()),
            Piece::Type(family) => Some(format!("type-{}", family.replace('_', "-"))),
            Piece::Hint => Some("hint".into()),
        }
    }
}

/// The lines of a messageStructure answer's Wire
pub fn wire_lines(structure: &Value) -> Vec<WireLine> {
    structure
        .get("wireLines")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|line| WireLine {
            indent: line.get("indent").and_then(Value::as_u64).unwrap_or(0) as usize,
            part: line.get("part").and_then(Value::as_u64).unwrap_or(0) as usize,
            opens: line.get("opens").and_then(Value::as_bool).unwrap_or(false),
            closes: line.get("closes").and_then(Value::as_bool).unwrap_or(false),
            pieces: line
                .get("pieces")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|piece| {
                    let kind = match piece.get("kind").and_then(Value::as_str).unwrap_or("") {
                        "space" => Piece::Space,
                        "bracket" => Piece::Bracket,
                        "number" => Piece::Number,
                        "nil" => Piece::Nil,
                        "type" => Piece::Type(text(piece, "family").unwrap_or_else(|| "application".into())),
                        "hint" => Piece::Hint,
                        _ => Piece::String,
                    };
                    (text(piece, "text").unwrap_or_default(), kind)
                })
                .collect(),
        })
        .collect()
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

/// The text of Wire: its runs with their tags, and where each part shows
#[derive(Default, Debug)]
pub struct WireText {
    pub runs: Vec<(String, Option<String>)>,
    pub parts: Vec<WirePart>,
}

/// A space and a word joiner (U+2060): a hint is held to its value by it, so a line never breaks between them
const NO_BREAK_SPACE: &str = " \u{2060}";

/// The text as a client reads it: without the word joiners that keep units on one line, a literal's line break
/// (drawn as \u{21b5}) as CRLF again
pub fn without_joiners(text: &str) -> String {
    text.replace('\u{2060}', "").replace('\u{21b5}', "\r\n")
}

/// A piece as Wire shows it: a string or a type is one unit, every character joined to the next, so no line breaks
/// inside it; a literal's CRLF is a \u{21b5} mark
fn shown(text: &str, piece: &Piece) -> String {
    match piece {
        Piece::Hint => text.trim_end().to_string() + NO_BREAK_SPACE,
        Piece::String | Piece::Type(_) => {
            let text = text.replace("\r\n", "\u{21b5}");
            let count = text.chars().count();
            text.chars()
                .enumerate()
                .flat_map(|(at, c)| std::iter::once(c).chain((at + 1 < count).then_some('\u{2060}')))
                .collect()
        }
        _ => text.to_string(),
    }
}

/// Puts the text of Wire together from its lines: with the hints or without, the lines inside a folded part left
/// out (a folded part shows its opening and closing lines)
pub fn wire_text(lines: &[WireLine], with_hints: bool, folded: &HashSet<usize>) -> WireText {
    // the lines of each part's opening and closing brackets
    let mut opens = std::collections::HashMap::new();
    let mut closes = std::collections::HashMap::new();
    for (at, line) in lines.iter().enumerate() {
        if line.opens {
            opens.entry(line.part).or_insert(at);
        }
        if line.closes {
            closes.insert(line.part, at);
        }
    }
    let hidden = |at: usize| {
        folded.iter().any(|part| match (opens.get(part), closes.get(part)) {
            (Some(open), Some(close)) => *open < at && at < *close,
            _ => false,
        })
    };
    let mut text = WireText::default();
    let mut chars = 0;
    let mut shown_lines = 0;
    let mut open_at = std::collections::HashMap::new();
    let push = |text: &mut WireText, chars: &mut usize, run: String, tag: Option<String>| {
        *chars += run.chars().count();
        match text.runs.last_mut() {
            Some((last, last_tag)) if *last_tag == tag => last.push_str(&run),
            _ => text.runs.push((run, tag)),
        }
    };
    for (at, line) in lines.iter().enumerate() {
        if hidden(at) {
            continue;
        }
        if shown_lines > 0 {
            push(&mut text, &mut chars, "\n".into(), None);
        }
        push(&mut text, &mut chars, "  ".repeat(line.indent), None);
        let brackets: Vec<usize> = line
            .pieces
            .iter()
            .enumerate()
            .filter(|(_, (_, piece))| *piece == Piece::Bracket)
            .map(|(index, _)| index)
            .collect();
        for (index, (piece_text, piece)) in line.pieces.iter().enumerate() {
            if *piece == Piece::Hint && !with_hints {
                continue;
            }
            // a part's own brackets: the first on its opening line, the last on its closing line
            if line.opens && brackets.first() == Some(&index) {
                open_at.insert(line.part, (chars, shown_lines));
            }
            if line.closes
                && brackets.last() == Some(&index)
                && let Some((open, opening_line)) = open_at.remove(&line.part)
            {
                text.parts.push(WirePart {
                    part: line.part,
                    open,
                    close: chars,
                    line: opening_line,
                });
            }
            push(&mut text, &mut chars, shown(piece_text, piece), piece.tag());
        }
        shown_lines += 1;
    }
    text
}

impl WireText {
    /// The text without its hints, what a copy of the whole gives
    #[cfg(test)]
    pub fn plain(&self) -> String {
        without_joiners(
            &self
                .runs
                .iter()
                .filter(|(_, tag)| tag.as_deref() != Some("hint"))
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The sidecar's messageStructure of every fixture, which scripts/structure-json.mjs writes before the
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
            let wire = wire_text(&wire_lines(&structure), true, &HashSet::new());
            assert_eq!(
                wire.parts.len(),
                parts.len(),
                "{name}: every part has its place in Wire"
            );
            // without the hints the text is the BODYSTRUCTURE, its spaces and line breaks aside
            let squeeze = |text: &str| text.chars().filter(|c| !c.is_whitespace()).collect::<String>();
            let bodystructure = structure.get("bodystructure").and_then(Value::as_str).unwrap_or("");
            assert_eq!(squeeze(&wire.plain()), squeeze(bodystructure), "{name}");
            // a folded top leaves its opening and closing lines
            let folded = wire_text(&wire_lines(&structure), false, &HashSet::from([0]));
            assert!(folded.text().lines().count() <= 2, "{name}");
        }
    }

    fn sample() -> Value {
        let piece = |text: &str, kind: &str| json!({ "text": text, "kind": kind });
        let kind = |text: &str, family: &str| json!({ "text": text, "kind": "type", "family": family });
        json!({
            "problemCounts": { "warning": 0, "info": 1 },
            "wireLines": [
                { "indent": 0, "part": 0, "opens": true, "closes": false, "pieces": [piece("(", "bracket")] },
                { "indent": 1, "part": 1, "opens": true, "closes": true, "pieces": [
                    piece("(", "bracket"), kind("\"TEXT\"", "text"), piece(" ", "space"), kind("\"PLAIN\"", "text"),
                    piece(" ", "space"), piece("(", "bracket"), piece("\"CHARSET\"", "string"), piece(" ", "space"),
                    piece("\"utf-8\"", "string"), piece(")", "bracket"), piece(" ", "space"), piece("size: ", "hint"),
                    piece("15", "number"), piece(" ", "space"), piece("md5: ", "hint"), piece("NIL", "nil"),
                    piece(")", "bracket")] },
                { "indent": 1, "part": 2, "opens": true, "closes": true, "pieces": [
                    piece("(", "bracket"), kind("\"IMAGE\"", "image"), piece(" ", "space"), kind("\"PNG\"", "image"),
                    piece(" ", "space"), piece("{3}\r\nabc", "string"), piece(")", "bracket")] },
                { "indent": 1, "part": 0, "opens": false, "closes": true, "pieces": [
                    kind("\"MIXED\"", "multipart"), piece(")", "bracket")] }
            ],
            "flat": [
                { "part": "", "section": "TEXT", "depth": 0, "type": "multipart/mixed", "encoding": null, "size": null,
                  "lines": null, "details": "boundary m", "problems": [], "parent": null, "children": [1, 2], "end": 3,
                  "share": 0, "label": "body, multipart/mixed" },
                { "part": "1", "section": "1", "depth": 1, "type": "text/plain", "encoding": "7bit", "size": 15, "lines": 1,
                  "details": "charset utf-8", "problems": [], "parent": 0, "children": [], "end": 2, "share": 0.55,
                  "label": "1, text/plain, 15 bytes, 7bit" },
                { "part": "2", "section": "2", "depth": 1, "type": "image/png", "encoding": "base64", "size": 12,
                  "disposition": "inline", "filename": "logo.png", "id": "<logo@x>",
                  "details": "inline, \u{201c}logo.png\u{201d}, Content-ID <logo@x>",
                  "problems": [{ "id": "unused_cid", "level": "info", "detail": "logo@x",
                                 "text": "Content-ID that nothing refers to: logo@x" }],
                  "parent": 0, "children": [], "end": 3, "share": 0.45, "label": "2, image/png" }
            ]
        })
    }

    #[test]
    fn parts_read_and_say_what_they_are() {
        let structure = sample();
        let parts = parts(&structure);
        assert_eq!(
            parts[2].outline_line(),
            "2 | 1 | image/png | base64 | 12 | - | inline, \u{201c}logo.png\u{201d}, Content-ID <logo@x> | unused_cid"
        );
        assert_eq!(
            parts[0].outline_line(),
            "- | 0 | multipart/mixed | - | - | - | boundary m | -"
        );
        assert_eq!((parts[0].end, parts[2].parent, parts[1].share), (3, Some(0), 0.55));
        assert_eq!(parts[2].problems[0].text, "Content-ID that nothing refers to: logo@x");
        assert_eq!(problems_count(&structure), "1 info");
        assert_eq!(problems_count(&json!({})), "No problems");
        assert_eq!(
            image_caption("BINARY[2], 70 bytes, image/png", 1, 1),
            "BINARY[2], 70 bytes, image/png, 1 \u{d7} 1 px"
        );
        assert!(parts[2].matches("LOGO") && parts[2].matches("png") && !parts[1].matches("logo"));
    }

    #[test]
    fn wire_puts_the_lines_together_with_hints() {
        let lines = wire_lines(&sample());
        let wire = wire_text(&lines, true, &HashSet::new());
        let text = wire.text();
        assert!(text.starts_with("(\n  (\"TEXT\" \"PLAIN\" (\"CHARSET\" \"utf-8\") size: 15 md5: NIL)"));
        assert!(text.ends_with("\n  \"MIXED\")"));
        assert!(!wire.plain().contains("size:"));
        assert!(!wire_text(&lines, false, &HashSet::new()).text().contains("size:"));
        // the parts: the leaves on lines 1 and 2, the top from line 0
        let places: Vec<(usize, usize)> = wire.parts.iter().map(|place| (place.part, place.line)).collect();
        assert_eq!(places, [(1, 1), (2, 2), (0, 0)]);
        // the offsets count the word joiners, as the text view does
        let shown: String = wire.runs.iter().map(|(text, _)| text.as_str()).collect();
        let top = wire.parts.iter().find(|place| place.part == 0).unwrap();
        assert_eq!(shown.chars().nth(top.open), Some('('));
        assert_eq!(shown.chars().nth(top.close), Some(')'));
        // a hint is held to its value and a string is one unit: no break opportunity inside either
        assert!(shown.contains("size: \u{2060}15"));
        assert!(shown.contains("\"\u{2060}u\u{2060}t\u{2060}f\u{2060}-\u{2060}8\u{2060}\""));
        // a literal's CRLF shows as a mark, and copies as CRLF
        assert!(shown.contains("\u{21b5}"));
        assert!(wire.plain().contains("{3}\r\nabc"));
    }

    #[test]
    fn wire_folds_a_part_to_its_opening_and_closing_lines() {
        let wire = wire_text(&wire_lines(&sample()), false, &HashSet::from([0]));
        assert_eq!(wire.text(), "(\n  \"MIXED\")");
        assert_eq!(wire.parts.len(), 1);
    }
}
