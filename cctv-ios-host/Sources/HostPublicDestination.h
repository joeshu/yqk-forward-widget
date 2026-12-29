#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <string.h>

static inline BOOL HostIPv4IsBlocked(struct in_addr addr) {
    uint32_t ip = ntohl(addr.s_addr);
    uint8_t a = (ip >> 24) & 0xff, b = (ip >> 16) & 0xff;
    return a == 0 || a == 10 || a == 127 || (a == 100 && b >= 64 && b <= 127) ||
           (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
           (a == 192 && b == 168) || a >= 224;
}

static inline BOOL HostIPv6IsBlocked(const struct in6_addr *addr) {
    if (!addr) return YES;
    if (IN6_IS_ADDR_UNSPECIFIED(addr) || IN6_IS_ADDR_LOOPBACK(addr) ||
        IN6_IS_ADDR_LINKLOCAL(addr) || IN6_IS_ADDR_MULTICAST(addr) ||
        (addr->s6_addr[0] & 0xfe) == 0xfc) return YES;
    // Block documentation prefix 2001:db8::/32
    if (addr->s6_addr[0] == 0x20 && addr->s6_addr[1] == 0x01 &&
        addr->s6_addr[2] == 0x0d && addr->s6_addr[3] == 0xb8) return YES;
    // Block NAT64 well-known prefix 64:ff9b::/96 wrapping embedded IPv4
    if (addr->s6_addr[0] == 0x00 && addr->s6_addr[1] == 0x64 &&
        addr->s6_addr[2] == 0xff && addr->s6_addr[3] == 0x9b &&
        addr->s6_addr[4] == 0 && addr->s6_addr[5] == 0 &&
        addr->s6_addr[6] == 0 && addr->s6_addr[7] == 0 &&
        addr->s6_addr[8] == 0 && addr->s6_addr[9] == 0 &&
        addr->s6_addr[10] == 0 && addr->s6_addr[11] == 0) {
        struct in_addr v4;
        memcpy(&v4, &addr->s6_addr[12], sizeof(v4));
        return HostIPv4IsBlocked(v4);
    }
    if (IN6_IS_ADDR_V4MAPPED(addr) || IN6_IS_ADDR_V4COMPAT(addr)) {
        struct in_addr v4;
        memcpy(&v4, &addr->s6_addr[12], sizeof(v4));
        return HostIPv4IsBlocked(v4);
    }
    return NO;
}

static inline NSString *HostNormalizedURLHost(NSURL *target) {
    NSString *host = [[target.host lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]] ?: @"";
    while ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    return host;
}

static inline BOOL HostURLIsLoopback(NSURL *target) {
    NSString *scheme = target.scheme.lowercaseString ?: @"";
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
    NSString *host = HostNormalizedURLHost(target);
    return [host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"::1"] || [host isEqualToString:@"localhost"];
}

static inline BOOL HostURLIsPublicDestinationInline(NSURL *target) {
    if (!target) return NO;
    NSString *scheme = target.scheme.lowercaseString ?: @"";
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
    if (target.user.length || target.password.length) return NO;
    NSString *host = HostNormalizedURLHost(target);
    if (!host.length) return NO;
#ifdef CCTV_ALLOW_TEST_LOOPBACK
    if ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"::1"] || [host isEqualToString:@"localhost"]) {
        return YES;
    }
#endif
    if ([host isEqualToString:@"localhost"] || [host hasSuffix:@".localhost"] || [host hasSuffix:@".local"] || [host hasSuffix:@".internal"]) {
        return NO;
    }
    struct in_addr v4;
    struct in6_addr v6;
    if (inet_pton(AF_INET, host.UTF8String, &v4) == 1) return !HostIPv4IsBlocked(v4);
    if (inet_pton(AF_INET6, host.UTF8String, &v6) == 1) return !HostIPv6IsBlocked(&v6);
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo(host.UTF8String, NULL, &hints, &res) != 0 || !res) {
        if (res) freeaddrinfo(res);
        return NO;
    }
    BOOL hasAddr = NO, blocked = NO;
    for (struct addrinfo *p = res; p != NULL; p = p->ai_next) {
        if (p->ai_family == AF_INET && p->ai_addrlen >= sizeof(struct sockaddr_in)) {
            hasAddr = YES;
            if (HostIPv4IsBlocked(((struct sockaddr_in *)p->ai_addr)->sin_addr)) { blocked = YES; break; }
        } else if (p->ai_family == AF_INET6 && p->ai_addrlen >= sizeof(struct sockaddr_in6)) {
            hasAddr = YES;
            if (HostIPv6IsBlocked(&((struct sockaddr_in6 *)p->ai_addr)->sin6_addr)) { blocked = YES; break; }
        }
    }
    freeaddrinfo(res);
    return hasAddr && !blocked;
}
