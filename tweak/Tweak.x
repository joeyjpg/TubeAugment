#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString * const TRPPreferencesPath = @"/var/mobile/Library/Preferences/dev.joeyjpg.tubereplacerplus.preferences.plist";
static NSString * const TRPSkipPageFilterKey = @"dev.joeyjpg.tubereplacerplus.skipPageFilter";
static NSString * const TRPCellEntryKey = @"dev.joeyjpg.tubereplacerplus.cellEntry";
static NSString * const TRPCellGeneratedImageKey = @"dev.joeyjpg.tubereplacerplus.generatedImage";

static NSMutableDictionary *TRPBrandingCache;
static NSMutableSet *TRPBrandingPending;
static NSMutableDictionary *TRPVideoCells;
static NSCache *TRPGeneratedImages;
static NSMutableDictionary *TRPPendingImageRequests;
static NSOperationQueue *TRPNetworkQueue;
static dispatch_queue_t TRPLogQueue;
static NSString *TRPDeArrowLogPath;
static IMP TRPOriginalImageRequestWithURL;
static IMP TRPOriginalImageRequestWithURLs;

typedef void (^TRPImageResponseBlock)(id image, BOOL fromCache);
typedef void (^TRPImageErrorBlock)(NSError *error);
typedef void (*TRPImageRequestURLFunction)(id, SEL, id, id, id);
typedef void (*TRPImageRequestURLsFunction)(id, SEL, id, CGSize, id, id);

static void TRPLog(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[[NSString alloc] initWithFormat:format arguments:arguments] autorelease];
    va_end(arguments);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message ?: @"(empty log message)"];
    dispatch_async(TRPLogQueue, ^{
        @autoreleasepool {
            @try {
            NSString *directory = [TRPDeArrowLogPath stringByDeletingLastPathComponent];
            NSError *directoryError = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&directoryError];
            if (![[NSFileManager defaultManager] fileExistsAtPath:TRPDeArrowLogPath]) {
                [[NSFileManager defaultManager] createFileAtPath:TRPDeArrowLogPath contents:nil attributes:nil];
            }
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:TRPDeArrowLogPath];
            if (handle) {
                [handle seekToEndOfFile];
                [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                [handle closeFile];
            } else {
                NSLog(@"[TubeReplacer+ DeArrow] Cannot write log at %@ (directory error: %@)", TRPDeArrowLogPath, directoryError);
            }
            } @catch (NSException *exception) {
                NSLog(@"[TubeReplacer+ DeArrow] Log write failed at %@: %@", TRPDeArrowLogPath, exception);
            }
        }
    });
}

static NSDictionary *TRPPreferences(void) {
    return [NSDictionary dictionaryWithContentsOfFile:TRPPreferencesPath];
}

static BOOL TRPDeArrowTitlesEnabled(void) {
    return [[TRPPreferences() objectForKey:@"DeArrowReplaceTitles"] boolValue];
}

static BOOL TRPDeArrowThumbnailsEnabled(void) {
    return [[TRPPreferences() objectForKey:@"DeArrowReplaceThumbnails"] boolValue];
}

static id TRPVideoForEntry(id entry) {
    if ([entry respondsToSelector:@selector(duration)] && [entry respondsToSelector:@selector(ID)]) return entry;
    if ([entry respondsToSelector:@selector(video)]) {
        return ((id (*)(id, SEL))[entry methodForSelector:@selector(video)])(entry, @selector(video));
    }
    return nil;
}

static NSString *TRPVideoID(id video) {
    if (![video respondsToSelector:@selector(ID)]) return nil;
    id videoID = ((id (*)(id, SEL))[video methodForSelector:@selector(ID)])(video, @selector(ID));
    return [videoID isKindOfClass:[NSString class]] ? videoID : nil;
}

static BOOL TRPIsEmojiCodepoint(unsigned int codepoint) {
    return (codepoint >= 0x1F000 && codepoint <= 0x1FAFF) ||
           (codepoint >= 0x2600 && codepoint <= 0x27BF) ||
           (codepoint >= 0x2300 && codepoint <= 0x23FF) ||
           (codepoint >= 0xFE00 && codepoint <= 0xFE0F) ||
           (codepoint >= 0x1F3FB && codepoint <= 0x1F3FF) ||
           codepoint == 0x200D || codepoint == 0x20E3;
}

