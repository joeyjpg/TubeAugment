#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString * const TAPreferencesPath = @"/var/mobile/Library/Preferences/dev.cloveroffour.tubeaugment.preferences.plist";
static NSString * const TALegacyPreferencesPath = @"/var/mobile/Library/Preferences/dev.joeyjpg.tubereplacerplus.preferences.plist";
static NSString * const TASkipPageFilterKey = @"dev.cloveroffour.tubeaugment.skipPageFilter";
static NSString * const TACellEntryKey = @"dev.cloveroffour.tubeaugment.cellEntry";
static NSString * const TACellGeneratedImageKey = @"dev.cloveroffour.tubeaugment.generatedImage";

static NSMutableDictionary *TABrandingCache;
static NSMutableSet *TABrandingPending;
static NSMutableDictionary *TAVideoCells;
static NSCache *TAGeneratedImages;
static NSMutableDictionary *TAPendingImageRequests;
static NSOperationQueue *TANetworkQueue;
static dispatch_queue_t TALogQueue;
static NSString *TADeArrowLogPath;
static IMP TAOriginalImageRequestWithURL;
static IMP TAOriginalImageRequestWithURLs;

typedef void (^TAImageResponseBlock)(id image, BOOL fromCache);
typedef void (^TAImageErrorBlock)(NSError *error);
typedef void (*TAImageRequestURLFunction)(id, SEL, id, id, id);
typedef void (*TAImageRequestURLsFunction)(id, SEL, id, CGSize, id, id);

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

