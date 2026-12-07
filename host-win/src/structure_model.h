// The Structure editor's data (docs/structure-view-plan.md): the sidecar's messageStructure read into the parts of
// the Outline and the laid out lines of Wire. The sidecar computes all of it (the tree, the shares, the spoken labels,
// the problems' words, the Wire lines); nothing here draws or knows Win32, so the unit test (tests/structure_test.cpp)
// checks the rows against the golden files of shell/fixtures/structure. Text is UTF-8 here; the editor widens it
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
    std::string level;  // "warning" or "info"
    std::string text;   // its words, with its detail after a colon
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
    std::string filename;
    std::string id;  // the Content-ID with its brackets
    std::string details;
    long long size = -1;   // -1: none (a multipart)
    long long lines = -1;  // -1: none
    std::vector<std::string> fetch;
    std::string command;
    bool hasCommand = false;
    std::vector<EnvelopeField> envelope;
    bool hasEnvelope = false;
    std::vector<Problem> problems;
    std::string wire;  // the part's slice of the BODYSTRUCTURE, what Ctrl+C copies
    bool hasWire = false;
    // the tree: the part it is in (-1 for the top), the parts in it, the index after its last descendant
    int parent = -1;
    std::vector<int> children;
    int end = 0;
    double share = 0;   // of the message's size, for the size bar
    std::string label;  // what screen readers read of its row

    Family family() const;
    bool multipart() const { return type.rfind("multipart/", 0) == 0; }
};

// Wire: a piece of a line and its kind (the sidecar's bracket, space, string, type, number, nil, hint)
enum class Token { Space, Bracket, String, TypeString, Number, Nil, Hint };

struct Piece {
    std::string text;
    Token kind = Token::Space;
    Family family = Family::Multipart;  // the color of a TypeString
};

struct WireLine {
    int indent = 0;  // in levels
    int part = -1;   // the part the line belongs to (the innermost)
    bool opens = false;   // the line of the part's opening bracket: the gutter shows its number
    bool closes = false;  // the part ends on it
    std::vector<Piece> pieces;
};

struct Model {
    std::vector<Part> parts;
    std::vector<WireLine> wireLines;
    std::string bodystructure;
    long long uid = -1;
    long long total = 0;  // the size the bars are scaled to
    int warnings = 0, infos = 0;
};

Family FamilyOf(const std::string& type);
Model Parse(const json& result);

// the golden line of a part (shell/fixtures/structure/README.md) and the whole text of a message, LF after each line
std::string GoldenLine(const Part& part);
std::string GoldenText(const Model& model);

}  // namespace structure