static NSString *TRPRemoveEmoji(NSString *string) {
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
        if (!TRPIsEmojiCodepoint(codepoint)) {
            [result appendString:[string substringWithRange:NSMakeRange(index, unitCount)]];
        }
        index += unitCount;
    }
    NSString *cleaned = [result stringByReplacingOccurrencesOfString:@"  " withString:@" "];
    return [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *TRPFormatTitle(NSString *title) {
    if (![title isKindOfClass:[NSString class]] || [title length] == 0) return title;
    NSString *formatted = [TRPRemoveEmoji(title) stringByReplacingOccurrencesOfString:@"!" withString:@""];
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

static NSDictionary *TRPBrandingForVideoID(NSString *videoID);

static NSString *TRPVideoIDFromThumbnailURL(id value) {
    NSURL *url = [value isKindOfClass:[NSURL class]] ? value :
                 ([value isKindOfClass:[NSString class]] ? [NSURL URLWithString:value] : nil);
    NSString *host = [[url host] lowercaseString];
    if (![host hasSuffix:@"ytimg.com"] && ![host hasSuffix:@"youtube.com"]) return nil;
    NSArray *components = [[url path] componentsSeparatedByString:@"/"];
    if ([components count] < 3 || ![[components objectAtIndex:1] isEqualToString:@"vi"]) return nil;
    NSString *videoID = [components objectAtIndex:2];
    return [videoID length] == 11 ? videoID : nil;
}

static NSDictionary *TRPBrandingForVideoID(NSString *videoID) {
    @synchronized (TRPBrandingCache) {
        return [TRPBrandingCache objectForKey:videoID];
    }
}

static void TRPSetThumbnailPending(NSString *videoID, BOOL pending) {
    @synchronized (TRPBrandingCache) {
        NSMutableDictionary *branding = [NSMutableDictionary dictionaryWithDictionary:[TRPBrandingCache objectForKey:videoID] ?: [NSDictionary dictionary]];
        if (pending) [branding setObject:@YES forKey:@"thumbnailPending"];
        else [branding removeObjectForKey:@"thumbnailPending"];
        [TRPBrandingCache setObject:branding forKey:videoID];
    }
}

static id TRPThumbnailImageViewForCell(id cell) {
    Ivar imageViewIvar = class_getInstanceVariable([cell class], "thumbnailView_");
    return imageViewIvar ? object_getIvar(cell, imageViewIvar) : nil;
}

static void TRPApplyImageToCell(id cell, NSString *videoID, UIImage *replacementImage) {
    id thumbnailImageView = TRPThumbnailImageViewForCell(cell);
    UIImage *newImage = [UIImage imageWithCGImage:[replacementImage CGImage]
                                           scale:[replacementImage scale]
                                     orientation:[replacementImage imageOrientation]];
    objc_setAssociatedObject(cell, &TRPCellGeneratedImageKey, newImage, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if ([thumbnailImageView respondsToSelector:@selector(setImage:animated:)]) {
        TRPLog(@"Removing old UIImage and assigning a newly created UIImage videoID=%@ cellClass=%@ imageViewClass=%@", videoID, NSStringFromClass([cell class]), NSStringFromClass([thumbnailImageView class]));
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(thumbnailImageView, @selector(setImage:animated:), nil, NO);
    } else if ([thumbnailImageView respondsToSelector:@selector(setImage:)]) {
        TRPLog(@"Removing old UIImage and assigning a newly created UIImage videoID=%@ cellClass=%@ imageViewClass=%@", videoID, NSStringFromClass([cell class]), NSStringFromClass([thumbnailImageView class]));
        ((void (*)(id, SEL, id))objc_msgSend)(thumbnailImageView, @selector(setImage:), nil);
    }
    if ([cell respondsToSelector:@selector(setThumbnail:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(cell, @selector(setThumbnail:animated:), newImage, YES);
    } else if ([thumbnailImageView respondsToSelector:@selector(setImage:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(thumbnailImageView, @selector(setImage:animated:), newImage, YES);
    } else if ([thumbnailImageView respondsToSelector:@selector(setImage:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(thumbnailImageView, @selector(setImage:), newImage);
    } else {
        TRPLog(@"Matched video cell has no image setter videoID=%@ cellClass=%@ imageView=%@", videoID, NSStringFromClass([cell class]), thumbnailImageView ?: @"nil");
    }
}

static void TRPUnregisterVideoCell(id cell, NSString *videoID) {
    if (![videoID length]) return;
    @synchronized (TRPVideoCells) {
        NSMutableArray *cells = [TRPVideoCells objectForKey:videoID];
        for (NSInteger index = (NSInteger)[cells count] - 1; index >= 0; index--) {
            if ([[cells objectAtIndex:index] nonretainedObjectValue] == cell) [cells removeObjectAtIndex:index];
        }
        if ([cells count] == 0) [TRPVideoCells removeObjectForKey:videoID];
    }
}

static void TRPRegisterVideoCell(id cell, id entry) {
    id oldEntry = objc_getAssociatedObject(cell, &TRPCellEntryKey);
    NSString *oldVideoID = TRPVideoID(TRPVideoForEntry(oldEntry));
    TRPUnregisterVideoCell(cell, oldVideoID);
    objc_setAssociatedObject(cell, &TRPCellGeneratedImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(cell, &TRPCellEntryKey, entry, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id video = TRPVideoForEntry(entry);
    NSString *videoID = TRPVideoID(video);
    if (![videoID length]) return;
    @synchronized (TRPVideoCells) {
        NSMutableArray *cells = [TRPVideoCells objectForKey:videoID];
        if (!cells) {
            cells = [NSMutableArray array];
            [TRPVideoCells setObject:cells forKey:videoID];
        }
        [cells addObject:[NSValue valueWithNonretainedObject:cell]];
    }
    TRPLog(@"Registered video cell class=%@ videoID=%@", NSStringFromClass([cell class]), videoID);
}

static void TRPApplyGeneratedImageToVideoCells(NSString *videoID, UIImage *image) {
    if (![videoID length] || !image) return;
    NSArray *cellReferences = nil;
    @synchronized (TRPVideoCells) { cellReferences = [[[TRPVideoCells objectForKey:videoID] copy] autorelease]; }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger applied = 0;
        for (NSValue *reference in cellReferences) {
            id cell = [reference nonretainedObjectValue];
            if (cell && [(UIView *)cell window]) {
                TRPApplyImageToCell(cell, videoID, image);
                applied++;
            }
        }
        TRPLog(@"Applied generated thumbnail to %lu visible video cell(s) for videoID=%@", (unsigned long)applied, videoID);
    });
}

static BOOL TRPThumbnailWorkPending(NSString *videoID) {
    BOOL brandingPending = NO;
    NSDictionary *branding = nil;
    @synchronized (TRPBrandingCache) {
        brandingPending = [TRPBrandingPending containsObject:videoID];
        branding = [TRPBrandingCache objectForKey:videoID];
    }
    return brandingPending || [[branding objectForKey:@"thumbnailPending"] boolValue];
}

static void TRPInvokeOriginalImageRequest(NSDictionary *pendingRequest) {
    id service = [pendingRequest objectForKey:@"service"];
    id urlOrURLs = [pendingRequest objectForKey:@"urls"];
    id responseBlock = [pendingRequest objectForKey:@"response"];
    id errorBlock = [pendingRequest objectForKey:@"error"];
    NSString *videoID = [pendingRequest objectForKey:@"videoID"];
    BOOL multiple = [[pendingRequest objectForKey:@"multiple"] boolValue];
    TRPImageResponseBlock wrappedResponse = ^(id image, BOOL fromCache) {
        UIImage *replacement = [TRPGeneratedImages objectForKey:videoID];
        TRPImageResponseBlock callback = responseBlock;
        if (callback) callback(replacement ?: image, replacement ? NO : fromCache);
    };

    if (multiple) {
        CGSize targetSize = CGSizeZero;
        [[pendingRequest objectForKey:@"targetSize"] getValue:&targetSize];
        if (TRPOriginalImageRequestWithURLs) {
            ((TRPImageRequestURLsFunction)TRPOriginalImageRequestWithURLs)(service,
                @selector(makeImageRequestWithURLs:targetSize:responseBlock:errorBlock:),
                urlOrURLs, targetSize, wrappedResponse, errorBlock);
        }
    } else if (TRPOriginalImageRequestWithURL) {
        ((TRPImageRequestURLFunction)TRPOriginalImageRequestWithURL)(service,
            @selector(makeImageRequestWithURL:responseBlock:errorBlock:),
            urlOrURLs, wrappedResponse, errorBlock);
    }
}

static void TRPQueueInterceptedImageRequest(id service, NSString *videoID, id urls, CGSize targetSize,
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

    @synchronized (TRPPendingImageRequests) {
        NSMutableArray *requests = [TRPPendingImageRequests objectForKey:videoID];
        if (!requests) {
            requests = [NSMutableArray array];
            [TRPPendingImageRequests setObject:requests forKey:videoID];
        }
        [requests addObject:request];
    }
    TRPLog(@"Held YouTube image request for DeArrow response videoID=%@", videoID);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        BOOL stillPending = NO;
        @synchronized (TRPPendingImageRequests) {
            NSMutableArray *requests = [TRPPendingImageRequests objectForKey:videoID];
            NSUInteger index = requests ? [requests indexOfObjectIdenticalTo:request] : NSNotFound;
            if (requests && index != NSNotFound) {
                [requests removeObjectAtIndex:index];
                stillPending = YES;
                if ([requests count] == 0) [TRPPendingImageRequests removeObjectForKey:videoID];
            }
        }
        if (!stillPending) return;
        UIImage *generatedImage = [TRPGeneratedImages objectForKey:videoID];
        if (generatedImage) {
            TRPImageResponseBlock callback = [request objectForKey:@"response"];
            dispatch_async(dispatch_get_main_queue(), ^{ if (callback) callback(generatedImage, NO); });
            TRPLog(@"Answered held image request from DeArrow cache videoID=%@", videoID);
        } else {
            TRPLog(@"DeArrow image not ready before timeout; starting original image request videoID=%@", videoID);
            TRPInvokeOriginalImageRequest(request);
        }
    });
}

static void TRPResolveInterceptedImageRequests(NSString *videoID, UIImage *image) {
    if (![videoID length] || !image) return;
    [TRPGeneratedImages setObject:image forKey:videoID];
    NSArray *requests = nil;
    @synchronized (TRPPendingImageRequests) {
        requests = [[[TRPPendingImageRequests objectForKey:videoID] copy] autorelease];
        [TRPPendingImageRequests removeObjectForKey:videoID];
    }
    if ([requests count] == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSDictionary *request in requests) {
            TRPImageResponseBlock callback = [request objectForKey:@"response"];
            if (callback) callback(image, NO);
        }
        TRPLog(@"Answered %lu YouTube image request(s) directly with DeArrow image videoID=%@", (unsigned long)[requests count], videoID);
    });
}

static NSString *TRPVideoIDFromImageURLs(id urls) {
    if (![urls isKindOfClass:[NSDictionary class]]) return nil;
    for (id value in [urls allValues]) {
        NSString *videoID = TRPVideoIDFromThumbnailURL(value);
        if (videoID) return videoID;
    }
    return nil;
}

static NSDictionary *TRPFirstEligibleSubmission(NSArray *submissions) {
    for (id submission in submissions) {
        if (![submission isKindOfClass:[NSDictionary class]] || [[submission objectForKey:@"original"] boolValue]) continue;
        BOOL locked = [[submission objectForKey:@"locked"] boolValue];
        BOOL hasVotes = [submission objectForKey:@"votes"] != nil;
        NSInteger votes = [[submission objectForKey:@"votes"] integerValue];
        if (locked || (hasVotes && votes >= 0)) return submission;
    }
    return nil;
}

static NSString *TRPHeaderValue(NSDictionary *headers, NSString *name) {
    for (id key in headers) {
        if ([[[key description] lowercaseString] isEqualToString:[name lowercaseString]]) {
            return [[headers objectForKey:key] description];
        }
    }
    return nil;
}

static NSURL *TRPPNGThumbnailProxyURL(NSURL *sourceURL) {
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

static void TRPFetchPNGThumbnailForVideoID(NSString *videoID, NSURL *pngURL) {
    if (!pngURL) {
        TRPLog(@"PNG conversion request not started: missing proxy URL videoID=%@", videoID);
        return;
    }
    TRPLog(@"PNG conversion request start videoID=%@ url=%@", videoID, pngURL);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:pngURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20.0];
    [NSURLConnection sendAsynchronousRequest:request queue:TRPNetworkQueue completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        NSString *contentType = TRPHeaderValue([httpResponse allHeaderFields], @"Content-Type") ?: @"unknown";
        TRPLog(@"PNG conversion response videoID=%@ status=%ld contentType=%@ bytes=%lu error=%@",
               videoID, (long)[httpResponse statusCode], contentType, (unsigned long)[data length], error ?: @"none");
        if (error || [httpResponse statusCode] != 200 || [data length] == 0) {
            TRPSetThumbnailPending(videoID, NO);
            return;
        }
        UIImage *image = [UIImage imageWithData:data];
        if (!image) {
            TRPLog(@"PNG decode failed videoID=%@ contentType=%@ bytes=%lu", videoID, contentType, (unsigned long)[data length]);
            TRPSetThumbnailPending(videoID, NO);
            return;
        }
        TRPLog(@"PNG decoded videoID=%@ dimensions={%.0f, %.0f}; replacing the UIImage object in registered cells", videoID, image.size.width, image.size.height);
        TRPSetThumbnailPending(videoID, NO);
        TRPResolveInterceptedImageRequests(videoID, image);
        TRPApplyGeneratedImageToVideoCells(videoID, image);
    }];
}

static void TRPFetchThumbnailForVideoID(NSString *videoID, NSNumber *timestamp, NSUInteger attempt) {
    NSString *urlString = [NSString stringWithFormat:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=%@&time=%@",
                           [videoID stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding], timestamp];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        TRPLog(@"Frame request not started: invalid URL for videoID=%@ timestamp=%@", videoID, timestamp);
        return;
    }
    TRPLog(@"Frame request start videoID=%@ timestamp=%@ attempt=%lu/%lu url=%@", videoID, timestamp, (unsigned long)(attempt + 1), (unsigned long)15, url);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12.0];
    [NSURLConnection sendAsynchronousRequest:request queue:TRPNetworkQueue completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
        TRPLog(@"Frame response videoID=%@ attempt=%lu status=%ld contentType=%@ bytes=%lu failureReason=%@ error=%@",
               videoID, (unsigned long)(attempt + 1), (long)[httpResponse statusCode],
               TRPHeaderValue([httpResponse allHeaderFields], @"Content-Type") ?: @"unknown",
               (unsigned long)[data length], TRPHeaderValue([httpResponse allHeaderFields], @"X-Failure-Reason") ?: @"none", error ?: @"none");
        if (!error && [httpResponse statusCode] == 200 && [data length] > 0) {
            NSMutableDictionary *branding = [NSMutableDictionary dictionaryWithDictionary:TRPBrandingForVideoID(videoID) ?: [NSDictionary dictionary]];
            NSString *returnedTimestamp = TRPHeaderValue([httpResponse allHeaderFields], @"X-Timestamp");
            NSURL *imageURL = url;
            if ([returnedTimestamp length] > 0) {
                NSString *verifiedURL = [NSString stringWithFormat:@"https://dearrow-thumb.ajay.app/api/v1/getThumbnail?videoID=%@&time=%@",
                                         [videoID stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding], returnedTimestamp];
                imageURL = [NSURL URLWithString:verifiedURL] ?: url;
            }
            NSURL *pngImageURL = TRPPNGThumbnailProxyURL(imageURL);
            if (pngImageURL) [branding setObject:pngImageURL forKey:@"thumbnailURL"];
            TRPLog(@"Frame received videoID=%@ bytes=%lu returnedTimestamp=%@ sourceURL=%@ pngProxyURL=%@",
                   videoID, (unsigned long)[data length], returnedTimestamp ?: timestamp, imageURL, pngImageURL ?: @"could not construct proxy URL");
            @synchronized (TRPBrandingCache) {
                [TRPBrandingCache setObject:branding forKey:videoID];
            }
            TRPLog(@"Loading converted DeArrow PNG for videoID=%@", videoID);
            TRPFetchPNGThumbnailForVideoID(videoID, pngImageURL);
        } else {
            NSString *reason = TRPHeaderValue([httpResponse allHeaderFields], @"X-Failure-Reason");
            BOOL queueFull = [reason rangeOfString:@"queue being too big" options:NSCaseInsensitiveSearch].location != NSNotFound;
            BOOL stillGenerating = [reason isEqualToString:@"Thumbnail not generated yet"];
            BOOL retryableResponse = [httpResponse statusCode] == 204 && (queueFull || stillGenerating);
            BOOL retryableError = error && attempt < 2;
            if (attempt < 14 && (retryableResponse || retryableError)) {
                NSTimeInterval delay = queueFull ? 10.0 : (error ? 4.0 : 2.0);
                TRPLog(@"Frame not ready videoID=%@ reason=%@; retrying in %.0f seconds (attempt %lu/15)",
                       videoID, reason ?: (error ? [error localizedDescription] : @"unknown"), delay, (unsigned long)(attempt + 1));
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    TRPFetchThumbnailForVideoID(videoID, timestamp, attempt + 1);
                });
            } else {
                TRPSetThumbnailPending(videoID, NO);
                TRPLog(@"Frame request stopped videoID=%@ attempt=%lu reason=%@ error=%@",
                       videoID, (unsigned long)(attempt + 1), reason ?: @"none", error ?: @"none");
            }
        }
    }];
}