static NSString *TAVideoID(id video) {
    if (![video respondsToSelector:@selector(ID)]) return nil;
    id videoID = ((id (*)(id, SEL))[video methodForSelector:@selector(ID)])(video, @selector(ID));
    return [videoID isKindOfClass:[NSString class]] ? videoID : nil;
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

static NSDictionary *TABrandingForVideoID(NSString *videoID);

static NSString *TAVideoIDFromThumbnailURL(id value) {
    NSURL *url = [value isKindOfClass:[NSURL class]] ? value :
                 ([value isKindOfClass:[NSString class]] ? [NSURL URLWithString:value] : nil);
    NSString *host = [[url host] lowercaseString];
    if (![host hasSuffix:@"ytimg.com"] && ![host hasSuffix:@"youtube.com"]) return nil;
    NSArray *components = [[url path] componentsSeparatedByString:@"/"];
    if ([components count] < 3 || ![[components objectAtIndex:1] isEqualToString:@"vi"]) return nil;
    NSString *videoID = [components objectAtIndex:2];
    return [videoID length] == 11 ? videoID : nil;
}

static NSDictionary *TABrandingForVideoID(NSString *videoID) {
    @synchronized (TABrandingCache) {
        return [TABrandingCache objectForKey:videoID];
    }
}

static void TASetThumbnailPending(NSString *videoID, BOOL pending) {
    @synchronized (TABrandingCache) {
        NSMutableDictionary *branding = [NSMutableDictionary dictionaryWithDictionary:[TABrandingCache objectForKey:videoID] ?: [NSDictionary dictionary]];
        if (pending) [branding setObject:@YES forKey:@"thumbnailPending"];
        else [branding removeObjectForKey:@"thumbnailPending"];
        [TABrandingCache setObject:branding forKey:videoID];
    }
}

static id TAThumbnailImageViewForCell(id cell) {
    Ivar imageViewIvar = class_getInstanceVariable([cell class], "thumbnailView_");
    return imageViewIvar ? object_getIvar(cell, imageViewIvar) : nil;
}

static void TAApplyImageToCell(id cell, NSString *videoID, UIImage *replacementImage) {
    id thumbnailImageView = TAThumbnailImageViewForCell(cell);
    UIImage *newImage = [UIImage imageWithCGImage:[replacementImage CGImage]
                                           scale:[replacementImage scale]
                                     orientation:[replacementImage imageOrientation]];
    objc_setAssociatedObject(cell, &TACellGeneratedImageKey, newImage, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if ([thumbnailImageView respondsToSelector:@selector(setImage:animated:)]) {
        TALog(@"Removing old UIImage and assigning a newly created UIImage videoID=%@ cellClass=%@ imageViewClass=%@", videoID, NSStringFromClass([cell class]), NSStringFromClass([thumbnailImageView class]));
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(thumbnailImageView, @selector(setImage:animated:), nil, NO);
    } else if ([thumbnailImageView respondsToSelector:@selector(setImage:)]) {
        TALog(@"Removing old UIImage and assigning a newly created UIImage videoID=%@ cellClass=%@ imageViewClass=%@", videoID, NSStringFromClass([cell class]), NSStringFromClass([thumbnailImageView class]));
        ((void (*)(id, SEL, id))objc_msgSend)(thumbnailImageView, @selector(setImage:), nil);
    }
    if ([cell respondsToSelector:@selector(setThumbnail:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(cell, @selector(setThumbnail:animated:), newImage, YES);
    } else if ([thumbnailImageView respondsToSelector:@selector(setImage:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(thumbnailImageView, @selector(setImage:animated:), newImage, YES);
    } else if ([thumbnailImageView respondsToSelector:@selector(setImage:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(thumbnailImageView, @selector(setImage:), newImage);
    } else {
        TALog(@"Matched video cell has no image setter videoID=%@ cellClass=%@ imageView=%@", videoID, NSStringFromClass([cell class]), thumbnailImageView ?: @"nil");
    }
}

static void TAUnregisterVideoCell(id cell, NSString *videoID) {
    if (![videoID length]) return;
    @synchronized (TAVideoCells) {
        NSMutableArray *cells = [TAVideoCells objectForKey:videoID];
        for (NSInteger index = (NSInteger)[cells count] - 1; index >= 0; index--) {
            if ([[cells objectAtIndex:index] nonretainedObjectValue] == cell) [cells removeObjectAtIndex:index];
        }
        if ([cells count] == 0) [TAVideoCells removeObjectForKey:videoID];
    }
}

static void TARegisterVideoCell(id cell, id entry) {
    id oldEntry = objc_getAssociatedObject(cell, &TACellEntryKey);
    NSString *oldVideoID = TAVideoID(TAVideoForEntry(oldEntry));
    TAUnregisterVideoCell(cell, oldVideoID);
    objc_setAssociatedObject(cell, &TACellGeneratedImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &TACellEntryKey, entry, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id video = TAVideoForEntry(entry);
    NSString *videoID = TAVideoID(video);
    if (![videoID length]) return;
    @synchronized (TAVideoCells) {
        NSMutableArray *cells = [TAVideoCells objectForKey:videoID];
        if (!cells) {
            cells = [NSMutableArray array];
            [TAVideoCells setObject:cells forKey:videoID];
        }
        [cells addObject:[NSValue valueWithNonretainedObject:cell]];
    }
    TALog(@"Registered video cell class=%@ videoID=%@", NSStringFromClass([cell class]), videoID);
}

static void TAApplyGeneratedImageToVideoCells(NSString *videoID, UIImage *image) {
    if (![videoID length] || !image) return;
    NSArray *cellReferences = nil;
    @synchronized (TAVideoCells) { cellReferences = [[[TAVideoCells objectForKey:videoID] copy] autorelease]; }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger applied = 0;
        for (NSValue *reference in cellReferences) {
            id cell = [reference nonretainedObjectValue];
            if (cell && [(UIView *)cell window]) {
                TAApplyImageToCell(cell, videoID, image);
                applied++;
            }
        }
        TALog(@"Applied generated thumbnail to %lu visible video cell(s) for videoID=%@", (unsigned long)applied, videoID);
    });
}

static BOOL TAThumbnailWorkPending(NSString *videoID) {
    BOOL brandingPending = NO;
    NSDictionary *branding = nil;
    @synchronized (TABrandingCache) {
        brandingPending = [TABrandingPending containsObject:videoID];
        branding = [TABrandingCache objectForKey:videoID];
    }
    return brandingPending || [[branding objectForKey:@"thumbnailPending"] boolValue];
}

static void TAInvokeOriginalImageRequest(NSDictionary *pendingRequest) {
    id service = [pendingRequest objectForKey:@"service"];
    id urlOrURLs = [pendingRequest objectForKey:@"urls"];
    id responseBlock = [pendingRequest objectForKey:@"response"];
    id errorBlock = [pendingRequest objectForKey:@"error"];
    NSString *videoID = [pendingRequest objectForKey:@"videoID"];
    BOOL multiple = [[pendingRequest objectForKey:@"multiple"] boolValue];
    TAImageResponseBlock wrappedResponse = ^(id image, BOOL fromCache) {
        UIImage *replacement = [TAGeneratedImages objectForKey:videoID];
        TAImageResponseBlock callback = responseBlock;
        if (callback) callback(replacement ?: image, replacement ? NO : fromCache);
    };

    if (multiple) {
        CGSize targetSize = CGSizeZero;
        [[pendingRequest objectForKey:@"targetSize"] getValue:&targetSize];
        if (TAOriginalImageRequestWithURLs) {
            ((TAImageRequestURLsFunction)TAOriginalImageRequestWithURLs)(service,
                @selector(makeImageRequestWithURLs:targetSize:responseBlock:errorBlock:),
                urlOrURLs, targetSize, wrappedResponse, errorBlock);
        }
    } else if (TAOriginalImageRequestWithURL) {
        ((TAImageRequestURLFunction)TAOriginalImageRequestWithURL)(service,
            @selector(makeImageRequestWithURL:responseBlock:errorBlock:),
            urlOrURLs, wrappedResponse, errorBlock);
    }
}

static void TAQueueInterceptedImageRequest(id service, NSString *videoID, id urls, CGSize targetSize,
                                           id responseBlock, id errorBlock, BOOL multiple) {
    NSMutableDictionary *request = [NSMutableDictionary dictionary];
    [request setObject:service forKey:@"service"];
    [request setObject:urls forKey:@"urls"];
    [request setObject:videoID forKey:@"videoID"];
    [request setObject:[NSNumber numberWithBool:multiple] forKey:@"multiple"];
    if (multiple) [request setObject:[NSValue value:&targetSize withObjCType:@encode(CGSize)] forKey:@"targetSize"];
    if (responseBlock) {
        id copiedBlock = [responseBlock copy];
        [request setObject:copiedBlock forKey:@"response"];
        [copiedBlock release];
    }
    if (errorBlock) {
        id copiedBlock = [errorBlock copy];
        [request setObject:copiedBlock forKey:@"error"];
        [copiedBlock release];
    }

    @synchronized (TAPendingImageRequests) {
        NSMutableArray *requests = [TAPendingImageRequests objectForKey:videoID];
        if (!requests) {
            requests = [NSMutableArray array];
            [TAPendingImageRequests setObject:requests forKey:videoID];
        }
        [requests addObject:request];
    }
    TALog(@"Held YouTube image request for DeArrow response videoID=%@", videoID);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BOOL stillPending = NO;
        @synchronized (TAPendingImageRequests) {
            NSMutableArray *requests = [TAPendingImageRequests objectForKey:videoID];
            NSUInteger index = requests ? [requests indexOfObjectIdenticalTo:request] : NSNotFound;
            if (requests && index != NSNotFound) {
                [requests removeObjectAtIndex:index];
                stillPending = YES;
                if ([requests count] == 0) [TAPendingImageRequests removeObjectForKey:videoID];
            }
        }
        if (!stillPending) return;
        UIImage *generatedImage = [TAGeneratedImages objectForKey:videoID];
        if (generatedImage) {
            TAImageResponseBlock callback = [request objectForKey:@"response"];
            dispatch_async(dispatch_get_main_queue(), ^{ if (callback) callback(generatedImage, NO); });
            TALog(@"Answered held image request from DeArrow cache videoID=%@", videoID);
        } else {
            TALog(@"DeArrow image not ready before timeout; starting original image request videoID=%@", videoID);
            TAInvokeOriginalImageRequest(request);
        }
    });
}

static void TAResolveInterceptedImageRequests(NSString *videoID, UIImage *image) {
    if (![videoID length] || !image) return;
    [TAGeneratedImages setObject:image forKey:videoID];
    NSArray *requests = nil;
    @synchronized (TAPendingImageRequests) {
        requests = [[[TAPendingImageRequests objectForKey:videoID] copy] autorelease];
        [TAPendingImageRequests removeObjectForKey:videoID];
    }
    if ([requests count] == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSDictionary *request in requests) {
            TAImageResponseBlock callback = [request objectForKey:@"response"];
            if (callback) callback(image, NO);
        }
        TALog(@"Answered %lu YouTube image request(s) directly with DeArrow image videoID=%@", (unsigned long)[requests count], videoID);
    });
}

static NSString *TAVideoIDFromImageURLs(id urls) {
    if (![urls isKindOfClass:[NSDictionary class]]) return nil;
    for (id value in [urls allValues]) {
        NSString *videoID = TAVideoIDFromThumbnailURL(value);
        if (videoID) return videoID;
    }
    return nil;
}

static NSDictionary *TAFirstEligibleSubmission(NSArray *submissions) {
    for (id submission in submissions) {
        if (![submission isKindOfClass:[NSDictionary class]] || [[submission objectForKey:@"original"] boolValue]) continue;
        BOOL locked = [[submission objectForKey:@"locked"] boolValue];
        BOOL hasVotes = [submission objectForKey:@"votes"] != nil;
        NSInteger votes = [[submission objectForKey:@"votes"] integerValue];
        if (locked || (hasVotes && votes >= 0)) return submission;
    }
    return nil;
}

static NSString *TAHeaderValue(NSDictionary *headers, NSString *name) {
    for (id key in headers) {
        if ([[[key description] lowercaseString] isEqualToString:[name lowercaseString]]) {
            return [[headers objectForKey:key] description];
        }
    }
    return nil;
}

static NSURL *TAPNGThumbnailProxyURL(NSURL *sourceURL) {
    if (!sourceURL) return nil;
    CFStringRef escapedSource = CFURLCreateStringByAddingPercentEscapes(
        kCFAllocatorDefault,
        (CFStringRef)[sourceURL absoluteString],
        NULL,
        CFSTR(";/?:@&=+$,#[]!%"),
        kCFStringEncodingUTF8);
    if (!escapedSource) return nil;
    NSString *encodedSource = [(NSString *)escapedSource autorelease];
    NSString *proxyURL = [NSString stringWithFormat:@"https://wsrv.nl/?url=%@&output=png", encodedSource];
    return [NSURL URLWithString:proxyURL];
}

static void TAFetchPNGThumbnailForVideoID(NSString *videoID, NSURL *pngURL) {
    if (!pngURL) {
        TALog(@"PNG conversion request not started: missing proxy URL videoID=%@", videoID);
        return;
    }
    TALog(@"PNG conversion request start videoID=%@ url=%@", videoID, pngURL);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:pngURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [NSURLConnection sendAsynchronousRequest:request queue:TANetworkQueue completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        NSString *contentType = TAHeaderValue([httpResponse allHeaderFields], @"Content-Type") ?: @"unknown";
        TALog(@"PNG conversion response videoID=%@ status=%ld contentType=%@ bytes=%lu error=%@",
               videoID, (long)[httpResponse statusCode], contentType, (unsigned long)[data length], error ?: @"none");
        if (error || [httpResponse statusCode] != 200 || [data length] == 0) {
            TASetThumbnailPending(videoID, NO);
            return;
        }
        UIImage *image = [UIImage imageWithData:data];
        if (!image) {
            TALog(@"PNG decode failed videoID=%@ contentType=%@ bytes=%lu", videoID, contentType, (unsigned long)[data length]);
            TASetThumbnailPending(videoID, NO);
            return;
        }
        TALog(@"PNG decoded videoID=%@ dimensions={%.0f, %.0f}; replacing the UIImage object in registered cells", videoID, image.size.width, image.size.height);
        TASetThumbnailPending(videoID, NO);
        TAResolveInterceptedImageRequests(videoID, image);
        TAApplyGeneratedImageToVideoCells(videoID, image);
    }];
}

static void TAFetchThumbnailForVideoID(NSString *videoID, NSNumber *timestamp, NSUInteger attempt) {
    NSString *urlString = [NSString stringWithFormat:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=%@&time=%@",
                           [videoID stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding], timestamp];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        TALog(@"Frame request not started: invalid URL for videoID=%@ timestamp=%@", videoID, timestamp);
        return;
    }
    TALog(@"Frame request start videoID=%@ timestamp=%@ attempt=%lu/%lu url=%@", videoID, timestamp, (unsigned long)(attempt + 1), (unsigned long)15, url);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12.0];
    [NSURLConnection sendAsynchronousRequest:request queue:TANetworkQueue completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        TALog(@"Frame response videoID=%@ attempt=%lu status=%ld contentType=%@ bytes=%lu failureReason=%@ error=%@",
               videoID, (unsigned long)(attempt + 1), (long)[httpResponse statusCode],
               TAHeaderValue([httpResponse allHeaderFields], @"Content-Type") ?: @"unknown",
               (unsigned long)[data length], TAHeaderValue([httpResponse allHeaderFields], @"X-Failure-Reason") ?: @"none", error ?: @"none");
        if (!error && [httpResponse statusCode] == 200 && [data length] > 0) {
            NSMutableDictionary *branding = [NSMutableDictionary dictionaryWithDictionary:TABrandingForVideoID(videoID) ?: [NSDictionary dictionary]];
            NSString *returnedTimestamp = TAHeaderValue([httpResponse allHeaderFields], @"X-Timestamp");
            NSURL *imageURL = url;
            if ([returnedTimestamp length] > 0) {
                NSString *verifiedURL = [NSString stringWithFormat:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=%@&time=%@",
                                         [videoID stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding], returnedTimestamp];
                imageURL = [NSURL URLWithString:verifiedURL] ?: url;
            }
            NSURL *pngImageURL = TAPNGThumbnailProxyURL(imageURL);
            if (pngImageURL) [branding setObject:pngImageURL forKey:@"thumbnailURL"];
            TALog(@"Frame received videoID=%@ bytes=%lu returnedTimestamp=%@ sourceURL=%@ pngProxyURL=%@",
                   videoID, (unsigned long)[data length], returnedTimestamp ?: timestamp, imageURL, pngImageURL ?: @"could not construct proxy URL");
            @synchronized (TABrandingCache) {
                [TABrandingCache setObject:branding forKey:videoID];
            }
            TALog(@"Loading converted DeArrow PNG for videoID=%@", videoID);
            TAFetchPNGThumbnailForVideoID(videoID, pngImageURL);
        } else {
            NSString *reason = TAHeaderValue([httpResponse allHeaderFields], @"X-Failure-Reason");
            BOOL queueFull = [reason rangeOfString:@"queue being too big" options:NSCaseInsensitiveSearch].location != NSNotFound;
            BOOL stillGenerating = [reason isEqualToString:@"Thumbnail not generated yet"];
            BOOL retryableResponse = [httpResponse statusCode] == 204 && (queueFull || stillGenerating);
            BOOL retryableError = error && attempt < 2;
            if (attempt < 14 && (retryableResponse || retryableError)) {
                NSTimeInterval delay = queueFull ? 10.0 : (error ? 4.0 : 2.0);
                TALog(@"Frame not ready videoID=%@ reason=%@; retrying in %.0f seconds (attempt %lu/15)",
                       videoID, reason ?: (error ? [error localizedDescription] : @"unknown"), delay, (unsigned long)(attempt + 1));
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    TAFetchThumbnailForVideoID(videoID, timestamp, attempt + 1);
                });
            } else {
                TASetThumbnailPending(videoID, NO);
                TALog(@"Frame request stopped videoID=%@ attempt=%lu reason=%@ error=%@",
                       videoID, (unsigned long)(attempt + 1), reason ?: @"none", error ?: @"none");
            }
        }
    }];
}

