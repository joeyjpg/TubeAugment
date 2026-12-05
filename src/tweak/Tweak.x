#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <math.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString * const TAPreferencesPath = @"/var/mobile/Library/Preferences/dev.cloveroffour.tubeaugment.preferences.plist";
static NSString * const TALegacyPreferencesPath = @"/var/mobile/Library/Preferences/dev.joeyjpg.tubereplacerplus.preferences.plist";
static NSString * const TASkipPageFilterKey = @"dev.cloveroffour.tubeaugment.skipPageFilter";

static dispatch_queue_t TALogQueue;
static NSString *TADeArrowLogPath;

static void TALog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[[NSString alloc] initWithFormat:format arguments:arguments] autorelease];
    va_end(arguments);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message ?: @"(empty log message)"];
    dispatch_async(TALogQueue, ^{
        @autoreleasepool {
            @try {
            NSString *directory = [TADeArrowLogPath stringByDeletingLastPathComponent];
            NSError *directoryError = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&directoryError];
            if (![[NSFileManager defaultManager] fileExistsAtPath:TADeArrowLogPath]) {
                [[NSFileManager defaultManager] createFileAtPath:TADeArrowLogPath contents:nil attributes:nil];
            }
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:TADeArrowLogPath];
            if (handle) {
                [handle seekToEndOfFile];
                [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                [handle closeFile];
            } else {
                NSLog(@"[TubeAugment DeArrow] Cannot write log at %@ (directory error: %@)", TADeArrowLogPath, directoryError);
            }
            } @catch (NSException *exception) {
                NSLog(@"[TubeAugment DeArrow] Log write failed at %@: %@", TADeArrowLogPath, exception);
            }
        }
    });
}

static NSDictionary *TAPreferences(void) {
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:TAPreferencesPath];
    return preferences ?: [NSDictionary dictionaryWithContentsOfFile:TALegacyPreferencesPath];
}

static BOOL TADeArrowTitlesEnabled(void) {
    return [[TAPreferences() objectForKey:@"DeArrowReplaceTitles"] boolValue];
}

static BOOL TADeArrowThumbnailsEnabled(void) {
    return [[TAPreferences() objectForKey:@"DeArrowReplaceThumbnails"] boolValue];
}

static id TAVideoForEntry(id entry) {
    if ([entry respondsToSelector:@selector(duration)] && [entry respondsToSelector:@selector(ID)]) return entry;
    if ([entry respondsToSelector:@selector(video)]) {
        return ((id (*)(id, SEL))[entry methodForSelector:@selector(video)])(entry, @selector(video));
    }
    return nil;
}

static BOOL TAIsEmojiCodepoint(unsigned int codepoint) {
    return (codepoint >= 0x1F000 && codepoint <= 0x1FAFF) ||
           (codepoint >= 0x2600 && codepoint <= 0x27BF) ||
           (codepoint >= 0x2300 && codepoint <= 0x23FF) ||
           (codepoint >= 0xFE00 && codepoint <= 0xFE0F) ||
           (codepoint >= 0x1F3FB && codepoint <= 0x1F3FF) ||
           codepoint == 0x200D || codepoint == 0x20E3;
}

