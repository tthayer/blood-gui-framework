// Installs a native File menu in NSApp's main menu (Blood's macOS host
// installs fixed App/Edit/View/Window menus with no app-extensible API).
// Menu items carry no key equivalents (so chords still reach the app
// directly); instead each action posts the corresponding keyboard event
// back into the NSApp event queue, where the app's existing ⌘-key
// handling acts on it.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <string.h>

static BOOL g_installed = NO;
static BOOL g_right_installed = NO;
static BOOL g_icon_installed = NO;
static id g_guikit_menu_target = nil;
static double g_guikit_ctx_x = 0.0;
static double g_guikit_ctx_y = 0.0;
static BOOL g_guikit_ctx_valid = NO;

static void GuikitPostKey(NSUInteger modifiers, unsigned short keyCode) {
    CGEventRef cgEvent = CGEventCreateKeyboardEvent(NULL, keyCode, true);
    if (cgEvent == NULL) return;
    CGEventSetFlags(cgEvent, (CGEventFlags)modifiers);
    NSEvent *event = [NSEvent eventWithCGEvent:cgEvent];
    CFRelease(cgEvent);
    if (event != nil) {
        [NSApp postEvent:event atStart:NO];
    }
}

@interface GuikitMenuTarget : NSObject
- (void)menuPrint:(id)sender;
- (void)menuSave:(id)sender;
- (void)menuExportPdf:(id)sender;
- (void)menuExportMd:(id)sender;
- (void)menuExportOpml:(id)sender;
@end

@implementation GuikitMenuTarget
- (void)menuPrint:(id)sender {
    GuikitPostKey(NSEventModifierFlagCommand, 35);
}
- (void)menuSave:(id)sender {
    GuikitPostKey(NSEventModifierFlagCommand, 1);
}
- (void)menuExportPdf:(id)sender {
    GuikitPostKey(NSEventModifierFlagCommand | NSEventModifierFlagShift, 35);
}
- (void)menuExportMd:(id)sender {
    GuikitPostKey(NSEventModifierFlagCommand | NSEventModifierFlagShift, 46);
}
- (void)menuExportOpml:(id)sender {
    GuikitPostKey(NSEventModifierFlagCommand | NSEventModifierFlagShift, 31);
}
@end

static NSMenuItem *GuikitItem(NSString *title, SEL action, id target) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = target;
    return item;
}

// Blood's macOS host forwards right-mouse events straight to AppKit and
// never converts them to Blood events, so override the surface view's
// rightMouseDown: to synthesize a left click at the same spot (the engine
// hit-tests and selects as usual) followed by a ⌘⌥R chord the app maps
// to "open context panel for the selected row".
static void GuikitRightMouseDown(id self, SEL _cmd, NSEvent *event) {
    NSWindow *window = [(NSView *)self window];
    if (window == nil) return;
    NSPoint loc = [event locationInWindow];
    NSTimeInterval ts = [event timestamp];
    NSInteger wNum = [window windowNumber];
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                       location:loc
                                  modifierFlags:0
                                      timestamp:ts
                                   windowNumber:wNum
                                        context:nil
                                    eventNumber:0
                                     clickCount:1
                                        pressure:1.0];
    NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                     location:loc
                                modifierFlags:0
                                    timestamp:ts
                                 windowNumber:wNum
                                      context:nil
                                  eventNumber:0
                                   clickCount:1
                                      pressure:0.0];
    if (down != nil) [NSApp postEvent:down atStart:NO];
    if (up != nil) [NSApp postEvent:up atStart:NO];
    NSRect cb = [[[self window] contentView] bounds];
    double by = cb.size.height - loc.y;
    double bx = loc.x;
    double maxX = cb.size.width - 216.0;
    if (maxX < 0.0) maxX = 0.0;
    double maxY = cb.size.height - 176.0;
    if (maxY < 0.0) maxY = 0.0;
    g_guikit_ctx_x = bx > maxX ? maxX : bx;
    if (g_guikit_ctx_x < 0.0) g_guikit_ctx_x = 0.0;
    g_guikit_ctx_y = by > maxY ? maxY : by;
    if (g_guikit_ctx_y < 0.0) g_guikit_ctx_y = 0.0;
    g_guikit_ctx_valid = YES;
    GuikitPostKey(NSEventModifierFlagCommand | NSEventModifierFlagOption, 15);
}

static void GuikitInstallRightClick(void) {
    if (g_right_installed) return;
    Class cls = objc_getClass("UiMetalView");
    if (cls == Nil) return;
    Method m = class_getInstanceMethod(cls, @selector(rightMouseDown:));
    IMP imp = (IMP)GuikitRightMouseDown;
    if (m != NULL) {
        method_setImplementation(m, imp);
    } else {
        class_addMethod(cls, @selector(rightMouseDown:), imp, "v@:@");
    }
    g_right_installed = YES;
}

int guikit_window_size(double *w, double *h) {
    NSWindow *win = [NSApp keyWindow];
    if (win == nil || w == NULL || h == NULL) return 0;
    NSRect bounds = [[win contentView] bounds];
    *w = bounds.size.width;
    *h = bounds.size.height;
    return 1;
}

// Starts security-scoped access for a panel-chosen URL (idempotent per
// path, held for the process lifetime). Returns 1 when access was
// started (or already held), 0 when the path is not security-scoped
// (unsandboxed processes rely on TCC grants instead; callers should
// still attempt the read/write after calling this).
static NSMutableSet *g_guikit_accessed_paths = nil;

