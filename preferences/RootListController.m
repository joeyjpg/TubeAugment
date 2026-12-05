#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

@interface TubeAugmentPrefsListController : PSListController
@end

@implementation TubeAugmentPrefsListController

- (NSArray *)specifiers {
    if (_specifiers == nil) {
        NSFileManager *fileManager = [NSFileManager defaultManager];
        NSString *oldPreferences = @"/var/mobile/Library/Preferences/dev.joeyjpg.tubereplacerplus.preferences.plist";
        NSString *newPreferences = @"/var/mobile/Library/Preferences/dev.cloveroffour.tubeaugment.preferences.plist";
        if (![fileManager fileExistsAtPath:newPreferences] && [fileManager fileExistsAtPath:oldPreferences]) {
            [fileManager copyItemAtPath:oldPreferences toPath:newPreferences error:nil];
        }
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