static void TRPScheduleBrandingLookup(id video) {
    BOOL replaceTitles = TRPDeArrowTitlesEnabled();
    BOOL replaceThumbnails = TRPDeArrowThumbnailsEnabled();
    if (!replaceTitles && !replaceThumbnails) return;

    NSString *videoID = TRPVideoID(video);
    if ([videoID length] == 0) return;
    unsigned int videoDurationSeconds = 0;
    if ([video respondsToSelector:@selector(duration)]) {
        videoDurationSeconds = ((unsigned int (*)(id, SEL))[video methodForSelector:@selector(duration)])(video, @selector(duration));
    }
    @synchronized (TRPBrandingCache) {
        NSDictionary *cached = [TRPBrandingCache objectForKey:videoID];
        BOOL titlesDone = !replaceTitles || [[cached objectForKey:@"titlesChecked"] boolValue];
        BOOL thumbnailsDone = !replaceThumbnails || [[cached objectForKey:@"thumbnailsChecked"] boolValue];
        if ((titlesDone && thumbnailsDone) || [TRPBrandingPending containsObject:videoID]) return;
        [TRPBrandingPending addObject:videoID];
    }

    NSString *encodedID = [videoID stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://sponsor.ajay.app/api/branding?videoID=%@", encodedID]];
    if (!url) {
        @synchronized (TRPBrandingCache) { [TRPBrandingPending removeObject:videoID]; }
        return;
    }
    TRPLog(@"Branding request start videoID=%@ url=%@ titles=%@ thumbnails=%@", videoID, url, replaceTitles ? @"on" : @"off", replaceThumbnails ? @"on" : @"off");
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:12.0];
    [NSURLConnection sendAsynchronousRequest:request queue:TRPNetworkQueue completionHandler:^(NSURLResponse *response, NSData *data, NSError *error) {
        @autoreleasepool {
            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
            TRPLog(@"Branding response videoID=%@ status=%ld bytes=%lu error=%@", videoID, (long)[httpResponse statusCode], (unsigned long)[data length], error ?: @"none");
            NSDictionary *json = nil;
            if (!error && [data length] > 0) {
                NSError *jsonError = nil;
                id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonError];
                if ([parsed isKindOfClass:[NSDictionary class]]) json = parsed;
                else TRPLog(@"Branding JSON parse failed videoID=%@ status=%ld error=%@", videoID, (long)[httpResponse statusCode], jsonError ?: @"response was not a dictionary");
            }

            NSMutableDictionary *branding = [NSMutableDictionary dictionaryWithDictionary:TRPBrandingForVideoID(videoID) ?: [NSDictionary dictionary]];
            if (replaceTitles) {
                [branding setObject:@YES forKey:@"titlesChecked"];
                NSDictionary *submission = TRPFirstEligibleSubmission([json objectForKey:@"titles"]);
                NSString *title = [submission objectForKey:@"title"];
                if ([title isKindOfClass:[NSString class]] && [title length] > 0) {
                    [branding setObject:TRPFormatTitle(title) forKey:@"title"];
                }
            }

            NSDictionary *thumbnail = replaceThumbnails ? TRPFirstEligibleSubmission([json objectForKey:@"thumbnails"]) : nil;
            if (replaceThumbnails) [branding setObject:@YES forKey:@"thumbnailsChecked"];
            id submittedTimestamp = [thumbnail objectForKey:@"timestamp"];
            NSNumber *timestamp = [submittedTimestamp isKindOfClass:[NSNumber class]] ? submittedTimestamp : nil;
            if (replaceThumbnails) {
                if (timestamp) {
                    [branding setObject:@YES forKey:@"thumbnailPending"];
                    TRPLog(@"Selected DeArrow thumbnail videoID=%@ timestamp=%@ votes=%@ locked=%@ UUID=%@",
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
                        TRPLog(@"Using DeArrow random-frame fallback videoID=%@ randomTime=%@ duration=%.3f timestamp=%@ source=%@",
                               videoID, randomTime, duration, timestamp,
                               hasAPIDuration && [apiVideoDuration doubleValue] > 0 ? @"branding API" : @"YTVideo.duration");
                    } else {
                        [branding removeObjectForKey:@"thumbnailPending"];
                        TRPLog(@"No eligible submission or usable random-frame metadata videoID=%@ submissions=%lu randomTime=%@ apiDuration=%@ videoDuration=%u",
                               videoID, (unsigned long)[[json objectForKey:@"thumbnails"] count],
                               randomTime ?: @"missing", apiVideoDuration ?: @"missing", videoDurationSeconds);
                    }
                }
                if (!timestamp) [branding removeObjectForKey:@"thumbnailPending"];
            }
            @synchronized (TRPBrandingCache) {
                [TRPBrandingPending removeObject:videoID];
                [TRPBrandingCache setObject:branding forKey:videoID];
            }
            if (timestamp) TRPFetchThumbnailForVideoID(videoID, timestamp, 0);
        }
    }];
}