static void TAScheduleBrandingLookup(id video) {
    BOOL replaceTitles = TADeArrowTitlesEnabled();
    BOOL replaceThumbnails = TADeArrowThumbnailsEnabled();
    if (!replaceTitles && !replaceThumbnails) return;

    NSString *videoID = TAVideoID(video);
    if ([videoID length] == 0) return;
    unsigned int videoDurationSeconds = 0;
    if ([video respondsToSelector:@selector(duration)]) {
        videoDurationSeconds = ((unsigned int (*)(id, SEL))[video methodForSelector:@selector(duration)])(video, @selector(duration));
    }
    @synchronized (TABrandingCache) {
        NSDictionary *cached = [TABrandingCache objectForKey:videoID];
        BOOL titlesDone = !replaceTitles || [[cached objectForKey:@"titlesChecked"] boolValue];
        BOOL thumbnailsDone = !replaceThumbnails || [[cached objectForKey:@"thumbnailsChecked"] boolValue];
        if ((titlesDone && thumbnailsDone) || [TABrandingPending containsObject:videoID]) return;
        [TABrandingPending addObject:videoID];
    }

    NSString *encodedID = [videoID stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://sponsor.ajay.app/api/branding?videoID=%@", encodedID]];
    if (!url) {
        @synchronized (TABrandingCache) { [TABrandingPending removeObject:videoID]; }
        return;
    }
    TALog(@"Branding request start videoID=%@ url=%@ titles=%@ thumbnails=%@", videoID, url, replaceTitles ? @"on" : @"off", replaceThumbnails ? @"on" : @"off");
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12.0];
    [NSURLConnection sendAsynchronousRequest:request queue:TANetworkQueue completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        @autoreleasepool {
            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
            TALog(@"Branding response videoID=%@ status=%ld bytes=%lu error=%@", videoID, (long)[httpResponse statusCode], (unsigned long)[data length], error ?: @"none");
            NSDictionary *json = nil;
            if (!error && [data length] > 0) {
                NSError *jsonError = nil;
                id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
                if ([parsed isKindOfClass:[NSDictionary class]]) json = parsed;
                else TALog(@"Branding JSON parse failed videoID=%@ status=%ld error=%@", videoID, (long)[httpResponse statusCode], jsonError ?: @"response was not a dictionary");
            }

            NSMutableDictionary *branding = [NSMutableDictionary dictionaryWithDictionary:TABrandingForVideoID(videoID) ?: [NSDictionary dictionary]];
            if (replaceTitles) {
                [branding setObject:@YES forKey:@"titlesChecked"];
                NSDictionary *submission = TAFirstEligibleSubmission([json objectForKey:@"titles"]);
                NSString *title = [submission objectForKey:@"title"];
                if ([title isKindOfClass:[NSString class]] && [title length] > 0) {
                    [branding setObject:TAFormatTitle(title) forKey:@"title"];
                }
            }

            NSDictionary *thumbnail = replaceThumbnails ? TAFirstEligibleSubmission([json objectForKey:@"thumbnails"]) : nil;
            if (replaceThumbnails) [branding setObject:@YES forKey:@"thumbnailsChecked"];
            id submittedTimestamp = [thumbnail objectForKey:@"timestamp"];
            NSNumber *timestamp = [submittedTimestamp isKindOfClass:[NSNumber class]] ? submittedTimestamp : nil;
            if (replaceThumbnails) {
                if (timestamp) {
                    [branding setObject:@YES forKey:@"thumbnailPending"];
                    TALog(@"Selected DeArrow thumbnail videoID=%@ timestamp=%@ votes=%@ locked=%@ UUID=%@",
                           videoID, timestamp, [thumbnail objectForKey:@"votes"] ?: @"unknown",
                           [thumbnail objectForKey:@"locked"] ?: @"unknown", [thumbnail objectForKey:@"UUID"] ?: @"unknown");
                } else {
                    NSNumber *randomTime = [json objectForKey:@"randomTime"];
                    id apiVideoDuration = [json objectForKey:@"videoDuration"];
                    BOOL hasAPIDuration = [apiVideoDuration isKindOfClass:[NSNumber class]];
                    double duration = hasAPIDuration ? [apiVideoDuration doubleValue] : 0;
                    if (duration <= 0) duration = videoDurationSeconds;
                    if ([randomTime isKindOfClass:[NSNumber class]] && duration > 0) {
                        timestamp = [NSNumber numberWithDouble:duration * [randomTime doubleValue]];
                        [branding setObject:@YES forKey:@"thumbnailPending"];
                        TALog(@"Using DeArrow random-frame fallback videoID=%@ randomTime=%@ duration=%.3f timestamp=%@ source=%@",
                               videoID, randomTime, duration, timestamp,
                               hasAPIDuration && [apiVideoDuration doubleValue] > 0 ? @"branding API" : @"YTVideo.duration");
                    } else {
                        [branding removeObjectForKey:@"thumbnailPending"];
                        TALog(@"No eligible submission or usable random-frame metadata videoID=%@ submissions=%lu randomTime=%@ apiDuration=%@ videoDuration=%u",
                               videoID, (unsigned long)[[json objectForKey:@"thumbnails"] count],
                               randomTime ?: @"missing", apiVideoDuration ?: @"missing", videoDurationSeconds);
                    }
                }
                if (!timestamp) [branding removeObjectForKey:@"thumbnailPending"];
            }
            @synchronized (TABrandingCache) {
                [TABrandingPending removeObject:videoID];
                [TABrandingCache setObject:branding forKey:videoID];
            }
            if (timestamp) TAFetchThumbnailForVideoID(videoID, timestamp, 0);
        }
    }];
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
    if (videoCount > 0 && keptVideoCount == 0) return entries;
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
    return %orig(filteredEntries, totalResults, (int)[filteredEntries count], startIndex, nextURL, previousURL);
}

