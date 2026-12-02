// SPDX-License-Identifier: MIT
// FolderBorder's Settings pane: the rows come from Root.plist, and every value
// row writes to the tweak's own domain and posts "<package id>/changed".
#import <Preferences/PSListController.h>

@interface FolderBorderPrefsRootListController : PSListController
@end

@implementation FolderBorderPrefsRootListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
