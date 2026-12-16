#import <AppKit/AppKit.h>
#import "macos.h"
#include "../script_platform.h"
#include <stdio.h>
#include <string.h>

static void previewLink(const char *url);

@interface AddressWell : NSView
@property(weak) NSTextField *field;
@end

@implementation AddressWell
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    BOOL focused = self.window.isKeyWindow && self.field.currentEditor != nil;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1, 1)
                                                        xRadius:10 yRadius:10];
    [NSColor.textBackgroundColor setFill];
    [path fill];
    [(focused ? NSColor.controlAccentColor : NSColor.separatorColor) setStroke];
    path.lineWidth = focused ? 2 : 1;
    [path stroke];
}
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    [self.field selectText:nil];
}
@end

@interface PageView : NSView <NSTextFieldDelegate, NSTextViewDelegate>
@property(strong) NSView *formContainer;
@property(strong) NSTextField *formField;
@property(strong) NSTextView *formText;
@property uint32_t formNode;
@end

@implementation PageView
- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)drawRect:(NSRect)dirty {
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSetRGBFillColor(context, 1, 1, 1, 1);
    CGContextFillRect(context, dirty);
    browser_paint(context, (float)NSMinY(dirty), (float)NSHeight(dirty));
}
- (void)mouseDown:(NSEvent *)event {
    const NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    browser_click((float)point.x, (float)point.y);
}
- (void)keyDown:(NSEvent *)event {
    const unichar typed = event.charactersIgnoringModifiers.length ? [event.charactersIgnoringModifiers characterAtIndex:0] : 0;
    int key = 0;
    if (typed == '\t' || typed == NSBackTabCharacter)
        key = (event.modifierFlags & NSEventModifierFlagShift) ? 2 : 1;
    else if (typed == NSCarriageReturnCharacter || typed == NSEnterCharacter) key = 3;
    else if (typed == 27) key = 4;
    else if (typed == ' ') key = 5;
    if (!key || !browser_form_key(key)) [super keyDown:event];
}
- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object != self.formField) return;
    NSText *editor = self.formField.currentEditor;
    browser_form_edit(self.formNode, (editor ? editor.string : self.formField.stringValue).UTF8String);
}
- (void)controlTextDidEndEditing:(NSNotification *)notification {
    if (notification.object == self.formField) {
        browser_form_edit(self.formNode, self.formField.stringValue.UTF8String);
        browser_form_end(self.formNode);
    }
}
- (void)textDidChange:(NSNotification *)notification {
    if (notification.object == self.formText) browser_form_edit(self.formNode, self.formText.string.UTF8String);
}
- (void)textDidEndEditing:(NSNotification *)notification {
    if (notification.object == self.formText) {
        browser_form_edit(self.formNode, self.formText.string.UTF8String);
        browser_form_end(self.formNode);
    }
}
- (BOOL)handleFormCommand:(SEL)command textView:(NSTextView *)textView multiline:(BOOL)multiline {
    if (command == @selector(insertNewline:) && !multiline) {
        browser_form_edit(self.formNode, textView.string.UTF8String);
        return browser_form_key(3);
    }
    if (command == @selector(insertTab:) || command == @selector(insertBacktab:)) {
        const BOOL backward = command == @selector(insertBacktab:);
        browser_form_edit(self.formNode, textView.string.UTF8String);
        if (!browser_form_key(backward ? 2 : 1)) {
            if (backward) [self.window selectPreviousKeyView:nil];
            else [self.window selectNextKeyView:nil];
        }
        return YES;
    }
    if (command == @selector(cancelOperation:)) {
        return browser_form_key(4);
    }
    return NO;
}
- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)command {
    return control == self.formField && [self handleFormCommand:command textView:textView multiline:NO];
}
- (BOOL)textView:(NSTextView *)textView doCommandBySelector:(SEL)command {
    return textView == self.formText && [self handleFormCommand:command textView:textView multiline:YES];
}
- (BOOL)textView:(NSTextView *)textView shouldChangeTextInRange:(NSRange)range replacementString:(NSString *)replacement {
    if (!replacement) return YES;
    NSString *candidate = [textView.string stringByReplacingCharactersInRange:range withString:replacement];
    return [candidate lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 65536;
}
- (void)resetCursorRects {
    [super resetCursorRects];
    [self addCursorRect:self.visibleRect cursor:NSCursor.arrowCursor];
}
- (void)updateTrackingAreas {
    for (NSTrackingArea *area in self.trackingAreas) [self removeTrackingArea:area];
    [super updateTrackingAreas];
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
        owner:self userInfo:nil];
    [self addTrackingArea:area];
}
- (void)mouseMoved:(NSEvent *)event {
    const NSPoint point = [self convertPoint:event.locationInWindow fromView:nil];
    NSCursor *cursor = browser_interactive((float)point.x, (float)point.y)
        ? NSCursor.pointingHandCursor : NSCursor.arrowCursor;
    [cursor set];
    previewLink(browser_link_at((float)point.x, (float)point.y));
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    previewLink(NULL);
}
@end