%end

%hook YTVideo

-(id)title {
    NSString *videoID = TAVideoID(self);
    NSString *originalTitle = %orig;
    if (TADeArrowTitlesEnabled()) {
        NSString *replacement = [videoID length] > 0 ? [TABrandingForVideoID(videoID) objectForKey:@"title"] : nil;
        if ([replacement length] > 0) return replacement;
        if ([videoID length] > 0) TAScheduleBrandingLookup(self);
        return TAFormatTitle(originalTitle);
    }
    return originalTitle;
}

-(id)thumbnailURLs {
    NSDictionary *originalURLs = %orig;
    NSString *videoID = TAVideoID(self);
    if (TADeArrowThumbnailsEnabled() && [videoID length] > 0) TAScheduleBrandingLookup(self);
    return originalURLs;
}

%end

%hook YTFeedController

-(void)setThumbnail:(id)image forEntry:(id)entry {
    id video = TAVideoForEntry(entry);
    NSString *videoID = TAVideoID(video);
    UIImage *replacement = (TADeArrowThumbnailsEnabled() && [videoID length] > 0) ? [TAGeneratedImages objectForKey:videoID] : nil;
    if (replacement) {
        TALog(@"YTFeedController supplied the cached DeArrow image for videoID=%@", videoID);
        %orig(replacement, entry);
        return;
    }
    %orig(image, entry);
}

