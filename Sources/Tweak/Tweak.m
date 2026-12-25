// SPDX-License-Identifier: MIT
// FolderBorder — a CoolFolder-style rewrite for iOS 16/17 on roothide.
//
// It gives the home screen folder icon and the opened folder the same
// treatment CoolFolder gave them on iOS 9-12: a coloured border, and a
// corner radius the user picks. Every setting lives in the package's own
// preferences domain and the Settings pane posts "<package id>/changed".
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <substrate.h>
#import <notify.h>

static os_log_t FBLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(APELIN_PACKAGE_ID, "tweak");
    });
    return log;
}

// A Preferences slider stores the fraction of its track (0 to 1), whatever
// minValue and maxValue say, so the width is kept as that fraction: 0 is
// 0.5pt, 1 is 8pt and the 0.2 default is the 2pt this tweak always drew.
static const CGFloat FBBorderWidthMin = 0.5;
static const CGFloat FBBorderWidthMax = 8.0;
static const CGFloat FBBorderWidthDefaultRatio = 0.2;

#pragma mark - settings

static NSDictionary *gSettings;

static NSDictionary *FBSettings(void) {
    if (gSettings == nil) {
        CFPropertyListRef values = CFPreferencesCopyMultiple(NULL,
                                                             CFSTR(APELIN_PACKAGE_ID),
                                                             kCFPreferencesCurrentUser,
                                                             kCFPreferencesAnyHost);
        gSettings = (__bridge_transfer NSDictionary *)values ?: @{};
    }
    return gSettings;
}

static BOOL FBBool(NSString *key, BOOL fallback) {
    id value = FBSettings()[key];
    return value != nil ? [value boolValue] : fallback;
}

static CGFloat FBCornerRadius(void) {
    id value = FBSettings()[@"radius"];
    return value != nil ? [value floatValue] : 50.0;
}

// The Preferences slider stores the fraction of its track, so it is converted
// back to points here.
static CGFloat FBBorderWidth(void) {
    id value = FBSettings()[@"borderwidth"];
    CGFloat ratio = value != nil ? [value floatValue] : FBBorderWidthDefaultRatio;
    if (ratio < 0.0) {
        ratio = 0.0;
    } else if (ratio > 1.0) {
        ratio = 1.0;
    }
    return FBBorderWidthMin + ratio * (FBBorderWidthMax - FBBorderWidthMin);
}

static NSInteger FBBorderColorIndex(void) {
    id value = FBSettings()[@"bordercolor"];
    return value != nil ? [value integerValue] : 0;
}

// The colour list of CoolFolder's pane, in its order: 0 is the default.
static UIColor *FBColorForIndex(NSInteger index) {
    switch (index) {
        case 1:  return [UIColor blackColor];
        case 2:  return [UIColor darkGrayColor];
        case 3:  return [UIColor lightGrayColor];
        case 4:  return [UIColor grayColor];
        case 5:  return [UIColor redColor];
        case 6:  return [UIColor greenColor];
        case 7:  return [UIColor blueColor];
        case 8:  return [UIColor cyanColor];
        case 9:  return [UIColor yellowColor];
        case 10: return [UIColor magentaColor];
        case 11: return [UIColor orangeColor];
        case 12: return [UIColor purpleColor];
        case 13: return [UIColor brownColor];
        case 14: return [UIColor clearColor];
        default: return [UIColor whiteColor];
    }
}

#pragma mark - styling

// The border is drawn by a plain view of ours laid over the folder plate
// rather than by the plate's own layer: on iOS 17 the plate is an
// MTMaterialView whose backdrop is drawn by private sublayers, and a layer
// border would be buried under it. With the ID passed in we also take the
// corner radius: the plate keeps whatever radius the system gave it
// (14.4pt for a folder icon, 38pt for the opened folder) unless the user
// asked for one of their own.
static char FBOverlayKey;

static UIView *FBPlateView(UIView *container) {
    UIView *masked = nil;
    for (UIView *subview in container.subviews) {
        if (!CGRectEqualToRect(subview.frame, container.bounds)) {
            continue;
        }
        if (subview.layer.cornerRadius > 0.5) {
            return subview;
        }
        if (masked == nil && subview.layer.masksToBounds) {
            masked = subview;
        }
    }
    return masked ?: container;
}

