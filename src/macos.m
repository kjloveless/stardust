#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <WebKit/WebKit.h>
#import <xpc/xpc.h>
#include "script_platform.h"
#include <stdio.h>
#include <string.h>
#include "platform.h"

static NSString *String(const char *value) {
    return value ? [NSString stringWithUTF8String:value] ?: @"" : @"";
}

static CGRect NativeRect(StardustRect rect) {
    return CGRectMake(rect.x, rect.y, rect.width, rect.height);
}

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

@interface StardustApp : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate, WKNavigationDelegate, WKDownloadDelegate>
@property(strong) NSWindow *window;
@property(strong) NSButton *back;
@property(strong) NSButton *forward;
@property(strong) NSTextField *address;
@property(strong) AddressWell *well;
@property(strong) NSImageView *locationIcon;
@property(strong) NSProgressIndicator *spinner;
@property(strong) NSTextField *preview;
- (void)updateStatusArea;
@property(strong) NSTextField *status;
@property(strong) NSButton *errorCopyButton;
@property(strong) NSButton *verifyButton;
@property(strong) WKWebView *verification;
@property uint64_t verificationGeneration;
@property(copy) NSString *verificationURL;
@property(copy) NSString *resultCSP;
@property(copy) NSString *resultType;
@property(strong) WKDownload *resultDownload;
@property(strong) NSURL *resultDirectory;
@property(strong) NSURL *resultURL;
@property BOOL receivingResults;
- (void)closeVerification;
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

static bool inspectImages;
static NSURL *captureDirectory;
static BOOL capturedResults;

static void captureSearchResults(void) {
    if (inspectImages) {
        int count = browser_probe_image_count();
        if (count >= 0) fprintf(stderr, "Rendered %d images. Previous link: %d. Next link: %d.\n",
                                count, browser_has_page_link(false), browser_has_page_link(true));
    }
    if (!captureDirectory || capturedResults) return;
    size_t length = 0;
    const uint8_t *source = browser_image_result_html(&length);
    if (!source || !length) return;
    NSURL *file = [captureDirectory URLByAppendingPathComponent:@"results.html.txt"];
    NSError *error = nil;
    capturedResults = [[NSData dataWithBytes:source length:length] writeToURL:file options:NSDataWritingAtomic error:&error];
    if (capturedResults) fprintf(stderr, "Local results fixture: %s\n", file.fileSystemRepresentation);
    else fprintf(stderr, "Could not save the temporary results fixture.\n");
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
    NSButton *reload = [self button:@"arrow.clockwise" label:@"Reload" action:@selector(reload:)
        frame:NSMakeRect(76, height - 39, 32, 30)];
    for (NSButton *button in @[self.back, self.forward, reload])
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
    self.address.placeholderString = @"HTTPS address or images <query>";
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
    self.verifyButton = [NSButton buttonWithTitle:@"Verify with Google" target:self action:@selector(verify:)];
    self.verifyButton.frame = NSMakeRect(width - 174, 1, 166, 23);
    self.verifyButton.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    self.verifyButton.hidden = YES;
    [content addSubview:self.verifyButton];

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
    [items addItemWithTitle:@"JavaScriptCore Demo" action:@selector(demo:) keyEquivalent:@""].target = self;
    [items addItemWithTitle:@"Save Image Results HTML…" action:@selector(saveImageResults:) keyEquivalent:@""].target = self;
    navigation.submenu = items;
    [main addItem:navigation];
    NSApp.mainMenu = main;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}