static NSArray *TRPFilteredEntries(NSArray *entries) {
    if (![entries isKindOfClass:[NSArray class]] || [entries count] == 0) return entries;

    NSDictionary *preferences = TRPPreferences();
    long long minimumLength = [[preferences objectForKey:@"MinimumVideoLengthSeconds"] longLongValue];
    long long maximumLength = [[preferences objectForKey:@"MaximumVideoLengthSeconds"] longLongValue];
    if (minimumLength < 0) minimumLength = 0;
    if (maximumLength < 0) maximumLength = 0;
    if (minimumLength == 0 && maximumLength == 0) return entries;

    if ([[[[NSThread currentThread] threadDictionary] objectForKey:TRPSkipPageFilterKey] boolValue]) return entries;

    NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:[entries count]];
    NSUInteger videoCount = 0;
    NSUInteger keptVideoCount = 0;
    for (id entry in entries) {
        id video = TRPVideoForEntry(entry);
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

%group TubeReplacerPlusYouTube13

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
    id previousSkipValue = [threadDictionary objectForKey:TRPSkipPageFilterKey];
    BOOL shouldSkipFilter = isPlaylist || isHistory;
    if (shouldSkipFilter) [threadDictionary setObject:@YES forKey:TRPSkipPageFilterKey];
    id page = nil;
    @try { page = %orig(body, error); }
    @finally {
        if (shouldSkipFilter) {
            if (previousSkipValue) [threadDictionary setObject:previousSkipValue forKey:TRPSkipPageFilterKey];
            else [threadDictionary removeObjectForKey:TRPSkipPageFilterKey];
        }
    }
    return page;
}