static NSString *TARemoveEmoji(NSString *string) {
    NSMutableString *result = [NSMutableString string];
    NSUInteger index = 0;
    while (index < [string length]) {
        unichar first = [string characterAtIndex:index];
        unsigned int codepoint = first;
        NSUInteger unitCount = 1;
        if (CFStringIsSurrogateHighCharacter(first) && index + 1 < [string length]) {
            unichar second = [string characterAtIndex:index + 1];
            if (CFStringIsSurrogateLowCharacter(second)) {
                codepoint = CFStringGetLongCharacterForSurrogatePair(first, second);
                unitCount = 2;
            }
        }
        if (!TAIsEmojiCodepoint(codepoint)) {
            [result appendString:[string substringWithRange:NSMakeRange(index, unitCount)]];
        }
        index += unitCount;
    }
    NSString *cleaned = [result stringByReplacingOccurrencesOfString:@"  " withString:@" "];
    return [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *TAFormatTitle(NSString *title) {
    if (![title isKindOfClass:[NSString class]] || [title length] == 0) return title;
    NSString *formatted = [TARemoveEmoji(title) stringByReplacingOccurrencesOfString:@"!" withString:@""];
    while ([formatted rangeOfString:@"  "].location != NSNotFound) {
        formatted = [formatted stringByReplacingOccurrencesOfString:@"  " withString:@" "];
    }
    formatted = [formatted stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    // The screenshot leaves non-English capitalization disabled. Keep titles
    // containing letters outside the Latin range in their submitted casing.
    BOOL hasNonLatinLetter = NO;
    for (NSUInteger index = 0; index < [formatted length]; index++) {
        unichar character = [formatted characterAtIndex:index];
        if ([[NSCharacterSet letterCharacterSet] characterIsMember:character] && character > 0x024F) {
            hasNonLatinLetter = YES;
            break;
        }
    }
    return hasNonLatinLetter ? formatted : [formatted capitalizedString];
}

static NSString *TAVideoIDFromThumbnailURL(id value) {
    NSURL *url = [value isKindOfClass:[NSURL class]] ? value :
                 ([value isKindOfClass:[NSString class]] ? [NSURL URLWithString:value] : nil);
    NSString *host = [[url host] lowercaseString];
    if (![host hasSuffix:@"ytimg.com"] && ![host hasSuffix:@"youtube.com"]) return nil;
    NSArray *components = [[url path] componentsSeparatedByString:@"/"];
    if ([components count] < 3) return nil;
    NSString *pathType = [components objectAtIndex:1];
    if (![pathType isEqualToString:@"vi"] && ![pathType isEqualToString:@"vi_webp"]) return nil;
    NSString *videoID = [components objectAtIndex:2];
    return [videoID length] == 11 ? videoID : nil;
}

static NSString *TAVideoIDFromImageURLs(id urls) {
    if (![urls isKindOfClass:[NSDictionary class]]) return nil;
    for (id value in [urls allValues]) {
        NSString *videoID = TAVideoIDFromThumbnailURL(value);
        if (videoID) return videoID;
    }
    return nil;
}

static NSURL *TAMidpointThumbnailURL(NSString *videoID) {
    if ([videoID length] != 11) return nil;
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://img.youtube.com/vi/%@/sd2.jpg", videoID]];
}

static id TAThumbnailURLValueLike(id originalValue, NSURL *replacementURL) {
    return [originalValue isKindOfClass:[NSString class]] ? [replacementURL absoluteString] : replacementURL;
}

static id TAReplaceThumbnailURLs(id urls, NSString *videoID) {
    if (![urls isKindOfClass:[NSDictionary class]]) return urls;
    NSURL *replacementURL = TAMidpointThumbnailURL(videoID);
    if (!replacementURL) return urls;

    NSMutableDictionary *rewritten = [urls mutableCopy];
    BOOL changed = NO;
    for (id key in urls) {
        id originalURL = [urls objectForKey:key];
        if ([TAVideoIDFromThumbnailURL(originalURL) isEqualToString:videoID]) {
            [rewritten setObject:TAThumbnailURLValueLike(originalURL, replacementURL) forKey:key];
            changed = YES;
        }
    }
    if (!changed) {
        [rewritten release];
        return urls;
    }
    return [rewritten autorelease];
}

typedef void (^TAImageResponseBlock)(id image, BOOL fromCache);

static UIImage *TACropThumbnailToSixteenByNine(UIImage *image) {
    CGImageRef source = [image CGImage];
    if (!source) return image;

    size_t width = CGImageGetWidth(source);
    size_t height = CGImageGetHeight(source);
    if (width == 0 || height == 0) return image;

    const CGFloat targetAspect = 16.0 / 9.0;
    CGFloat sourceAspect = (CGFloat)width / (CGFloat)height;
    if (fabs(sourceAspect - targetAspect) < 0.01) return image;

    CGRect cropRect;
    if (sourceAspect < targetAspect) {
        size_t cropHeight = (size_t)floor((CGFloat)width / targetAspect);
        if (cropHeight == 0 || cropHeight >= height) return image;
        size_t top = (height - cropHeight) / 2;
        cropRect = CGRectMake(0, top, width, cropHeight);
    } else {
        size_t cropWidth = (size_t)floor((CGFloat)height * targetAspect);
        if (cropWidth == 0 || cropWidth >= width) return image;
        size_t left = (width - cropWidth) / 2;
        cropRect = CGRectMake(left, 0, cropWidth, height);
    }

    CGImageRef cropped = CGImageCreateWithImageInRect(source, cropRect);
    if (!cropped) return image;
    UIImage *result = [UIImage imageWithCGImage:cropped scale:[image scale] orientation:[image imageOrientation]];
    TALog(@"Cropped midpoint thumbnail to 16:9 source={%lu,%lu} crop={%.0f,%.0f,%.0f,%.0f}",
          (unsigned long)width, (unsigned long)height,
          cropRect.origin.x, cropRect.origin.y, cropRect.size.width, cropRect.size.height);
    CGImageRelease(cropped);
    return result ?: image;
}

static id TACroppedImageResponse(NSString *videoID, id responseBlock) {
    id copiedResponse = [responseBlock copy];
    TAImageResponseBlock croppedResponse = ^(id image, BOOL fromCache) {
        id deliveredImage = [image isKindOfClass:[UIImage class]] ? TACropThumbnailToSixteenByNine(image) : image;
        TAImageResponseBlock callback = copiedResponse;
        if (callback) callback(deliveredImage, fromCache);
        TALog(@"Delivered YouTube midpoint thumbnail videoID=%@ cropped=%@", videoID, deliveredImage != image ? @"yes" : @"no");
    };
    id copiedWrapper = [croppedResponse copy];
    [copiedResponse release];
    return copiedWrapper;
}

static void TAConfigureThumbnailViewForCell(id cell) {
    if (!TADeArrowThumbnailsEnabled()) return;
    Ivar imageViewIvar = class_getInstanceVariable([cell class], "_thumbnailView");
    if (!imageViewIvar) imageViewIvar = class_getInstanceVariable([cell class], "thumbnailView_");
    UIImageView *imageView = imageViewIvar ? object_getIvar(cell, imageViewIvar) : nil;
    if (![imageView isKindOfClass:[UIImageView class]]) return;
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    imageView.clipsToBounds = YES;
}

static NSArray *TAFilteredEntries(NSArray *entries) {
    if (![entries isKindOfClass:[NSArray class]] || [entries count] == 0) return entries;

    NSDictionary *preferences = TAPreferences();
    long long minimumLength = [[preferences objectForKey:@"MinimumVideoLengthSeconds"] longLongValue];
    long long maximumLength = [[preferences objectForKey:@"MaximumVideoLengthSeconds"] longLongValue];
    if (minimumLength < 0) minimumLength = 0;
    if (maximumLength < 0) maximumLength = 0;
    if (minimumLength == 0 && maximumLength == 0) return entries;

    if ([[[[NSThread currentThread] threadDictionary] objectForKey:TASkipPageFilterKey] boolValue]) return entries;

    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:[entries count]];
    NSUInteger videoCount = 0;
    NSUInteger keptVideoCount = 0;
    for (id entry in entries) {
        id video = TAVideoForEntry(entry);
        if (![video respondsToSelector:@selector(duration)]) {
            [filtered addObject:entry];
            continue;
        }
        videoCount++;
        unsigned int duration = ((unsigned int (*)(id, SEL))[video methodForSelector:@selector(duration)])(video, @selector(duration));
        if (duration == 0 || ((minimumLength == 0 || duration >= minimumLength) &&
                              (maximumLength == 0 || duration <= maximumLength))) {
            [filtered addObject:entry];
            keptVideoCount++;
        }
    }
    TALog(@"Length filter applied minimum=%lld maximum=%lld entries=%lu videos=%lu kept=%lu",
          minimumLength, maximumLength, (unsigned long)[entries count],
          (unsigned long)videoCount, (unsigned long)keptVideoCount);
    return [NSArray arrayWithArray:filtered];
}

%group TubeAugmentYouTube13

%hook YTPageParser

-(id)parseElement:(id)body error:(NSError **)error {
    id entryParser = nil;
    @try { entryParser = [self valueForKey:@"entryParser"]; }
    @catch (NSException *exception) { entryParser = nil; }
    Class playlistParserClass = NSClassFromString(@"YTPlaylistParser");
    BOOL isPlaylist = playlistParserClass && [entryParser isKindOfClass:playlistParserClass];
    id browseID = [body isKindOfClass:[NSDictionary class]] ? body[@"responseContext"][@"serviceTrackingParams"][0][@"params"][0][@"value"] : nil;
    BOOL isHistory = [browseID isKindOfClass:[NSString class]] && [browseID isEqualToString:@"FEhistory"];

    NSMutableDictionary *threadDictionary = [[NSThread currentThread] threadDictionary];
    id previousSkipValue = [threadDictionary objectForKey:TASkipPageFilterKey];
    BOOL shouldSkipFilter = isPlaylist || isHistory;
    if (shouldSkipFilter) [threadDictionary setObject:@YES forKey:TASkipPageFilterKey];
    id page = nil;
    @try { page = %orig(body, error); }
    @finally {
        if (shouldSkipFilter) {
            if (previousSkipValue) [threadDictionary setObject:previousSkipValue forKey:TASkipPageFilterKey];
            else [threadDictionary removeObjectForKey:TASkipPageFilterKey];
        }
    }
    return page;
}

%end

%hook YTPage

-(id)initWithEntries:(id)entries totalResults:(int)totalResults entriesPerPage:(int)entriesPerPage startIndex:(int)startIndex nextURL:(id)nextURL previousURL:(id)previousURL {
    NSArray *filteredEntries = TAFilteredEntries(entries);
    if (filteredEntries == entries) return %orig(entries, totalResults, entriesPerPage, startIndex, nextURL, previousURL);
    int filteredEntriesPerPage = (int)[filteredEntries count];
    if (filteredEntriesPerPage == 0) filteredEntriesPerPage = entriesPerPage > 0 ? entriesPerPage : 1;
    return %orig(filteredEntries, totalResults, filteredEntriesPerPage, startIndex, nextURL, previousURL);
}

%end

%hook YTVideo

-(id)title {
    NSString *originalTitle = %orig;
    return TADeArrowTitlesEnabled() ? TAFormatTitle(originalTitle) : originalTitle;
}

%end

%hook YTImageService

-(void)makeImageRequestWithURLs:(id)urls targetSize:(CGSize)targetSize responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *videoID = TAVideoIDFromImageURLs(urls);
    if (!TADeArrowThumbnailsEnabled() || ![videoID length]) {
        %orig(urls, targetSize, responseBlock, errorBlock);
        return;
    }
    id replacementURLs = TAReplaceThumbnailURLs(urls, videoID);
    if (replacementURLs != urls) {
        TALog(@"Rewriting video thumbnail request videoID=%@ sourceURLs=%@ replacementURL=%@", videoID, urls, TAMidpointThumbnailURL(videoID));
    }
    id croppedResponse = TACroppedImageResponse(videoID, responseBlock);
    %orig(replacementURLs, targetSize, croppedResponse, errorBlock);
    [croppedResponse release];
}

-(void)makeImageRequestWithURL:(id)url responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *videoID = TAVideoIDFromThumbnailURL(url);
    if (!TADeArrowThumbnailsEnabled() || ![videoID length]) {
        %orig(url, responseBlock, errorBlock);
        return;
    }
    NSURL *replacementURL = TAMidpointThumbnailURL(videoID);
    id replacementValue = TAThumbnailURLValueLike(url, replacementURL);
    TALog(@"Rewriting video thumbnail request videoID=%@ sourceURL=%@ replacementURL=%@", videoID, url, replacementURL);
    id croppedResponse = TACroppedImageResponse(videoID, responseBlock);
    %orig(replacementValue, croppedResponse, errorBlock);
    [croppedResponse release];
}