- (void)saveImageResults:(id)sender {
    (void)sender;
    size_t length = 0;
    const uint8_t *bytes = browser_image_result_html(&length);
    if (!bytes) {
        self.status.stringValue = @"Open an image search result before saving its HTML.";
        [self updateStatusArea];
        return;
    }
    NSData *data = [NSData dataWithBytes:bytes length:length];
    NSSavePanel *panel = NSSavePanel.savePanel;
    panel.nameFieldStringValue = @"image-results.html.txt";
    panel.message = @"Save the original Google search HTML for offline testing. It may contain private links and search details.";
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSModalResponseOK) return;
        NSError *error = nil;
        BOOL saved = [data writeToURL:panel.URL options:NSDataWritingAtomic error:&error];
        self.status.stringValue = saved ? @"Saved the search HTML." : error.localizedDescription;
        [self updateStatusArea];
    }];
}
- (void)updateStatusArea {
    self.preview.hidden = YES;
    BOOL empty = self.status.stringValue.length == 0 && self.verifyButton.hidden && self.errorCopyButton.hidden;
    self.status.hidden = empty;
    CGFloat footer = empty ? 0 : 25;
    NSRect bounds = self.window.contentView.bounds;
    self.scroll.frame = NSMakeRect(0, footer, NSWidth(bounds), NSHeight(bounds) - 50 - footer);
    self.verification.frame = self.scroll.frame;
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
- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (captureDirectory) [NSFileManager.defaultManager removeItemAtURL:captureDirectory error:nil];
    captureDirectory = nil;
    [self closeVerification];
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
    if (item.action == @selector(previousPage:)) return browser_has_page_link(false);
    if (item.action == @selector(nextPage:)) return browser_has_page_link(true);
    return YES;
}
- (void)previousPage:(id)sender { (void)sender; browser_follow_page_link(false); }
- (void)nextPage:(id)sender { (void)sender; browser_follow_page_link(true); }
- (void)goBack:(id)sender { (void)sender; browser_step(false); }
- (void)goForward:(id)sender { (void)sender; browser_step(true); }
- (void)reload:(id)sender { (void)sender; browser_reload(); }
- (void)demo:(id)sender { (void)sender; browser_demo(); }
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

- (void)closeVerification {
    if (!self.verification) return;
    self.verification.navigationDelegate = nil;
    [self.verification stopLoading];
    [self.verification removeFromSuperview];
    self.verification = nil;
    self.resultDownload.delegate = nil;
    [self.resultDownload cancel:nil];
    self.resultDownload = nil;
    if (self.resultDirectory) [NSFileManager.defaultManager removeItemAtURL:self.resultDirectory error:nil];
    self.resultDirectory = nil;
    self.resultURL = nil;
    self.resultCSP = nil;
    self.resultType = nil;
    self.receivingResults = NO;
    self.verificationGeneration = 0;
    self.scroll.hidden = NO;
    self.verifyButton.title = @"Verify with Google";
}

- (void)verificationFailed:(NSString *)reason {
    [self closeVerification];
    self.status.stringValue = reason;
    self.errorCopyButton.hidden = NO;
    self.verifyButton.frame = NSMakeRect(NSWidth(self.window.contentView.bounds) - 268, 1, 166, 23);
    [self.status setFrameSize:NSMakeSize(NSWidth(self.window.contentView.bounds) - 280, 17)];
}

