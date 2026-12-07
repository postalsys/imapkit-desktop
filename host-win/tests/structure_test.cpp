// The Structure editor's rows (src/structure_model.cpp) for every fixture of shell/fixtures/structure: the Outline
// rows built from the sidecar's messageStructure (written as JSON by scripts/win-structure-json.mjs) must give the
// golden <name>.outline.txt, and Wire must lay out every part with its brackets. Run by scripts/win-build.cmd:
// structure_test <folder of the JSON files> <shell/fixtures/structure>
#include "structure_model.h"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>

namespace fs = std::filesystem;

namespace {

std::string Read(const fs::path& file) {
    std::ifstream in(file, std::ios::binary);
    std::stringstream text;
    text << in.rdbuf();
    return text.str();
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "usage: structure_test <json folder> <fixtures folder>\n";
        return 2;
    }
    fs::path jsonDir = argv[1], fixtures = argv[2];
    int checked = 0, failed = 0;
    for (const auto& entry : fs::directory_iterator(fixtures)) {
        if (entry.path().extension() != ".eml") {
            continue;
        }
        std::string name = entry.path().stem().string();
        fs::path data = jsonDir / (name + ".json");
        if (!fs::exists(data)) {
            std::cerr << "FAIL " << name << ": no " << data.string() << "\n";
            failed++;
            continue;
        }
        structure::Model model = structure::Parse(nlohmann::json::parse(Read(data)));
        std::string expected = Read(fixtures / (name + ".outline.txt"));
        std::string got = structure::GoldenText(model);
        checked++;
        if (got != expected) {
            std::cerr << "FAIL " << name << ": the Outline rows differ from the golden file\n--- expected\n" << expected << "--- got\n" << got;
            failed++;
            continue;
        }
        // Wire: every part has a line with its number (its opening bracket) and one where it ends, hints or not
        for (bool hints : {true, false}) {
            std::vector<structure::WireLine> lines = structure::WireLines(model, hints);
            for (size_t i = 0; i < model.parts.size(); i++) {
                bool opens = false, closes = false;
                for (const structure::WireLine& line : lines) {
                    opens = opens || (line.part == static_cast<int>(i) && line.opens);
                    closes = closes || (line.part == static_cast<int>(i) && line.closes);
                }
                if (!opens || !closes) {
                    std::cerr << "FAIL " << name << ": Wire has no " << (opens ? "end" : "start") << " of part " << model.parts[i].number << " (" << model.parts[i].type
                              << ")\n";
                    failed++;
                }
            }
            // the plain text of the lines has the BODYSTRUCTURE's tokens: as many brackets
            std::string plain;
            for (const structure::WireLine& line : lines) {
                plain += structure::PlainText(line);
            }
            auto count = [](const std::string& text, char c) { return std::count(text.begin(), text.end(), c); };
            if (count(plain, '(') != count(plain, ')')) {
                std::cerr << "FAIL " << name << ": Wire's brackets do not pair\n";
                failed++;
            }
        }
    }
    if (checked == 0) {
        std::cerr << "FAIL no fixtures in " << fixtures.string() << "\n";
        return 1;
    }
    if (failed) {
        return 1;
    }
    std::cout << "structure tests passed (" << checked << " fixtures)\n";
    return 0;
}