%end

%hook YTPage

-(id)initWithEntries:(id)entries totalResults:(int)totalResults entriesPerPage:(int)entriesPerPage startIndex:(int)startIndex nextURL:(id)nextURL previousURL:(id)previousURL {
    NSArray *filteredEntries = TRPFilteredEntries(entries);
    if (filteredEntries == entries) return %orig(entries, totalResults, entriesPerPage, startIndex, nextURL, previousURL);
    return %orig(filteredEntries, totalResults, (int)[filteredEntries count], startIndex, nextURL, previousURL);
}

%end

%hook YTVideo

-(id)title {
    NSString *videoID = TRPVideoID(self);
    NSString *originalTitle = %orig;
    if (TRPDeArrowTitlesEnabled()) {
        NSString *replacement = [videoID length] > 0 ? [TRPBrandingForVideoID(videoID) objectForKey:@"title"] : nil;
        if ([replacement length] > 0) return replacement;
        if ([videoID length] > 0) TRPScheduleBrandingLookup(self);
        return TRPFormatTitle(originalTitle);
    }
    return originalTitle;
}

-(id)thumbnailURLs {
    NSDictionary *originalURLs = %orig;
    NSString *videoID = TRPVideoID(self);
    if (TRPDeArrowThumbnailsEnabled() && [videoID length] > 0) TRPScheduleBrandingLookup(self);
    return originalURLs;
}