- (void)verify:(id)sender {
    (void)sender;
    if (self.verification) {
        [self closeVerification];
        self.status.stringValue = @"Verification cancelled.";
        return;
    }
    const uint64_t generation = browser_verification_generation();
    NSURL *url = [NSURL URLWithString:self.verificationURL];
    if (!url || !browser_verification_target(generation, url.absoluteString.UTF8String, false)) return;
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    WKWebView *view = [[WKWebView alloc] initWithFrame:self.scroll.frame configuration:configuration];
    view.autoresizingMask = self.scroll.autoresizingMask;
    view.navigationDelegate = self;
    self.verificationGeneration = generation;
    self.verification = view;
    self.errorCopyButton.hidden = YES;
    self.verifyButton.frame = NSMakeRect(NSWidth(self.window.contentView.bounds) - 174, 1, 166, 23);
    [self.status setFrameSize:NSMakeSize(NSWidth(self.window.contentView.bounds) - 192, 17)];
    self.scroll.hidden = YES;
    [self.window.contentView addSubview:view];
    [self.window makeFirstResponder:view];
    self.verifyButton.title = @"Cancel verification";
    self.status.stringValue = @"Loading Google verification…";

    NSMutableArray<NSHTTPCookie *> *cookies = [NSMutableArray array];
    browser_verification_cookies(generation, (__bridge void *)cookies);
    dispatch_group_t ready = dispatch_group_create();
    for (NSHTTPCookie *cookie in cookies) {
        dispatch_group_enter(ready);
        [configuration.websiteDataStore.httpCookieStore setCookie:cookie completionHandler:^{
            dispatch_group_leave(ready);
        }];
    }
    dispatch_group_notify(ready, dispatch_get_main_queue(), ^{
        if (self.verification != view || generation != browser_verification_generation()) return;
        [view loadRequest:[NSURLRequest requestWithURL:url]];
    });
}

static BOOL VerificationFrame(NSURL *url) {
    if ([url.absoluteString isEqualToString:@"about:blank"]) return YES;
    if (![url.scheme.lowercaseString isEqualToString:@"https"] || url.user || url.password ||
        (url.port && url.port.integerValue != 443)) return NO;
    return [@[@"www.google.com", @"www.recaptcha.net", @"www.gstatic.com", @"recaptcha.google.com"]
        containsObject:url.host.lowercaseString] && [url.path hasPrefix:@"/recaptcha/"];
}

- (void)webView:(WKWebView *)view decidePolicyForNavigationAction:(WKNavigationAction *)action
        decisionHandler:(void (^)(WKNavigationActionPolicy))decision {
    NSURL *url = action.request.URL;
    BOOL allowed = NO;
    if (view == self.verification && action.targetFrame && url && !self.receivingResults) {
        const char *target = url.absoluteString.UTF8String;
        allowed = action.targetFrame.isMainFrame
            ? browser_verification_target(self.verificationGeneration, target, false) ||
              ([action.request.HTTPMethod isEqualToString:@"GET"] &&
               browser_verification_target(self.verificationGeneration, target, true))
            : VerificationFrame(url);
    }
    decision(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)view decidePolicyForNavigationResponse:(WKNavigationResponse *)navigation
        decisionHandler:(void (^)(WKNavigationResponsePolicy))decision {
    NSURLResponse *response = navigation.response;
    NSURL *url = response.URL;
    if (view != self.verification || !url) {
        decision(WKNavigationResponsePolicyCancel);
        return;
    }
    if (!navigation.isForMainFrame) {
        decision(VerificationFrame(url) ? WKNavigationResponsePolicyAllow : WKNavigationResponsePolicyCancel);
        return;
    }
    const char *target = url.absoluteString.UTF8String;
    if (browser_verification_target(self.verificationGeneration, target, false) && navigation.canShowMIMEType) {
        decision(WKNavigationResponsePolicyAllow);
        return;
    }
    // Transfer the redirected HTML to Zig before WebKit renders or executes it.
    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    if (browser_verification_target(self.verificationGeneration, target, true) && status >= 200 && status < 300 &&
        [response.MIMEType.lowercaseString isEqualToString:@"text/html"] && response.expectedContentLength <= 2 * 1024 * 1024) {
        self.resultType = [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"Content-Type"];
        self.resultCSP = [(NSHTTPURLResponse *)response valueForHTTPHeaderField:@"Content-Security-Policy"];
        self.receivingResults = YES;
        self.status.stringValue = @"Loading image results…";
        decision(WKNavigationResponsePolicyDownload);
        return;
    }
    decision(WKNavigationResponsePolicyCancel);
    [self verificationFailed:@"Google did not return a supported search document."];
}

- (void)webView:(WKWebView *)view navigationResponse:(WKNavigationResponse *)response didBecomeDownload:(WKDownload *)download {
    if (view != self.verification || !self.receivingResults || !response.isForMainFrame || self.resultDownload) {
        [download cancel:nil];
        return;
    }
    self.resultDownload = download;
    download.delegate = self;
}

- (void)download:(WKDownload *)download willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request decisionHandler:(void (^)(WKDownloadRedirectPolicy))decision {
    decision(WKDownloadRedirectPolicyCancel);
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
        suggestedFilename:(NSString *)name completionHandler:(void (^)(NSURL *))complete {
    if (self.resultDownload != download || !response.URL ||
        !browser_verification_target(self.verificationGeneration, response.URL.absoluteString.UTF8String, true)) {
        complete(nil);
        return;
    }
    NSURL *directory = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:NO
            attributes:@{NSFilePosixPermissions: @0700} error:nil]) {
        complete(nil);
        [self verificationFailed:@"Could not prepare the search document."];
        return;
    }
    self.resultURL = response.URL;
    self.resultDirectory = directory;
    complete([directory URLByAppendingPathComponent:@"results.html"]);
}

