// SPDX-License-Identifier: MIT
// CoolFolder — a Dock and folder background without its frosted glass, with a
// border line drawn around it. Author: qweasdhxy.
//
// What iOS 17.1.1 SpringBoard actually uses (checked on this device):
//  - SBDockView keeps its panel in -backgroundView, an MTMaterialView, and has
//    -setBackgroundAlpha: for that panel's opacity.
//  - An open folder's panel is SBFolderBackgroundView.
//  - A folder's home screen icon is SBFolderIconImageView, whose own
//    -backgroundView is the frosted rounded square.
//  - MTMaterialView (and its MTMaterialLayer) answer -setBlurEnabled:, but the
//    blur a person sees comes from a backdrop, so the background is taken away
//    by hiding the panel instead; the border is drawn where the panel was.
// A border is a CFCoolFolderBorderView added to the panel's superview, so it
// stays visible while the panel itself is hidden, and it is brought to front
// once per pass. Every styled panel is remembered in a registry, so a panel
// that is hidden for the user is still updated and cleaned up later.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <stdio.h>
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

#pragma mark - Diagnostics, in the live log, for a build that is being tried

#if DEBUG
// The live log is where a check can hear it: a sandbox refuses SpringBoard the
// write of a file anywhere outside its own container, so there is no file.
static void CFDiag(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    os_log(TweakLog(), "[CF] %{public}@", line);
}
#else
#define CFDiag(...) do { } while (0)
#endif

#if DEBUG
// The live log is only heard while it listens, and the moment a folder closes is
// over in a second: this keeps the same decisions in a file, one line for each
// time an outline changes state, so what happened can be read afterwards. SpringBoard
// writes it as root under /private/var/tmp, where nothing of the tweak's own could.
static void CFDiagFile(const char *format, ...) {
    static FILE *file = NULL;
    static BOOL opened = NO;
    static int lines = 0;
    if (!opened) {
        opened = YES;
        file = fopen("/private/var/tmp/coolfolder.log", "w");
    }
    if (file == NULL || lines > 8000) {
        return;
    }
    lines++;
    fprintf(file, "%.2f ", CFAbsoluteTimeGetCurrent());
    va_list arguments;
    va_start(arguments, format);
    vfprintf(file, format, arguments);
    va_end(arguments);
    fputc('\n', file);
    fflush(file);
}
#else
#define CFDiagFile(...) do { } while (0)
#endif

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
- (void)setBackgroundAlpha:(CGFloat)alpha;
@end

@protocol CFFolderIconImage <NSObject>
- (UIView *)backgroundView;
@end

@interface CFCoolFolderBorderView : UIView
- (void)applyRadius:(CGFloat)radius lineWidth:(CGFloat)width color:(UIColor *)color;
@end

@implementation CFCoolFolderBorderView {
    CAShapeLayer *_stroke;
    CGFloat _radius;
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
    _radius = radius;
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
    CGFloat radius = MAX(0.0, _radius - width / 2.0);
    radius = MIN(radius, MIN(rect.size.width, rect.size.height) / 2.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:radius];
    _stroke.path = path.CGPath;
}

@end

#pragma mark - Settings

typedef struct {
    BOOL enabled;
    BOOL dockHideBackground;
    BOOL dockBorder;
    BOOL folderIconHideBackground;
    BOOL folderIconBorder;
    BOOL folderHideBackground;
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
    settings.dockHideBackground = CFPrefBool(CFSTR("DockHideBackground"), YES);
    settings.dockBorder = CFPrefBool(CFSTR("DockBorder"), YES);
    settings.folderIconHideBackground = CFPrefBool(CFSTR("FolderIconHideBackground"), YES);
    settings.folderIconBorder = CFPrefBool(CFSTR("FolderIconBorder"), YES);
    settings.folderHideBackground = CFPrefBool(CFSTR("FolderHideBackground"), YES);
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

#pragma mark - Geometry helpers

static CGFloat CFViewRadius(UIView *view) {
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

static BOOL CFNameContains(const char *name, const char *needle) {
    return name != NULL && strstr(name, needle) != NULL;
}

static BOOL CFNameEndsWith(const char *name, const char *suffix) {
    if (name == NULL || suffix == NULL) {
        return NO;
    }
    size_t nameLength = strlen(name);
    size_t suffixLength = strlen(suffix);
    return nameLength >= suffixLength && strcmp(name + nameLength - suffixLength, suffix) == 0;
}

#pragma mark - Turning a material's blur off

static BOOL CFIsMaterial(UIView *view) {
    Class material = objc_getClass("MTMaterialView");
    if (material != Nil && [view isKindOfClass:material]) {
        return YES;
    }
    return CFNameContains(object_getClassName(view), "MaterialView");
}

static void CFDisableBlur(UIView *view, int depth) {
    if (depth > 8) {
        return;
    }
    BOOL material = CFIsMaterial(view);
    if (material && [view respondsToSelector:@selector(setBlurEnabled:)]) {
        @try {
            [(id<CFMaterial>)view setBlurEnabled:NO];
        } @catch (NSException *exception) {
            CFDiag(@"setBlurEnabled read failed on %s: %@", object_getClassName(view), exception.reason);
        }
    }
    if (material && [view.layer respondsToSelector:@selector(setBlurEnabled:)]) {
        @try {
            [(id<CFMaterial>)view.layer setBlurEnabled:NO];
        } @catch (NSException *exception) {
        }
    }
    for (UIView *child in view.subviews) {
        CFDisableBlur(child, depth + 1);
    }
}

#pragma mark - What has been styled, so a hidden panel is still looked after

@interface CFAppliedPanel : NSObject
@property (nonatomic, weak) UIView *panel;      // the view whose background is taken away
@property (nonatomic, weak) UIView *anchor;     // the view the border traces
@property (nonatomic, weak) UIView *container;  // the border's superview
@property (nonatomic, weak) CFCoolFolderBorderView *border;
@property (nonatomic, copy) NSString *kind;
@property (nonatomic) BOOL hidPanel;            // the panel is hidden by this tweak, not by iOS
@property (nonatomic) BOOL borderHeld;          // the outline is in place but out of sight
@property (nonatomic) BOOL borderSawAbsent;      // its icon had no window at some point
@end

@implementation CFAppliedPanel
@end

static NSMutableArray<CFAppliedPanel *> *CFPanels(void) {
    static NSMutableArray *panels;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        panels = [NSMutableArray array];
    });
    return panels;
}