%end

%hook YTImageService

-(void)makeImageRequestWithURLs:(id)urls targetSize:(CGSize)targetSize responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *videoID = TRPVideoIDFromImageURLs(urls);
    if (!TRPDeArrowThumbnailsEnabled() || ![videoID length]) {
        %orig(urls, targetSize, responseBlock, errorBlock);
        return;
    }
    UIImage *generatedImage = [TRPGeneratedImages objectForKey:videoID];
    if (generatedImage) {
        TRPLog(@"Intercepted YouTube image request and answered from DeArrow image cache videoID=%@", videoID);
        id copiedBlock = [responseBlock copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (copiedBlock) ((TRPImageResponseBlock)copiedBlock)(generatedImage, NO);
            [copiedBlock release];
        });
        return;
    }
    if (TRPThumbnailWorkPending(videoID)) {
        TRPQueueInterceptedImageRequest(self, videoID, urls, targetSize, responseBlock, errorBlock, YES);
        return;
    }
    %orig(urls, targetSize, responseBlock, errorBlock);
}

-(void)makeImageRequestWithURL:(id)url responseBlock:(id)responseBlock errorBlock:(id)errorBlock {
    NSString *videoID = TRPVideoIDFromThumbnailURL(url);
    if (!TRPDeArrowThumbnailsEnabled() || ![videoID length]) {
        %orig(url, responseBlock, errorBlock);
        return;
    }
    UIImage *generatedImage = [TRPGeneratedImages objectForKey:videoID];
    if (generatedImage) {
        TRPLog(@"Intercepted YouTube image request and answered from DeArrow image cache videoID=%@", videoID);
        id copiedBlock = [responseBlock copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (copiedBlock) ((TRPImageResponseBlock)copiedBlock)(generatedImage, NO);
            [copiedBlock release];
        });
        return;
    }
    if (TRPThumbnailWorkPending(videoID)) {
        TRPQueueInterceptedImageRequest(self, videoID, url, CGSizeZero, responseBlock, errorBlock, NO);
        return;
    }
    %orig(url, responseBlock, errorBlock);
}