- (void)downloadDidFinish:(WKDownload *)download {
    if (download != self.resultDownload) return;
    NSURL *file = [self.resultDirectory URLByAppendingPathComponent:@"results.html"];
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
    NSData *html = [handle readDataUpToLength:2 * 1024 * 1024 + 1 error:nil];
    [handle closeFile];
    NSURL *url = self.resultURL;
    uint64_t generation = self.verificationGeneration;
    if (!html.length || html.length > 2 * 1024 * 1024) {
        [self verificationFailed:@"Google returned an empty or oversized search document."];
        return;
    }
    WKWebView *view = self.verification;
    if (inspectImages) fprintf(stderr, "Received %zu bytes of search HTML after verification.\n", (size_t)html.length);
    [view.configuration.websiteDataStore.httpCookieStore getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
        if (self.verification != view || self.resultDownload != download ||
            !browser_verification_target(generation, url.absoluteString.UTF8String, true)) return;
        __attribute__((objc_precise_lifetime)) NSMutableArray<NSString *> *fields = [NSMutableArray array];
        for (NSHTTPCookie *cookie in cookies) {
            NSString *domain = cookie.domain.lowercaseString;
            if (![@[@"www.google.com", @".www.google.com", @".google.com"] containsObject:domain]) continue;
            if (![cookie.path hasPrefix:@"/"] || [cookie.path containsString:@";"] ||
                [cookie.name containsString:@";"] || [cookie.value containsString:@";"]) continue;
            NSString *age = @"";
            if (cookie.expiresDate) {
                NSTimeInterval seconds = cookie.expiresDate.timeIntervalSinceNow;
                if (seconds < 1) continue;
                age = [NSString stringWithFormat:@"; Max-Age=%lld", (long long)seconds];
            }
            [fields addObject:[NSString stringWithFormat:@"%@=%@; Secure; Path=%@%@%@",
                cookie.name, cookie.value, cookie.path, cookie.HTTPOnly ? @"; HttpOnly" : @"", age]];
            if (fields.count == 32) break;
        }
        const char *headers[32];
        for (NSUInteger i = 0; i < fields.count; i++) headers[i] = fields[i].UTF8String;
        NSString *contentType = self.resultType;
        NSString *csp = self.resultCSP;
        self.resultDownload = nil;
        [self closeVerification];
        browser_verification_result(generation, url.absoluteString.UTF8String, html.bytes, html.length,
                                    contentType.UTF8String, csp.UTF8String, headers, fields.count);
        captureSearchResults();
    }];
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)data {
    if (download == self.resultDownload) [self verificationFailed:error.localizedDescription];
}
- (void)webView:(WKWebView *)view didFinishNavigation:(WKNavigation *)navigation {
    if (view == self.verification && !self.receivingResults)
        self.status.stringValue = @"Complete the check on Google's page to return to your search.";
}
- (void)webView:(WKWebView *)view didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (view == self.verification && !self.receivingResults && error.code != NSURLErrorCancelled)
        [self verificationFailed:error.localizedDescription];
}
- (void)webView:(WKWebView *)view didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self webView:view didFailNavigation:navigation withError:error];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)view {
    if (view == self.verification) [self verificationFailed:@"Google verification stopped. Try again."];
}
@end

