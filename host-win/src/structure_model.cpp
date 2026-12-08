// The Structure editor's data: the sidecar's messageStructure as Outline parts and Wire lines (see structure_model.h)
#include "structure_model.h"

#include <algorithm>

namespace structure {

namespace {

std::string Text(const json& value, const char* key) {
    return value.is_object() && value.contains(key) && value[key].is_string() ? value[key].get<std::string>() : std::string();
}

long long Number(const json& value, const char* key) {
    return value.is_object() && value.contains(key) && value[key].is_number_integer() ? value[key].get<long long>() : -1;
}

// a family by its [colors.structure] key, as the sidecar names it on a type piece
Family FamilyByKey(const std::string& key) {
    if (key == "text") {
        return Family::Text;
    }
    if (key == "image") {
        return Family::Image;
    }
    if (key == "audio_video") {
        return Family::AudioVideo;
    }
    if (key == "message") {
        return Family::Message;
    }
    if (key == "multipart") {
        return Family::Multipart;
    }
    return Family::Application;
}

Token TokenOf(const std::string& kind) {
    if (kind == "bracket") {
        return Token::Bracket;
    }
    if (kind == "string") {
        return Token::String;
    }
    if (kind == "type") {
        return Token::TypeString;
    }
    if (kind == "number") {
        return Token::Number;
    }
    if (kind == "nil") {
        return Token::Nil;
    }
    if (kind == "hint") {
        return Token::Hint;
    }
    return Token::Space;
}

}  // namespace

Family FamilyOf(const std::string& type) {
    std::string top = type.substr(0, type.find('/'));
    for (char& c : top) {
        c = static_cast<char>(tolower(static_cast<unsigned char>(c)));
    }
    return FamilyByKey(top == "audio" || top == "video" ? "audio_video" : top);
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
    model.uid = Number(result, "uid");
    model.total = std::max(0LL, Number(result, "totalSize"));
    if (result.contains("problemCounts") && result["problemCounts"].is_object()) {
        model.warnings = result["problemCounts"].value("warning", 0);
        model.infos = result["problemCounts"].value("info", 0);
    }
    for (const json& item : result.value("flat", json::array())) {
        Part part;
        part.number = Text(item, "part");
        part.section = Text(item, "section");
        part.depth = item.value("depth", 0);
        part.type = Text(item, "type");
        part.encoding = Text(item, "encoding");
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
        if (item.contains("envelope") && item["envelope"].is_array()) {
            part.hasEnvelope = true;
            for (const json& field : item["envelope"]) {
                bool nil = !field.contains("value") || !field["value"].is_string();
                part.envelope.push_back({Text(field, "label"), Text(field, "value"), nil});
            }
        }
        for (const json& problem : item.value("problems", json::array())) {
            part.problems.push_back({Text(problem, "id"), Text(problem, "level"), Text(problem, "text")});
        }
        part.hasWire = item.contains("wire") && item["wire"].is_string();
        part.wire = Text(item, "wire");
        part.parent = item.contains("parent") && item["parent"].is_number_integer() ? item["parent"].get<int>() : -1;
        for (const json& child : item.value("children", json::array())) {
            if (child.is_number_integer()) {
                part.children.push_back(child.get<int>());
            }
        }
        part.end = item.value("end", static_cast<int>(model.parts.size()) + 1);
        part.share = item.value("share", 0.0);
        part.label = Text(item, "label");
        model.parts.push_back(std::move(part));
    }
    for (const json& item : result.value("wireLines", json::array())) {
        WireLine line;
        line.indent = item.value("indent", 0);
        line.part = item.contains("part") && item["part"].is_number_integer() ? item["part"].get<int>() : -1;
        line.opens = item.value("opens", false);
        line.closes = item.value("closes", false);
        for (const json& piece : item.value("pieces", json::array())) {
            Token kind = TokenOf(Text(piece, "kind"));
            line.pieces.push_back({Text(piece, "text"), kind, kind == Token::TypeString ? FamilyByKey(Text(piece, "family")) : Family::Multipart});
        }
        model.wireLines.push_back(std::move(line));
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
    return field(part.number) + " | " + std::to_string(part.depth) + " | " + field(part.type) + " | " + field(part.encoding) + " | " + number(part.size) +
           " | " + number(part.lines) + " | " + field(part.details) + " | " + field(problems);
}

std::string GoldenText(const Model& model) {
    std::string text;
    for (const Part& part : model.parts) {
        text += GoldenLine(part) + "\n";
    }
    return text;
}

}  // namespace structure