static void FBRemoveOverlay(UIView *container) {
    UIView *overlay = objc_getAssociatedObject(container, &FBOverlayKey);
    if (overlay == nil) {
        return;
    }
    [overlay removeFromSuperview];
    objc_setAssociatedObject(container, &FBOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The App Library's own folder-shaped tile is not a folder, and CoolFolder left
// it alone.
static BOOL FBIsAppLibraryTile(UIView *container) {
    return [NSStringFromClass([container class]) isEqualToString:@"SBHLibraryAdditionalItemsIndicatorIconImageView"];
}

// CoolFolder never touched the blur. Hiding it is a setting of its own: the
// folder icon's plate and the opened folder's backdrop are both MTMaterialViews,
// so dropping them to alpha 0 leaves the icons sitting on the wallpaper. The
// views we hid are remembered, so turning the setting off restores them without
// un-hiding anything SpringBoard hid itself.
static char FBHiddenBlurKey;

static BOOL FBIsMaterialView(UIView *view) {
    NSString *name = NSStringFromClass([view class]);
    if ([name hasPrefix:@"MTMaterial"] || [name hasPrefix:@"_UIBackdrop"]) {
        return YES;
    }
    return [view isKindOfClass:[UIVisualEffectView class]];
}

static void FBCollectMaterialViews(UIView *view, int depth, NSMutableArray *out) {
    if (depth > 4) {
        return;
    }
    for (UIView *subview in view.subviews) {
        if (FBIsMaterialView(subview)) {
            [out addObject:subview];
            continue;
        }
        FBCollectMaterialViews(subview, depth + 1, out);
    }
}

static char FBMaskedKey;

// hides a material for good: alpha keeps it out of sight while hidden holds
// against an alpha animation, and an empty mask makes the backdrop invisible at
// the compositing stage, which is the one thing a fade done by SpringBoard
// cannot override. The original mask is kept to put back.
static void FBHideMaterialView(UIView *view) {
    if (objc_getAssociatedObject(view, &FBMaskedKey) == nil) {
        id original = view.layer.mask ?: [NSNull null];
        objc_setAssociatedObject(view, &FBMaskedKey, original, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.layer.mask = [CAShapeLayer layer];
    }
    view.alpha = 0.0;
    view.hidden = YES;
}

static void FBShowMaterialView(UIView *view) {
    id original = objc_getAssociatedObject(view, &FBMaskedKey);
    if (original != nil) {
        view.layer.mask = (original == [NSNull null]) ? nil : original;
        objc_setAssociatedObject(view, &FBMaskedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    view.hidden = NO;
    view.alpha = 1.0;
}

static void FBApplyBlurVisibility(UIView *container, BOOL hideBlur) {
    NSMutableSet<UIView *> *hidden = objc_getAssociatedObject(container, &FBHiddenBlurKey);
    if (!hideBlur) {
        for (UIView *view in hidden) {
            FBShowMaterialView(view);
        }
        objc_setAssociatedObject(container, &FBHiddenBlurKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (hidden == nil) {
        hidden = [NSMutableSet set];
        objc_setAssociatedObject(container, &FBHiddenBlurKey, hidden, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSMutableArray *materials = [NSMutableArray array];
    FBCollectMaterialViews(container, 0, materials);
    // Drop the ones SpringBoard has since thrown away, so a long session with
    // many folder opens does not keep every old backdrop alive.
    for (UIView *view in [hidden allObjects]) {
        if (![view isDescendantOfView:container]) {
            [hidden removeObject:view];
        }
    }
    for (UIView *view in materials) {
        FBHideMaterialView(view);
        [hidden addObject:view];
    }
}

// While a folder opens or closes, SpringBoard morphs the icon's plate into the
// opened folder's one inside this very view; the border would keep the icon's
// own corner radius and its corners would poke out of the morphing plate. The
// opened folder draws its border itself, so the icon's is hidden meanwhile.
static BOOL FBIconIsMorphingIntoFolder(UIView *container) {
    for (UIView *subview in container.subviews) {
        if ([NSStringFromClass([subview class]) containsString:@"FloatyFolder"]) {
            return YES;
        }
        for (UIView *inner in subview.subviews) {
            if ([NSStringFromClass([inner class]) containsString:@"FloatyFolder"]) {
                return YES;
            }
        }
    }
    return NO;
}

// The notification badge must stay above the border. SpringBoard keeps it
// either directly in the icon view or in a small holder view of its own, so the
// border is placed just under the first direct child that carries the badge.
static BOOL FBSubtreeHasBadge(UIView *view, int depth) {
    if (depth > 3) {
        return NO;
    }
    if ([NSStringFromClass([view class]) containsString:@"Badge"]) {
        return YES;
    }
    for (UIView *sub in view.subviews) {
        if (FBSubtreeHasBadge(sub, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

static void FBIconOrderOverlay(UIView *container, UIView *overlay) {
    // Only a home-screen sized icon can have a badge sitting over its plate; the
    // opened folder's border runs along its far edge, and scanning its whole
    // icon grid on every layout would be wasted work.
    if (container.bounds.size.width <= 100.0) {
        UIView *badgeHost = nil;
        for (UIView *sub in container.subviews) {
            if (sub == overlay) {
                continue;
            }
            if (FBSubtreeHasBadge(sub, 0)) {
                badgeHost = sub;
                break;
            }
        }
        if (badgeHost != nil) {
            [container insertSubview:overlay belowSubview:badgeHost];
            return;
        }
    }
    if ([container.subviews lastObject] != overlay) {
        [container bringSubviewToFront:overlay];
    }
}

static void FBApplyToContainer(UIView *container, BOOL allowed) {
    // The App Library's own tile is not a folder: no border, and its blur stays.
    if (FBIsAppLibraryTile(container)) {
        FBApplyBlurVisibility(container, NO);
        FBRemoveOverlay(container);
        return;
    }
    FBApplyBlurVisibility(container, FBBool(@"hideblur", NO));

    BOOL style = allowed && FBBool(@"enabled", YES);
    if (!style) {
        FBRemoveOverlay(container);
    } else {
        UIView *plate = FBPlateView(container);
        BOOL custom = FBBool(@"customradius", NO);
        CGFloat radius = custom ? FBCornerRadius() : plate.layer.cornerRadius;
        if (custom) {
            plate.layer.cornerRadius = radius;
            plate.layer.cornerCurve = kCACornerCurveContinuous;
        }

        UIView *overlay = objc_getAssociatedObject(container, &FBOverlayKey);
        if (overlay == nil) {
            overlay = [[UIView alloc] initWithFrame:container.bounds];
            overlay.userInteractionEnabled = NO;
            overlay.backgroundColor = [UIColor clearColor];
            overlay.layer.borderWidth = FBBorderWidth();
            overlay.layer.masksToBounds = YES;
            objc_setAssociatedObject(container, &FBOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [container addSubview:overlay];
        }
        overlay.hidden = FBIconIsMorphingIntoFolder(container);
        overlay.frame = container.bounds;
        overlay.layer.cornerRadius = radius;
        overlay.layer.cornerCurve = kCACornerCurveContinuous;
        overlay.layer.borderWidth = FBBorderWidth();
        overlay.layer.borderColor = FBColorForIndex(FBBorderColorIndex()).CGColor;
        FBIconOrderOverlay(container, overlay);
    }
}

#pragma mark - dock

// The dock is not a folder view and does not go through FBPlateView: its plate
// is an MTMaterialView inset from SBDockView's bounds (14pt a side on this
// device), so the border is a view of ours laid over exactly that frame.
static char FBDockOverlayKey;

static void FBRemoveDockOverlay(UIView *dock) {
    UIView *overlay = objc_getAssociatedObject(dock, &FBDockOverlayKey);
    if (overlay == nil) {
        return;
    }
    [overlay removeFromSuperview];
    objc_setAssociatedObject(dock, &FBDockOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void FBApplyToDock(UIView *dock) {
    // The dock's own backdrop goes with the folders' one when the blur is off.
    FBApplyBlurVisibility(dock, FBBool(@"hideblur", NO));

    BOOL style = FBBool(@"enabled", YES) && FBBool(@"dockborder", YES);
    UIView *plate = nil;
    if (style) {
        for (UIView *subview in dock.subviews) {
            // The plate may be hidden by us already; find it all the same.
            if (FBIsMaterialView(subview)) {
                plate = subview;
                break;
            }
        }
        style = plate != nil;
    }
    if (!style) {
        FBRemoveDockOverlay(dock);
        return;
    }

    CGFloat radius = FBBool(@"customradius", NO) ? FBCornerRadius() : plate.layer.cornerRadius;
    if (radius <= 0.5) {
        // A plate rounded by a mask rather than by its layer.
        radius = CGRectGetHeight(plate.bounds) * 0.31;
    }

    UIView *overlay = objc_getAssociatedObject(dock, &FBDockOverlayKey);
    if (overlay == nil) {
        overlay = [[UIView alloc] initWithFrame:plate.frame];
        overlay.userInteractionEnabled = NO;
        overlay.backgroundColor = [UIColor clearColor];
        overlay.layer.borderWidth = FBBorderWidth();
        overlay.layer.masksToBounds = YES;
        objc_setAssociatedObject(dock, &FBDockOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [dock addSubview:overlay];
    }
    overlay.frame = plate.frame;
    overlay.layer.cornerRadius = radius;
    overlay.layer.cornerCurve = kCACornerCurveContinuous;
    overlay.layer.borderWidth = FBBorderWidth();
    overlay.layer.borderColor = FBColorForIndex(FBBorderColorIndex()).CGColor;
    if (overlay.superview != dock) {
        [dock addSubview:overlay];
    }
    if ([dock.subviews lastObject] != overlay) {
        [dock bringSubviewToFront:overlay];
    }
}

#pragma mark - widgets

// A widget's content, on the home screen page and inside a stack as well as in
// the Today View, sits in an SBHWidgetContainerView rounded by its own layer's
// corner radius, so the border is a view of ours over exactly that container.
static char FBWidgetOverlayKey;

static void FBRemoveWidgetOverlay(UIView *container) {
    UIView *overlay = objc_getAssociatedObject(container, &FBWidgetOverlayKey);
    if (overlay == nil) {
        return;
    }
    [overlay removeFromSuperview];
    objc_setAssociatedObject(container, &FBWidgetOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void FBApplyToWidget(UIView *container) {
    BOOL style = FBBool(@"enabled", YES) && FBBool(@"widgetborder", YES);
    CGRect bounds = container.bounds;
    if (!style || bounds.size.width < 1.0 || bounds.size.height < 1.0) {
        FBRemoveWidgetOverlay(container);
        return;
    }

    CGFloat radius = FBBool(@"customradius", NO) ? FBCornerRadius() : container.layer.cornerRadius;
    if (radius <= 0.5) {
        // A container rounded by a mask rather than by its layer.
        radius = CGRectGetHeight(bounds) * 0.135;
    }

    UIView *overlay = objc_getAssociatedObject(container, &FBWidgetOverlayKey);
    if (overlay == nil) {
        overlay = [[UIView alloc] initWithFrame:bounds];
        overlay.userInteractionEnabled = NO;
        overlay.backgroundColor = [UIColor clearColor];
        overlay.layer.borderWidth = FBBorderWidth();
        overlay.layer.masksToBounds = YES;
        objc_setAssociatedObject(container, &FBWidgetOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    overlay.frame = bounds;
    overlay.layer.cornerRadius = radius;
    overlay.layer.cornerCurve = kCACornerCurveContinuous;
    overlay.layer.borderWidth = FBBorderWidth();
    overlay.layer.borderColor = FBColorForIndex(FBBorderColorIndex()).CGColor;
    if (overlay.superview != container) {
        [container addSubview:overlay];
    }
    if ([container.subviews lastObject] != overlay) {
        [container bringSubviewToFront:overlay];
    }
}

#pragma mark - hooks

#if DEBUG
static void FBDumpView(UIView *v, int depth, NSMutableString *out);
#endif

static void (*OriginalFolderIconLayout)(id self, SEL _cmd);
static void HookedFolderIconLayout(id self, SEL _cmd) {
    if (OriginalFolderIconLayout != NULL) {
        OriginalFolderIconLayout(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        FBApplyToContainer(self, YES);
    }
}

static void (*OriginalFolderBackgroundLayout)(id self, SEL _cmd);
static void HookedFolderBackgroundLayout(id self, SEL _cmd) {
    if (OriginalFolderBackgroundLayout != NULL) {
        OriginalFolderBackgroundLayout(self, _cmd);
    }
    if (![self isKindOfClass:[UIView class]]) {
        return;
    }
    // "Disabled in open state" leaves the opened folder alone.
    FBApplyToContainer(self, !FBBool(@"disabledopend", NO));
#if DEBUG
    static dispatch_once_t onceDump;
    dispatch_once(&onceDump, ^{
        NSMutableString *out = [NSMutableString stringWithString:@"== open folder background ==\n"];
        FBDumpView((UIView *)self, 1, out);
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/fb-diag-open.txt"];
        [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    });
#endif
}

// The clip view only decides how the folder's content is cut off, so it gets
// the radius and no border of its own.
static void (*OriginalFloatlyClipLayout)(id self, SEL _cmd);
static void HookedFloatyClipLayout(id self, SEL _cmd) {
    if (OriginalFloatlyClipLayout != NULL) {
        OriginalFloatlyClipLayout(self, _cmd);
    }
    if (![self isKindOfClass:[UIView class]]) {
        return;
    }
    if (FBBool(@"enabled", YES) && FBBool(@"customradius", NO)) {
        UIView *clipView = (UIView *)self;
        clipView.layer.cornerRadius = FBCornerRadius();
        clipView.layer.cornerCurve = kCACornerCurveContinuous;
    }
}

static void (*OriginalDockLayout)(id self, SEL _cmd);
static void HookedDockLayout(id self, SEL _cmd) {
    if (OriginalDockLayout != NULL) {
        OriginalDockLayout(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        FBApplyToDock(self);
    }
}

static void (*OriginalWidgetContainerLayout)(id self, SEL _cmd);
static void HookedWidgetContainerLayout(id self, SEL _cmd) {
    if (OriginalWidgetContainerLayout != NULL) {
        OriginalWidgetContainerLayout(self, _cmd);
    }
    if ([self isKindOfClass:[UIView class]]) {
        FBApplyToWidget(self);
    }
}

#pragma mark - settings changes

static void FBRelayoutFolderViews(UIView *view) {
    NSString *name = NSStringFromClass([view class]);
    if ([name containsString:@"Folder"] || [name containsString:@"Dock"] ||
        [name containsString:@"WidgetContainer"]) {
        [view setNeedsLayout];
    }
    for (UIView *subview in view.subviews) {
        FBRelayoutFolderViews(subview);
    }
}

static void FBPreferencesChanged(void) {
    gSettings = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) {
            continue;
        }
        for (UIWindow *window in [(UIWindowScene *)scene windows]) {
            FBRelayoutFolderViews(window);
        }
    }
}

#pragma mark - diagnose (temporary)

#if DEBUG
static void FBDumpView(UIView *v, int depth, NSMutableString *out) {
    if (depth > 8) {
        return;
    }
    [out appendFormat:@"%*s%s f=%@ a=%.2f hid=%d r=%.2f m=%d sub=%lu\n", depth * 2, "",
                      class_getName([v class]), NSStringFromCGRect(v.frame),
                      v.alpha, v.hidden ? 1 : 0, v.layer.cornerRadius,
                      v.layer.masksToBounds ? 1 : 0, (unsigned long)v.subviews.count];
    for (UIView *s in v.subviews) {
        FBDumpView(s, depth + 1, out);
    }
}

static void FBFindViews(UIView *v, NSString *needle, int depth, NSMutableString *out) {
    if (depth > 30) {
        return;
    }
    if ([NSStringFromClass([v class]) containsString:needle]) {
        [out appendFormat:@"### %@\n", NSStringFromClass([v class])];
        FBDumpView(v, 1, out);
        return;
    }
    for (UIView *s in v.subviews) {
        FBFindViews(s, needle, depth + 1, out);
    }
}

static void FBDumpAll(void) {
    NSMutableString *out = [NSMutableString string];
    int count = objc_getClassList(NULL, 0);
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    count = objc_getClassList(classes, count);
    [out appendString:@"== classes with Dock ==\n"];
    for (int i = 0; i < count; i++) {
        NSString *n = NSStringFromClass(classes[i]);
        if ([n containsString:@"Dock"]) [out appendFormat:@"%@\n", n];
    }
    [out appendString:@"== classes with Badge ==\n"];
    for (int i = 0; i < count; i++) {
        NSString *n = NSStringFromClass(classes[i]);
        if ([n containsString:@"Badge"]) [out appendFormat:@"%@\n", n];
    }
    free(classes);
    [out appendString:@"== hierarchy ==\n"];
    const char *names[] = {"SBFolderBackgroundView", "SBFolderIconImageView", "SBDockView",
                           "SBFolderView", "SBFloatyFolderView", "MTMaterialView"};
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        Class cls = objc_getClass(names[i]);
        if (cls == Nil) {
            [out appendFormat:@"%s: MISSING\n", names[i]];
            continue;
        }
        [out appendFormat:@"%s:", names[i]];
        for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
            [out appendFormat:@" %s", class_getName(c)];
        }
        [out appendString:@"\n"];
    }
    [out appendString:@"== windows ==\n"];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in [(UIWindowScene *)scene windows]) {
            [out appendFormat:@"WINDOW %s hidden=%d level=%.0f\n", class_getName([w class]),
                              w.hidden ? 1 : 0, w.windowLevel];
            FBFindViews(w, @"Dock", 1, out);
            FBFindViews(w, @"FolderIconImageView", 1, out);
            FBFindViews(w, @"FolderBackgroundView", 1, out);
        }
    }
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/fb-diag.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}
#endif

#pragma mark - install

static void FBHookInstanceMethod(const char *className, SEL selector, IMP replacement, IMP *original) {
    Class cls = objc_getClass(className);
    if (cls == Nil) {
        os_log(FBLog(), "FolderBorder: no class %{public}s", className);
        return;
    }
    MSHookMessageEx(cls, selector, replacement, original);
}

__attribute__((constructor)) static void FolderBorderInitialize(void) {
    // Apelin's confirm_loaded looks for this exact marker and build id under
    // the package id's subsystem. Keep the line, and keep it public.
    os_log(FBLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());

    if (objc_getClass("SpringBoard") == Nil) {
        return;  // Loaded into some other process the filter names.
    }

    FBHookInstanceMethod("SBFolderIconImageView", @selector(layoutSubviews),
                         (IMP)HookedFolderIconLayout, (IMP *)&OriginalFolderIconLayout);
    FBHookInstanceMethod("SBFolderBackgroundView", @selector(layoutSubviews),
                         (IMP)HookedFolderBackgroundLayout, (IMP *)&OriginalFolderBackgroundLayout);
    FBHookInstanceMethod("SBFloatyFolderBackgroundClipView", @selector(layoutSubviews),
                         (IMP)HookedFloatyClipLayout, (IMP *)&OriginalFloatlyClipLayout);
    FBHookInstanceMethod("SBDockView", @selector(layoutSubviews),
                         (IMP)HookedDockLayout, (IMP *)&OriginalDockLayout);
    FBHookInstanceMethod("SBHWidgetContainerView", @selector(layoutSubviews),
                         (IMP)HookedWidgetContainerLayout, (IMP *)&OriginalWidgetContainerLayout);

    int token = 0;
    notify_register_dispatch(APELIN_PACKAGE_ID "/changed", &token, dispatch_get_main_queue(), ^(__unused int notification) {
        FBPreferencesChanged();
    });

#if DEBUG
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        FBDumpAll();
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        FBDumpAll();
    });
#endif
}