static CFAppliedPanel *CFPanelFor(UIView *panel) {
    for (CFAppliedPanel *record in CFPanels()) {
        if (record.panel == panel) {
            return record;
        }
    }
    return nil;
}

#pragma mark - A panel this tweak has taken away, and the answer to its return

// Set on a view the setting hides, holding why it is hidden. The hooks below
// run on whatever class that view happens to be — a folder panel, a folder
// icon's own background — and they answer from this mark alone, so nothing else
// of the same class is ever touched.
static char CFHiddenKindKey;

static void CFInstallHiddenHooksForClass(Class cls);

// A folder that opens or closes animates its own icon: the icon grows into the
// folder and shrinks back out of it. An outline drawn inside an icon rides that
// scale, so on the way the border is drawn thick — a frame no icon ever shows — and
// once the folder is open the outline would sit inside the folder at its enlarged
// size. That icon alone is held back. The other icons on the home screen only fade
// while a folder moves, and an outline inside one fades with it: it looks right the
// whole way, so it is left where it is rather than taken away and made again, which
// is what used to blink across the whole screen when the folder closed.
static NSHashTable *CFFolderPanels = nil;
static NSHashTable *CFTransitionIcons = nil;
static BOOL CFRetryPending = NO;
// When a folder was last made or taken away. A folder's close animation runs on
// after its panel is gone, so time is kept of it.
static CFAbsoluteTime CFFolderChangeTime = 0;
static const double CFFolderSettleWindow = 1.0;

static void CFReconcile(void);
static void CFScheduleRetryAfter(double delay);

static void CFTrackFolderPanel(UIView *panel) {
    if (panel == nil) {
        return;
    }
    if (CFFolderPanels == nil) {
        CFFolderPanels = [NSHashTable weakObjectsHashTable];
    }
    CFFolderChangeTime = CFAbsoluteTimeGetCurrent();
    CFDiagFile("panel+ %p", (__bridge void *)panel);
    [CFFolderPanels addObject:panel];
}

// The panel of a folder is made as the folder opens and is gone again once it has
// closed, so one of them attached to a window means a folder is opening, open or
// closing.
static BOOL CFFolderViewOnScreen(void) {
    for (UIView *panel in CFFolderPanels.allObjects) {
        if (panel.superview != nil && panel.window != nil) {
            return YES;
        }
    }
    return NO;
}

static void CFScheduleRetryAfter(double delay) {
    if (CFRetryPending) {
        return;
    }
    CFRetryPending = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CFRetryPending = NO;
        CFReconcile();
    });
}

static void CFScheduleRetry(void) {
    // Just after a folder moves, the outlines come back inside the animation's own
    // time, so look again often; later on a coarse look is enough.
    double since = CFAbsoluteTimeGetCurrent() - CFFolderChangeTime;
    CFScheduleRetryAfter(since < 2.0 ? 0.12 : 0.4);
}

// Geometry only. A layer being drawn at a size, place or scale other than its own
// is a layer still on its way, and an outline inside it is drawn at that size too:
// a thick border on the way in, a thin one on the way out. Opacity is not this
// rule's business — an outline inside an icon that fades rides the fade and looks
// right the whole way, so a fading icon keeps its outline.
enum {
    CFRestFine = 0,
    CFRestAbsent = 1,
    CFRestScaled = 2,
    CFRestMoved = 4,
};

static int CFViewRestFailure(UIView *view, BOOL frameToo) {
    if (view == nil || view.isHidden || view.window == nil) {
        return CFRestAbsent;
    }
    CALayer *layer = view.layer;
    CALayer *presentation = layer.presentationLayer;
    if (presentation == nil) {
        return CFRestFine;
    }
    if (fabs(presentation.transform.m11 - 1.0) > 0.03 ||
        fabs(presentation.transform.m22 - 1.0) > 0.03) {
        return CFRestScaled;
    }
    if (!frameToo) {
        return CFRestFine;
    }
    CGRect presented = presentation.bounds;
    if (presented.size.width > 1.0 && presented.size.height > 1.0) {
        if (fabs(presented.size.width - layer.bounds.size.width) > 1.0 ||
            fabs(presented.size.height - layer.bounds.size.height) > 1.0 ||
            fabs(presentation.position.x - layer.position.x) > 1.0 ||
            fabs(presentation.position.y - layer.position.y) > 1.0) {
            return CFRestMoved;
        }
    }
    return CFRestFine;
}

