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

static const CGFloat FBBorderWidth = 2.0;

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

#if DEBUG
static void FBDiagnose(UIView *root);
#endif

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

static void FBApplyToContainer(UIView *container, BOOL allowed) {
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
            overlay.layer.borderWidth = FBBorderWidth;
            overlay.layer.masksToBounds = YES;
            objc_setAssociatedObject(container, &FBOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [container addSubview:overlay];
        }
        overlay.frame = container.bounds;
        overlay.layer.cornerRadius = radius;
        overlay.layer.cornerCurve = kCACornerCurveContinuous;
        overlay.layer.borderColor = FBColorForIndex(FBBorderColorIndex()).CGColor;
        if ([container.subviews lastObject] != overlay) {
            [container bringSubviewToFront:overlay];
        }
    }
#if DEBUG
    FBDiagnose(container);
#endif
}

#if DEBUG
// Temporary: the hierarchy cannot be read from a log while the folder is on
// screen, so a debug build leaves a short record in the prefs folder.
static void FBDiagnose(UIView *container) {
    static NSInteger written;
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/folderborder-diag.txt"];
        [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    });
    if (written > 15) {
        return;
    }
    UIView *overlay = objc_getAssociatedObject(container, &FBOverlayKey);
    UIView *plate = FBPlateView(container);
    NSMutableString *line = [NSMutableString stringWithFormat:@"---- %@ frame=%@ plate=%s r=%.1f overlay=%d oradius=%.1f border=%.1f colorIndex=%ld subviews=%lu\n",
                             NSStringFromClass([container class]), NSStringFromCGRect(container.bounds),
                             class_getName([plate class]), plate.layer.cornerRadius,
                             overlay != nil, overlay.layer.cornerRadius,
                             overlay.layer.borderWidth, (long)FBBorderColorIndex(),
                             (unsigned long)container.subviews.count];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    [handle seekToEndOfFile];
    [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
    written++;
}
#endif

#pragma mark - hooks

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

#pragma mark - settings changes

static void FBRelayoutFolderViews(UIView *view) {
    if ([NSStringFromClass([view class]) containsString:@"Folder"]) {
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

    int token = 0;
    notify_register_dispatch(APELIN_PACKAGE_ID "/changed", &token, dispatch_get_main_queue(), ^(__unused int notification) {
        FBPreferencesChanged();
    });
}