%end

%hook YTBaseVideoCell_iPhone

-(void)setEntry:(id)entry {
    %orig(entry);
    TRPRegisterVideoCell(self, entry);
    TRPScheduleBrandingLookup(TRPVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TRPCellEntryKey);
    TRPUnregisterVideoCell(self, TRPVideoID(TRPVideoForEntry(entry)));
    %orig;
}

%end

%hook YTVideoCell_iPhone

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    UIImage *replacement = objc_getAssociatedObject(self, &TRPCellGeneratedImageKey);
    if (replacement && image != replacement) {
        TRPLog(@"Kept generated thumbnail when YouTube completed a later image load videoID=%@", TRPVideoID(TRPVideoForEntry(objc_getAssociatedObject(self, &TRPCellEntryKey))) ?: @"unknown");
        %orig(replacement, animated);
        return;
    }
    %orig(image, animated);
}

-(void)setEntry:(id)entry {
    %orig(entry);
    TRPRegisterVideoCell(self, entry);
    TRPScheduleBrandingLookup(TRPVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TRPCellEntryKey);
    TRPUnregisterVideoCell(self, TRPVideoID(TRPVideoForEntry(entry)));
    %orig;
}

%end

%hook YTBaseVideoCell_iPad

-(void)setThumbnail:(id)image animated:(BOOL)animated {
    UIImage *replacement = objc_getAssociatedObject(self, &TRPCellGeneratedImageKey);
    if (replacement && image != replacement) {
        TRPLog(@"Kept generated thumbnail when YouTube completed a later image load videoID=%@", TRPVideoID(TRPVideoForEntry(objc_getAssociatedObject(self, &TRPCellEntryKey))) ?: @"unknown");
        %orig(replacement, animated);
        return;
    }
    %orig(image, animated);
}