// The icon itself is followed down to its frame, since a folder's transition may
// move the icon rather than scale it. The views above it are looked at for a scale
// only, except while a folder is moving: swiping the home screen sets their frames
// again on every frame and their drawing trails by one, which is not a folder
// opening. Judging them by their frames took the outline off whichever icons
// happened to be under the finger, which is why borders went missing while
// scrolling; judging them by a scale alone missed a folder transition that carries
// the icon inside a view it resizes, which drew the border at the folder's size and
// left it thick on the way back.
static int CFOutlineBlockFailure(UIView *anchor, BOOL framesAbove) {
    int failure = CFViewRestFailure(anchor, YES);
    if (failure != CFRestFine) {
        return failure;
    }
    UIView *cursor = anchor.superview;
    for (int level = 1; level < 3 && cursor != nil; level++, cursor = cursor.superview) {
        failure = CFViewRestFailure(cursor, framesAbove);
        if (failure != CFRestFine) {
            return failure;
        }
    }
    return CFRestFine;
}

// A folder is moving from the moment its panel appears until a while after it has
// gone: the panel is taken away before the icon it belongs to has finished
// shrinking back.
static BOOL CFFolderMoving(void) {
    if (CFFolderViewOnScreen()) {
        return YES;
    }
    return (CFAbsoluteTimeGetCurrent() - CFFolderChangeTime) < CFFolderSettleWindow;
}

// Called with the view that would carry the outline. An animation ends without
// anything this tweak hears about, so a look again is booked whenever one is in
// the way.
static int CFLastBlockFailure = CFRestFine;

static BOOL CFOutlineAllowed(UIView *anchor) {
    BOOL moving = CFFolderMoving();
    int failure = CFOutlineBlockFailure(anchor, moving);
    CFLastBlockFailure = failure;
    if (failure != CFRestFine) {
        // Only a folder's own icon is scaled this way, so only it is remembered:
        // it comes to rest inside the folder, where no outline belongs.
        if (moving) {
            if (CFTransitionIcons == nil) {
                CFTransitionIcons = [NSHashTable weakObjectsHashTable];
            }
            [CFTransitionIcons addObject:anchor];
        }
        if ((anchor.window != nil && !anchor.isHidden) ||
            (CFAbsoluteTimeGetCurrent() - CFFolderChangeTime) < CFFolderSettleWindow) {
            // The folder's own icon has no window at all while the folder is open and
            // until the close animation has put it back: asked for again even then,
            // or its border waits for the next coarse pass and appears well after the
            // icon has landed, which reads as a late pop.
            CFScheduleRetry();
        }
        return NO;
    }
    // Remembered while a folder was on screen: kept back for as long as that folder
    // is open, and released the moment the icon has finished shrinking back — the
    // settle window is not waited out, which used to leave the folder's own border
    // arriving about a second after the icon had already stopped.
    if (CFFolderViewOnScreen() && CFTransitionIcons != nil &&
        [CFTransitionIcons containsObject:anchor]) {
        CFLastBlockFailure = CFRestScaled;
        CFScheduleRetry();
        return NO;
    }
    if (CFTransitionIcons != nil) {
        [CFTransitionIcons removeObject:anchor];
    }
    return YES;
}

static const char *CFApplySource = "reconcile";

#pragma mark - Applying one panel

#if DEBUG
static NSMutableSet<NSString *> *CFSeen(void) {
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        seen = [NSMutableSet set];
    });
    return seen;
}
#define CFSeenReset() [CFSeen() removeAllObjects]
#else
#define CFSeenReset() do { } while (0)
#endif

#if DEBUG
static void CFDiagIconState(UIView *anchor, const char *decision) {
    CALayer *layer = anchor.layer;
    CALayer *presentation = layer.presentationLayer;
    CGFloat opacity = presentation != nil ? presentation.opacity : -1.0;
    CGFloat scale = presentation != nil ? presentation.transform.m22 : -1.0;
    BOOL folder = CFFolderViewOnScreen();
    CFDiagFile("%s %p h=%d a=%.2f po=%.2f sc=%.3f inwin=%d fv=%d", decision, (__bridge void *)anchor,
               anchor.isHidden, anchor.alpha, opacity, scale, anchor.window != nil, folder);
}
#else
#define CFDiagIconState(anchor, decision) do { } while (0)
#endif

