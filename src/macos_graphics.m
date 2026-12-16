#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import "macos.h"

NSFont *StardustTextFont(StardustFont style) {
    CTFontRef font;
    if (style.family == STARDUST_SERIF) font = CTFontCreateWithName(CFSTR("Times New Roman"), style.size, NULL);
    else if (style.family == STARDUST_MONOSPACE) font = CTFontCreateWithName(CFSTR("Menlo"), style.size, NULL);
    else font = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, style.size, NULL);
    CTFontSymbolicTraits traits = (style.italic ? kCTFontItalicTrait : 0) | (style.bold ? kCTFontBoldTrait : 0);
    if (traits) {
        CTFontRef variant = CTFontCreateCopyWithSymbolicTraits(font, 0, NULL, traits, traits);
        if (variant) {
            CFRelease(font);
            font = variant;
        }
    }
    return CFBridgingRelease(font);
}

static CTLineRef MakeLine(const char *text, size_t length, StardustFont style, uint32_t color) {
    NSString *string = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    if (!string) return NULL;
    NSFont *font = StardustTextFont(style);
    CGColorRef ink = CGColorCreateSRGB(((color >> 16) & 255) / 255.0,
        ((color >> 8) & 255) / 255.0, (color & 255) / 255.0, (color >> 24) / 255.0);
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:string attributes:@{
        (__bridge NSString *)kCTFontAttributeName:font,
        (__bridge NSString *)kCTForegroundColorAttributeName:(__bridge id)ink
    }];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);
    CGColorRelease(ink);
    return line;
}

float platform_measure(const char *text, size_t len, StardustFont style) {
    @autoreleasepool {
        CTLineRef line = MakeLine(text, len, style, 0xff000000);
        if (!line) return 0;
        const float width = (float)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        CFRelease(line);
        return width;
    }
}

void platform_text(void *canvas, StardustRect rect, const char *text, size_t len, StardustFont style, uint32_t color) {
    @autoreleasepool {
        CTLineRef line = MakeLine(text, len, style, color);
        if (!line) return;
        CGContextRef context = canvas;
        CGContextSaveGState(context);
        CGContextSetTextMatrix(context, CGAffineTransformMakeScale(1, -1));
        CGContextSetTextPosition(context, rect.x, rect.y + style.size);
        CTLineDraw(line, context);
        CGContextRestoreGState(context);
        CFRelease(line);
    }
}

void platform_push_clip(void *canvas, StardustRect rect) {
    CGContextSaveGState(canvas);
    CGContextClipToRect(canvas, NativeRect(rect));
}

void platform_pop_clip(void *canvas) {
    CGContextRestoreGState(canvas);
}

void platform_fill(void *canvas, StardustRect rect, uint32_t color) {
    CGContextRef context = canvas;
    CGContextSetRGBFillColor(context, ((color >> 16) & 255) / 255.0,
        ((color >> 8) & 255) / 255.0, (color & 255) / 255.0, (color >> 24) / 255.0);
    CGContextFillRect(context, NativeRect(rect));
}

void platform_path(void *canvas, StardustRect rect, const StardustSegment *segments, size_t count, uint32_t fill) {
    CGContextRef ctx = canvas;
    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, NativeRect(rect));
    CGContextTranslateCTM(ctx, rect.x, rect.y);
    CGContextSetRGBFillColor(ctx, ((fill >> 16) & 255) / 255., ((fill >> 8) & 255) / 255.,
                            (fill & 255) / 255., (fill >> 24) / 255.);
    CGContextBeginPath(ctx);
    for (size_t i = 0; i < count; ++i) {
        const StardustSegment s = segments[i];
        switch (s.kind) {
            case STARDUST_MOVE: CGContextMoveToPoint(ctx, s.x, s.y); break;
            case STARDUST_LINE: CGContextAddLineToPoint(ctx, s.x, s.y); break;
            case STARDUST_CUBIC: CGContextAddCurveToPoint(ctx, s.x1, s.y1, s.x2, s.y2, s.x, s.y); break;
            case STARDUST_CLOSE: CGContextClosePath(ctx); break;
        }
    }
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);
}

void platform_box(void *canvas, StardustRect rect, uint32_t background, uint32_t border, float thickness, float radius) {
    if (rect.width <= 0 || rect.height <= 0) return;
    if (radius == 0 && thickness == 0) {
        platform_fill(canvas, rect, background);
        return;
    }
    CGContextRef ctx = canvas;
    const CGFloat limit = MIN(rect.width, rect.height) / 2;
    const CGFloat stroke = MIN(thickness, limit);
    const CGFloat corner = MAX(0, MIN(radius, limit) - stroke / 2);
    CGRect box = CGRectInset(NativeRect(rect), stroke / 2, stroke / 2);
    CGPathRef path = CGPathCreateWithRoundedRect(box, corner, corner, NULL);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, path);
    CGContextSetRGBFillColor(ctx, ((background >> 16) & 255) / 255., ((background >> 8) & 255) / 255.,
                            (background & 255) / 255., (background >> 24) / 255.);
    if (stroke > 0) {
        CGContextSetLineWidth(ctx, stroke);
        CGContextSetRGBStrokeColor(ctx, ((border >> 16) & 255) / 255., ((border >> 8) & 255) / 255.,
                                  (border & 255) / 255., (border >> 24) / 255.);
    }
    CGContextDrawPath(ctx, stroke > 0 ? kCGPathFillStroke : kCGPathFill);
    CGContextRestoreGState(ctx);
    CGPathRelease(path);
}

void *platform_image_open(const uint8_t *bytes, size_t length, float *width, float *height) {
    NSData *data = [NSData dataWithBytes:bytes length:length];
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NULL;
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSUInteger w = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger h = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    CGImageRef image = NULL;
    if (w > 0 && h > 0 && w <= 4096 && h <= 4096) {
        NSDictionary *options = @{ (__bridge NSString *)kCGImageSourceShouldCacheImmediately:@YES };
        image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    }
    CFRelease(source);
    if (!image) return NULL;
    *width = (float)CGImageGetWidth(image);
    *height = (float)CGImageGetHeight(image);
    return (void *)image;
}

void platform_image_close(void *image) {
    CGImageRelease(image);
}

void platform_image_draw(void *canvas, StardustRect rect, void *image) {
    CGContextRef context = canvas;
    CGContextSaveGState(context);
    CGContextTranslateCTM(context, rect.x, rect.y + rect.height);
    CGContextScaleCTM(context, 1, -1);
    CGContextDrawImage(context, CGRectMake(0, 0, rect.width, rect.height), image);
    CGContextRestoreGState(context);
}
