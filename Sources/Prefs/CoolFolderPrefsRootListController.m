// SPDX-License-Identifier: MIT
// CoolFolder's settings pane. Root.plist holds the switches; each one names the
// preferences domain and key it stores, and posts <package id>/changed, which
// the tweak listens for.
//
// The three style rows are built here, not in the plist: a PSListItemsController
// pushed from a PSLinkListCell row crashed Preferences on this device
// (-[__NSCFNumber count] inside -[PSListController prepareSpecifiersMetadata]),
// so each row is a plain title/value row that steps to the next choice when
// tapped, writes the preferences domain itself, and posts the same notification.
#import <Preferences/PSListController.h>
#import <CoreFoundation/CoreFoundation.h>

static NSString *const kCFDomain = @"com.qweasdhxy.coolfolder";
static NSString *const kCFChanged = @"com.qweasdhxy.coolfolder/changed";

static NSString *const kCFWidthID = @"cf.style.width";
static NSString *const kCFAlphaID = @"cf.style.alpha";
static NSString *const kCFColorID = @"cf.style.color";

// The table's delegate method, and the value row's setters: the framework has
// them, Apelin's Preferences header declares what builds a row and the value
// pair, so what is missing is declared in a category here, as the header asks.
@interface PSListController (CFRowSelection)
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath;
@end

static NSArray<NSNumber *> *CFWidthValues(void) {
    return @[@0.5, @1.0, @1.5, @2.0, @3.0];
}

static NSArray<NSNumber *> *CFAlphaValues(void) {
    return @[@0.2, @0.35, @0.5, @0.7, @1.0];
}

static NSArray<NSNumber *> *CFColorValues(void) {
    return @[@0, @1, @2, @3, @4, @5, @6];
}

static NSArray<NSString *> *CFColorTitles(void) {
    return @[@"自动", @"白色", @"黑色", @"灰色", @"蓝色", @"紫色", @"粉色"];
}

static CFStringRef CFKeyForIdentifier(NSString *identifier) {
    if ([identifier isEqualToString:kCFWidthID]) {
        return CFSTR("BorderWidth");
    }
    if ([identifier isEqualToString:kCFAlphaID]) {
        return CFSTR("BorderAlpha");
    }
    if ([identifier isEqualToString:kCFColorID]) {
        return CFSTR("BorderColor");
    }
    return NULL;
}

static double CFReadNumber(CFStringRef key, double fallback) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(key, (__bridge CFStringRef)kCFDomain);
    if (value == NULL) {
        return fallback;
    }
    double result = fallback;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)value, kCFNumberDoubleType, &result);
    } else if (CFGetTypeID(value) == CFStringGetTypeID()) {
        result = [(__bridge NSString *)value doubleValue];
    }
    CFRelease(value);
    return result;
}

static NSInteger CFNearestIndex(NSArray<NSNumber *> *values, double value) {
    NSInteger best = 0;
    double bestDistance = -1.0;
    for (NSInteger index = 0; index < (NSInteger)values.count; index++) {
        double distance = fabs(values[(NSUInteger)index].doubleValue - value);
        if (bestDistance < 0.0 || distance < bestDistance) {
            bestDistance = distance;
            best = index;
        }
    }
    return best;
}

/// The values a style row steps through, and where it stands now.
static NSArray<NSNumber *> *CFValuesForIdentifier(NSString *identifier) {
    if ([identifier isEqualToString:kCFWidthID]) {
        return CFWidthValues();
    }
    if ([identifier isEqualToString:kCFAlphaID]) {
        return CFAlphaValues();
    }
    if ([identifier isEqualToString:kCFColorID]) {
        return CFColorValues();
    }
    return nil;
}

static double CFFallbackForIdentifier(NSString *identifier) {
    if ([identifier isEqualToString:kCFWidthID]) {
        return 1.0;
    }
    if ([identifier isEqualToString:kCFAlphaID]) {
        return 0.35;
    }
    return 0.0;
}

/// The specifier the shown row belongs to. The list is flat: every group row
/// opens a section, so the walk counts them rather than adding an index.
static PSSpecifier *CFSpecifierAtIndexPath(NSArray<PSSpecifier *> *specifiers, NSIndexPath *indexPath) {
    NSInteger section = -1;
    NSInteger row = -1;
    for (PSSpecifier *specifier in specifiers) {
        if (specifier.cellType == PSGroupCell) {
            section++;
            row = -1;
            continue;
        }
        if (section == indexPath.section) {
            row++;
            if (row == (NSInteger)indexPath.row) {
                return specifier;
            }
        }
    }
    return nil;
}

@interface CoolFolderPrefsRootListController : PSListController
@end

@implementation CoolFolderPrefsRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        NSMutableArray *specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        [specifiers addObject:[self styleRowNamed:@"粗细" identifier:kCFWidthID]];
        [specifiers addObject:[self styleRowNamed:@"不透明度" identifier:kCFAlphaID]];
        [specifiers addObject:[self styleRowNamed:@"颜色" identifier:kCFColorID]];
        _specifiers = specifiers;
    }
    return _specifiers;
}

- (PSSpecifier *)styleRowNamed:(NSString *)name identifier:(NSString *)identifier {
    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name
                                                      target:self
                                                         set:@selector(setPreferenceValue:specifier:)
                                                         get:@selector(readPreferenceValue:)
                                                      detail:nil
                                                        cell:PSTitleValueCell
                                                        edit:nil];
    row.identifier = identifier;
    return row;
}

/// The value a style row shows on its right: the same words the tweak's
/// settings use, so a person sees what is in force.
- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *identifier = specifier.identifier;
    CFStringRef key = CFKeyForIdentifier(identifier);
    if (key == NULL) {
        return [super readPreferenceValue:specifier];
    }
    NSArray<NSNumber *> *values = CFValuesForIdentifier(identifier);
    double current = CFReadNumber(key, CFFallbackForIdentifier(identifier));
    NSInteger index = CFNearestIndex(values, current);
    if ([identifier isEqualToString:kCFWidthID]) {
        return [NSString stringWithFormat:@"%.1f pt", values[(NSUInteger)index].doubleValue];
    }
    if ([identifier isEqualToString:kCFAlphaID]) {
        return [NSString stringWithFormat:@"%ld%%", (long)lround(values[(NSUInteger)index].doubleValue * 100.0)];
    }
    return CFColorTitles()[(NSUInteger)index];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *identifier = specifier.identifier;
    CFStringRef key = CFKeyForIdentifier(identifier);
    if (key == NULL) {
        [super setPreferenceValue:value specifier:specifier];
        return;
    }
    CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)value, (__bridge CFStringRef)kCFDomain);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kCFDomain);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)kCFChanged, NULL, NULL, true);
}

/// A tap on a style row moves it to the next choice, which is written at once:
/// nothing is pushed, so nothing can go wrong while it is pushed.
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *specifier = CFSpecifierAtIndexPath(_specifiers, indexPath);
    NSArray<NSNumber *> *values = CFValuesForIdentifier(specifier.identifier);
    if (values.count > 0) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        CFStringRef key = CFKeyForIdentifier(specifier.identifier);
        double current = CFReadNumber(key, CFFallbackForIdentifier(specifier.identifier));
        NSInteger index = CFNearestIndex(values, current);
        index = (index + 1) % (NSInteger)values.count;
        [self setPreferenceValue:values[(NSUInteger)index] specifier:specifier];
        [self reloadSpecifier:specifier];
        return;
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}

@end