static void CFApplyPanel(UIView *panel, UIView *anchor, NSString *kind,
                         BOOL hideBackground, BOOL border,
                         const CFSettings *settings) {
    if (panel == nil || anchor == nil) {
        return;
    }
    CFAppliedPanel *record = CFPanelFor(panel);
    if (record == nil) {
        record = [[CFAppliedPanel alloc] init];
        record.panel = panel;
        record.kind = kind;
        [CFPanels() addObject:record];
    }
    if (hideBackground) {
        // Marked before the hiding calls: the hooks those calls reach read the
        // mark. iOS brings a folder's panel back many times while the folder
        // opens and closes, so the answer has to be right from the first frame.
        objc_setAssociatedObject(panel, &CFHiddenKindKey, kind, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CFInstallHiddenHooksForClass(object_getClass(panel));
        CFDisableBlur(panel, 0);
        if (panel.alpha != 0.0) {
            panel.alpha = 0.0;
        }
        // Hidden at once rather than faded out: a folder that is just being opened
        // draws its panel for a frame or two before the opacity settles, which
        // reads as a flash of frosted glass. A hidden layer is not drawn at all,
        // whatever opacity animation iOS is running on it.
        if (!panel.hidden) {
            panel.hidden = YES;
        }
        record.hidPanel = YES;
    } else {
        objc_setAssociatedObject(panel, &CFHiddenKindKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (record.hidPanel) {
            record.hidPanel = NO;
            panel.hidden = NO;
        }
        if (panel.alpha == 0.0) {
            panel.alpha = 1.0;
        }
    }

    CGFloat width = border ? settings->borderWidth : 0.0;
    // A border that traces something other than the panel this tweak hides — a
    // folder's home screen icon — goes inside that icon instead of beside it, so
    // the icon's own frame, alpha and hidden flag carry it. Beside the icon it
    // hung in the air for a frame while the folder opened, then blinked out.
    BOOL insideAnchor = (anchor != panel);
    {
        static void *lastAnchor = NULL;
        static void *lastPanel = NULL;
        if ((__bridge void *)anchor != lastAnchor || (__bridge void *)panel != lastPanel) {
            lastAnchor = (__bridge void *)anchor;
            lastPanel = (__bridge void *)panel;
            CFDiagFile("pair panel=%p anchor=%p inside=%d", (__bridge void *)panel,
                       (__bridge void *)anchor, insideAnchor);
        }
    }
    if (width >= 0.1 && insideAnchor && !CFOutlineAllowed(anchor)) {
        CFDiagIconState(anchor, "hold");
        CFDiagFile("hold %p %s why=%d border=%d held=%d", (__bridge void *)anchor,
                   object_getClassName(anchor), CFLastBlockFailure, record.border != nil, record.borderHeld);
        // Kept inside the icon and hidden, not taken away: a folder that closes
        // brings every outline on the home screen back in one pass, and outlines
        // that have to be made and added again each time pop in a frame late,
        // which reads as a flash of borders over the whole screen.
        if (record.border != nil && !record.borderHeld) {
            record.borderHeld = YES;
            record.borderSawAbsent = YES;
            CFDiagFile("hold %s why=%d f=%s", object_getClassName(anchor), CFLastBlockFailure,
                       NSStringFromCGRect([anchor convertRect:anchor.bounds toView:anchor.window]).UTF8String);
            if (!record.border.isHidden) {
                record.border.hidden = YES;
            }
        }
        return;
    }
    if (width < 0.1) {
        record.borderHeld = NO;
        if (record.border != nil) {
            [record.border removeFromSuperview];
            record.border = nil;
        }
        return;
    }

    UIView *container = insideAnchor ? anchor : (anchor.superview ?: panel.superview);
    if (container == nil) {
        if (insideAnchor) {
            CFScheduleRetry();
        }
        return;
    }

    CGRect rect = insideAnchor ? anchor.bounds
                               : [anchor convertRect:anchor.bounds toView:container];
    if (rect.size.width < 8.0 || rect.size.height < 8.0) {
        // An icon that has just been laid out is measured before it has its size,
        // and a border made there would be a speck. Asked for again shortly rather
        // than left to the coarse pass, which is long enough to see as a gap.
        if (insideAnchor) {
            CFScheduleRetry();
        }
        return;
    }
    CGFloat radius = CFViewRadius(anchor);
    if (radius <= 0.5) {
        radius = CFViewRadius(panel);
    }
    if (radius <= 0.5) {
        radius = MIN(rect.size.width, rect.size.height) * 0.16;
    }

    CFCoolFolderBorderView *outline = record.border;
    if (outline != nil && outline.superview != container) {
        [outline removeFromSuperview];
        outline = nil;
        record.border = nil;
    }
    BOOL fresh = (outline == nil);
    if (outline == nil) {
        outline = [[CFCoolFolderBorderView alloc] initWithFrame:rect];
        [container addSubview:outline];
        record.border = outline;
        if (insideAnchor) {
            CALayer *presentation = anchor.layer.presentationLayer;
            CFDiagFile("new %s f=%s ps=%.1f", object_getClassName(anchor),
                       NSStringFromCGRect(rect).UTF8String,
                       presentation != nil ? presentation.bounds.size.width : -1.0);
        }
    }
    if (!CGRectEqualToRect(outline.frame, rect)) {
        outline.frame = rect;
    }
    record.container = container;
    record.anchor = anchor;
    if (insideAnchor && CFFolderMoving()) {
        CFDiagIconState(anchor, "draw");
    }
    UIColor *color = [CFBorderColor(settings->colorIndex) colorWithAlphaComponent:settings->borderAlpha];
    [outline applyRadius:radius lineWidth:width color:color];
    if ([container.subviews lastObject] != outline) {
        [container bringSubviewToFront:outline];
    }
    // Coming back from a hold, the whole home screen's outlines show up in this
    // one pass; faded in over a fraction of a second they read as the screen
    // settling rather than as a flash of borders.
    BOOL restoring = record.borderHeld;
    record.borderHeld = NO;
    BOOL wasHidden = outline.isHidden;
    if (outline.isHidden) {
        outline.hidden = NO;
    }
    // Anything that comes back as visible without having been handed back to us —
    // the folder's own icon, whose outline is not drawn at all while it has no
    // window and is simply there again when the icon lands — would otherwise
    // appear in one frame, which reads as a pop next to the icon.
    BOOL appeared = restoring || (CFFolderMoving() && (fresh || wasHidden || record.borderSawAbsent));
    record.borderSawAbsent = NO;
    if (restoring) {
        CFDiagFile("back %s f=%s", object_getClassName(anchor),
                   NSStringFromCGRect([anchor convertRect:anchor.bounds toView:anchor.window]).UTF8String);
    }
    if (appeared) {
        outline.alpha = 0.0;
        [UIView animateWithDuration:0.3
                              delay:0.0
                            options:(UIViewAnimationOptionCurveEaseOut |
                                     UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:^{
            outline.alpha = 1.0;
        } completion:nil];
    } else if (outline.alpha < 1.0 && outline.layer.animationKeys.count == 0) {
        // A fade that never ran — the icon went out of the window between setting
        // the alpha and the animation — would otherwise leave this outline
        // invisible for good.
        outline.alpha = 1.0;
    }

#if DEBUG
    NSString *key = [NSString stringWithFormat:@"%@|%s|%@", kind, object_getClassName(panel),
                                               NSStringFromCGRect(rect)];
    if (![CFSeen() containsObject:key]) {
        [CFSeen() addObject:key];
        CFDiag(@"%@ %s rect=%@ radius=%.1f hidden=%d anchor=%s", kind, object_getClassName(panel),
               NSStringFromCGRect(rect), radius, hideBackground, object_getClassName(anchor));
    }
#endif
}

static void CFApplyDock(UIView *dock, const CFSettings *settings) {
    UIView *panel = nil;
    if ([dock respondsToSelector:@selector(backgroundView)]) {
        panel = [(id<CFDock>)dock backgroundView];
    }
    if (panel == nil) {
        return;
    }
    if (settings->dockHideBackground && [dock respondsToSelector:@selector(setBackgroundAlpha:)]) {
        @try {
            [(id<CFDock>)dock setBackgroundAlpha:0.0];
        } @catch (NSException *exception) {
        }
    }
    CFApplyPanel(panel, panel, @"dock", settings->dockHideBackground, settings->dockBorder, settings);
}

static void CFApplyFolderPanel(UIView *background, const CFSettings *settings) {
    CFApplyPanel(background, background, @"folder", settings->folderHideBackground,
                 settings->folderBorder, settings);
}

static void CFApplyFolderIcon(UIView *iconImage, const CFSettings *settings) {
    // Only the icon's own background panel is hidden: when the icon carries no
    // background view of its own, the whole icon is left alone rather than
    // hidden with it.
    UIView *panel = nil;
    if ([iconImage respondsToSelector:@selector(backgroundView)]) {
        panel = [(id<CFFolderIconImage>)iconImage backgroundView];
    }
    if (panel == nil) {
        panel = iconImage;
    }
    BOOL hide = settings->folderIconHideBackground && panel != iconImage;
    CFApplyPanel(panel, iconImage, @"folderIcon", hide, settings->folderIconBorder, settings);
}

#pragma mark - Walking what is on screen

static void CFWalkView(UIView *view, const CFSettings *settings, int depth) {
    if (depth > 40) {
        return;
    }
    const char *name = object_getClassName(view);
    if (name != NULL) {
        if (strcmp(name, "SBFolderBackgroundView") == 0) {
            CFApplyFolderPanel(view, settings);
        } else if (strcmp(name, "SBFolderIconImageView") == 0) {
            CFApplyFolderIcon(view, settings);
        } else if (CFNameEndsWith(name, "DockView") && !CFNameContains(name, "Floating")) {
            CFApplyDock(view, settings);
        }
    }
    // A panel this tweak hid is looked at again — that is how it comes back when
    // the setting is turned off — but nothing inside a hidden view is worth a walk.
    if (view.isHidden) {
        return;
    }
    NSArray<UIView *> *subviews = view.subviews;
    if (subviews.count == 0) {
        return;
    }
    for (UIView *child in subviews) {
        CFWalkView(child, settings, depth + 1);
    }
}

#pragma mark - A dump of what is really there, on demand

#if DEBUG
static void CFDumpTree(UIView *view, int depth, const char *tag) {
    if (view == nil || depth > 12) {
        return;
    }
    // No %*s here: the width star is not read as one argument, and the next spec
    // then takes a plain C string where an object belongs, which crashed SpringBoard.
    CFDiag(@"%@ d=%d %s f=%@ a=%.2f h=%d", tag, depth, object_getClassName(view),
           NSStringFromCGRect(view.frame), view.alpha, view.isHidden);
    for (UIView *child in view.subviews) {
        CFDumpTree(child, depth + 1, tag);
    }
}

static void CFSearch(UIView *view, int depth, int *counts) {
    if (depth > 40 || view.isHidden) {
        return;
    }
    const char *name = object_getClassName(view);
    if (name != NULL) {
        if (CFNameEndsWith(name, "DockView") && !CFNameContains(name, "Floating")) {
            counts[0]++;
            if (counts[0] == 1) {
                id<CFDock> dock = (id<CFDock>)view;
                UIView *panel = [view respondsToSelector:@selector(backgroundView)] ? [dock backgroundView] : nil;
                CFDiag(@"DUMP dock %s panel=%s f=%@", name,
                       panel != nil ? object_getClassName(panel) : "nil",
                       NSStringFromCGRect(view.frame));
                if (panel != nil) {
                    CFDiag(@"DUMP dock panel alpha=%.2f f=%@ layer=%s", panel.alpha,
                           NSStringFromCGRect(panel.frame), object_getClassName(panel.layer));
                }
                CFDumpTree(view, 0, "DUMPdock");
            }
        } else if (strcmp(name, "SBFolderBackgroundView") == 0) {
            counts[1]++;
            if (counts[1] == 1) {
                CFDiag(@"DUMP folder %s f=%@ a=%.2f", name, NSStringFromCGRect(view.frame), view.alpha);
                CFDumpTree(view, 0, "DUMPfolder");
            }
        } else if (strcmp(name, "SBFolderIconImageView") == 0) {
            counts[2]++;
            if (counts[2] == 1) {
                id<CFFolderIconImage> icon = (id<CFFolderIconImage>)view;
                UIView *panel = [view respondsToSelector:@selector(backgroundView)] ? [icon backgroundView] : nil;
                CFDiag(@"DUMP icon %s panel=%s f=%@ a=%.2f", name,
                       panel != nil ? object_getClassName(panel) : "nil",
                       NSStringFromCGRect(view.frame), panel != nil ? panel.alpha : -1.0);
                CFDumpTree(view, 0, "DUMPicon");
            }
        }
    }
    for (UIView *child in view.subviews) {
        CFSearch(child, depth + 1, counts);
    }
}

static void CFDump(void) {
    int counts[3] = {0, 0, 0};
    int windows = 0;
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.isHidden || window.alpha < 0.01) {
            continue;
        }
        windows++;
        CFSearch(window, 0, counts);
    }
    CFDiag(@"DUMP windows=%d dock=%d folderPanel=%d folderIcon=%d", windows,
           counts[0], counts[1], counts[2]);
}
#else
#define CFDump() do { } while (0)
#endif

static void CFForgetDeadPanels(void) {
    NSMutableArray *dead = [NSMutableArray array];
    for (CFAppliedPanel *record in CFPanels()) {
        if (record.panel == nil || record.container == nil || record.container.window == nil) {
            [dead addObject:record];
        }
    }
    for (CFAppliedPanel *record in dead) {
        if (record.border != nil) {
            CFDiagFile("drop %s", record.kind != nil ? record.kind.UTF8String : "?");
        }
        [record.border removeFromSuperview];
        [CFPanels() removeObject:record];
    }
}

static void CFResetAll(void) {
    for (CFAppliedPanel *record in CFPanels()) {
        [record.border removeFromSuperview];
        if (record.panel != nil) {
            if (record.hidPanel) {
                record.hidPanel = NO;
                record.panel.hidden = NO;
            }
            if (record.panel.alpha == 0.0) {
                record.panel.alpha = 1.0;
            }
        }
    }
    [CFPanels() removeAllObjects];
}

#pragma mark - Settings read once, and applied the moment a panel is laid out

static CFSettings CFLiveSettings;
static BOOL CFLiveSettingsValid = NO;
static BOOL CFApplying = NO;

static void CFRefreshLiveSettings(void) {
    CFLiveSettings = CFReadSettings();
    CFLiveSettingsValid = YES;
}

static void CFApplyLive(UIView *view) {
    if (view == nil || CFApplying) {
        return;
    }
    if (!CFLiveSettingsValid) {
        CFRefreshLiveSettings();
    }
    if (!CFLiveSettings.enabled) {
        return;
    }
    const char *name = object_getClassName(view);
    if (name == NULL) {
        return;
    }
    CFApplying = YES;
    if (strcmp(name, "SBFolderBackgroundView") == 0) {
        CFApplyFolderPanel(view, &CFLiveSettings);
    } else if (strcmp(name, "SBFolderIconImageView") == 0) {
        CFApplyFolderIcon(view, &CFLiveSettings);
    } else if (CFNameEndsWith(name, "DockView") && !CFNameContains(name, "Floating")) {
        CFApplyDock(view, &CFLiveSettings);
    }
    CFApplying = NO;
}

// Laid out is early enough for a panel that is already there: layoutSubviews runs
// before the frame is drawn, and again on every frame of an animation. A folder
// builds its panel as it opens, and can show it for a frame before that first
// layout, so the opacity and the hidden flag are answered too, from the moment it
// joins a superview: for as long as the setting says the panel goes away, a
// folder cannot bring it back.
static void (*CFOriginalFolderPanelLayout)(id, SEL);
static void (*CFOriginalFolderIconLayout)(id, SEL);
static void (*CFOriginalDockLayout)(id, SEL);
static void (*CFOriginalFolderPanelSetAlpha)(id, SEL, CGFloat);
static void (*CFOriginalFolderPanelSetHidden)(id, SEL, BOOL);
static void (*CFOriginalFolderPanelDidMoveToSuperview)(id, SEL);
static void (*CFOriginalFolderIconDidMoveToSuperview)(id, SEL);

static BOOL CFFolderPanelWanted(void) {
    if (!CFLiveSettingsValid) {
        CFRefreshLiveSettings();
    }
    return CFLiveSettings.enabled && CFLiveSettings.folderHideBackground;
}

static BOOL CFWantsHidden(NSString *kind) {
    if (!CFLiveSettingsValid) {
        CFRefreshLiveSettings();
    }
    if (!CFLiveSettings.enabled) {
        return NO;
    }
    if ([kind isEqualToString:@"dock"]) {
        return CFLiveSettings.dockHideBackground;
    }
    if ([kind isEqualToString:@"folderIcon"]) {
        return CFLiveSettings.folderIconHideBackground;
    }
    return CFLiveSettings.folderHideBackground;
}

// The class of a panel is whatever iOS made it — SBFolderBackgroundView, a
// folder icon's own background view, the Dock's MTMaterialView — so -setHidden:
// and -setAlpha: are hooked on each class the moment this tweak first hides an
// instance of it. A call reaches a hook only for a marked view; every other view
// of that class takes the original path untouched.
typedef struct CFHiddenHook {
    Class cls;
    IMP setHidden;
    IMP setAlpha;
    struct CFHiddenHook *next;
} CFHiddenHook;

static CFHiddenHook *CFHiddenHooks = NULL;

static CFHiddenHook *CFHiddenHookForClass(Class cls) {
    for (CFHiddenHook *hook = CFHiddenHooks; hook != NULL; hook = hook->next) {
        if (hook->cls == cls) {
            return hook;
        }
    }
    return NULL;
}

static CFHiddenHook *CFHiddenHookForObject(id object) {
    for (Class cls = object_getClass(object); cls != Nil; cls = class_getSuperclass(cls)) {
        CFHiddenHook *hook = CFHiddenHookForClass(cls);
        if (hook != NULL) {
            return hook;
        }
    }
    return NULL;
}

static void CFHookedHiddenSetHidden(id self, SEL _cmd, BOOL hidden) {
    CFHiddenHook *hook = CFHiddenHookForObject(self);
    NSString *kind = objc_getAssociatedObject(self, &CFHiddenKindKey);
    if (!hidden && kind != nil && CFWantsHidden(kind)) {
        hidden = YES;
    }
    if (hook != NULL && hook->setHidden != NULL) {
        ((void (*)(id, SEL, BOOL))hook->setHidden)(self, _cmd, hidden);
    }
}

static void CFHookedHiddenSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    CFHiddenHook *hook = CFHiddenHookForObject(self);
    NSString *kind = objc_getAssociatedObject(self, &CFHiddenKindKey);
    if (alpha > 0.001 && kind != nil && CFWantsHidden(kind)) {
        alpha = 0.0;
    }
    if (hook != NULL && hook->setAlpha != NULL) {
        ((void (*)(id, SEL, CGFloat))hook->setAlpha)(self, _cmd, alpha);
    }
}