%end

%hook YTImageService

-(void)makeImageRequestWithURLs:(id)urls targetSize:(CGSize)targetSize responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *videoID = TAVideoIDFromImageURLs(urls);
    if (!TADeArrowThumbnailsEnabled() || ![videoID length]) {
        %orig(urls, targetSize, responseBlock, errorBlock);
        return;
    }
    UIImage *generatedImage = [TAGeneratedImages objectForKey:videoID];
    if (generatedImage) {
        TALog(@"Intercepted YouTube image request and answered from DeArrow image cache videoID=%@", videoID);
        id copiedBlock = [responseBlock copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (copiedBlock) ((TAImageResponseBlock)copiedBlock)(generatedImage, NO);
            [copiedBlock release];
        });
        return;
    }
    if (TAThumbnailWorkPending(videoID)) {
        TAQueueInterceptedImageRequest(self, videoID, urls, targetSize, responseBlock, errorBlock, YES);
        return;
    }
    %orig(urls, targetSize, responseBlock, errorBlock);
}

-(void)makeImageRequestWithURL:(id)url responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *videoID = TAVideoIDFromThumbnailURL(url);
    if (!TADeArrowThumbnailsEnabled() || ![videoID length]) {
        %orig(url, responseBlock, errorBlock);
        return;
    }
    UIImage *generatedImage = [TAGeneratedImages objectForKey:videoID];
    if (generatedImage) {
        TALog(@"Intercepted YouTube image request and answered from DeArrow image cache videoID=%@", videoID);
        id copiedBlock = [responseBlock copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (copiedBlock) ((TAImageResponseBlock)copiedBlock)(generatedImage, NO);
            [copiedBlock release];
        });
        return;
    }
    if (TAThumbnailWorkPending(videoID)) {
        TAQueueInterceptedImageRequest(self, videoID, url, CGSizeZero, responseBlock, errorBlock, NO);
        return;
    }
    %orig(url, responseBlock, errorBlock);
}