void platform_verification_cookie(void *context, const char *field) {
    NSMutableArray *cookies = (__bridge NSMutableArray *)context;
    NSURL *origin = [NSURL URLWithString:@"https://www.google.com/"];
    [cookies addObjectsFromArray:[NSHTTPCookie cookiesWithResponseHeaderFields:@{@"Set-Cookie":String(field)} forURL:origin]];
}

void platform_state(const char *title, const char *url, bool back, bool forward, bool loading, const char *message) {
    if (probe && !loading && (!benchmarking || message[0]))
        fprintf(message[0] ? stderr : stdout, "%s\n", message[0] ? message : title);
    if (inspectImages && !loading && message[0]) fprintf(stderr, "Stardust: %s\n", message);
    if (!app) return;
    NSString *name = String(title);
    app.window.title = [name isEqualToString:@"Stardust"] ? name : [name stringByAppendingString:@" — Stardust"];
    NSString *address = String(url);
    if (!app.preserveAddress && ![app.address.stringValue isEqualToString:address]) app.address.stringValue = address;
    app.back.enabled = back;
    app.forward.enabled = forward;
    NSString *status = String(message);
    app.locationIcon.hidden = loading;
    if (loading) [app.spinner startAnimation:nil]; else [app.spinner stopAnimation:nil];
    NSString *label = status;
    if (![app.status.stringValue isEqualToString:label]) app.status.stringValue = label;
    const uint64_t verification = browser_verification_generation();
    if (app.verification && verification != app.verificationGeneration) [app closeVerification];
    app.verificationURL = verification ? address : nil;
    app.verifyButton.frame = NSMakeRect(NSWidth(app.window.contentView.bounds) - 174, 1, 166, 23);
    app.verifyButton.hidden = verification == 0;
    app.errorCopyButton.hidden = status.length == 0 || verification != 0;
    [app.status setFrameSize:NSMakeSize(NSWidth(app.window.contentView.bounds) - (verification ? 192 : 118), 17)];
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

void platform_form_open(uint32_t id, StardustRect rect, int kind, const char *value, const char *hint, bool read_only) {
    PageView *page = app.page;
    if (!page) return;
    platform_form_close();
    page.formNode = id;
    if (kind == 3) {
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NativeRect(rect)];
        scroll.borderType = NSBezelBorder;
        scroll.hasVerticalScroller = YES;
        scroll.autohidesScrollers = YES;
        NSTextView *text = [[NSTextView alloc] initWithFrame:scroll.contentView.bounds];
        text.font = [NSFont systemFontOfSize:14];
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
        [page.window makeFirstResponder:text];
        return;
    }
    NSTextField *field = kind == 2 ? [[NSSecureTextField alloc] initWithFrame:NativeRect(rect)]
                                    : [[NSTextField alloc] initWithFrame:NativeRect(rect)];
    field.font = [NSFont systemFontOfSize:14];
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
    NSText *editor = field.currentEditor;
    if (editor) [editor setSelectedRange:NSMakeRange(editor.string.length, 0)];
}

