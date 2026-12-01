// SPDX-License-Identifier: MIT
// CoolFolder — outlines for folders and the Dock, a Dock without its blurred
// background. Author: qweasdhxy.
//
// iOS 16/17 home screen facts this relies on (checked on iOS 17.1.1):
//  - SBDockView carries its panel in -backgroundView, an MTMaterialView.
//  - An open folder's panel is SBFolderBackgroundView, one MTMaterialView
//    inside it.
//  - MTMaterialView has -setBlurEnabled:, so the blur goes away while the
//    tint stays.
//  - UIView has the private -_continuousCornerRadius, which is the radius the
//    panel is drawn with.
// A panel is found by walking the visible windows, so nothing here depends on
// the exact SpringBoard class layout beyond those names.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <notify.h>
#import <substrate.h>

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(APELIN_PACKAGE_ID, "coolfolder");
    });
    return log;
}

#pragma mark - The little of the private classes this needs

@protocol CFCornerRadius <NSObject>
- (CGFloat)_continuousCornerRadius;
@end

@protocol CFMaterial <NSObject>
- (BOOL)isBlurEnabled;
- (void)setBlurEnabled:(BOOL)enabled;
@end

@protocol CFDock <NSObject>
- (UIView *)backgroundView;
@end

@interface CFCoolFolderBorderView : UIView
@property (nonatomic, assign) CGFloat radius;
- (void)applyRadius:(CGFloat)radius lineWidth:(CGFloat)width color:(UIColor *)color;
@end

@implementation CFCoolFolderBorderView {
    CAShapeLayer *_stroke;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        _stroke = [CAShapeLayer layer];
        _stroke.fillColor = [UIColor clearColor].CGColor;
        _stroke.lineJoin = kCALineJoinRound;
        [self.layer addSublayer:_stroke];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _stroke.frame = self.bounds;
    [self updatePath];
}

- (void)applyRadius:(CGFloat)radius lineWidth:(CGFloat)width color:(UIColor *)color {
    self.radius = radius;
    _stroke.lineWidth = width;
    _stroke.strokeColor = color.CGColor;
    CGFloat scale = self.traitCollection.displayScale;
    _stroke.contentsScale = scale > 0 ? scale : [UIScreen mainScreen].scale;
    _stroke.frame = self.bounds;
    [self updatePath];
}

- (void)updatePath {
    CGFloat width = _stroke.lineWidth > 0 ? _stroke.lineWidth : 1.0;
    CGRect rect = CGRectInset(self.bounds, width / 2.0, width / 2.0);
    if (rect.size.width <= 1.0 || rect.size.height <= 1.0) {
        _stroke.path = NULL;
        return;
    }
    CGFloat radius = MAX(0.0, self.radius - width / 2.0);
    radius = MIN(radius, MIN(rect.size.width, rect.size.height) / 2.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
    _stroke.path = path.CGPath;
}

@end

#pragma mark - Settings

typedef struct {
    BOOL enabled;
    BOOL dockHideBlur;
    BOOL dockBorder;
    BOOL folderHideBlur;
    BOOL folderBorder;
    CGFloat borderWidth;
    CGFloat borderAlpha;
    NSInteger colorIndex;
} CFSettings;

static BOOL CFPrefBool(CFStringRef key, BOOL fallback) {
    Boolean ok = false;
    Boolean value = CFPreferencesGetAppBooleanValue(key, CFSTR(APELIN_PACKAGE_ID), &ok);
    return ok ? (BOOL)value : fallback;
}

static double CFPrefNumber(CFStringRef key, double fallback) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(key, CFSTR(APELIN_PACKAGE_ID));
    if (value == NULL) {
        return fallback;
    }
    double result = fallback;
    CFTypeID type = CFGetTypeID(value);
    if (type == CFNumberGetTypeID()) {
        double number = fallback;
        CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &number);
        result = number;
    } else if (type == CFStringGetTypeID()) {
        result = [(__bridge NSString *)value doubleValue];
    }
    CFRelease(value);
    return result;
}