%end

%hook YTBaseVideoCell_iPhone

-(void)setEntry:(id)entry {
    %orig(entry);
    TARegisterVideoCell(self, entry);
    TAScheduleBrandingLookup(TAVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TACellEntryKey);
    TAUnregisterVideoCell(self, TAVideoID(TAVideoForEntry(entry)));
    %orig;
}

%end

%hook YTVideoCell_iPhone

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    UIImage *replacement = objc_getAssociatedObject(self, &TACellGeneratedImageKey);
    if (replacement && image != replacement) {
        TALog(@"Kept generated thumbnail when YouTube completed a later image load videoID=%@", TAVideoID(TAVideoForEntry(objc_getAssociatedObject(self, &TACellEntryKey))) ?: @"unknown");
        %orig(replacement, animated);
        return;
    }
    %orig(image, animated);
}

-(void)setEntry:(id)entry {
    %orig(entry);
    TARegisterVideoCell(self, entry);
    TAScheduleBrandingLookup(TAVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TACellEntryKey);
    TAUnregisterVideoCell(self, TAVideoID(TAVideoForEntry(entry)));
    %orig;
}

%end

%hook YTBaseVideoCell_iPad

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    UIImage *replacement = objc_getAssociatedObject(self, &TACellGeneratedImageKey);
    if (replacement && image != replacement) {
        TALog(@"Kept generated thumbnail when YouTube completed a later image load videoID=%@", TAVideoID(TAVideoForEntry(objc_getAssociatedObject(self, &TACellEntryKey))) ?: @"unknown");
        %orig(replacement, animated);
        return;
    }
    %orig(image, animated);
}

