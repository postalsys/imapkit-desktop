// The Structure editor's data: the sidecar's parts as Outline rows and its BODYSTRUCTURE list as Wire lines (see
// structure_model.h)
#include "structure_model.h"

#include <algorithm>
#include <map>

namespace structure {

namespace {

std::string Text(const json& value, const char* key) {
    return value.is_object() && value.contains(key) && value[key].is_string() ? value[key].get<std::string>() : std::string();
}

long long Number(const json& value, const char* key) {
    return value.is_object() && value.contains(key) && value[key].is_number_integer() ? value[key].get<long long>() : -1;
}

std::string Lower(std::string text) {
    std::transform(text.begin(), text.end(), text.begin(), [](char c) { return static_cast<char>(tolower(static_cast<unsigned char>(c))); });
    return text;
}

// a string as the wire quotes it
std::string Quoted(const std::string& text) {
    std::string out = "\"";
    for (char c : text) {
        if (c == '"' || c == '\\') {
            out += '\\';
        }
        out += c;
    }
    return out + "\"";
}

}  // namespace

Family FamilyOf(const std::string& type) {
    std::string top = Lower(type.substr(0, type.find('/')));
    if (top == "text") {
        return Family::Text;
    }
    if (top == "image") {
        return Family::Image;
    }
    if (top == "audio" || top == "video") {
        return Family::AudioVideo;
    }
    if (top == "message") {
        return Family::Message;
    }
    if (top == "multipart") {
        return Family::Multipart;
    }
    return Family::Application;
}

Family Part::family() const {
    return FamilyOf(type);
}

Model Parse(const json& result) {
    Model model;
    if (!result.is_object()) {
        return model;
    }
    model.bodystructure = Text(result, "bodystructure");
    model.list = result.value("list", json());
    model.uid = Number(result, "uid");
    std::vector<int> open;  // the last part seen at each depth
    for (const json& item : result.value("flat", json::array())) {
        Part part;
        part.number = Text(item, "part");
        part.section = Text(item, "section");
        part.depth = item.value("depth", 0);
        part.type = Text(item, "type");
        part.encoding = Text(item, "encoding");
        part.disposition = Text(item, "disposition");
        part.filename = Text(item, "filename");
        part.id = Text(item, "id");
        part.details = Text(item, "details");
        part.size = Number(item, "size");
        part.lines = Number(item, "lines");
        for (const json& name : item.value("fetch", json::array())) {
            if (name.is_string()) {
                part.fetch.push_back(name.get<std::string>());
            }
        }
        part.hasCommand = item.contains("command") && item["command"].is_string();
        part.command = Text(item, "command");
        for (const json& cid : item.value("cids", json::array())) {
            if (cid.is_string()) {
                part.cids.push_back(cid.get<std::string>());
            }
        }
        if (item.contains("envelope") && item["envelope"].is_array()) {
            part.hasEnvelope = true;
            for (const json& field : item["envelope"]) {
                EnvelopeField entry;
                entry.label = Text(field, "label");
                entry.nil = !field.contains("value") || !field["value"].is_string();
                entry.value = Text(field, "value");
                part.envelope.push_back(entry);
            }
        }
        for (const json& problem : item.value("problems", json::array())) {
            part.problems.push_back({Text(problem, "id"), Text(problem, "level"), Text(problem, "detail")});
        }
        for (const json& index : item.value("listPath", json::array())) {
            if (index.is_number_integer()) {
                part.listPath.push_back(index.get<int>());
            }
        }
        part.hasWire = item.contains("wire") && item["wire"].is_string();
        part.wire = Text(item, "wire");
        int index = static_cast<int>(model.parts.size());
        if (part.depth > 0 && static_cast<size_t>(part.depth) <= open.size()) {
            part.parent = open[static_cast<size_t>(part.depth) - 1];
            model.parts[static_cast<size_t>(part.parent)].children.push_back(index);
        }
        open.resize(static_cast<size_t>(part.depth) + 1);
        open[static_cast<size_t>(part.depth)] = index;
        if (part.size > 0 && part.children.empty() && !part.multipart() && part.type != "message/rfc822") {
            model.total += part.size;
        }
        model.parts.push_back(std::move(part));
    }
    // an embedded message is counted by its parts, unless it has none
    for (const Part& part : model.parts) {
        if (part.type == "message/rfc822" && part.size > 0) {
            bool counted = false;
            for (int child : part.children) {
                counted = counted || model.parts[static_cast<size_t>(child)].size > 0 || !model.parts[static_cast<size_t>(child)].children.empty();
            }
            if (!counted) {
                model.total += part.size;
            }
        }
    }
    return model;
}

std::string GoldenLine(const Part& part) {
    auto field = [](const std::string& text) { return text.empty() ? std::string("-") : text; };
    auto number = [](long long value) { return value < 0 ? std::string("-") : std::to_string(value); };
    std::string problems;
    for (const Problem& problem : part.problems) {
        problems += (problems.empty() ? "" : ",") + problem.id;
    }
    return field(part.number) + " | " + std::to_string(part.depth) + " | " + field(part.type) + " | " + field(part.encoding) + " | " + number(part.size) + " | " +
           number(part.lines) + " | " + field(part.details) + " | " + field(problems);
}

std::string GoldenText(const Model& model) {
    std::string text;
    for (const Part& part : model.parts) {
        text += GoldenLine(part) + "\n";
    }
    return text;
}

std::string Spoken(const Part& part, const std::vector<std::pair<std::string, std::string>>& problemWords) {
    std::vector<std::string> pieces;
    pieces.push_back(part.number.empty() ? "message body" : part.number);
    pieces.push_back(part.type);
    if (!part.disposition.empty()) {
        pieces.push_back(part.disposition);
    }
    if (!part.filename.empty()) {
        pieces.push_back(part.filename);
    }
    if (part.size >= 0) {
        pieces.push_back(std::to_string(part.size) + (part.size == 1 ? " byte" : " bytes"));
    }
    if (!part.encoding.empty()) {
        pieces.push_back(part.encoding);
    }
    for (const Problem& problem : part.problems) {
        std::string words = problem.id;
        for (const auto& [id, text] : problemWords) {
            if (id == problem.id) {
                words = text;
            }
        }
        pieces.push_back(problem.detail.empty() ? words : words + " " + problem.detail);
    }
    std::string text;
    for (const std::string& piece : pieces) {
        text += (text.empty() ? "" : ", ") + piece;
    }
    return text;
}

void CountProblems(const Model& model, int& warnings, int& infos) {
    warnings = infos = 0;
    for (const Part& part : model.parts) {
        for (const Problem& problem : part.problems) {
            (problem.level == "warning" ? warnings : infos)++;
        }
    }
}

// ---- Wire ----

namespace {

struct Layout {
    const Model& model;
    bool hints;
    std::map<std::vector<int>, int> partAt;  // listPath to part
    std::vector<WireLine> lines;

