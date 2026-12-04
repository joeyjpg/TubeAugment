#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

@interface TubeReplacerPlusPrefsListController : PSListController
@end

@implementation TubeReplacerPlusPrefsListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