int guikit_access_path(const char *path_bytes, size_t path_len) {
    if (path_bytes == NULL || path_len == 0) return 0;
    NSString *path = [[NSString alloc] initWithBytes:path_bytes length:path_len encoding:NSUTF8StringEncoding];
    if (path == nil) return 0;
    @synchronized (g_guikit_accessed_paths) {
        if (g_guikit_accessed_paths == nil) g_guikit_accessed_paths = [[NSMutableSet alloc] init];
        if ([g_guikit_accessed_paths containsObject:path]) return 1;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    if (url == nil) return 0;
    if (![url startAccessingSecurityScopedResource]) return 0;
    @synchronized (g_guikit_accessed_paths) {
        [g_guikit_accessed_paths addObject:path];
    }
    return 1;
}

// Writes the executable's directory (no trailing slash) into `out`
// (capacity `cap`), returning the byte length written, or 0 on error.
// Useful for resolving bundle-relative resources when launched via
// LaunchServices (where the process CWD is `/`).
int guikit_executable_dir(char *out, size_t cap) {
    if (out == NULL || cap == 0) return 0;
    char tmp[4096];
    uint32_t size = sizeof(tmp);
    if (_NSGetExecutablePath(tmp, &size) != 0) return 0;
    size_t len = strlen(tmp);
    size_t last_slash = len;
    while (last_slash > 0 && tmp[last_slash - 1] != '/') last_slash--;
    size_t dirlen = last_slash > 0 ? last_slash - 1 : 0;
    if (dirlen == 0 && len > 0 && tmp[0] == '/') dirlen = 1;
    size_t n = dirlen < cap ? dirlen : cap;
    memcpy(out, tmp, n);
    return (int)n;
}

int guikit_system_dark(void) {
    NSAppearance *appearance = [NSApp effectiveAppearance];
    if (appearance == nil) return 0;
    NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    return [match isEqualToString:NSAppearanceNameDarkAqua] ? 1 : 0;
}

int guikit_last_right_click(double *x, double *y) {
    if (!g_guikit_ctx_valid || x == NULL || y == NULL) return 0;
    *x = g_guikit_ctx_x;
    *y = g_guikit_ctx_y;
    return 1;
}

// Draws a rounded-tile application icon with the given label (first
// glyph(s) of `label`, e.g. "M") and sets it as NSApp's icon.
int guikit_install_icon(const char *label_bytes, size_t label_len) {
    if (g_icon_installed) return 1;
    if (NSApp == nil) return 0;
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(512, 512)];
    [img lockFocus];
    NSRect rect = NSMakeRect(16, 16, 480, 480);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:96 yRadius:96];
    [[NSColor colorWithSRGBRed:0.0 green:0.4 blue:0.8 alpha:1.0] setFill];
    [path fill];
    NSString *label = @"M";
    if (label_bytes != NULL && label_len > 0) {
        NSString *text = [[NSString alloc] initWithBytes:label_bytes length:label_len encoding:NSUTF8StringEncoding];
        if (text != nil && [text length] > 0) label = text;
    }
    NSFont *font = [NSFont boldSystemFontOfSize:300];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: [NSColor whiteColor],
    };
    NSSize textSize = [label sizeWithAttributes:attrs];
    [label drawAtPoint:NSMakePoint(256 - textSize.width / 2, 256 - textSize.height / 2) withAttributes:attrs];
    [img unlockFocus];
    [NSApp setApplicationIconImage:img];
    g_icon_installed = YES;
    return 1;
}

// TEMPLATE: adapt the File menu items and their posted key chords to your
// app, and register matching View.key handlers for those chords in Blood.
// Items deliberately carry no key equivalents: AppKit would intercept the
// chord and re-trigger the action instead of delivering it to the app.
int guikit_install_menu(void) {
    GuikitInstallRightClick();
    if (g_installed) return 1;
    NSMenu *bar = [NSApp mainMenu];
    if (bar == nil) return 0;
    for (NSMenuItem *existing in [bar itemArray]) {
        if ([[existing title] isEqualToString:@"File"]) {
            g_installed = YES;
            return 1;
        }
    }
    g_guikit_menu_target = [[GuikitMenuTarget alloc] init];
    NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];
    [fileMenu addItem:GuikitItem(@"Print…    ⌘P", @selector(menuPrint:), g_guikit_menu_target)];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItem:GuikitItem(@"Export PDF…    ⇧⌘P", @selector(menuExportPdf:), g_guikit_menu_target)];
    [fileMenu addItem:GuikitItem(@"Export Markdown…    ⇧⌘M", @selector(menuExportMd:), g_guikit_menu_target)];
    [fileMenu addItem:GuikitItem(@"Export OPML…    ⇧⌘O", @selector(menuExportOpml:), g_guikit_menu_target)];
    [fileMenu addItem:[NSMenuItem separatorItem]];
    [fileMenu addItem:GuikitItem(@"Save    ⌘S", @selector(menuSave:), g_guikit_menu_target)];
    NSMenuItem *fileItem = [[NSMenuItem alloc] init];
    [fileItem setSubmenu:fileMenu];
    NSUInteger index = 1;
    if ([bar numberOfItems] < index) index = [bar numberOfItems];
    [bar insertItem:fileItem atIndex:index];
    g_installed = YES;
    return 1;
}