void platform_form_position(StardustRect rect) {
    app.page.formContainer.frame = NativeRect(rect);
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

static CTLineRef MakeLine(const char *text, size_t length, StardustFont style, uint32_t color) {
    NSString *string = [[NSString alloc] initWithBytes:text length:length encoding:NSUTF8StringEncoding];
    if (!string) return NULL;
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
    CGColorRef ink = CGColorCreateSRGB(((color >> 16) & 255) / 255.0,
        ((color >> 8) & 255) / 255.0, (color & 255) / 255.0, (color >> 24) / 255.0);
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:string attributes:@{
        (__bridge NSString *)kCTFontAttributeName:(__bridge id)font,
        (__bridge NSString *)kCTForegroundColorAttributeName:(__bridge id)ink
    }];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);
    CGColorRelease(ink);
    CFRelease(font);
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

@interface Download : NSObject
@property uint64_t identifier;
@property(strong) NSURLSessionDataTask *task;
@property size_t limit;
@property(strong) NSMutableData *bytes;
@property(strong) NSHTTPURLResponse *response;
@property(copy) NSString *errorMessage;
@end
@implementation Download
@end

@interface Transport : NSObject <NSURLSessionDataDelegate>
@property(strong) NSURLSession *session;
@property(strong) NSMutableDictionary<NSNumber *, Download *> *active;
@end

static Transport *transport;

// Drop the delegate entry before cancellation so an old completion cannot
// consume a slot or deliver a response to a newer navigation.
void platform_cancel_request(uint64_t identifier) {
    for (NSNumber *key in transport.active.allKeys) {
        Download *item = transport.active[key];
        if (item.identifier != identifier) continue;
        [transport.active removeObjectForKey:key];
        [item.task cancel];
        break;
    }
}

