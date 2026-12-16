#define COBJMACROS
#include "win32_api.h"
#include <initguid.h>
#include <d2d1.h>
#include <dwrite.h>
#include <wincodec.h>
#include <limits.h>
#include "../platform.h"

// Child IDs and cursor resource IDs are integers in pointer-shaped Win32
// parameters. They need not satisfy Zig's pointer alignment checks.
HWND win_create_child(HWND parent, LPCWSTR class_name, LPCWSTR label,
                      DWORD extended, DWORD style, UINT_PTR id) {
    return CreateWindowExW(extended, class_name, label, WS_CHILD | WS_VISIBLE | style,
                           0, 0, 0, 0, parent, (HMENU)id, GetModuleHandleW(NULL), NULL);
}

HCURSOR win_cursor(bool interactive) {
    return LoadCursorW(NULL, MAKEINTRESOURCEW(interactive ? 32649 : 32512));
}

static ID2D1Factory *factory;
static IDWriteFactory *text_factory;
static IWICImagingFactory *image_factory;
static ID2D1HwndRenderTarget *target;
static ID2D1SolidColorBrush *brush;

bool win_graphics_start(void) {
    HRESULT hr = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    if (FAILED(hr)) return false;
    hr = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, &IID_ID2D1Factory, NULL, (void **)&factory);
    if (SUCCEEDED(hr))
        hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, &IID_IDWriteFactory, (IUnknown **)&text_factory);
    if (SUCCEEDED(hr))
        hr = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER,
                              &IID_IWICImagingFactory, (void **)&image_factory);
    if (SUCCEEDED(hr)) return true;
    if (text_factory) IDWriteFactory_Release(text_factory);
    if (factory) ID2D1Factory_Release(factory);
    CoUninitialize();
    return false;
}

static void ReleaseTarget(void) {
    if (brush) ID2D1SolidColorBrush_Release(brush);
    if (target) ID2D1HwndRenderTarget_Release(target);
    brush = NULL;
    target = NULL;
}

void win_graphics_stop(void) {
    ReleaseTarget();
    IWICImagingFactory_Release(image_factory);
    IDWriteFactory_Release(text_factory);
    ID2D1Factory_Release(factory);
    CoUninitialize();
}

static D2D1_COLOR_F Color(uint32_t rgb) {
    return (D2D1_COLOR_F){
        ((rgb >> 16) & 255) / 255.0f, ((rgb >> 8) & 255) / 255.0f,
        (rgb & 255) / 255.0f, (rgb >> 24) / 255.0f,
    };
}

static D2D1_RECT_F NativeRect(StardustRect rect) {
    return (D2D1_RECT_F){ rect.x, rect.y, rect.x + rect.width, rect.y + rect.height };
}

static IDWriteTextLayout *MakeText(const char *text, size_t len, StardustFont style) {
    WCHAR wide[512];
    if (len > INT_MAX) return NULL;
    int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, (int)len, wide, 512);
    if (!length) return NULL;
    IDWriteTextFormat *format = NULL;
    const WCHAR *family = style.family == STARDUST_SERIF ? L"Times New Roman" :
                           style.family == STARDUST_MONOSPACE ? L"Consolas" : L"Segoe UI";
    HRESULT hr = IDWriteFactory_CreateTextFormat(text_factory, family, NULL,
        style.bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
        style.italic ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL,
        DWRITE_FONT_STRETCH_NORMAL, style.size, L"", &format);
    if (FAILED(hr)) return NULL;
    IDWriteTextFormat_SetWordWrapping(format, DWRITE_WORD_WRAPPING_NO_WRAP);
    IDWriteTextLayout *layout = NULL;
    hr = IDWriteFactory_CreateTextLayout(text_factory, wide, (UINT32)length, format, 32768, 1024, &layout);
    IDWriteTextFormat_Release(format);
    return SUCCEEDED(hr) ? layout : NULL;
}

float platform_measure(const char *text, size_t len, StardustFont style) {
    IDWriteTextLayout *layout = MakeText(text, len, style);
    if (!layout) return 0;
    DWRITE_TEXT_METRICS metrics;
    HRESULT hr = IDWriteTextLayout_GetMetrics(layout, &metrics);
    IDWriteTextLayout_Release(layout);
    return SUCCEEDED(hr) ? metrics.widthIncludingTrailingWhitespace : 0;
}

void platform_text(void *canvas, StardustRect rect, const char *text, size_t length, StardustFont style, uint32_t color) {
    IDWriteTextLayout *layout = MakeText(text, length, style);
    if (!layout) return;
    const D2D1_POINT_2F point = { rect.x, rect.y };
    const D2D1_COLOR_F tint = Color(color);
    ID2D1SolidColorBrush_SetColor(brush, &tint);
    ID2D1RenderTarget_DrawTextLayout((ID2D1RenderTarget *)canvas, point, layout,
                                     (ID2D1Brush *)brush, D2D1_DRAW_TEXT_OPTIONS_NONE);
    IDWriteTextLayout_Release(layout);
}

