#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>
#include <signal.h>

static NSString *const ResolvePath = @"/DaVinci Resolve.app/Contents/MacOS/Resolve";

static id attribute(AXUIElementRef element, CFStringRef name) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, name, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static CGRect frameOf(AXUIElementRef element) {
    CGPoint position;
    CGSize size;
    id p = attribute(element, kAXPositionAttribute);
    id s = attribute(element, kAXSizeAttribute);
    if (!p || !s || !AXValueGetValue((__bridge AXValueRef)p, kAXValueCGPointType, &position) ||
        !AXValueGetValue((__bridge AXValueRef)s, kAXValueCGSizeType, &size)) return CGRectNull;
    return (CGRect){position, size};
}

static CGWindowID windowNumber(pid_t pid, CGRect frame) {
    if (CGRectIsNull(frame)) return kCGNullWindowID;
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
    CGWindowID result = kCGNullWindowID;
    for (NSDictionary *window in list) {
        if ([window[(__bridge NSString *)kCGWindowOwnerPID] intValue] != pid) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge NSString *)kCGWindowBounds], &bounds)) continue;
        if (fabs(bounds.origin.x - frame.origin.x) > 2 || fabs(bounds.origin.y - frame.origin.y) > 2 ||
            fabs(bounds.size.width - frame.size.width) > 2 || fabs(bounds.size.height - frame.size.height) > 2) continue;
        if (result != kCGNullWindowID) return kCGNullWindowID;
        result = [window[(__bridge NSString *)kCGWindowNumber] unsignedIntValue];
    }
    return result;
}

static void findTimelineTabs(AXUIElementRef element, NSString *title, NSMutableArray *matches, int depth) {
    if (depth > 9) return;
    if ([attribute(element,kAXRoleAttribute) isEqual:@"AXGroup"] &&
        [attribute(element,kAXTitleAttribute) isEqual:title]) {
        CGRect bounds = frameOf(element);
        if (bounds.size.width > 200 && bounds.size.height >= 14 && bounds.size.height <= 46) {
            [matches addObject:[NSValue valueWithRect:bounds]];
        }
    }
    for (id child in attribute(element,kAXChildrenAttribute)) {
        findTimelineTabs((__bridge AXUIElementRef)child, title, matches, depth + 1);
    }
}

static CGImageRef captureWindow(CGWindowID number) {
    char directory[] = "/tmp/dafenqi-beat-image.XXXXXX";
    if (!mkdtemp(directory)) return NULL;
    NSString *folder = [NSString stringWithUTF8String:directory];
    NSString *path = [folder stringByAppendingPathComponent:@"window.png"];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
    task.arguments = @[@"-x", @"-o", @"-a", [NSString stringWithFormat:@"-l%u", number], path];
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    CGImageRef image = NULL;
    if ([task launchAndReturnError:NULL]) {
        [task waitUntilExit];
        if (task.terminationStatus == 0) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            CGImageSourceRef source = data ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
            if (source) {
                image = CGImageSourceCreateImageAtIndex(source, 0,
                    (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageSourceShouldCacheImmediately:@YES});
                CFRelease(source);
            }
        }
    }
    [NSFileManager.defaultManager removeItemAtPath:folder error:NULL];
    return image;
}

typedef struct {
    int left, right, y;
} Border;

static BOOL isSelectionRed(const uint8_t *pixel) {
    return abs((int)pixel[0] - 234) <= 9 &&
           abs((int)pixel[1] - 86) <= 10 &&
           abs((int)pixel[2] - 66) <= 10;
}

static BOOL hasVerticalBorder(const uint8_t *pixels, size_t width, int x, int top, int bottom, int tolerance) {
    int samples = 0;
    for (int y = top + tolerance; y < bottom - tolerance; y += tolerance) {
        for (int offset = -tolerance; offset <= tolerance; offset++) {
            int column = x + offset;
            if (column >= 0 && column < (int)width && isSelectionRed(pixels + ((size_t)y * width + column) * 4)) {
                samples++;
                break;
            }
        }
    }
    return samples * tolerance * 3 >= bottom - top;
}