static CFSettings CFReadSettings(void) {
    CFSettings settings;
    memset(&settings, 0, sizeof(settings));
    settings.enabled = CFPrefBool(CFSTR("Enabled"), YES);
    settings.dockHideBlur = CFPrefBool(CFSTR("DockHideBlur"), YES);
    settings.dockBorder = CFPrefBool(CFSTR("DockBorder"), YES);
    settings.folderHideBlur = CFPrefBool(CFSTR("FolderHideBlur"), NO);
    settings.folderBorder = CFPrefBool(CFSTR("FolderBorder"), YES);
    settings.borderWidth = (CGFloat)CFPrefNumber(CFSTR("BorderWidth"), 1.0);
    settings.borderAlpha = (CGFloat)CFPrefNumber(CFSTR("BorderAlpha"), 0.35);
    settings.colorIndex = (NSInteger)CFPrefNumber(CFSTR("BorderColor"), 0);
    if (settings.borderWidth < 0.0) {
        settings.borderWidth = 0.0;
    }
    if (settings.borderAlpha <= 0.0) {
        settings.borderAlpha = 1.0;
    }
    return settings;
}

static UIColor *CFBorderColor(NSInteger index) {
    switch (index) {
        case 1: return [UIColor whiteColor];
        case 2: return [UIColor blackColor];
        case 3: return [UIColor colorWithWhite:0.55 alpha:1.0];
        case 4: return [UIColor systemBlueColor];
        case 5: return [UIColor systemPurpleColor];
        case 6: return [UIColor systemPinkColor];
        default: break;
    }
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark ? [UIColor whiteColor] : [UIColor blackColor];
    }];
}

#pragma mark - Material and geometry helpers

static BOOL CFIsMaterial(UIView *view) {
    Class material = objc_getClass("MTMaterialView");
    if (material != Nil && [view isKindOfClass:material]) {
        return YES;
    }
    const char *name = object_getClassName(view);
    return name != NULL && strstr(name, "MaterialView") != NULL;
}

static UIView *CFFindMaterial(UIView *root, int depth) {
    if (CFIsMaterial(root)) {
        return root;
    }
    if (depth <= 0) {
        return nil;
    }
    for (UIView *view in root.subviews) {
        UIView *found = CFFindMaterial(view, depth - 1);
        if (found != nil) {
            return found;
        }
    }
    return nil;
}

static void CFSetBlur(UIView *root, BOOL enabled) {
    if (CFIsMaterial(root) && [root respondsToSelector:@selector(setBlurEnabled:)] &&
        [root respondsToSelector:@selector(isBlurEnabled)]) {
        @try {
            id<CFMaterial> material = (id<CFMaterial>)root;
            if ([material isBlurEnabled] != enabled) {
                [material setBlurEnabled:enabled];
            }
        } @catch (NSException *exception) {
            os_log(TweakLog(), "setBlurEnabled failed on %{public}s: %{public}s",
                   object_getClassName(root), exception.reason.UTF8String);
        }
    }
    for (UIView *view in root.subviews) {
        CFSetBlur(view, enabled);
    }
}

static CGFloat CFPanelRadius(UIView *view) {
    CGFloat radius = 0.0;
    if ([view respondsToSelector:@selector(_continuousCornerRadius)]) {
        @try {
            radius = [(id<CFCornerRadius>)view _continuousCornerRadius];
        } @catch (NSException *exception) {
            radius = 0.0;
        }
    }
    if (radius <= 0.5) {
        radius = view.layer.cornerRadius;
    }
    return radius;
}

static BOOL CFNameEndsWith(const char *name, const char *suffix) {
    if (name == NULL || suffix == NULL) {
        return NO;
    }
    size_t nameLength = strlen(name);
    size_t suffixLength = strlen(suffix);
    return nameLength >= suffixLength && strcmp(name + nameLength - suffixLength, suffix) == 0;
}

#pragma mark - Applying