@interface StardustApp : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate>
@property(strong) NSWindow *window;
@property(strong) NSButton *back;
@property(strong) NSButton *forward;
@property(strong) NSButton *reload;
@property(strong) NSTextField *address;
@property(strong) AddressWell *well;
@property(strong) NSImageView *locationIcon;
@property(strong) NSProgressIndicator *spinner;
@property(strong) NSTextField *preview;
- (void)updateStatusArea;
@property(strong) NSTextField *status;
@property(strong) NSButton *errorCopyButton;
@property(strong) NSScrollView *scroll;
@property(strong) PageView *page;
@property float documentWidth;
@property float documentHeight;
@property BOOL preserveAddress;
@end

static StardustApp *app;
static void previewLink(const char *url) {
    if (!app || !app.status.hidden || !url) {
        app.preview.hidden = YES;
        return;
    }
    NSString *text = [NSString stringWithFormat:@"  %@  ", String(url)];
    if (!app.preview.hidden && [app.preview.stringValue isEqualToString:text]) return;
    app.preview.stringValue = text;
    [app.preview setFrameSize:NSMakeSize(MIN(NSWidth(app.scroll.bounds) * 0.85, ceil(app.preview.intrinsicContentSize.width)), 19)];
    app.preview.hidden = NO;
}

static bool probe;
static bool benchmarking;
static bool painted;

bool platform_schedule_frame(uint64_t generation) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        browser_frame(generation);
    });
    return true;
}

static void openCache(void) {
    NSString *root = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (root) browser_cache_path([root stringByAppendingPathComponent:@"Stardust/http-v1"].fileSystemRepresentation);
}

void logResponse(NSHTTPURLResponse *response, size_t length) {
    const NSInteger status = response.statusCode;
    if (probe && !benchmarking) {
        NSURL *url = response.URL;
        fprintf(stderr, "HTTPS %ld %s%s (%zu bytes)\n", (long)status, url.host.UTF8String ?: "",
                url.path.UTF8String ?: "", length);
    }
}

static NSString *initialAddress;

