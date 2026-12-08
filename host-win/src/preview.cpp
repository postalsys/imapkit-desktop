// WebView2 for message bodies and sources. The documents come from the sidecar with a Content-Security-Policy that
// allows only embedded images; on top of that scripts, dev tools and the context menu are off, every request but
// data: (and http(s) images once the user asked for the pictures of that message) is refused here, navigation is
// cancelled, links open in the default browser (http, https and mailto only) and no window opens
#include "preview.h"

#include <algorithm>

#include <shellapi.h>
#include <shlobj.h>

using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;

namespace {

// NavigateToString takes at most 2 MB
constexpr size_t kMaxDocument = 1900000;

bool StartsWith(const wchar_t* text, const wchar_t* prefix) {
    return text && _wcsnicmp(text, prefix, wcslen(prefix)) == 0;
}

void OpenExternally(const wchar_t* uri) {
    if (StartsWith(uri, L"http://") || StartsWith(uri, L"https://") || StartsWith(uri, L"mailto:")) {
        ShellExecuteW(nullptr, L"open", uri, nullptr, nullptr, SW_SHOWNORMAL);
    }
}

std::wstring UserDataFolder() {
    PWSTR local = nullptr;
    std::wstring folder;
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local))) {
        folder = std::wstring(local) + L"\\ImapKitDesktop\\WebView2";
    }
    CoTaskMemFree(local);
    return folder;
}

// the reader's default look for a document of the sidecar: Segoe UI and margins like the header's, put right after
// the Content-Security-Policy, so the message's own styles come later and win. A document without the policy is
// returned as it is (the policy has to stay the first thing in the head)
std::wstring ReaderDocument(const std::wstring& html, bool dark, bool remoteImages) {
    size_t policy = html.find(L"http-equiv=\"Content-Security-Policy\"");
    size_t end = policy == std::wstring::npos ? std::wstring::npos : html.find(L'>', policy);
    if (end == std::wstring::npos) {
        return html;
    }
    // the source (the sidecar's .src, which takes its font from --mono and --mono-size) in Cascadia Mono at the
    // protocol log's size, 9 points
    // dark: the page on the reading pane's color, so it does not lie a shade darker under the header (a selector
    // stronger than the sidecar's html,body rule, which comes later in the head)
    wchar_t pane[80] = L"";
    if (dark) {
        COLORREF card = look::Color(look::Role::Card);
        swprintf_s(pane, L"html:root,html:root>body{background:#%02x%02x%02x!important}", GetRValue(card), GetGValue(card), GetBValue(card));
    }
    // a picture from the network that is blocked: a box its size (64 by 64 without one) with a 1 pixel edge and its
    // alt text, as on the Mac and Linux. The alt text lies over the broken picture mark Chromium draws, on the page's
    // color
    std::wstring blocked;
    if (!remoteImages) {
        COLORREF card = look::Color(look::Role::Card);
        wchar_t cover[80] = L"";
        swprintf_s(cover, L"background:#%02x%02x%02x;", GetRValue(card), GetGValue(card), GetBValue(card));
        blocked =
            L"img[src^=\"http\"]{display:inline-block;position:relative;box-sizing:border-box;min-width:64px;min-height:64px;"
            L"border:1px solid rgba(128,128,128,.6);overflow:hidden;vertical-align:top}"
            L"img[src^=\"http\"]::before{content:attr(alt);position:absolute;inset:0;padding:4px 3px;font-size:14px;" +
            std::wstring(cover) + L"}";
    }
    return html.substr(0, end + 1) + L"<style>" + std::wstring(pane) + blocked +
           L"html{font-family:\"Segoe UI\",sans-serif;font-size:14px}body{margin:12px 16px}"
           L":root{--mono:\"Cascadia Mono\",Consolas,monospace;--mono-size:12px}</style>" +
           html.substr(end + 1);
}

}  // namespace

Preview::~Preview() {
    *alive_ = false;
    if (parent_ && IsWindow(parent_)) {
        RemovePropW(parent_, L"ImapKitDesktopPreviewLoads");
    }
    if (controller_) {
        controller_->Close();
    }
}