-(void)setEntry:(id)entry {
    %orig(entry);
    TARegisterVideoCell(self, entry);
    TAScheduleBrandingLookup(TAVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TACellEntryKey);
    TAUnregisterVideoCell(self, TAVideoID(TAVideoForEntry(entry)));
    %orig;
}

%end

%hook YTVideoCell_iPad

-(void)setEntry:(id)entry {
    %orig(entry);
    TARegisterVideoCell(self, entry);
    TAScheduleBrandingLookup(TAVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TACellEntryKey);
    TAUnregisterVideoCell(self, TAVideoID(TAVideoForEntry(entry)));
    %orig;
}

%end

%end

%ctor {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSBundle *bundle = [NSBundle mainBundle];
    if ([[bundle bundleIdentifier] isEqualToString:@"com.google.ios.youtube"] &&
        [[bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] isEqualToString:@"1.3.0"]) {
        Class imageServiceClass = objc_getClass("YTImageService");
        Method singleImageMethod = imageServiceClass ? class_getInstanceMethod(imageServiceClass, @selector(makeImageRequestWithURL:responseBlock:errorBlock:)) : NULL;
        Method multipleImageMethod = imageServiceClass ? class_getInstanceMethod(imageServiceClass, @selector(makeImageRequestWithURLs:targetSize:responseBlock:errorBlock:)) : NULL;
        TAOriginalImageRequestWithURL = singleImageMethod ? method_getImplementation(singleImageMethod) : NULL;
        TAOriginalImageRequestWithURLs = multipleImageMethod ? method_getImplementation(multipleImageMethod) : NULL;
        TABrandingCache = [[NSMutableDictionary alloc] init];
        TABrandingPending = [[NSMutableSet alloc] init];
        TAVideoCells = [[NSMutableDictionary alloc] init];
        TAGeneratedImages = [[NSCache alloc] init];
        [TAGeneratedImages setCountLimit:48];
        TAPendingImageRequests = [[NSMutableDictionary alloc] init];
        TANetworkQueue = [[NSOperationQueue alloc] init];
        TALogQueue = dispatch_queue_create("dev.cloveroffour.tubeaugment.dearrowlog", DISPATCH_QUEUE_SERIAL);
        NSArray *documentDirectories = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *documentDirectory = [documentDirectories count] > 0 ? [documentDirectories objectAtIndex:0] : NSHomeDirectory();
        TADeArrowLogPath = [[documentDirectory stringByAppendingPathComponent:@"TubeAugment-DeArrow.log"] copy];
        [TANetworkQueue setMaxConcurrentOperationCount:4];
        TALog(@"DeArrow logging initialized; log file=%@", TADeArrowLogPath);
        %init(TubeAugmentYouTube13);
    }
    [pool drain];
}