@implementation StardustApp
- (NSButton *)button:(NSString *)symbol label:(NSString *)label action:(SEL)action frame:(NSRect)frame {
    NSImage *image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:label];
    NSButton *button = [NSButton buttonWithImage:image target:self action:action];
    button.frame = frame;
    button.bezelStyle = NSBezelStyleToolbar;
    button.showsBorderOnlyWhileMouseInside = YES;
    button.image = [image imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightMedium]];
    button.toolTip = label;
    [button setAccessibilityLabel:label];
    [self.window.contentView addSubview:button];
    return button;
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1000, 720)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
            NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.titlebarAppearsTransparent = YES;
    self.window.backgroundColor = NSColor.windowBackgroundColor;
    self.window.minSize = NSMakeSize(420, 290);
    self.window.title = @"Stardust";
    self.window.delegate = self;
    [self.window center];

    NSView *content = self.window.contentView;
    const CGFloat width = NSWidth(content.bounds);
    const CGFloat height = NSHeight(content.bounds);
    NSBox *toolbar = [[NSBox alloc] initWithFrame:NSMakeRect(0, height - 50, width, 50)];
    toolbar.boxType = NSBoxCustom;
    toolbar.borderWidth = 0;
    toolbar.fillColor = NSColor.windowBackgroundColor;
    toolbar.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:toolbar];
    self.back = [self button:@"chevron.left" label:@"Back" action:@selector(goBack:)
        frame:NSMakeRect(10, height - 39, 32, 30)];
    self.forward = [self button:@"chevron.right" label:@"Forward" action:@selector(goForward:)
        frame:NSMakeRect(43, height - 39, 32, 30)];
    self.reload = [self button:@"arrow.clockwise" label:@"Reload" action:@selector(reload:)
        frame:NSMakeRect(76, height - 39, 32, 30)];
    for (NSButton *button in @[self.back, self.forward, self.reload])
        button.autoresizingMask = NSViewMinYMargin;

    self.well = [[AddressWell alloc] initWithFrame:NSMakeRect(117, height - 41, width - 131, 34)];
    self.well.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:self.well];
    self.locationIcon = [[NSImageView alloc] initWithFrame:NSMakeRect(11, 9, 16, 16)];
    self.locationIcon.image = [NSImage imageWithSystemSymbolName:@"globe" accessibilityDescription:nil];
    self.locationIcon.contentTintColor = NSColor.secondaryLabelColor;
    [self.well addSubview:self.locationIcon];
    self.spinner = [[NSProgressIndicator alloc] initWithFrame:self.locationIcon.frame];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.controlSize = NSControlSizeSmall;
    self.spinner.displayedWhenStopped = NO;
    [self.well addSubview:self.spinner];
    self.address = [[NSTextField alloc] initWithFrame:NSMakeRect(33, 8, NSWidth(self.well.bounds) - 45, 18)];
    self.address.bezeled = NO;
    self.address.drawsBackground = NO;
    self.address.focusRingType = NSFocusRingTypeNone;
    self.address.font = [NSFont systemFontOfSize:13];
    self.well.field = self.address;
    self.address.placeholderString = @"HTTPS address";
    self.address.usesSingleLineMode = YES;
    self.address.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.address.target = self;
    self.address.action = @selector(openAddress:);
    self.address.delegate = self;
    self.address.autoresizingMask = NSViewWidthSizable;
    [self.address setAccessibilityLabel:@"Address"];
    [self.well addSubview:self.address];

    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(0, height - 50, width, 1)];
    divider.boxType = NSBoxSeparator;
    divider.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:divider];

    self.scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, width, height - 50)];
    self.scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.scroll.hasVerticalScroller = YES;
    self.scroll.hasHorizontalScroller = YES;
    self.scroll.autohidesScrollers = YES;
    self.scroll.drawsBackground = YES;
    self.scroll.backgroundColor = NSColor.whiteColor;
    self.page = [[PageView alloc] initWithFrame:NSMakeRect(0, 0, width, height - 50)];
    self.scroll.documentView = self.page;
    [content addSubview:self.scroll];

    self.preview = [NSTextField labelWithString:@""];
    self.preview.hidden = YES;
    self.preview.drawsBackground = YES;
    self.preview.backgroundColor = NSColor.windowBackgroundColor;
    self.preview.font = [NSFont systemFontOfSize:12];
    self.preview.lineBreakMode = NSLineBreakByTruncatingTail;
    self.preview.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [content addSubview:self.preview];

    self.status = [NSTextField labelWithString:@""];
    self.status.hidden = YES;
    self.status.frame = NSMakeRect(12, 4, width - 118, 17);
    self.status.selectable = YES;
    self.status.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    self.status.textColor = NSColor.secondaryLabelColor;
    self.status.font = [NSFont systemFontOfSize:11];
    self.status.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.status setAccessibilityLabel:@"Browser status"];
    [content addSubview:self.status];
    self.errorCopyButton = [NSButton buttonWithTitle:@"Copy Error" target:self action:@selector(copyStatusError:)];
    self.errorCopyButton.frame = NSMakeRect(width - 100, 1, 92, 23);
    self.errorCopyButton.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    self.errorCopyButton.hidden = YES;
    [content addSubview:self.errorCopyButton];

    [self makeMenu];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activate];
    browser_resize((float)self.scroll.contentSize.width);
    if (initialAddress) {
        browser_address(initialAddress.UTF8String);
        [self.window makeFirstResponder:self.page];
    } else {
        browser_start();
        [self focusAddress:nil];
    }
}
- (void)makeMenu {
    NSMenu *main = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *application = [[NSMenuItem alloc] initWithTitle:@"Stardust" action:nil keyEquivalent:@""];
    NSMenu *program = [[NSMenu alloc] initWithTitle:@"Stardust"];
    [program addItemWithTitle:@"Quit Stardust" action:@selector(terminate:) keyEquivalent:@"q"];
    application.submenu = program;
    [main addItem:application];

    NSMenuItem *edit = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu *editing = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editing addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editing addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editing addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editing addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    edit.submenu = editing;
    [main addItem:edit];

    NSMenuItem *navigation = [[NSMenuItem alloc] initWithTitle:@"Navigate" action:nil keyEquivalent:@""];
    NSMenu *items = [[NSMenu alloc] initWithTitle:@"Navigate"];
    [items addItemWithTitle:@"Open Address" action:@selector(focusAddress:) keyEquivalent:@"l"].target = self;
    [items addItemWithTitle:@"Reload" action:@selector(reload:) keyEquivalent:@"r"].target = self;
    [items addItemWithTitle:@"Back" action:@selector(goBack:) keyEquivalent:@"["].target = self;
    [items addItemWithTitle:@"Forward" action:@selector(goForward:) keyEquivalent:@"]"].target = self;
    NSMenuItem *previous = [items addItemWithTitle:@"Previous Page" action:@selector(previousPage:) keyEquivalent:@"["];
    NSMenuItem *next = [items addItemWithTitle:@"Next Page" action:@selector(nextPage:) keyEquivalent:@"]"];
    previous.target = next.target = self;
    previous.keyEquivalentModifierMask = next.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    navigation.submenu = items;
    [main addItem:navigation];
    NSApp.mainMenu = main;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}
