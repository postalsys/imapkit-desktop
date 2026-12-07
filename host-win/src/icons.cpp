// The Fluent icons of shell/icons (SVG, built into the exe as resources by app.rc) drawn at any size with Direct2D, so
// they are sharp at every DPI. Only their coverage is kept: the parts draw them in the ink of the theme
#include "app.h"

#include <d2d1_3.h>
#include <shlwapi.h>
#include <wincodec.h>
#include <wrl/client.h>

using Microsoft::WRL::ComPtr;

namespace {

// the Fluent designs are 20 by 20
constexpr float kDesignSize = 20.0f;

ID2D1Factory1* Factory() {
    static ComPtr<ID2D1Factory1> factory;
    if (!factory) {
        D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, factory.GetAddressOf());
    }
    return factory.Get();
}

IWICImagingFactory* Wic() {
    static ComPtr<IWICImagingFactory> wic;
    if (!wic) {
        CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(wic.GetAddressOf()));
    }
    return wic.Get();
}

}  // namespace

const look::AlphaMask& CachedIcon(const std::string& name, int size) {
    static std::map<std::pair<std::string, int>, look::AlphaMask> cache;
    auto key = std::make_pair(name, size);
    auto found = cache.find(key);
    if (found == cache.end()) {
        found = cache.emplace(key, IconMask(name.c_str(), size)).first;
    }
    return found->second;
}

look::AlphaMask IconMask(const char* name, int size) {
    look::AlphaMask mask;
    HRSRC resource = FindResourceW(nullptr, Widen(name).c_str(), RT_RCDATA);
    HGLOBAL loaded = resource ? LoadResource(nullptr, resource) : nullptr;
    const void* data = loaded ? LockResource(loaded) : nullptr;
    if (!data || !Factory() || !Wic() || size <= 0) {
        return mask;
    }
    ComPtr<IStream> stream;
    stream.Attach(SHCreateMemStream(static_cast<const BYTE*>(data), SizeofResource(nullptr, resource)));
    ComPtr<IWICBitmap> bitmap;
    ComPtr<ID2D1RenderTarget> target;
    ComPtr<ID2D1DeviceContext5> context;
    ComPtr<ID2D1SvgDocument> document;
    auto properties = D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_DEFAULT,
                                                   D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED));
    auto side = static_cast<UINT>(size);
    if (!stream || FAILED(Wic()->CreateBitmap(side, side, GUID_WICPixelFormat32bppPBGRA, WICBitmapCacheOnLoad, &bitmap)) ||
        FAILED(Factory()->CreateWicBitmapRenderTarget(bitmap.Get(), properties, &target)) || FAILED(target.As(&context)) ||
        FAILED(context->CreateSvgDocument(stream.Get(), D2D1::SizeF(kDesignSize, kDesignSize), &document))) {
        return mask;
    }
    context->BeginDraw();
    context->Clear(D2D1::ColorF(0, 0.0f));
    float scale = static_cast<float>(size) / kDesignSize;
    context->SetTransform(D2D1::Matrix3x2F::Scale(scale, scale));
    context->DrawSvgDocument(document.Get());
    if (FAILED(context->EndDraw())) {
        return mask;
    }
    std::vector<BYTE> pixels(static_cast<size_t>(size) * size * 4);
    if (FAILED(bitmap->CopyPixels(nullptr, side * 4, static_cast<UINT>(pixels.size()), pixels.data()))) {
        return mask;
    }
    mask.size = size;
    mask.alpha.resize(static_cast<size_t>(size) * size);
    for (size_t i = 0; i < mask.alpha.size(); i++) {
        mask.alpha[i] = pixels[i * 4 + 3];
    }
    return mask;
}
