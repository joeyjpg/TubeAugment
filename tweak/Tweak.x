#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static NSString * const TRPPreferencesPath = @"/var/mobile/Library/Preferences/dev.joeyjpg.tubereplacerplus.preferences.plist";
static NSString * const TRPSkipPageFilterKey = @"dev.joeyjpg.tubereplacerplus.skipPageFilter";

static id TRPVideoForEntry(id entry) {
    if ([entry respondsToSelector:@selector(duration)]) return entry;
    if ([entry respondsToSelector:@selector(video)]) {
        return ((id (*)(id, SEL))[entry methodForSelector:@selector(video)])(entry, @selector(video));
    }
    return nil;
}

static NSArray *TRPFilteredEntries(NSArray *entries) {
    if (![entries isKindOfClass:[NSArray class]] || [entries count] == 0) {
        return entries;
    }

    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:TRPPreferencesPath];
    long long minimumLength = [[preferences objectForKey:@"MinimumVideoLengthSeconds"] longLongValue];
    long long maximumLength = [[preferences objectForKey:@"MaximumVideoLengthSeconds"] longLongValue];
    if (minimumLength < 0) minimumLength = 0;
    if (maximumLength < 0) maximumLength = 0;
    if (minimumLength == 0 && maximumLength == 0) return entries;

    if ([[[[NSThread currentThread] threadDictionary] objectForKey:TRPSkipPageFilterKey] boolValue]) {
        return entries;
    }

    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:[entries count]];
    NSUInteger videoCount = 0;
    NSUInteger keptVideoCount = 0;

    for (id entry in entries) {
        id video = TRPVideoForEntry(entry);
        if (!video || ![video respondsToSelector:@selector(duration)]) {
            [filtered addObject:entry];
            continue;
        }

        videoCount++;
        unsigned int duration = ((unsigned int (*)(id, SEL))[video methodForSelector:@selector(duration)])(video, @selector(duration));
        if (duration == 0 ||
            ((minimumLength == 0 || duration >= minimumLength) &&
             (maximumLength == 0 || duration <= maximumLength))) {
            [filtered addObject:entry];
            keptVideoCount++;
        }
    }

    // Keep the original page if the filter would otherwise make it video-empty.
    if (videoCount > 0 && keptVideoCount == 0) return entries;
    return [NSArray arrayWithArray:filtered];
}

%group TubeReplacerPlusYouTube13

%hook YTPageParser

-(id)parseElement:(id)body error:(NSError **)error {
    id entryParser = nil;
    @try {
        entryParser = [self valueForKey:@"entryParser"];
    } @catch (NSException *exception) {
        entryParser = nil;
    }

    Class playlistParserClass = NSClassFromString(@"YTPlaylistParser");
    BOOL isPlaylist = playlistParserClass && [entryParser isKindOfClass:playlistParserClass];
    id browseID = nil;
    if ([body isKindOfClass:[NSDictionary class]]) {
        browseID = body[@"responseContext"][@"serviceTrackingParams"][0][@"params"][0][@"value"];
    }
    BOOL isHistory = [browseID isKindOfClass:[NSString class]] && [browseID isEqualToString:@"FEhistory"];

    NSMutableDictionary *threadDictionary = [[NSThread currentThread] threadDictionary];
    id previousSkipValue = [threadDictionary objectForKey:TRPSkipPageFilterKey];
    BOOL shouldSkipFilter = isPlaylist || isHistory;
    if (shouldSkipFilter) {
        [threadDictionary setObject:[NSNumber numberWithBool:YES] forKey:TRPSkipPageFilterKey];
    }

    id page = nil;
    @try {
        page = %orig(body, error);
    } @finally {
        if (shouldSkipFilter) {
            if (previousSkipValue) {
                [threadDictionary setObject:previousSkipValue forKey:TRPSkipPageFilterKey];
            } else {
                [threadDictionary removeObjectForKey:TRPSkipPageFilterKey];
            }
        }
    }
    return page;
}

%end

%hook YTPage

-(id)initWithEntries:(id)entries
        totalResults:(int)totalResults
      entriesPerPage:(int)entriesPerPage
          startIndex:(int)startIndex
             nextURL:(id)nextURL
         previousURL:(id)previousURL {
    NSArray *filteredEntries = TRPFilteredEntries(entries);
    if (filteredEntries == entries) {
        return %orig(entries, totalResults, entriesPerPage, startIndex, nextURL, previousURL);
    }
    return %orig(filteredEntries, totalResults, (int)[filteredEntries count], startIndex, nextURL, previousURL);
}

%end

%end

%ctor {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *bundleIdentifier = [bundle bundleIdentifier];
    NSString *shortVersion = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];

    if ([bundleIdentifier isEqualToString:@"com.google.ios.youtube"] &&
        [shortVersion isEqualToString:@"1.3.0"]) {
        %init(TubeReplacerPlusYouTube13);
    }
    [pool drain];
}