    int PartAt(const std::vector<int>& path) const {
        auto found = partAt.find(path);
        return found == partAt.end() ? -1 : found->second;
    }

    // a piece, a space before it unless it follows an opening bracket
    static void Add(WireLine& line, const std::string& text, Token kind, Family family = Family::Multipart, int bracketOf = -1) {
        if (!line.pieces.empty() && line.pieces.back().text != "(") {
            line.pieces.push_back({" ", Token::Space});
        }
        line.pieces.push_back({text, kind, family, bracketOf});
    }

    // a value of the list: a string, a number, NIL or a list in brackets
    void Value(WireLine& line, const json& value, Token stringKind = Token::String, Family family = Family::Multipart) {
        if (value.is_null()) {
            Add(line, "NIL", Token::Nil);
        } else if (value.is_number()) {
            Add(line, value.dump(), Token::Number);
        } else if (value.is_string()) {
            Add(line, Quoted(value.get<std::string>()), stringKind, family);
        } else if (value.is_array()) {
            Add(line, "(", Token::Bracket);
            for (const json& item : value) {
                Value(line, item);
            }
            line.pieces.push_back({")", Token::Bracket});
        }
    }

    void Field(WireLine& line, const char* hint, const json& value) {
        if (hints && hint) {
            Add(line, std::string(hint) + ":", Token::Hint);
        }
        Value(line, value);
    }