- (void)updateStatusArea {
    self.preview.hidden = YES;
    BOOL empty = self.status.stringValue.length == 0 && self.errorCopyButton.hidden;
    self.status.hidden = empty;
    CGFloat footer = empty ? 0 : 25;
    NSRect bounds = self.window.contentView.bounds;
    self.scroll.frame = NSMakeRect(0, footer, NSWidth(bounds), NSHeight(bounds) - 50 - footer);
    [self updatePage:-1];
}
- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    self.well.needsDisplay = YES;
}
- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    self.well.needsDisplay = YES;
    self.preview.hidden = YES;
}
- (void)controlTextDidBeginEditing:(NSNotification *)notification {
    (void)notification;
    self.well.needsDisplay = YES;
}
- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    if (self.scroll == nil) return;
    browser_resize((float)self.scroll.contentSize.width);
    [self updatePage:-1];
}
- (void)controlTextDidChange:(NSNotification *)notification {
    if (notification.object == self.address) self.preserveAddress = YES;
}
- (void)controlTextDidEndEditing:(NSNotification *)notification {
    if (notification.object != self.address) return;
    self.preserveAddress = NO;
    self.well.needsDisplay = YES;
}
- (void)focusAddress:(id)sender {
    (void)sender;
    [self.window makeFirstResponder:self.address];
    [self.address selectText:nil];
    self.well.needsDisplay = YES;
}
- (void)openAddress:(id)sender {
    (void)sender;
    NSString *value = self.address.stringValue;
    [self.window makeFirstResponder:self.page];
    self.preserveAddress = NO;
    browser_address(value.UTF8String);
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(goBack:)) return self.back.enabled;
    if (item.action == @selector(goForward:)) return self.forward.enabled;
    if (item.action == @selector(reload:)) return self.reload.enabled;
    if (item.action == @selector(previousPage:)) return browser_has_page_link(false);
    if (item.action == @selector(nextPage:)) return browser_has_page_link(true);
    return YES;
}
- (void)previousPage:(id)sender { (void)sender; browser_follow_page_link(false); }
- (void)nextPage:(id)sender { (void)sender; browser_follow_page_link(true); }
- (void)goBack:(id)sender { (void)sender; browser_step(false); }
- (void)goForward:(id)sender { (void)sender; browser_step(true); }
- (void)reload:(id)sender { (void)sender; browser_reload(); }
- (void)copyStatusError:(id)sender {
    (void)sender;
    NSString *message = self.status.stringValue;
    if (self.errorCopyButton.hidden || message.length == 0) return;
    NSPasteboard *clipboard = NSPasteboard.generalPasteboard;
    [clipboard clearContents];
    [clipboard setString:message forType:NSPasteboardTypeString];
}
- (void)updatePage:(float)position {
    NSClipView *clip = self.scroll.contentView;
    const NSSize viewport = self.scroll.contentSize;
    [self.page setFrameSize:NSMakeSize(MAX(viewport.width, self.documentWidth), MAX(viewport.height, self.documentHeight))];
    // A non-overlay scrollbar may have changed the available layout width.
    // Wait for AppKit to finish tiling before triggering another reflow.
    if (fabs(self.scroll.contentSize.width - viewport.width) >= 0.5) {
        dispatch_async(dispatch_get_main_queue(), ^{
            browser_resize((float)self.scroll.contentSize.width);
        });
    }
    if (position >= 0) {
        const CGFloat top = MIN(position, MAX(0, NSHeight(self.page.frame) - viewport.height));
        [clip scrollToPoint:NSMakePoint(0, top)];
    }
    [self.scroll reflectScrolledClipView:clip];
    [self.page setNeedsDisplay:YES];
}
@end