void platform_push_clip(void *canvas, StardustRect rect) {
    ID2D1RenderTarget *surface = canvas;
    const D2D1_RECT_F box = NativeRect(rect);
    ID2D1RenderTarget_PushAxisAlignedClip(surface, &box, D2D1_ANTIALIAS_MODE_ALIASED);
}

void platform_pop_clip(void *canvas) {
    ID2D1RenderTarget *surface = canvas;
    ID2D1RenderTarget_PopAxisAlignedClip(surface);
}

void platform_fill(void *canvas, StardustRect rect, uint32_t color) {
    const D2D1_RECT_F box = NativeRect(rect);
    const D2D1_COLOR_F tint = Color(color);
    ID2D1SolidColorBrush_SetColor(brush, &tint);
    ID2D1RenderTarget_FillRectangle((ID2D1RenderTarget *)canvas, &box, (ID2D1Brush *)brush);
}

void platform_path(void *canvas, StardustRect rect, const StardustSegment *segments, size_t count, uint32_t fill) {
    ID2D1RenderTarget *surface = canvas;
    ID2D1PathGeometry *geometry = NULL;
    ID2D1GeometrySink *sink = NULL;
    if (FAILED(ID2D1Factory_CreatePathGeometry(factory, &geometry))) return;
    if (FAILED(ID2D1PathGeometry_Open(geometry, &sink))) {
        ID2D1PathGeometry_Release(geometry);
        return;
    }
    ID2D1GeometrySink_SetFillMode(sink, D2D1_FILL_MODE_WINDING);
    bool open = false;
    D2D1_POINT_2F current = { rect.x, rect.y };
    for (size_t i = 0; i < count; ++i) {
        const StardustSegment s = segments[i];
        const D2D1_POINT_2F to = { rect.x + s.x, rect.y + s.y };
        if (s.kind == STARDUST_MOVE || s.kind == STARDUST_CLOSE) {
            if (open) ID2D1GeometrySink_EndFigure(sink, D2D1_FIGURE_END_CLOSED);
            open = false;
        } else {
            if (!open) ID2D1GeometrySink_BeginFigure(sink, current, D2D1_FIGURE_BEGIN_FILLED);
            open = true;
            if (s.kind == STARDUST_CUBIC) {
                const D2D1_BEZIER_SEGMENT curve = { {rect.x + s.x1, rect.y + s.y1}, {rect.x + s.x2, rect.y + s.y2}, to };
                ID2D1GeometrySink_AddBezier(sink, &curve);
            } else ID2D1GeometrySink_AddLine(sink, to);
        }
        current = to;
    }
    if (open) ID2D1GeometrySink_EndFigure(sink, D2D1_FIGURE_END_CLOSED);
    if (SUCCEEDED(ID2D1GeometrySink_Close(sink))) {
        const D2D1_RECT_F clip = NativeRect(rect);
        const D2D1_COLOR_F color = Color(fill);
        ID2D1SolidColorBrush_SetColor(brush, &color);
        ID2D1RenderTarget_PushAxisAlignedClip(surface, &clip, D2D1_ANTIALIAS_MODE_ALIASED);
        ID2D1RenderTarget_FillGeometry(surface, (ID2D1Geometry *)geometry, (ID2D1Brush *)brush, NULL);
        ID2D1RenderTarget_PopAxisAlignedClip(surface);
    }
    ID2D1GeometrySink_Release(sink);
    ID2D1PathGeometry_Release(geometry);
}

void platform_box(void *canvas, StardustRect rect, uint32_t background, uint32_t border, float thickness, float radius) {
    if (rect.width <= 0 || rect.height <= 0) return;
    if (radius == 0 && thickness == 0) {
        platform_fill(canvas, rect, background);
        return;
    }
    ID2D1RenderTarget *surface = canvas;
    const float limit = (rect.width < rect.height ? rect.width : rect.height) / 2;
    const float stroke = thickness < limit ? thickness : limit;
    float corner = (radius < limit ? radius : limit) - stroke / 2;
    if (corner < 0) corner = 0;
    rect.x += stroke / 2; rect.y += stroke / 2;
    rect.width -= stroke; rect.height -= stroke;
    D2D1_ROUNDED_RECT box = { NativeRect(rect), corner, corner };
    if (background) {
        D2D1_COLOR_F fill = Color(background);
        ID2D1SolidColorBrush_SetColor(brush, &fill);
        ID2D1RenderTarget_FillRoundedRectangle(surface, &box, (ID2D1Brush *)brush);
    }
    if (stroke > 0) {
        D2D1_COLOR_F line = Color(border);
        ID2D1SolidColorBrush_SetColor(brush, &line);
        ID2D1RenderTarget_DrawRoundedRectangle(surface, &box, (ID2D1Brush *)brush, stroke, NULL);
    }
}