static NSHashTable<UIView *> *CFOutlines(void) {
    static NSHashTable *outlines;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        outlines = [NSHashTable weakObjectsHashTable];
    });
    return outlines;
}

static CFCoolFolderBorderView *CFOutlineIn(UIView *container) {
    for (UIView *view in container.subviews) {
        if ([view isKindOfClass:[CFCoolFolderBorderView class]]) {
            return (CFCoolFolderBorderView *)view;
        }
    }
    return nil;
}

#if DEBUG
static void CFTreeDescription(UIView *view, int depth, NSMutableString *into) {
    NSString *radius = @"";
    CGFloat r = CFPanelRadius(view);
    if (r > 0.5) {
        radius = [NSString stringWithFormat:@" radius=%.1f", r];
    }
    [into appendFormat:@"\n%*s%s %@ blur=%@%@", depth * 2, "", object_getClassName(view),
                       NSStringFromCGRect(view.frame),
                       CFIsMaterial(view) ? ([view respondsToSelector:@selector(isBlurEnabled)] ?
                                             ([(id<CFMaterial>)view isBlurEnabled] ? @"on" : @"off") : @"?") : @"-",
                       radius];
    if (depth >= 5) {
        return;
    }
    for (UIView *child in view.subviews) {
        CFTreeDescription(child, depth + 1, into);
    }
}

static void CFDiagnose(UIView *container, UIView *panel) {
    static NSMutableSet<NSString *> *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        seen = [NSMutableSet set];
    });
    NSString *key = [NSString stringWithFormat:@"%s|%s", object_getClassName(container), object_getClassName(panel)];
    if ([seen containsObject:key]) {
        static NSTimeInterval lastLog = 0;
        NSTimeInterval now = CACurrentMediaTime();
        if (now - lastLog < 6.0) {
            return;
        }
        lastLog = now;
        os_log(TweakLog(), "panel %{public}s/%{public}s frame=%{public}@ radius=%{public}.1f",
               object_getClassName(container), object_getClassName(panel),
               NSStringFromCGRect(panel.frame), CFPanelRadius(panel));
        return;
    }
    [seen addObject:key];
    NSMutableString *text = [NSMutableString string];
    CFTreeDescription(container, 0, text);
    os_log(TweakLog(), "panel %{public}s/%{public}s tree:%{public}s",
           object_getClassName(container), object_getClassName(panel), text.UTF8String);
}
#endif

static void CFApplyPanel(UIView *container, UIView *panel, BOOL hideBlur, BOOL border, const CFSettings *settings) {
    if (panel == nil || container == nil) {
        return;
    }
    CFSetBlur(panel, !hideBlur);

    CFCoolFolderBorderView *outline = CFOutlineIn(container);
    CGFloat width = border ? settings->borderWidth : 0.0;
    if (width < 0.1) {
        if (outline != nil) {
            [outline removeFromSuperview];
        }
        return;
    }

    CGRect rect = [panel convertRect:panel.bounds toView:container];
    if (rect.size.width < 8.0 || rect.size.height < 8.0) {
        return;
    }
    CGFloat radius = CFPanelRadius(panel);
    if (radius <= 0.5) {
        radius = CFPanelRadius(container);
    }
    if (radius <= 0.5) {
        radius = MIN(rect.size.width, rect.size.height) * 0.16;
    }

    if (outline == nil) {
        outline = [[CFCoolFolderBorderView alloc] initWithFrame:rect];
        [container addSubview:outline];
        [CFOutlines() addObject:outline];
    }
    outline.frame = rect;
    UIColor *color = [CFBorderColor(settings->colorIndex) colorWithAlphaComponent:settings->borderAlpha];
    [outline applyRadius:radius lineWidth:width color:color];
    [container bringSubviewToFront:outline];

#if DEBUG
    CFDiagnose(container, panel);
#endif
}