namespace {

// one WebView2 environment for every preview of the app: a second one on the same user data folder can not make
// controllers. The previews that ask while it is being made wait for it
ComPtr<ICoreWebView2Environment> g_environment;
bool g_creating = false;
std::vector<std::function<void(ICoreWebView2Environment*)>> g_waiting;

void WithEnvironment(std::function<void(ICoreWebView2Environment*)> done) {
    if (g_environment) {
        done(g_environment.Get());
        return;
    }
    g_waiting.push_back(std::move(done));
    if (g_creating) {
        return;
    }
    g_creating = true;
    std::wstring folder = UserDataFolder();
    HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(
        nullptr, folder.c_str(), nullptr,
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>([](HRESULT result, ICoreWebView2Environment* environment) {
            g_creating = false;
            if (SUCCEEDED(result)) {
                g_environment = environment;
            }
            auto waiting = std::move(g_waiting);
            g_waiting.clear();
            for (auto& callback : waiting) {
                callback(g_environment.Get());
            }
            return S_OK;
        }).Get());
    if (FAILED(hr)) {
        g_creating = false;
        auto waiting = std::move(g_waiting);
        g_waiting.clear();
        for (auto& callback : waiting) {
            callback(nullptr);
        }
    }
}

}  // namespace

void Preview::Create(HWND parent, std::function<void(const std::wstring&)> onError) {
    parent_ = parent;
    onError_ = std::move(onError);
    std::shared_ptr<bool> alive = alive_;
    WithEnvironment([this, alive](ICoreWebView2Environment* environment) {
        if (!*alive) {
            return;
        }
        if (!environment) {
            onError_(L"The WebView2 runtime is not available, message bodies can not be shown.");
            return;
        }
        environment_ = environment;
        environment->CreateCoreWebView2Controller(
            parent_, Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>([this, alive](HRESULT created, ICoreWebView2Controller* controller) {
                         if (!*alive) {
                             // the pane went away while the WebView2 was made
                             if (controller) {
                                 controller->Close();
                             }
                             return S_OK;
                         }
                         if (FAILED(created) || !controller) {
                             wchar_t code[16];
                             swprintf_s(code, L"%08X", static_cast<unsigned>(created));
                             onError_(L"Creating the WebView2 failed (" + std::wstring(code) + L").");
                             return S_OK;
                         }
                         controller_ = controller;
                         controller_->get_CoreWebView2(&view_);
                         Configure();
                         return S_OK;
                     }).Get());
    });
}

void Preview::Configure() {
    // a DPI the UI test forced: the page drawn at that scale too, not the screen's
    if (UINT forced = look::ForcedDpi()) {
        ComPtr<ICoreWebView2Controller3> scaled;
        if (SUCCEEDED(controller_.As(&scaled))) {
            scaled->put_ShouldDetectMonitorScaleChanges(FALSE);
            scaled->put_RasterizationScale(forced / 96.0);
        }
    }
    ComPtr<ICoreWebView2Settings> settings;
    view_->get_Settings(&settings);
    settings->put_IsScriptEnabled(FALSE);
    settings->put_AreDefaultScriptDialogsEnabled(FALSE);
    settings->put_IsWebMessageEnabled(FALSE);
    settings->put_AreDevToolsEnabled(FALSE);
    settings->put_AreDefaultContextMenusEnabled(FALSE);
    settings->put_IsStatusBarEnabled(FALSE);
    settings->put_IsZoomControlEnabled(TRUE);

    // nothing is loaded from the network, also not what a CSP would let through
    view_->AddWebResourceRequestedFilter(L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL);
    view_->add_WebResourceRequested(
        Callback<ICoreWebView2WebResourceRequestedEventHandler>([this](ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs* args) {
            ComPtr<ICoreWebView2WebResourceRequest> request;
            args->get_Request(&request);
            LPWSTR uri = nullptr;
            request->get_Uri(&uri);
            COREWEBVIEW2_WEB_RESOURCE_CONTEXT context = COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL;
            args->get_ResourceContext(&context);
            // embedded data, and images from the network only when the user asked for them; never anything else
            bool allowed = StartsWith(uri, L"data:") || (remoteImages_ && context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_IMAGE &&
                                                         (StartsWith(uri, L"http://") || StartsWith(uri, L"https://")));
            if (!allowed) {
                ComPtr<ICoreWebView2WebResourceResponse> response;
                environment_->CreateWebResourceResponse(nullptr, 403, L"Blocked", L"", &response);
                args->put_Response(response.Get());
            }
            CoTaskMemFree(uri);
            return S_OK;
        }).Get(),
        nullptr);

    // links open in the browser, the pane only ever shows the documents it is given
    view_->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>([](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) {
                                      LPWSTR uri = nullptr;
                                      args->get_Uri(&uri);
                                      if (!StartsWith(uri, L"data:") && !StartsWith(uri, L"about:")) {
                                          args->put_Cancel(TRUE);
                                          BOOL user = FALSE;
                                          args->get_IsUserInitiated(&user);
                                          if (user) {
                                              OpenExternally(uri);
                                          }
                                      }
                                      CoTaskMemFree(uri);
                                      return S_OK;
                                  }).Get(),
                                  nullptr);
    view_->add_NewWindowRequested(Callback<ICoreWebView2NewWindowRequestedEventHandler>([](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) {
                                      LPWSTR uri = nullptr;
                                      args->get_Uri(&uri);
                                      args->put_Handled(TRUE);
                                      OpenExternally(uri);
                                      CoTaskMemFree(uri);
                                      return S_OK;
                                  }).Get(),
                                  nullptr);
    view_->add_NavigationCompleted(Callback<ICoreWebView2NavigationCompletedEventHandler>([this](ICoreWebView2*, ICoreWebView2NavigationCompletedEventArgs*) {
                                       finished_++;
                                       // for the UI test: how many documents finished loading, on the window the preview lies in
                                       SetPropW(parent_, L"ImapKitDesktopPreviewLoads", reinterpret_cast<HANDLE>(static_cast<INT_PTR>(finished_)));
                                       if (onFinish) {
                                           onFinish();
                                       }
                                       return S_OK;
                                   }).Get(),
                                   nullptr);

    ApplyLook();
    controller_->put_Bounds(bounds_);
    // what the view asked for before the controller was there (an empty reading pane keeps it hidden)
    controller_->put_IsVisible(visible_ && IsWindowVisible(parent_) ? TRUE : FALSE);
    if (hasPending_) {
        hasPending_ = false;
        // moved out first: Show() would clear what it is given
        std::wstring pending = std::move(pending_);
        Show(pending, remoteImages_);
    } else {
        Clear();
    }
}