%end

%hook YTEventCell_iPhone

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    %orig(image, animated);
    TAConfigureThumbnailViewForCell(self);
}

%end

%hook YTEventCell_iPad

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    %orig(image, animated);
    TAConfigureThumbnailViewForCell(self);
}

%end

%hook YTVideoCell_iPhone

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    %orig(image, animated);
    TAConfigureThumbnailViewForCell(self);
}

%end

%hook YTVideoCell_iPad

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    %orig(image, animated);
    TAConfigureThumbnailViewForCell(self);
}

%end

%hook YTRelatedVideoCell_iPad

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    %orig(image, animated);
    TAConfigureThumbnailViewForCell(self);
}

%end

%end

%ctor {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSBundle *bundle = [NSBundle mainBundle];
    if ([[bundle bundleIdentifier] isEqualToString:@"com.google.ios.youtube"] &&
        [[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"1.3.0"]) {
        TALogQueue = dispatch_queue_create("dev.cloveroffour.tubeaugment.dearrowlog", DISPATCH_QUEUE_SERIAL);
        NSArray *documentDirectories = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *documentDirectory = [documentDirectories count] > 0 ? [documentDirectories objectAtIndex:0] : NSHomeDirectory();
        TADeArrowLogPath = [[documentDirectory stringByAppendingPathComponent:@"TubeAugment-DeArrow.log"] copy];
        TALog(@"DeArrow logging initialized; log file=%@", TADeArrowLogPath);
        %init(TubeAugmentYouTube13);
    }
    [pool drain];
}
