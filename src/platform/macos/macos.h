#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include "../platform.h"

@class NSFont;
NSFont *StardustTextFont(StardustFont style);
void closeTransport(void);
void logResponse(NSHTTPURLResponse *response, size_t length);

static inline NSString *String(const char *value) {
    return value ? [NSString stringWithUTF8String:value] ?: @"" : @"";
}

static inline CGRect NativeRect(StardustRect rect) {
    return CGRectMake(rect.x, rect.y, rect.width, rect.height);
}
