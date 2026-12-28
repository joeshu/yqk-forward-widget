#import "RootHostUtilities.h"
#import "MediaSubscriptionToken.h"
#import "TVBoxCatalogStore.h"
#import "M3UParser.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <ifaddrs.h>
#import <arpa/inet.h>

NSString *const CCTVTVBoxTokenPlaceholder = @"__LYTVS_SUBSCRIPTION_TOKEN__";

NSString *CCTVDeviceLANIPv4Address(void) {
    struct ifaddrs *interfaces = NULL;
    NSString *fallback = nil;
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *cursor = interfaces; cursor != NULL; cursor = cursor->ifa_next) {
            if (!cursor->ifa_addr || cursor->ifa_addr->sa_family != AF_INET) continue;
            NSString *ifName = cursor->ifa_name ? [NSString stringWithUTF8String:cursor->ifa_name] : @"";
            if ([ifName isEqualToString:@"lo0"]) continue;
            char addrBuf[INET_ADDRSTRLEN] = {0};
            const struct sockaddr_in *sin = (const struct sockaddr_in *)cursor->ifa_addr;
            if (!inet_ntop(AF_INET, &sin->sin_addr, addrBuf, sizeof(addrBuf))) continue;
            NSString *ip = [NSString stringWithUTF8String:addrBuf];
            if (!ip.length || [ip hasPrefix:@"127."] || [ip hasPrefix:@"169.254."]) continue;
            if ([ifName isEqualToString:@"en0"] || [ifName isEqualToString:@"en1"]) {
                freeifaddrs(interfaces);
                return ip;
            }
            if (!fallback) fallback = ip;
        }
        freeifaddrs(interfaces);
    }
    return fallback ?: @"127.0.0.1";
}

NSDictionary *CCTVTVBoxTokenKeychainQuery(void) {
    return @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.yqk.cctvhost.resource-subscription",
        (__bridge id)kSecAttrAccount: @"lytvs-ios"
    };
}

NSURL *CCTVURLFromPossiblyUnescapedString(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || !raw.length) return nil;
    NSURL *u = [NSURL URLWithString:raw];
    if (u) return u;
    NSMutableCharacterSet *allowed = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
    [allowed addCharactersInString:@"#%/:?@[]!$&'()*+,;="];
    NSString *encoded = [raw stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    return encoded.length ? [NSURL URLWithString:encoded] : nil;
}

BOOL CCTVTVBoxSaveSubscriptionToken(NSString *token) {
    token = MediaLytvsSubscriptionToken(token);
    NSData *data = [token dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length || data.length > 512) return NO;
    NSMutableDictionary *attributes = [@{
        (__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    } mutableCopy];
    NSDictionary *query = CCTVTVBoxTokenKeychainQuery();
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attributes);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *item = [query mutableCopy];
        [item addEntriesFromDictionary:attributes];
        status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
    }
    return status == errSecSuccess;
}