@implementation Transport
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.active = [NSMutableDictionary dictionary];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.URLCache = nil;
    configuration.HTTPCookieStorage = nil;
    configuration.URLCredentialStorage = nil;
    configuration.HTTPShouldSetCookies = NO;
    configuration.timeoutIntervalForRequest = 20;
    configuration.timeoutIntervalForResource = 30;
    self.session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:NSOperationQueue.mainQueue];
    return self;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
        completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)request;
    self.active[@(task.taskIdentifier)].response = response;
    completionHandler(nil);
}
static BOOL skipResponseBody(NSInteger status) {
    switch (status) {
        case 301: case 302: case 303: case 304: case 307: case 308:
            return YES;
        default:
            return NO;
    }
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
        didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    Download *download = self.active[@(task.taskIdentifier)];
    if (!download || ![response isKindOfClass:NSHTTPURLResponse.class]) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    download.response = (NSHTTPURLResponse *)response;
    const NSInteger status = download.response.statusCode;
    if (skipResponseBody(status)) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (response.expectedContentLength > (int64_t)download.limit) {
        download.errorMessage = @"The response exceeded the download limit.";
        completionHandler(NSURLSessionResponseCancel);
    } else {
        completionHandler(NSURLSessionResponseAllow);
    }
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    Download *download = self.active[@(task.taskIdentifier)];
    if (!download) return;
    if (data.length > download.limit - download.bytes.length) {
        download.errorMessage = @"The response exceeded the download limit.";
        [task cancel];
        return;
    }
    [download.bytes appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    NSNumber *key = @(task.taskIdentifier);
    Download *download = self.active[key];
    if (!download) return;
    [self.active removeObjectForKey:key];
    const NSInteger status = download.response.statusCode;
    NSString *problem = download.errorMessage;
    if (inspectImages) fprintf(stderr, "HTTPS %ld (%zu bytes, %s)\n", (long)status,
                               (size_t)download.bytes.length, download.response.textEncodingName.UTF8String ?: "no charset");
    if (probe && !benchmarking) {
        NSURL *url = download.response.URL;
        fprintf(stderr, "HTTPS %ld %s%s (%zu bytes)\n", (long)status, url.host.UTF8String ?: "",
                url.path.UTF8String ?: "", (size_t)download.bytes.length);
    }
    if (!problem && error && !(skipResponseBody(status) && error.code == NSURLErrorCancelled)) {
        problem = error.localizedDescription;
    }
    // Pass Foundation's combined field intact for cookie-date parsing in Zig.
    __attribute__((objc_precise_lifetime)) NSString *setCookie = [download.response valueForHTTPHeaderField:@"Set-Cookie"];
    const char *cookieValue = setCookie.UTF8String;
    if (cookieValue && strlen(cookieValue) != [setCookie lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) cookieValue = NULL;
    const char *setCookies[] = { cookieValue };
    StardustCacheHeaders headers = {
        [download.response valueForHTTPHeaderField:@"Cache-Control"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Vary"].UTF8String,
        [download.response valueForHTTPHeaderField:@"ETag"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Last-Modified"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Date"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Age"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Expires"].UTF8String,
    };
    browser_network_response(download.identifier, (unsigned)status,
        [download.response valueForHTTPHeaderField:@"Location"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Content-Type"].UTF8String,
        download.bytes.bytes, download.bytes.length, problem.UTF8String,
        [download.response valueForHTTPHeaderField:@"Content-Security-Policy"].UTF8String,
        setCookies[0] ? setCookies : NULL, setCookies[0] ? 1 : 0, &headers);
    captureSearchResults();
}
@end

bool platform_request(uint64_t id, const char *url, size_t limit, const uint8_t *body, size_t body_length, const char *cookie, const char *etag, const char *modified) {
    if (!transport) transport = [[Transport alloc] init];
    if (transport.active.count >= 24) return false;
    NSURL *target = [NSURL URLWithString:String(url)];
    if (!target || ![target.scheme.lowercaseString isEqualToString:@"https"] || !target.host ||
        target.user || target.password) return false;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:target];
    request.HTTPShouldHandleCookies = NO;
    if (etag) [request setValue:String(etag) forHTTPHeaderField:@"If-None-Match"];
    if (modified) [request setValue:String(modified) forHTTPHeaderField:@"If-Modified-Since"];
    if (cookie) [request setValue:String(cookie) forHTTPHeaderField:@"Cookie"];
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSData dataWithBytes:body length:body_length];
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    }
    NSURLSessionDataTask *task = [transport.session dataTaskWithRequest:request];
    if (!task) return false;
    Download *download = [[Download alloc] init];
    download.identifier = id;
    download.task = task;
    download.limit = limit;
    download.bytes = [NSMutableData data];
    transport.active[@(task.taskIdentifier)] = download;
    [task resume];
    return true;
}

static xpc_connection_t scriptConnection;
static uint64_t scriptGeneration;
static uint64_t pendingScript;
static dispatch_source_t scriptTimer;
static uint64_t scriptTimerRevision;

static void clearScriptTimer(void) {
    ++scriptTimerRevision;
    if (scriptTimer) dispatch_source_cancel(scriptTimer);
    scriptTimer = nil;
}

bool platform_script_schedule(uint64_t generation, uint64_t token, uint32_t delay_ms) {
    if (!scriptConnection || generation != scriptGeneration) return false;
    clearScriptTimer();
    if (!token) return true;

    scriptTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!scriptTimer) return false;
    const uint64_t revision = scriptTimerRevision;
    dispatch_source_set_event_handler(scriptTimer, ^{
        if (scriptTimerRevision != revision || scriptGeneration != generation) return;
        clearScriptTimer();
        browser_script_timer(generation, token);
    });
    dispatch_source_set_timer(scriptTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay_ms * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_activate(scriptTimer);
    return true;
}

void platform_script_cancel(void) {
    clearScriptTimer();
    pendingScript = 0;
    scriptGeneration = 0;
    if (scriptConnection) xpc_connection_cancel(scriptConnection);
    scriptConnection = nil;
}

bool platform_script_send(uint64_t generation, uint64_t request, uint32_t command, uint32_t node, const uint8_t *payload, size_t length) {
    if (length > stardust_script_request_limit(command) || (length && !payload)) return false;
    if (generation != scriptGeneration) platform_script_cancel();
    if (pendingScript != 0) return false;
    if (!scriptConnection) {
        scriptConnection = xpc_connection_create(STARDUST_SCRIPT_SERVICE, dispatch_get_main_queue());
        if (!scriptConnection) return false;
        xpc_connection_set_event_handler(scriptConnection, ^(xpc_object_t event) { (void)event; });
        xpc_connection_resume(scriptConnection);
        scriptGeneration = generation;
    }

    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(message, "command", command);
    xpc_dictionary_set_uint64(message, "node", node);
    if (length) xpc_dictionary_set_data(message, "payload", payload, length);
    pendingScript = request;
    xpc_connection_t connection = scriptConnection;

    xpc_connection_send_message_with_reply(connection, message, dispatch_get_main_queue(), ^(xpc_object_t reply) {
        if (scriptConnection != connection || generation != scriptGeneration || request != pendingScript) return;
        pendingScript = 0;
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
            const char *description = xpc_get_type(reply) == XPC_TYPE_ERROR
                ? xpc_dictionary_get_string(reply, XPC_ERROR_KEY_DESCRIPTION) : NULL;
            platform_script_cancel();
            browser_script_reply(generation, request, NULL, 0,
                description ?: "The sandboxed JavaScript worker stopped.");
            return;
        }
        size_t size = 0;
        const void *bytes = xpc_dictionary_get_data(reply, "snapshot", &size);
        const char *problem = xpc_dictionary_get_string(reply, "problem");
        browser_script_reply(generation, request, bytes, size, problem);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ((command == 1 || command == 5) ? STARDUST_SCRIPT_STARTUP_MS : STARDUST_SCRIPT_TIMEOUT_MS) * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (scriptConnection != connection || generation != scriptGeneration || request != pendingScript) return;
        platform_script_cancel();
        browser_script_reply(generation, request, NULL, 0, "The sandboxed JavaScript worker timed out.");
    });
    return true;
}