-(void)setEntry:(id)entry {
    %orig(entry);
    TRPRegisterVideoCell(self, entry);
    TRPScheduleBrandingLookup(TRPVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TRPCellEntryKey);
    TRPUnregisterVideoCell(self, TRPVideoID(TRPVideoForEntry(entry)));
    %orig;
}

%end

%hook YTVideoCell_iPad

-(void)setEntry:(id)entry {
    %orig(entry);
    TRPRegisterVideoCell(self, entry);
    TRPScheduleBrandingLookup(TRPVideoForEntry(entry));
}

-(void)dealloc {
    id entry = objc_getAssociatedObject(self, &TRPCellEntryKey);
    TRPUnregisterVideoCell(self, TRPVideoID(TRPVideoForEntry(entry)));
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
        TRPOriginalImageRequestWithURL = singleImageMethod ? method_getImplementation(singleImageMethod) : NULL;
        TRPOriginalImageRequestWithURLs = multipleImageMethod ? method_getImplementation(multipleImageMethod) : NULL;
        TRPBrandingCache = [[NSMutableDictionary alloc] init];
        TRPBrandingPending = [[NSMutableSet alloc] init];
        TRPVideoCells = [[NSMutableDictionary alloc] init];
        TRPGeneratedImages = [[NSCache alloc] init];
        [TRPGeneratedImages setCountLimit:48];
        TRPPendingImageRequests = [[NSMutableDictionary alloc] init];
        TRPNetworkQueue = [[NSOperationQueue alloc] init];
        TRPLogQueue = dispatch_queue_create("dev.cloveroffour.tubereplacerplus.dearrowlog", DISPATCH_QUEUE_SERIAL);
        NSArray *documentDirectories = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *documentDirectory = [documentDirectories count] > 0 ? [documentDirectories objectAtIndex:0] : NSHomeDirectory();
        TRPDeArrowLogPath = [[documentDirectory stringByAppendingPathComponent:@"TubeReplacerPlus-DeArrow.log"] copy];
        [TRPNetworkQueue setMaxConcurrentOperationCount:4];
        TRPLog(@"DeArrow logging initialized; log file=%@", TRPDeArrowLogPath);
        %init(TubeReplacerPlusYouTube13);
    }
    [pool drain];
}