static void CFInstallHiddenHooksForClass(Class cls) {
    if (cls == Nil || CFHiddenHookForClass(cls) != NULL) {
        return;
    }
    CFHiddenHook *hook = calloc(1, sizeof(CFHiddenHook));
    if (hook == NULL) {
        return;
    }
    hook->cls = cls;
    hook->next = CFHiddenHooks;
    CFHiddenHooks = hook;
    MSHookMessageEx(cls, @selector(setHidden:), (IMP)CFHookedHiddenSetHidden, &hook->setHidden);
    MSHookMessageEx(cls, @selector(setAlpha:), (IMP)CFHookedHiddenSetAlpha, &hook->setAlpha);
}

// A folder's panel is made as the folder opens and shown before anything has had
// a chance to lay it out, so it is taken away in its own initialiser: the first
// frame of the opening animation already has it gone.
static id (*CFOriginalFolderPanelInit)(id, SEL, CGRect);

static id CFHookedFolderPanelInitWithFrame(id self, SEL _cmd, CGRect frame) {
    if (CFOriginalFolderPanelInit != NULL) {
        self = CFOriginalFolderPanelInit(self, _cmd, frame);
    }
    if (self != nil && CFFolderPanelWanted()) {
        objc_setAssociatedObject(self, &CFHiddenKindKey, @"folder", OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        CFInstallHiddenHooksForClass(object_getClass(self));
        CFTrackFolderPanel(self);
        ((UIView *)self).hidden = YES;
    }
    return self;
}

static void CFHookedFolderPanelSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    BOOL away = CFFolderPanelWanted();
    if (CFOriginalFolderPanelSetAlpha != NULL) {
        CFOriginalFolderPanelSetAlpha(self, _cmd, away ? 0.0 : alpha);
    }
    if (away) {
        UIView *panel = (UIView *)self;
        if (!panel.hidden) {
            panel.hidden = YES;
        }
    }
}