static BOOL locateClip(CGImageRef image, CGRect window, CGRect tabs, CGPoint *point) {
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    double scale = width / window.size.width;
    if (scale < 0.9 || scale > 3.1 || height > 9000 || width > 12000 ||
        fabs(height / window.size.height - scale) > 0.02) return NO;
    CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, width * 4, color,
                            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(color);
    if (!context) return NO;
    CGContextDrawImage(context, CGRectMake(0,0,width,height), image);
    const uint8_t *pixels = CGBitmapContextGetData(context);
    int minX = MAX(0, (int)((CGRectGetMinX(tabs) - CGRectGetMinX(window) + 70) * scale));
    int maxX = MIN((int)width, (int)((CGRectGetMaxX(tabs) - CGRectGetMinX(window)) * scale));
    int minY = MAX(0, (int)((CGRectGetMaxY(tabs) - CGRectGetMinY(window) + 16) * scale));
    int maxY = (int)(height - 40 * scale);
    int tolerance = MAX(2, (int)ceil(scale * 2));
    int playheadGap = (int)ceil(scale * 8);
    int minWidth = (int)(22 * scale);
    Border borders[512];
    int count = 0;
    for (int y = minY; y < maxY; y++) {
        int left = -1, right = -1;
        for (int x = minX; x <= maxX; x++) {
            if (x < maxX && isSelectionRed(pixels + ((size_t)y * width + x) * 4)) {
                if (left < 0) left = x;
                right = x;
                continue;
            }
            if (left < 0 || (x < maxX && x - right <= playheadGap)) continue;
            if (right - left >= minWidth) {
                BOOL sameBorder = NO;
                for (int i = count - 1; i >= 0 && y - borders[i].y <= tolerance; i--) {
                    if (abs(borders[i].left - left) <= tolerance && abs(borders[i].right - right) <= tolerance) {
                        sameBorder = YES;
                        break;
                    }
                }
                if (!sameBorder) {
                    if (count == (int)(sizeof(borders)/sizeof(borders[0]))) { CGContextRelease(context); return NO; }
                    borders[count++] = (Border){left, right, y};
                }
            }
            left = -1;
        }
    }
    int matches = 0;
    for (int top = 0; top < count; top++) {
        for (int bottom = top + 1; bottom < count; bottom++) {
            Border a = borders[top], b = borders[bottom];
            int dy = b.y - a.y;
            if (dy > 240 * scale) break;
            if (dy < 12 * scale || abs(a.left - b.left) > tolerance || abs(a.right - b.right) > tolerance) continue;
            BOOL sideVisible = hasVerticalBorder(pixels,width,a.left,a.y,b.y,tolerance) ||
                               hasVerticalBorder(pixels,width,a.right,a.y,b.y,tolerance);
            // With a zoomed timeline, both clip ends can be beyond the viewport.
            int viewportWidth = maxX - minX;
            BOOL spansViewport = maxX - a.right <= 12 * scale &&
                a.left - minX <= viewportWidth * 0.23 && a.right - a.left >= viewportWidth * 0.65;
            if (!sideVisible && !spansViewport) continue;
            CGPoint candidate = {window.origin.x + (a.left + a.right) / (2.0 * scale),
                                 window.origin.y + (a.y + (b.y - a.y) * 0.70) / scale};
            if (matches && fabs(candidate.x - point->x) < 5 && fabs(candidate.y - point->y) < 5) continue;
            *point = candidate;
            matches++;
        }
    }
    CGContextRelease(context);
    return matches == 1;
}

static NSString *clipLabel(NSString *label) {
    NSCharacterSet *punctuation = NSCharacterSet.alphanumericCharacterSet.invertedSet;
    return [[[label lowercaseString] componentsSeparatedByCharactersInSet:punctuation] componentsJoinedByString:@""];
}

static BOOL locateClipName(CGImageRef image, CGRect window, CGRect tabs, NSString *title, CGPoint *point) {
    NSString *requested = clipLabel(title);
    if (requested.length < 4) return NO;
    double scale = CGImageGetWidth(image) / window.size.width;
    if (scale < 0.9 || scale > 3.1 || CGImageGetHeight(image) > 9000) return NO;
    CGRect region = CGRectMake((CGRectGetMinX(tabs) - CGRectGetMinX(window) + 70) * scale,
                              (CGRectGetMaxY(tabs) - CGRectGetMinY(window) + 16) * scale,
                              (tabs.size.width - 70) * scale, 0);
    region.size.height = CGImageGetHeight(image) - CGRectGetMinY(region) - 40 * scale;
    if (CGRectIsEmpty(region)) return NO;
    CGImageRef cropped = CGImageCreateWithImageInRect(image, region);
    if (!cropped) return NO;

    VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
    BOOL ascii = [requested canBeConvertedToEncoding:NSASCIIStringEncoding];
    request.recognitionLevel = ascii ? VNRequestTextRecognitionLevelFast : VNRequestTextRecognitionLevelAccurate;
    request.usesLanguageCorrection = NO;
    NSArray *supported = [request supportedRecognitionLanguagesAndReturnError:NULL];
    if (!ascii && [supported containsObject:@"zh-Hans"]) request.recognitionLanguages = @[@"zh-Hans",@"en-US"];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cropped options:@{}];
    BOOL read = [handler performRequests:@[request] error:NULL];
    CGImageRelease(cropped);
    if (!read) return NO;
    int count = 0;
    for (VNRecognizedTextObservation *observation in request.results) {
        VNRecognizedText *best = [observation topCandidates:1].firstObject;
        NSString *text = clipLabel(best.string);
        NSUInteger prefix = 0, limit = MIN(requested.length,text.length);
        while (prefix < limit && [requested characterAtIndex:prefix] == [text characterAtIndex:prefix]) prefix++;
        if (prefix < MIN(requested.length, 8) || (prefix != limit && prefix < 14)) continue;
        CGRect bounds = observation.boundingBox;
        double lineHeight = bounds.size.height * region.size.height / scale;
        if (lineHeight < 6 || lineHeight > 24) continue;
        point->x = window.origin.x + (region.origin.x + CGRectGetMidX(bounds) * region.size.width) / scale;
        point->y = window.origin.y + (region.origin.y + (1 - CGRectGetMaxY(bounds)) * region.size.height) / scale - 4;
        count++;
    }
    return count == 1;
}

