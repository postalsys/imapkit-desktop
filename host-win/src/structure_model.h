// The Structure editor's data (docs/structure-view-plan.md): the parts of the sidecar's messageStructure as rows of
// the Outline, and its BODYSTRUCTURE `list` laid out as the lines of Wire. Nothing here draws or knows Win32, so the
// unit test (tests/structure_test.cpp) checks the rows against the golden files of shell/fixtures/structure. Text is
// UTF-8 here; the editor widens it to draw
#pragma once

#include <nlohmann/json.hpp>

#include <string>
#include <vector>

namespace structure {

using json = nlohmann::json;

// the color family of a media type (gen::structure_colors)
enum class Family { Text, Image, AudioVideo, Application, Message, Multipart };

struct Problem {
    std::string id;
    std::string level;  // "info" or "warning"
    std::string detail;
};

struct EnvelopeField {
    std::string label;
    std::string value;
    bool nil = true;
};

struct Part {
    std::string number;   // the section number, "" for the multipart body of a message
    std::string section;  // what messagePart and the command take
    int depth = 0;
    std::string type;
    std::string encoding;
    std::string disposition;
    std::string filename;
    std::string id;  // the Content-ID with its brackets
    std::string details;
    long long size = -1;   // -1: none (a multipart)
    long long lines = -1;  // -1: none
    std::vector<std::string> fetch;
    std::string command;
    bool hasCommand = false;
    std::vector<std::string> cids;
    std::vector<EnvelopeField> envelope;
    bool hasEnvelope = false;
    std::vector<Problem> problems;
    std::vector<int> listPath;
    std::string wire;
    bool hasWire = false;
    // the tree: the part this one is in (-1 for the top) and the parts in it
    int parent = -1;
    std::vector<int> children;

    Family family() const;
    bool multipart() const { return type.rfind("multipart/", 0) == 0; }
};

struct Model {
    std::vector<Part> parts;
    std::string bodystructure;
    json list;
    // the size of the message as its parts add up (the leaves), what the size bars are scaled to
    long long total = 0;
    long long uid = -1;
};

Family FamilyOf(const std::string& type);
Model Parse(const json& result);

// the golden line of a part (shell/fixtures/structure/README.md) and the whole text of a message, LF after each line
std::string GoldenLine(const Part& part);
std::string GoldenText(const Model& model);

// what screen readers read of a part: "1.2.2, image/png, inline, logo.png, 12 bytes, base64", then its problems in
// `problemWords` (id to words)
std::string Spoken(const Part& part, const std::vector<std::pair<std::string, std::string>>& problemWords);

// the problems of a message by level, for the count in the editor bar ("2 warnings, 1 info")
void CountProblems(const Model& model, int& warnings, int& infos);

// ---- Wire ----

enum class Token { Space, Bracket, String, TypeString, Number, Nil, Hint };

struct Piece {
    std::string text;
    Token kind = Token::Space;
    Family family = Family::Multipart;  // the color of a TypeString
    // the part a bracket opens or closes (the brackets highlighted around the selection), else -1
    int bracketOf = -1;
};

struct WireLine {
    int indent = 0;  // in levels
    std::vector<Piece> pieces;
    int part = -1;       // the part the line belongs to (the innermost)
    bool opens = false;  // the line of the part's opening bracket: the gutter shows its number
    bool closes = false;  // the part ends on it: the faint end rule
};

// the BODYSTRUCTURE pretty-printed: one block per part, the parts of a multipart one level in; `hints` adds the names
// of the positional fields (size: 15) as Hint pieces, which copy never includes
std::vector<WireLine> WireLines(const Model& model, bool hints);
// a line's text without its hints
std::string PlainText(const WireLine& line);

}  // namespace structure