NSString *CCTVTVBoxTokenFromInput(NSString *input) {
    NSString *value = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    NSURL *u = CCTVURLFromPossiblyUnescapedString(value);
    NSURLComponents *parts = u ? [NSURLComponents componentsWithURL:u resolvingAgainstBaseURL:NO] : [NSURLComponents componentsWithString:value];
    if ([parts.host.lowercaseString isEqual:@"sub.lytvs.top"]) {
        for (NSURLQueryItem *item in parts.queryItems) {
            if ([@[@"token", @"tk"] containsObject:item.name.lowercaseString] &&
                item.value.length &&
                ![item.value isEqualToString:CCTVTVBoxTokenPlaceholder]) {
                return MediaLytvsSubscriptionToken(item.value);
            }
        }
        NSString *path = parts.path ?: @"";
        if (path.length) {
            static NSRegularExpression *pathRe = nil;
            static dispatch_once_t pathReOnce;
            dispatch_once(&pathReOnce, ^{
                pathRe = [NSRegularExpression regularExpressionWithPattern:@"(?:^|[_/-])tk_([A-Za-z0-9]{6,64})(?:\\.[A-Za-z0-9]+|$)"
                                                                 options:NSRegularExpressionCaseInsensitive
                                                                   error:NULL];
            });
            NSTextCheckingResult *match = [pathRe firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
            if (match && match.numberOfRanges > 1) {
                NSString *tk = [path substringWithRange:[match rangeAtIndex:1]];
                if (tk.length && ![tk isEqualToString:CCTVTVBoxTokenPlaceholder]) {
                    return MediaLytvsSubscriptionToken(tk);
                }
            }
        }
        return nil;
    }
    if (value.length > 512 || [value rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) return nil;
    return MediaLytvsSubscriptionToken(value);
}

NSString *CCTVTVBoxStoredSubscriptionToken(void) {
    NSMutableDictionary *query = [CCTVTVBoxTokenKeychainQuery() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess && result) {
        NSData *data = (__bridge_transfer NSData *)result;
        NSString *stored = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (stored.length) {
            NSString *normalized = MediaLytvsSubscriptionToken(stored);
            if (normalized.length && ![normalized isEqualToString:stored]) {
                CCTVTVBoxSaveSubscriptionToken(normalized);
            }
            return normalized ?: @"";
        }
    }
    for (NSDictionary *cat in [TVBoxCatalogStore catalogs]) {
        for (NSString *urlKey in @[@"url", @"origin", @"sourceURL"]) {
            NSString *u = [cat[urlKey] isKindOfClass:NSString.class] ? cat[urlKey] : @"";
            if ([u.lowercaseString containsString:@"sub.lytvs.top"]) {
                NSString *extracted = CCTVTVBoxTokenFromInput(u);
                if (extracted.length) {
                    CCTVTVBoxSaveSubscriptionToken(extracted);
                    return extracted;
                }
            }
        }
    }
    return @"";
}

NSString *CCTVTVBoxURLByResolvingToken(NSString *url, NSString *token) {
    if (![url containsString:CCTVTVBoxTokenPlaceholder]) {
        NSURL *u = CCTVURLFromPossiblyUnescapedString(url);
        return u ? u.absoluteString : url;
    }
    NSURL *baseU = CCTVURLFromPossiblyUnescapedString(url);
    NSURLComponents *parts = baseU ? [NSURLComponents componentsWithURL:baseU resolvingAgainstBaseURL:NO] : [NSURLComponents componentsWithString:url];
    if (![parts.scheme.lowercaseString isEqual:@"https"] ||
        ![parts.host.lowercaseString isEqual:@"sub.lytvs.top"] ||
        parts.user.length ||
        parts.password.length ||
        (parts.port && parts.port.integerValue != 443)) {
        return nil;
    }
    BOOL replaced = NO;
    NSMutableArray *items = [NSMutableArray array];
    for (NSURLQueryItem *item in parts.queryItems) {
        NSString *value = item.value ?: @"";
        if ([value containsString:CCTVTVBoxTokenPlaceholder]) {
            value = [value stringByReplacingOccurrencesOfString:CCTVTVBoxTokenPlaceholder withString:token ?: @""];
            replaced = YES;
        }
        [items addObject:[NSURLQueryItem queryItemWithName:item.name value:value]];
    }
    if (!replaced) return nil;
    parts.queryItems = items;
    return parts.URL.absoluteString;
}

NSString *CCTVBuildTag(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"未知";
}

NSString *CCTVImportRuntimeLabel(NSString *runtime) {
    if ([runtime isEqual:@"node"]) return @"Node.js Mobile 18.20.4";
    if ([runtime isEqual:@"python"]) return @"CPython 3.13";
    if ([runtime isEqual:@"javascript"]) return @"JavaScriptCore";
    return runtime.length ? runtime : @"未识别";
}

NSString *CCTVImportProtocolLabel(NSString *protocol) {
    NSDictionary *labels = @{
        @"python-spider": @"Python Spider",
        @"python-http": @"Python HTTP 服务",
        @"catvod-js": @"CatVod / TVBox JS",
        @"catvod-spider": @"CatPaw JS Spider",
        @"drpy": @"DRPY",
        @"cctvhost.media/1": @"CCTVHost Media API",
        @"catpaw-http": @"CatPaw HTTP",
        @"iptv-extractor": @"IPTV Extractor",
        @"widget-extractor": @"Widget Extractor",
        @"nanotv-service-v2": @"NanoTV Service v2",
        @"hamo-source-v3": @"Hamo Source v3"
    };
    return labels[protocol] ?: (protocol.length ? protocol : @"未知协议");
}

NSString *CCTVSubscriptionChannelID(NSString *source, NSString *url) {
    NSData *data = [[NSString stringWithFormat:@"%@\n%@", source, url] dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *identifier = [NSMutableString stringWithString:@"subscription:"];
    for (NSUInteger i = 0; i < sizeof(digest); i++) {
        [identifier appendFormat:@"%02x", digest[i]];
    }
    return identifier;
}

NSArray<NSDictionary *> *CCTVPlaylistSnapshotRows(NSArray *channels, NSString *source) {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray arrayWithCapacity:channels.count];
    for (id value in channels) {
        if ([value isKindOfClass:NSDictionary.class]) {
            if ([NSPropertyListSerialization propertyList:value isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
                [rows addObject:[value copy]];
            }
            continue;
        }
        if (![value isKindOfClass:M3UChannel.class]) continue;
        M3UChannel *channel = value;
        NSMutableDictionary *row = [@{
            @"name": channel.name ?: @"未命名频道",
            @"group": channel.group ?: @"订阅",
            @"verified": @NO,
            @"remoteURL": channel.url ?: @"",
            @"id": CCTVSubscriptionChannelID(source, channel.url ?: @""),
            @"subscriptionSources": source.length ? @[source] : @[]
        } mutableCopy];
        if (channel.catchupSource.length) {
            row[@"catchupSource"] = channel.catchupSource;
            row[@"catchupMode"] = channel.catchupMode ?: @"default";
            row[@"catchupDays"] = @(channel.catchupDays);
            row[@"tvgShift"] = @(channel.tvgShift);
        }
        if (channel.epgID.length) row[@"epgID"] = channel.epgID;
        if (channel.tvgName.length) row[@"tvgName"] = channel.tvgName;
        if (channel.logo.length) row[@"logo"] = channel.logo;
        if (channel.headers.count) row[@"headers"] = channel.headers;
        if ([NSPropertyListSerialization propertyList:row isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
            [rows addObject:row.copy];
        }
    }
    return rows.copy;
}
