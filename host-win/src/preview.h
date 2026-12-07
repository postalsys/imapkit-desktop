// The message pane: a WebView2 that shows the sidecar's documents (previewHtml, sourceHtml) with scripts off and no
// network access
#pragma once

#include "app.h"

#include <wrl.h>

#include <WebView2.h>

class Preview {
public:
    Preview() = default;
    Preview(const Preview&) = delete;
    Preview& operator=(const Preview&) = delete;
    ~Preview();

    // creates the WebView2 in `parent` (asynchronously), `onError` gets a message when that fails
    void Create(HWND parent, std::function<void(const std::wstring&)> onError);
    // remoteImages lets images from the network load, for this document only
    void Show(const std::wstring& html, bool remoteImages = false);
    void Clear();
    void Resize(const RECT& bounds);
    // WebView2 stops drawing while its window is hidden, the page tells it when it is on screen again
    void SetVisible(bool visible);
    // the documents' look: dark, or light (also when messages show as sent); the background under them in it, so
    // nothing flashes white
    void SetLook(bool dark);
    // documents that finished loading
    int finished() const { return finished_; }
    std::function<void()> onFinish;

private:
    void Configure();
    void ApplyLook();

    HWND parent_ = nullptr;
    RECT bounds_ = {};
    bool visible_ = true;
    // a document given before the WebView2 was ready
    std::wstring pending_;
    bool hasPending_ = false;
    bool remoteImages_ = false;
    bool dark_ = false;
    int finished_ = 0;
    std::function<void(const std::wstring&)> onError_;
    // the WebView2 lives on after this object when its creation completes late: the callbacks check this
    std::shared_ptr<bool> alive_ = std::make_shared<bool>(true);
    Microsoft::WRL::ComPtr<ICoreWebView2Environment> environment_;
    Microsoft::WRL::ComPtr<ICoreWebView2Controller> controller_;
    Microsoft::WRL::ComPtr<ICoreWebView2> view_;
};
