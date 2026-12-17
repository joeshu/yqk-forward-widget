#pragma once
#import <Foundation/Foundation.h>

// Current scripts implement their own probes. Only legacy packages need text patches.
static inline BOOL CCTVADMDataYQK(NSString *address) {
    if (![address isKindOfClass:NSString.class]) return NO;
    NSURL *url=[NSURL URLWithString:address];
    return [url.scheme.lowercaseString isEqual:@"https"] &&
           [url.host.lowercaseString isEqual:@"raw.githubusercontent.com"] &&
           [url.path.lowercaseString isEqual:@"/joeshu/for-adm/data/cctvhost/yqk.js"];
}