void platform_state(const char *title, const char *url, bool back, bool forward, bool loading, const char *message) {
    if (probe && !loading && (!benchmarking || message[0]))
        fprintf(message[0] ? stderr : stdout, "%s\n", message[0] ? message : title);
    if (!app) return;
    NSString *name = String(title);
    app.window.title = [name isEqualToString:@"Stardust"] ? name : [name stringByAppendingString:@" — Stardust"];
    NSString *address = String(url);
    if (!app.preserveAddress && ![app.address.stringValue isEqualToString:address]) app.address.stringValue = address;
    app.back.enabled = back;
    app.forward.enabled = forward;
    app.reload.enabled = address.length > 0;
    NSString *status = String(message);
    app.locationIcon.hidden = loading;
    if (loading) [app.spinner startAnimation:nil]; else [app.spinner stopAnimation:nil];
    if (![app.status.stringValue isEqualToString:status]) app.status.stringValue = status;
    app.errorCopyButton.hidden = status.length == 0;
    [app.status setFrameSize:NSMakeSize(NSWidth(app.window.contentView.bounds) - 118, 17)];
    [app updateStatusArea];
}

void platform_redraw(float width, float height, float position) {
    if (benchmarking && !painted && browser_probe_status() == 1) {
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(NULL, 960, 720, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGColorSpaceRelease(space);
        if (ctx) {
            CGContextTranslateCTM(ctx, 0, 720);
            CGContextScaleCTM(ctx, 1, -1);
            browser_paint(ctx, 0, 720);
            CGContextRelease(ctx);
            painted = true;
        }
    }
    if (!app) return;
    app.documentWidth = width;
    app.documentHeight = height;
    [app updatePage:position];
}

void platform_form_close(void) {
    PageView *page = app.page;
    NSView *editor = page.formContainer;
    page.formField.delegate = nil;
    page.formText.delegate = nil;
    page.formContainer = nil;
    page.formField = nil;
    page.formText = nil;
    [editor removeFromSuperview];
}

void platform_form_position(StardustEditor style) {
    PageView *page = app.page;
    page.formContainer.frame = NativeRect(style.rect);
    NSFont *font = StardustTextFont(style.font);
    uint32_t rgb = style.color;
    NSColor *ink = [NSColor colorWithSRGBRed:((rgb >> 16) & 255) / 255.0
        green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:(rgb >> 24) / 255.0];
    page.formField.font = font;
    page.formField.textColor = ink;
    NSTextView *text = page.formText ?: (NSTextView *)page.formField.currentEditor;
    text.font = font;
    text.textColor = ink;
    text.insertionPointColor = ink;
    text.drawsBackground = NO;
}

void platform_form_open(uint32_t id, StardustEditor style, int kind, const char *value, const char *hint, bool read_only) {
    PageView *page = app.page;
    if (!page) return;
    platform_form_close();
    page.formNode = id;
    StardustRect rect = style.rect;
    if (kind == 3) {
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NativeRect(rect)];
        scroll.borderType = NSNoBorder;
        scroll.drawsBackground = NO;
        scroll.contentView.drawsBackground = NO;
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;
        NSTextView *text = [[NSTextView alloc] initWithFrame:scroll.contentView.bounds];
        text.focusRingType = NSFocusRingTypeNone;
        text.textContainer.lineFragmentPadding = 0;
        text.richText = NO;
        text.usesFindBar = NO;
        text.editable = !read_only;
        text.verticallyResizable = YES;
        text.autoresizingMask = NSViewWidthSizable;
        text.textContainer.widthTracksTextView = YES;
        text.string = String(value);
        text.delegate = page;
        scroll.documentView = text;
        page.formText = text;
        page.formContainer = scroll;
        [page addSubview:scroll];
        platform_form_position(style);
        [page.window makeFirstResponder:text];
        return;
    }
    NSTextField *field = kind == 2 ? [[NSSecureTextField alloc] initWithFrame:NativeRect(rect)]
                                    : [[NSTextField alloc] initWithFrame:NativeRect(rect)];
    field.bordered = NO;
    field.bezeled = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.usesSingleLineMode = YES;
    field.stringValue = String(value);
    field.placeholderString = String(hint);
    field.editable = !read_only;
    field.selectable = YES;
    field.delegate = page;
    page.formField = field;
    page.formContainer = field;
    [page addSubview:field];
    [page.window makeFirstResponder:field];
    platform_form_position(style);
    NSText *editor = field.currentEditor;
    if (editor) [editor setSelectedRange:NSMakeRange(editor.string.length, 0)];
}