static void CFHookedFolderPanelSetHidden(id self, SEL _cmd, BOOL hidden) {
    BOOL wanted = (hidden || CFFolderPanelWanted()) ? YES : NO;
    if (CFOriginalFolderPanelSetHidden != NULL) {
        CFOriginalFolderPanelSetHidden(self, _cmd, wanted);
    }
}

static void CFHookedFolderPanelDidMoveToSuperview(id self, SEL _cmd) {
    if (CFOriginalFolderPanelDidMoveToSuperview != NULL) {
        CFOriginalFolderPanelDidMoveToSuperview(self, _cmd);
    }
    CFApplySource = "move";
    CFApplyLive((UIView *)self);
    // A panel that leaves its superview is the end of the folder: the icons it
    // covered get their outlines back once the close animation it starts has run.
    if ([(UIView *)self superview] == nil) {
        CFFolderChangeTime = CFAbsoluteTimeGetCurrent();
        CFDiagFile("panel- %p", (__bridge void *)self);
        CFScheduleRetryAfter(0.05);
    }
}

static void CFHookedFolderIconDidMoveToSuperview(id self, SEL _cmd) {
    if (CFOriginalFolderIconDidMoveToSuperview != NULL) {
        CFOriginalFolderIconDidMoveToSuperview(self, _cmd);
    }
    CFApplySource = "move";
    CFApplyLive((UIView *)self);
}