void *platform_image_open(const uint8_t *bytes, size_t length, float *width, float *height) {
    if (length > UINT_MAX) return NULL;
    IWICStream *stream = NULL;
    IWICBitmapDecoder *decoder = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICFormatConverter *converter = NULL;
    IWICBitmap *image = NULL;
    UINT w = 0, h = 0;

    HRESULT hr = IWICImagingFactory_CreateStream(image_factory, &stream);
    if (SUCCEEDED(hr)) hr = IWICStream_InitializeFromMemory(stream, (BYTE *)bytes, (DWORD)length);
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateDecoderFromStream(image_factory, (IStream *)stream,
                                NULL, WICDecodeMetadataCacheOnDemand, &decoder);
    if (SUCCEEDED(hr)) hr = IWICBitmapDecoder_GetFrame(decoder, 0, &frame);
    if (SUCCEEDED(hr)) hr = IWICBitmapFrameDecode_GetSize(frame, &w, &h);
    if (SUCCEEDED(hr) && (w == 0 || h == 0 || w > 4096 || h > 4096)) hr = E_FAIL;
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateFormatConverter(image_factory, &converter);
    if (SUCCEEDED(hr)) hr = IWICFormatConverter_Initialize(converter, (IWICBitmapSource *)frame,
                                &GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, NULL, 0,
                                WICBitmapPaletteTypeCustom);
    if (SUCCEEDED(hr)) hr = IWICImagingFactory_CreateBitmapFromSource(image_factory, (IWICBitmapSource *)converter,
                                WICBitmapCacheOnLoad, &image);
    if (converter) IWICFormatConverter_Release(converter);
    if (frame) IWICBitmapFrameDecode_Release(frame);
    if (decoder) IWICBitmapDecoder_Release(decoder);
    if (stream) IWICStream_Release(stream);
    if (FAILED(hr)) return NULL;
    *width = (float)w;
    *height = (float)h;
    return image;
}

void platform_image_close(void *image) {
    IWICBitmap_Release((IWICBitmap *)image);
}

void platform_image_draw(void *canvas, StardustRect rect, void *image) {
    ID2D1RenderTarget *surface = canvas;
    ID2D1Bitmap *bitmap = NULL;
    if (FAILED(ID2D1RenderTarget_CreateBitmapFromWicBitmap(surface, (IWICBitmapSource *)image, NULL, &bitmap))) return;
    const D2D1_RECT_F destination = NativeRect(rect);
    ID2D1RenderTarget_DrawBitmap(surface, bitmap, &destination, 1, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, NULL);
    ID2D1Bitmap_Release(bitmap);
}

void win_paint(HWND window, float left, float top) {
    RECT rect;
    if (!GetClientRect(window, &rect) || rect.right <= 0 || rect.bottom <= 0) return;
    const D2D1_SIZE_U dimensions = { (UINT32)rect.right, (UINT32)rect.bottom };
    if (!target) {
        const D2D1_RENDER_TARGET_PROPERTIES properties = {
            D2D1_RENDER_TARGET_TYPE_DEFAULT, { DXGI_FORMAT_UNKNOWN, D2D1_ALPHA_MODE_UNKNOWN },
            96, 96, D2D1_RENDER_TARGET_USAGE_NONE, D2D1_FEATURE_LEVEL_DEFAULT,
        };
        const D2D1_HWND_RENDER_TARGET_PROPERTIES hwnd = { window, dimensions, D2D1_PRESENT_OPTIONS_NONE };
        HRESULT hr = ID2D1Factory_CreateHwndRenderTarget(factory, &properties, &hwnd, &target);
        if (SUCCEEDED(hr)) {
            const D2D1_COLOR_F black = Color(0xff000000);
            hr = ID2D1RenderTarget_CreateSolidColorBrush((ID2D1RenderTarget *)target, &black, NULL, &brush);
        }
        if (FAILED(hr)) {
            ReleaseTarget();
            return;
        }
    } else if (FAILED(ID2D1HwndRenderTarget_Resize(target, &dimensions))) {
        ReleaseTarget();
        return;
    }
    ID2D1RenderTarget *surface = (ID2D1RenderTarget *)target;
    const D2D1_MATRIX_3X2_F transform = { ._11 = 1, ._22 = 1, ._31 = -left, ._32 = -top };
    const D2D1_COLOR_F white = Color(0xffffffff);
    ID2D1RenderTarget_BeginDraw(surface);
    ID2D1RenderTarget_Clear(surface, &white);
    ID2D1RenderTarget_SetTransform(surface, &transform);
    browser_paint(surface, top, (float)dimensions.height);
    if (FAILED(ID2D1RenderTarget_EndDraw(surface, NULL, NULL))) {
        ReleaseTarget();
        InvalidateRect(window, NULL, FALSE);
    }
}
