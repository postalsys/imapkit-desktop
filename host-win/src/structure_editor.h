// Messages > Structure (docs/structure-view-plan.md): one editor with two modes over the parts of a message, Outline
// (a row per part) and Wire (the BODYSTRUCTURE pretty-printed), the header fields as a third tab, and the inspector of
// the selected part under them (its FETCH names, the ready command, its content Raw or Decoded, its problems). A
// window of its own in the reading pane: messages.cpp places it and gives it the sidecar's messageStructure
#pragma once

#include "app.h"
#include "structure_model.h"

#include <functional>
#include <memory>

class StructureEditor {
public:
    StructureEditor();
    ~StructureEditor();
    StructureEditor(const StructureEditor&) = delete;
    StructureEditor& operator=(const StructureEditor&) = delete;

    void Create(HWND parent, const Fonts& fonts);
    void SetFonts(const Fonts& fonts);
    HWND hwnd() const;
    // where it lies in its parent, and whether it shows
    void Place(const RECT& box, bool shown);
    // the message's structure (the sidecar's messageStructure) and where the message is, for messagePart
    void SetData(const json& result, const std::string& path, const std::string& account, bool outbox);
    void Clear();
    // the colors changed (View > Appearance)
    void ThemeChanged();
    void Focus();
    // the part chosen as an attachment in Message (its file name and type): selected here
    void SelectFile(const std::wstring& filename, const std::wstring& type);
    // the selected part changed: messages.cpp highlights its attachment
    std::function<void(const structure::Part*)> onSelect;
    // a key the main window would take as a shortcut (Ctrl+1, Ctrl+2) while the editor has the keyboard: the editor
    // takes it (Outline, Wire); true when taken
    bool TakeKey(const MSG& msg);

    struct Impl;

private:
    std::unique_ptr<Impl> impl_;
};