static void CFHookedFolderPanelLayout(id self, SEL _cmd) {
    if (CFOriginalFolderPanelLayout != NULL) {
        CFOriginalFolderPanelLayout(self, _cmd);
    }
    CFApplySource = "layout";
    CFApplyLive((UIView *)self);
}

static void CFHookedFolderIconLayout(id self, SEL _cmd) {
    if (CFOriginalFolderIconLayout != NULL) {
        CFOriginalFolderIconLayout(self, _cmd);
    }
    CFApplySource = "layout";
    CFApplyLive((UIView *)self);
}

static void CFHookedDockLayout(id self, SEL _cmd) {
    if (CFOriginalDockLayout != NULL) {
        CFOriginalDockLayout(self, _cmd);
    }
    CFApplySource = "layout";
    CFApplyLive((UIView *)self);
}

static void CFInstallHooks(void) {
    static BOOL hookedFolderPanel = NO;
    static BOOL hookedFolderIcon = NO;
    static BOOL hookedDock = NO;
    Class cls = Nil;
    if (!hookedFolderPanel && (cls = objc_getClass("SBFolderBackgroundView")) != Nil) {
        MSHookMessageEx(cls, @selector(initWithFrame:), (IMP)CFHookedFolderPanelInitWithFrame,
                        (IMP *)&CFOriginalFolderPanelInit);
        MSHookMessageEx(cls, @selector(layoutSubviews), (IMP)CFHookedFolderPanelLayout,
                        (IMP *)&CFOriginalFolderPanelLayout);
        MSHookMessageEx(cls, @selector(setAlpha:), (IMP)CFHookedFolderPanelSetAlpha,
                        (IMP *)&CFOriginalFolderPanelSetAlpha);
        MSHookMessageEx(cls, @selector(setHidden:), (IMP)CFHookedFolderPanelSetHidden,
                        (IMP *)&CFOriginalFolderPanelSetHidden);
        MSHookMessageEx(cls, @selector(didMoveToSuperview), (IMP)CFHookedFolderPanelDidMoveToSuperview,
                        (IMP *)&CFOriginalFolderPanelDidMoveToSuperview);
        hookedFolderPanel = YES;
        CFDiag(@"hooked SBFolderBackgroundView");
    }
    if (!hookedFolderIcon && (cls = objc_getClass("SBFolderIconImageView")) != Nil) {
        MSHookMessageEx(cls, @selector(layoutSubviews), (IMP)CFHookedFolderIconLayout,
                        (IMP *)&CFOriginalFolderIconLayout);
        MSHookMessageEx(cls, @selector(didMoveToSuperview), (IMP)CFHookedFolderIconDidMoveToSuperview,
                        (IMP *)&CFOriginalFolderIconDidMoveToSuperview);
        hookedFolderIcon = YES;
    }
    if (!hookedDock && (cls = objc_getClass("SBDockView")) != Nil) {
        MSHookMessageEx(cls, @selector(layoutSubviews), (IMP)CFHookedDockLayout,
                        (IMP *)&CFOriginalDockLayout);
        hookedDock = YES;
    }
}