    void Render(const json& node, std::vector<int> path, int indent) {
        int part = PartAt(path);
        if (!node.is_array() || node.empty()) {
            return;
        }
        if (node[0].is_array()) {
            // a multipart: its opening bracket, its parts one level in, then its subtype and the rest
            WireLine open;
            open.indent = indent;
            open.part = part;
            open.opens = true;
            Add(open, "(", Token::Bracket, Family::Multipart, part);
            lines.push_back(open);
            size_t i = 0;
            for (; i < node.size() && node[i].is_array(); i++) {
                std::vector<int> child = path;
                child.push_back(static_cast<int>(i));
                Render(node[i], child, indent + 1);
            }
            WireLine tail;
            tail.indent = indent + 1;
            tail.part = part;
            tail.closes = true;
            const char* params = i + 1 < node.size() && node[i + 1].is_null() ? "params" : nullptr;
            const char* names[] = {nullptr, params, "disposition", "language", "location"};
            for (size_t k = i; k < node.size(); k++) {
                size_t position = k - i;
                if (position == 0) {
                    Value(tail, node[k], Token::TypeString, Family::Multipart);
                } else {
                    Field(tail, position < std::size(names) ? names[position] : nullptr, node[k]);
                }
            }
            tail.pieces.push_back({")", Token::Bracket, Family::Multipart, part});
            lines.push_back(tail);
            return;
        }
        std::string type = node.size() > 1 && node[0].is_string() && node[1].is_string() ? Lower(node[0].get<std::string>() + "/" + node[1].get<std::string>()) : "";
        Family family = FamilyOf(type);
        bool message = type == "message/rfc822" && node.size() > 8 && node[8].is_array();
        bool text = family == Family::Text;
        // the names of the positional fields after the size (RFC 3501 body-type-*, body-ext-1part)
        std::vector<const char*> after;
        if (message) {
            after = {"envelope", "body", "lines", "md5", "disposition", "language", "location"};
        } else if (text) {
            after = {"lines", "md5", "disposition", "language", "location"};
        } else {
            after = {"md5", "disposition", "language", "location"};
        }
        // the parameters are named only when NIL, so every positional NIL has its name
        const char* params = node.size() > 2 && node[2].is_null() ? "params" : nullptr;
        const char* first[] = {nullptr, nullptr, params, "id", "description", "encoding", "size"};
        WireLine line;
        line.indent = indent;
        line.part = part;
        line.opens = true;
        Add(line, "(", Token::Bracket, family, part);
        for (size_t k = 0; k < node.size() && k < 7; k++) {
            if (k < 2) {
                Value(line, node[k], Token::TypeString, family);
            } else {
                Field(line, first[k], node[k]);
            }
        }
        if (!message) {
            for (size_t k = 7; k < node.size(); k++) {
                Field(line, k - 7 < after.size() ? after[k - 7] : nullptr, node[k]);
            }
            line.pieces.push_back({")", Token::Bracket, family, part});
            line.closes = true;
            lines.push_back(line);
            return;
        }
        // an embedded message: its envelope on a line of its own, its body one level in, then the rest
        lines.push_back(line);
        WireLine envelope;
        envelope.indent = indent + 1;
        envelope.part = part;
        Field(envelope, "envelope", node[7]);
        lines.push_back(envelope);
        std::vector<int> body = path;
        body.push_back(8);
        if (hints) {
            WireLine label;
            label.indent = indent + 1;
            label.part = part;
            Add(label, "body:", Token::Hint);
            lines.push_back(label);
        }
        Render(node[8], body, indent + 1);
        WireLine tail;
        tail.indent = indent + 1;
        tail.part = part;
        tail.closes = true;
        for (size_t k = 9; k < node.size(); k++) {
            Field(tail, k - 7 < after.size() ? after[k - 7] : nullptr, node[k]);
        }
        tail.pieces.push_back({")", Token::Bracket, family, part});
        lines.push_back(tail);
    }
};

}  // namespace

std::vector<WireLine> WireLines(const Model& model, bool hints) {
    Layout layout{model, hints, {}, {}};
    for (size_t i = 0; i < model.parts.size(); i++) {
        layout.partAt[model.parts[i].listPath] = static_cast<int>(i);
    }
    layout.Render(model.list, {}, 0);
    return layout.lines;
}

std::string PlainText(const WireLine& line) {
    std::string text;
    for (const Piece& piece : line.pieces) {
        if (piece.kind == Token::Hint) {
            continue;
        }
        if (piece.kind == Token::Space && (text.empty() || text.back() == ' ' || text.back() == '(')) {
            continue;
        }
        text += piece.text;
    }
    return text;
}

}  // namespace structure