static void CFApplyDock(UIView *dock, const CFSettings *settings) {
    UIView *panel = nil;
    if ([dock respondsToSelector:@selector(backgroundView)]) {
        panel = [(id<CFDock>)dock backgroundView];
    }
    if (panel == nil) {
        panel = CFFindMaterial(dock, 4);
    }
    if (panel == nil) {
        panel = dock;
    }
    CFApplyPanel(dock, panel, settings->dockHideBlur, settings->dockBorder, settings);
}

static void CFApplyFolder(UIView *background, const CFSettings *settings) {
    UIView *panel = CFFindMaterial(background, 4);
    if (panel == nil) {
        panel = background;
    }
    CFApplyPanel(background, panel, settings->folderHideBlur, settings->folderBorder, settings);
}

static void CFWalkView(UIView *view, const CFSettings *settings, int depth) {
    if (depth > 40 || view.isHidden || view.alpha < 0.01) {
        return;
    }
    const char *name = object_getClassName(view);
    if (name != NULL) {
        if (strcmp(name, "SBFolderBackgroundView") == 0) {
            CFApplyFolder(view, settings);
        } else if (CFNameEndsWith(name, "DockView")) {
            CFApplyDock(view, settings);
        }
    }
    NSArray<UIView *> *subviews = view.subviews;
    if (subviews.count == 0) {
        return;
    }
    for (UIView *child in subviews) {
        CFWalkView(child, settings, depth + 1);
    }
}

static void CFReconcile(void) {
    static BOOL applied = NO;
    CFSettings settings = CFReadSettings();
    if (!settings.enabled && !applied) {
        return;
    }
    CFSettings effective = settings;
    if (!settings.enabled) {
        effective.dockBorder = NO;
        effective.folderBorder = NO;
        effective.dockHideBlur = NO;
        effective.folderHideBlur = NO;
        effective.borderWidth = 0.0;
    }
    UIApplication *application = [UIApplication sharedApplication];
    for (UIWindow *window in application.windows) {
        if (window.isHidden || window.alpha < 0.01) {
            continue;
        }
        CFWalkView(window, &effective, 0);
    }
    if (!settings.enabled) {
        for (UIView *outline in CFOutlines().allObjects) {
            [outline removeFromSuperview];
        }
        [CFOutlines() removeAllObjects];
        os_log(TweakLog(), "disabled, styles removed");
    }
    applied = settings.enabled;
}

#pragma mark - Life cycle

static dispatch_source_t CFTimer(void) {
    static dispatch_source_t timer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        if (timer == NULL) {
            return;
        }
        int64_t start = (int64_t)(1.5 * NSEC_PER_SEC);
        uint64_t interval = (uint64_t)(1.5 * NSEC_PER_SEC);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, start), interval,
                                  (uint64_t)(0.3 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            CFReconcile();
        });
        dispatch_resume(timer);
    });
    return timer;
}

static void CFStart(void) {
    CFTimer();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CFReconcile();
    });
    static int token = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        notify_register_dispatch(APELIN_PACKAGE_ID "/changed", &token, dispatch_get_main_queue(), ^(int note) {
            os_log(TweakLog(), "settings changed, applying");
            CFReconcile();
        });
    });
}

static void (*OriginalDidFinishLaunching)(id self, SEL _cmd, id application);

static void HookedDidFinishLaunching(id self, SEL _cmd, id application) {
    if (OriginalDidFinishLaunching != NULL) {
        OriginalDidFinishLaunching(self, _cmd, application);
    }
    os_log(TweakLog(), "ApelinHooked %{public}s -[SpringBoard applicationDidFinishLaunching:]", APELIN_BUILD_ID);
    CFStart();
}

__attribute__((constructor)) static void TweakInitialize(void) {
    os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());

    Class springBoard = objc_getClass("SpringBoard");
    if (springBoard != Nil) {
        MSHookMessageEx(springBoard,
                        @selector(applicationDidFinishLaunching:),
                        (IMP)HookedDidFinishLaunching,
                        (IMP *)&OriginalDidFinishLaunching);
        return;
    }
    // Loaded somewhere the filter names but SpringBoard is not: still start,
    // since the dock and folder views live in the host that owns them.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CFStart();
    });
}