void platform_form_page_focus(void) {
    [app.window makeFirstResponder:app.page];
}

void platform_form_reveal(StardustRect rect) {
    [app.page scrollRectToVisible:NativeRect(rect)];
}

@interface FormMenuTarget : NSObject
@property uint32_t selected;
@end

@implementation FormMenuTarget
- (void)pick:(NSMenuItem *)item {
    self.selected = (uint32_t)item.tag;
}
@end

uint32_t platform_form_choose(StardustRect rect, const StardustFormChoice *choices, size_t count) {
    PageView *page = app.page;
    if (!page) return 0;
    FormMenuTarget *target = [[FormMenuTarget alloc] init];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    for (size_t i = 0; i < count; i++) {
        NSMenuItem *item = [menu addItemWithTitle:String(choices[i].title) action:@selector(pick:) keyEquivalent:@""];
        item.target = target;
        item.tag = (NSInteger)(i + 1);
        item.enabled = !choices[i].disabled;
    }
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(rect.x, rect.y + rect.height) inView:page];
    return target.selected;
}

int platform_run(void) {
    @autoreleasepool {
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        if (arguments.count == 2 && [arguments[1] isEqualToString:@"--smoke-jsc"]) {
            if (!browser_check_jsc()) return 1;
            puts("Sandboxed JavaScriptCore, timeout recovery and controlled external script checks passed.");
            return 0;
        }
        if (arguments.count == 2 && [arguments[1] isEqualToString:@"--smoke-browser"]) {
            if (!browser_check_navigation()) return 1;
            puts("Browser rendering, navigation and script isolation checks passed.");
            return 0;
        }
        if (arguments.count == 4 && [arguments[1] isEqualToString:@"--replay-images"]) {
            NSFileHandle *input = [NSFileHandle fileHandleForReadingFromURL:[NSURL fileURLWithPath:arguments[3]] error:NULL];
            NSData *html = [input readDataUpToLength:2 * 1024 * 1024 + 1 error:NULL];
            [input closeFile];
            if (!html.length || html.length > 2 * 1024 * 1024) {
                fputs("Expected a readable HTML fixture up to 2 MiB.\n", stderr);
                return 1;
            }
            return browser_replay_images(arguments[2].UTF8String, html.bytes, html.length) ? 0 : 1;
        }
        if (arguments.count > 1 && [arguments[1] isEqualToString:@"--replay-scripts"]) {
            if (arguments.count != 5) {
                fputs("Usage: Stardust --replay-scripts <fixture path> <saved HTML file> <Content-Security-Policy value>\n", stderr);
                return 1;
            }
            NSFileHandle *input = [NSFileHandle fileHandleForReadingFromURL:[NSURL fileURLWithPath:arguments[3]] error:NULL];
            NSData *page = [input readDataUpToLength:STARDUST_SCRIPT_PAGE_LIMIT + 1 error:NULL];
            if (!page.length || page.length > STARDUST_SCRIPT_PAGE_LIMIT) {
                fputs("Could not read a document within the replay size limit.\n", stderr);
                return 1;
            }
            return browser_replay_scripts(arguments[2].UTF8String, page.bytes, page.length, arguments[4].UTF8String) ? 0 : 1;
        }
        if (arguments.count == 3 && [arguments[1] isEqualToString:@"--benchmark"]) {
            probe = benchmarking = true;
            int failed = 0;
            // A new in-memory cache per invocation keeps the first load cold.
            for (int pass = 0; pass < 2; pass++) {
                painted = false;
                browser_address(arguments[2].UTF8String);
                NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
                while (browser_probe_image_count() < 0 && deadline.timeIntervalSinceNow > 0) {
                    @autoreleasepool {
                        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
                    }
                }
                browser_report();
                if (!painted || browser_probe_image_count() < 0) { failed = 1; break; }
            }
            closeTransport();
            browser_shutdown();
            return failed;
        }
        BOOL imageProbe = arguments.count == 3 && [arguments[1] isEqualToString:@"--probe-images"];
        if (imageProbe || (arguments.count == 3 && [arguments[1] isEqualToString:@"--probe-https"])) {
            probe = true;
            browser_address(arguments[2].UTF8String);
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:35];
            while ((imageProbe ? browser_probe_image_count() < 0 : browser_probe_status() == 0) && deadline.timeIntervalSinceNow > 0) {
                @autoreleasepool {
                    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.025]];
                }
            }
            int result = browser_probe_status();
            if (imageProbe) {
                int count = browser_probe_image_count();
                printf("Rendered image count: %d\n", count);
                result = count > 0 ? 1 : 2;
            }
            closeTransport();
            browser_shutdown();
            return result == 1 ? 0 : 1;
        }
        if (arguments.count > 1 && [arguments[1] isEqualToString:@"--script-origin"]) {
            if (arguments.count != 3 || !browser_set_script_origin(arguments[2].UTF8String)) {
                fputs("Expected --script-origin with one loopback HTTPS origin.\n", stderr);
                return 1;
            }
        }
        if (arguments.count == 3 && [arguments[1] isEqualToString:@"--address"])
            initialAddress = arguments[2];
        openCache();
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyRegular];
        app = [[StardustApp alloc] init];
        application.delegate = app;
        [application run];
        closeTransport();
        browser_shutdown();
    }
    return 0;
}