static BOOL frontmost(pid_t pid) {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    return app.processIdentifier == pid && [app.executableURL.path hasSuffix:ResolvePath];
}

static BOOL pointInWindow(AXUIElementRef window, pid_t pid, CGPoint point) {
    AXUIElementRef system = AXUIElementCreateSystemWide();
    AXUIElementRef hit = NULL;
    AXError status = AXUIElementCopyElementAtPosition(system,point.x,point.y,&hit);
    id hitWindow = hit ? attribute(hit,kAXWindowAttribute) : nil;
    if (!hitWindow && hit) {
        id parent = attribute(hit,kAXParentAttribute);
        for (int n = 0; parent && n < 12; n++) {
            AXUIElementRef e = (__bridge AXUIElementRef)parent;
            if ([attribute(e,kAXRoleAttribute) isEqual:@"AXWindow"]) {
                hitWindow = parent;
                break;
            }
            parent = attribute(e,kAXParentAttribute);
        }
    }
    pid_t hitPID = 0;
    if (hit) AXUIElementGetPid(hit, &hitPID);
    BOOL correct = status == kAXErrorSuccess && hitPID == pid && hitWindow &&
        (CFEqual(window,(__bridge CFTypeRef)hitWindow) ||
         CGRectEqualToRect(frameOf(window),frameOf((__bridge AXUIElementRef)hitWindow)));
    if (hit) CFRelease(hit);
    CFRelease(system);
    return correct;
}

