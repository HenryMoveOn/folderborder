// SPDX-License-Identifier: MIT
// CoolFolder's settings pane. Root.plist holds the rows; each one names the
// preferences domain and key it stores, and posts <package id>/changed, which
// the tweak listens for.
#import <Preferences/PSListController.h>

@interface CoolFolderPrefsRootListController : PSListController
@end

@implementation CoolFolderPrefsRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