static void CFReconcile(void) {
    static BOOL hadPanels = NO;
    CFRefreshLiveSettings();
    if (!CFLiveSettings.enabled) {
        if (hadPanels) {
            CFResetAll();
            CFDiag(@"disabled, every style removed");
            hadPanels = NO;
        }
        return;
    }
    hadPanels = YES;
    CFApplySource = "reconcile";
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.isHidden || window.alpha < 0.01) {
            continue;
        }
        CFWalkView(window, &CFLiveSettings, 0);
    }
    CFForgetDeadPanels();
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
    CFInstallHooks();
    CFTimer();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CFInstallHooks();
        CFReconcile();
    });
    static int token = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        notify_register_dispatch(APELIN_PACKAGE_ID "/changed", &token, dispatch_get_main_queue(), ^(int note) {
            (void)note;
            CFDiag(@"settings changed");
            CFLiveSettingsValid = NO;
            CFSeenReset();
            CFReconcile();
#if DEBUG
            // A build that is being tried logs what is on screen for a few
            // seconds after a setting is written, so a check can hear it.
            for (int pass = 0; pass < 3; pass++) {
                double delay = 0.5 * (double)(pass + 1);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    CFDump();
                });
            }
#endif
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
    CFDiag(@"loaded %s in %s", APELIN_BUILD_ID, getprogname());

    Class springBoard = objc_getClass("SpringBoard");
    if (springBoard != Nil) {
        MSHookMessageEx(springBoard,
                        @selector(applicationDidFinishLaunching:),
                        (IMP)HookedDidFinishLaunching,
                        (IMP *)&OriginalDidFinishLaunching);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        CFStart();
    });
}