void platform_script_pump(void) {
    @autoreleasepool {
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.02 repeats:NO block:^(NSTimer *unused) { (void)unused; }];
        [NSRunLoop.currentRunLoop addTimer:timer forMode:NSDefaultRunLoopMode];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        [timer invalidate];
    }
}

int platform_run(void) {
    @autoreleasepool {
        NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
        if (arguments.count == 2 && [arguments[1] isEqualToString:@"--smoke-jsc"]) {
            if (!browser_check_jsc() || !browser_check_controlled_script()) return 1;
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
            [transport.session invalidateAndCancel];
            transport = nil;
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
            [transport.session invalidateAndCancel];
            transport = nil;
            browser_shutdown();
            return result == 1 ? 0 : 1;
        }
        if (arguments.count > 1 && [arguments[1] isEqualToString:@"--script-origin"]) {
            if (arguments.count != 3 || !browser_set_script_origin(arguments[2].UTF8String)) {
                fputs("Expected --script-origin with one loopback HTTPS origin.\n", stderr);
                return 1;
            }
        }
        if (arguments.count == 3 && [arguments[1] isEqualToString:@"--capture-images"]) {
            NSURL *directory = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:NO
                    attributes:@{NSFilePosixPermissions: @0700} error:nil]) return 1;
            captureDirectory = directory;
        }
        if (arguments.count == 3 && (captureDirectory || [arguments[1] isEqualToString:@"--inspect-images"])) {
            inspectImages = true;
            initialAddress = [@"images " stringByAppendingString:arguments[2]];
        }
        if (arguments.count == 3 && [arguments[1] isEqualToString:@"--address"])
            initialAddress = arguments[2];
        openCache();
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyRegular];
        app = [[StardustApp alloc] init];
        application.delegate = app;
        [application run];
        if (captureDirectory) [NSFileManager.defaultManager removeItemAtURL:captureDirectory error:nil];
        [transport.session invalidateAndCancel];
        transport = nil;
        browser_shutdown();
    }
    return 0;
}