void Preview::SetLook(bool dark) {
    if (dark != dark_) {
        dark_ = dark;
        ApplyLook();
    }
}

void Preview::ApplyLook() {
    if (!view_ || !controller_) {
        return;
    }
    // the documents pick their look by prefers-color-scheme; the background is theirs (sidecar/src/dark.js)
    ComPtr<ICoreWebView2_13> view13;
    ComPtr<ICoreWebView2Profile> profile;
    if (SUCCEEDED(view_.As(&view13)) && SUCCEEDED(view13->get_Profile(&profile))) {
        profile->put_PreferredColorScheme(dark_ ? COREWEBVIEW2_PREFERRED_COLOR_SCHEME_DARK : COREWEBVIEW2_PREFERRED_COLOR_SCHEME_LIGHT);
    }
    ComPtr<ICoreWebView2Controller2> controller2;
    if (SUCCEEDED(controller_.As(&controller2))) {
        COLORREF card = look::Color(look::Role::Card);
        COREWEBVIEW2_COLOR color = dark_ ? COREWEBVIEW2_COLOR{255, GetRValue(card), GetGValue(card), GetBValue(card)} : COREWEBVIEW2_COLOR{255, 255, 255, 255};
        controller2->put_DefaultBackgroundColor(color);
    }
}

void Preview::Show(const std::wstring& html, bool remoteImages) {
    remoteImages_ = remoteImages;
    if (!view_) {
        pending_ = html;
        hasPending_ = true;
        return;
    }
    if (html.size() > kMaxDocument) {
        view_->NavigateToString(
            L"<!doctype html><html><body style=\"font:14px 'Segoe UI'\"><p>This message is too large to preview. Use <b>Source</b> to see it.</p></body></html>");
        return;
    }
    view_->NavigateToString(ReaderDocument(html, dark_, remoteImages_).c_str());
}

void Preview::Clear() {
    Show(L"<!doctype html><html><head><meta name=\"color-scheme\" content=\"light dark\"></head><body></body></html>");
}

void Preview::SetVisible(bool visible) {
    visible_ = visible;
    if (controller_) {
        controller_->put_IsVisible(visible ? TRUE : FALSE);
    }
}

void Preview::Resize(const RECT& bounds) {
    // never upside down: WebView2 draws a sliver for a rectangle whose bottom is above its top
    bounds_ = {bounds.left, bounds.top, std::max(bounds.left, bounds.right), std::max(bounds.top, bounds.bottom)};
    if (controller_) {
        controller_->put_Bounds(bounds_);
    }
}