static void clickClip(CGPoint point) {
    CGWarpMouseCursorPosition(point);
    CGEventRef down = CGEventCreateMouseEvent(NULL,kCGEventLeftMouseDown,point,kCGMouseButtonLeft);
    CGEventRef up = CGEventCreateMouseEvent(NULL,kCGEventLeftMouseUp,point,kCGMouseButtonLeft);
    if (down && up) {
        CGEventSetFlags(down,kCGEventFlagMaskControl);
        CGEventSetFlags(up,kCGEventFlagMaskControl);
        CGEventSetIntegerValueField(down,kCGMouseEventClickState,1);
        CGEventSetIntegerValueField(up,kCGMouseEventClickState,1);
        CGEventPost(kCGHIDEventTap,down);
        usleep(50000);
        CGEventPost(kCGHIDEventTap,up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static void escapeMenu(void) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL,53,true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL,53,false);
    if (down && up) {
        CGEventSetFlags(down,0);
        CGEventSetFlags(up,0);
        CGEventPost(kCGHIDEventTap,down);
        CGEventPost(kCGHIDEventTap,up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static id beatCommand(AXUIElementRef application, pid_t pid, CGWindowID *menuNumber) {
    id found = nil;
    for (id window in attribute(application,kAXWindowsAttribute)) {
        AXUIElementRef win = (__bridge AXUIElementRef)window;
        if ([attribute(win,kAXTitleAttribute) length]) continue;
        for (id menu in attribute(win,kAXChildrenAttribute)) {
            AXUIElementRef m = (__bridge AXUIElementRef)menu;
            if (![attribute(m,kAXRoleAttribute) isEqual:@"AXMenu"]) continue;
            for (id item in attribute(m,kAXChildrenAttribute)) {
                AXUIElementRef e = (__bridge AXUIElementRef)item;
                NSString *title = attribute(e,kAXTitleAttribute);
                if (![title isEqual:@"显示音乐节拍"] && ![title isEqual:@"Show Music Beats"]) continue;
                if (found) return nil;
                *menuNumber = windowNumber(pid,frameOf(win));
                if (*menuNumber == kCGNullWindowID) return nil;
                found = item;
            }
        }
    }
    return found;
}

static NSString *openClipMenu(AXUIElementRef application, pid_t pid, NSString *project, NSString *timeline, NSString *clipName) {
    if (!CGPreflightScreenCaptureAccess()) {
        CGRequestScreenCaptureAccess();
        return @"screen-permission";
    }
    CGWindowID already = kCGNullWindowID;
    if (beatCommand(application,pid,&already)) return @"menu-open";
    NSMutableArray *windows = [NSMutableArray array];
    for (id window in attribute(application,kAXWindowsAttribute)) {
        if ([attribute((__bridge AXUIElementRef)window,kAXTitleAttribute) isEqual:project]) [windows addObject:window];
    }
    if (windows.count != 1) return @"window";
    AXUIElementRef window = (__bridge AXUIElementRef)windows[0];
    CGRect frame = frameOf(window);
    CGWindowID number = windowNumber(pid,frame);
    NSMutableArray *tabs = [NSMutableArray array];
    findTimelineTabs(window,timeline,tabs,0);
    if (number == kCGNullWindowID || tabs.count != 1) return @"window";
    CGRect tabFrame = [tabs[0] rectValue];
    CGImageRef image = captureWindow(number);
    if (!image) return @"capture";
    CGPoint point;
    BOOL visible = locateClip(image,frame,tabFrame,&point) || locateClipName(image,frame,tabFrame,clipName,&point);
    CGImageRelease(image);
    if (!visible) return @"clip";
    if (!frontmost(pid)) return @"focus";
    if (windowNumber(pid,frameOf(window)) != number) return @"window";
    if (!pointInWindow(window,pid,point)) return @"occluded";
    CGEventRef current = CGEventCreate(NULL);
    CGPoint oldPoint = current ? CGEventGetLocation(current) : point;
    if (current) CFRelease(current);
    clickClip(point);
    for (int i = 0; i < 20 && frontmost(pid); i++) {
        CGWindowID popup = kCGNullWindowID;
        if (beatCommand(application,pid,&popup)) {
            return [NSString stringWithFormat:@"menu %u %.2f %.2f %.2f %.2f",
                popup, point.x, point.y, oldPoint.x, oldPoint.y];
        }
        usleep(25000);
    }
    // Do not send Escape to the editor unless the expected menu can be identified.
    return @"menu";
}

static NSString *changeMenu(AXUIElementRef application, pid_t pid, NSString *operation, char **args) {
    CGWindowID number = kCGNullWindowID;
    id command = beatCommand(application,pid,&number);
    if (!command || number != strtoul(args[2],NULL,10) || !frontmost(pid)) return @"menu-changed";
    AXUIElementRef item = (__bridge AXUIElementRef)command;
    NSString *result = @"ok";
    if ([operation isEqual:@"dismiss"]) {
        escapeMenu();
    } else {
        id checked = attribute(item,kAXValueAttribute);
        BOOL desired = [operation isEqual:@"show"];
        if (![checked isKindOfClass:NSNumber.class] || [attribute(item,kAXEnabledAttribute) isEqual:@NO]) {
            escapeMenu();
            result = @"menu-state";
        } else if ([checked boolValue] == desired) {
            escapeMenu();
        } else if (AXUIElementPerformAction(item,kAXPressAction) != kAXErrorSuccess) {
            result = @"menu-action";
        }
    }
    CGEventRef current = CGEventCreate(NULL);
    if (current) {
        CGPoint position = CGEventGetLocation(current);
        CFRelease(current);
        if (fabs(position.x - atof(args[3])) < 2 && fabs(position.y - atof(args[4])) < 2) {
            CGWarpMouseCursorPosition(CGPointMake(atof(args[5]),atof(args[6])));
        }
    }
    return result;
}

static void helperTimeout(int signalNumber) {
    (void)signalNumber;
    static const char message[] = "menu-timeout\n";
    write(STDOUT_FILENO,message,sizeof(message)-1);
    _exit(0);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 5 && argc != 7) return 2;
        signal(SIGALRM,helperTimeout);
        alarm(12);
        NSString *operation = [NSString stringWithUTF8String:argv[1]];
        NSRunningApplication *resolve = NSWorkspace.sharedWorkspace.frontmostApplication;
        pid_t pid = resolve.processIdentifier;
        if (!frontmost(pid)) { puts("focus"); return 0; }
        if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES}) ||
            !CGPreflightPostEventAccess()) {
            puts("accessibility");
            return 0;
        }
        AXUIElementRef application = AXUIElementCreateApplication(pid);
        AXUIElementSetMessagingTimeout(application,0.4);
        NSString *result = nil;
        if (argc == 5 && [operation isEqual:@"open"]) {
            result = openClipMenu(application,pid,[NSString stringWithUTF8String:argv[2]],
                                  [NSString stringWithUTF8String:argv[3]], [NSString stringWithUTF8String:argv[4]]);
        } else if (argc == 7 && [@[@"show",@"hide",@"dismiss"] containsObject:operation]) {
            result = changeMenu(application,pid,operation,argv);
        }
        CFRelease(application);
        if (result) puts(result.UTF8String);
        return result ? 0 : 2;
    }
}
