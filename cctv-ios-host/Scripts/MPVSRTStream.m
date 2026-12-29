// Isolated inside CCTVMPVCore. Only the registration function crosses the ABI.
// Read-only mpv/stream_cb.h ABI (mpv 0.41). A live SRT message cannot be
// partially read, so retain its tail across smaller libmpv reads.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <stdbool.h>
#include <string.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <libsrt/srt.h>

#include <mpv/stream_cb.h>

typedef struct {
    SRTSOCKET socket;
    atomic_bool cancelled;
    size_t pos, length;
    int maxTimeouts;
    char bytes[65536];
} Receiver;

static int64_t readLive(void *cookie, char *dst, uint64_t size) {
    Receiver *r=cookie;
    if (!size) return 0;
    int timeouts=0;
    while (!atomic_load(&r->cancelled)) {
        if (r->pos < r->length) {
            size_t n=MIN(size, r->length-r->pos);
            memcpy(dst,r->bytes+r->pos,n);
            r->pos+=n;
            return n;
        }
        int count=srt_recvmsg(r->socket,r->bytes,sizeof(r->bytes));
        if (count<=0) {
            if (count<0 && srt_getlasterror(NULL)==SRT_ETIMEOUT && ++timeouts<r->maxTimeouts) continue;
            return -1;
        }
        r->length=count;
        r->pos=0;
    }
    return -1;
}
static void cancelLive(void *cookie) { atomic_store(&((Receiver *)cookie)->cancelled, true); }
static void closeLive(void *cookie) {
    Receiver *r=cookie;
    srt_close(r->socket);
    free(r);
}

static BOOL MPVSRTIPv4IsBlocked(struct in_addr addr) {
    uint32_t ip = ntohl(addr.s_addr);
    uint8_t a = (ip >> 24) & 0xff, b = (ip >> 16) & 0xff;
    return a == 0 || a == 10 || a == 127 || (a == 100 && b >= 64 && b <= 127) ||
           (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
           (a == 192 && b == 168) || a >= 224;
}

static BOOL MPVSRTAddrIsBlocked(const struct addrinfo *a) {
    if (!a || !a->ai_addr) return YES;
    if (a->ai_family == AF_INET && a->ai_addrlen >= sizeof(struct sockaddr_in)) {
        return MPVSRTIPv4IsBlocked(((const struct sockaddr_in *)a->ai_addr)->sin_addr);
    }
    if (a->ai_family == AF_INET6 && a->ai_addrlen >= sizeof(struct sockaddr_in6)) {
        const struct in6_addr *v6 = &((const struct sockaddr_in6 *)a->ai_addr)->sin6_addr;
        if (IN6_IS_ADDR_UNSPECIFIED(v6) || IN6_IS_ADDR_LOOPBACK(v6) ||
            IN6_IS_ADDR_LINKLOCAL(v6) || IN6_IS_ADDR_MULTICAST(v6) ||
            (v6->s6_addr[0] & 0xfe) == 0xfc) return YES;
        if (v6->s6_addr[0] == 0x20 && v6->s6_addr[1] == 0x01 &&
            v6->s6_addr[2] == 0x0d && v6->s6_addr[3] == 0xb8) return YES;
        if (v6->s6_addr[0] == 0x00 && v6->s6_addr[1] == 0x64 &&
            v6->s6_addr[2] == 0xff && v6->s6_addr[3] == 0x9b &&
            v6->s6_addr[4] == 0 && v6->s6_addr[5] == 0 &&
            v6->s6_addr[6] == 0 && v6->s6_addr[7] == 0 &&
            v6->s6_addr[8] == 0 && v6->s6_addr[9] == 0 &&
            v6->s6_addr[10] == 0 && v6->s6_addr[11] == 0) {
            struct in_addr v4; memcpy(&v4, &v6->s6_addr[12], sizeof(v4));
            return MPVSRTIPv4IsBlocked(v4);
        }
        if (IN6_IS_ADDR_V4MAPPED(v6) || IN6_IS_ADDR_V4COMPAT(v6)) {
            struct in_addr v4; memcpy(&v4, &v6->s6_addr[12], sizeof(v4));
            return MPVSRTIPv4IsBlocked(v4);
        }
        return NO;
    }
    return YES;
}

static int openLive(void *unused, char *uri, mpv_stream_cb_info *info) {
    @autoreleasepool {
        NSURLComponents *parts=[NSURLComponents componentsWithString:[NSString stringWithUTF8String:uri]];
        if (!parts.host.length || parts.user || parts.password || parts.port.intValue<1 || parts.port.intValue>65535) return -1;
        NSMutableDictionary *opts=[NSMutableDictionary dictionary];
        for (NSURLQueryItem *q in parts.queryItems) opts[q.name.lowercaseString]=q.value ?: @"";
        NSString *mode = [opts[@"mode"] lowercaseString] ?: @"caller";
        BOOL isListener = NO;
        BOOL isRendezvous = [mode isEqualToString:@"rendezvous"];
        if (![mode isEqualToString:@"caller"] && !isRendezvous) return -1;
        NSString *host=parts.host;
        if ([host hasPrefix:@"["] && [host hasSuffix:@"]"]) host=[host substringWithRange:NSMakeRange(1,host.length-2)];
        NSString *hostLow = host.lowercaseString;
        while ([hostLow hasSuffix:@"."]) hostLow = [hostLow substringToIndex:hostLow.length - 1];
        if (!hostLow.length || [hostLow isEqualToString:@"localhost"] || [hostLow hasSuffix:@".localhost"] || [hostLow hasSuffix:@".local"] || [hostLow hasSuffix:@".internal"]) return -1;
        struct addrinfo hints={0}, *addresses=NULL;
        hints.ai_socktype=SOCK_DGRAM;
        hints.ai_flags=AI_NUMERICSERV;
        if (getaddrinfo(host.UTF8String,parts.port.stringValue.UTF8String,&hints,&addresses)) return -1;
        for (struct addrinfo *chk = addresses; chk; chk = chk->ai_next) {
            if (MPVSRTAddrIsBlocked(chk)) {
                freeaddrinfo(addresses);
                return -1;
            }
        }
        int connectMs=3000,recvMs=250;
        long long requestedConnect=[opts[@"connect_timeout"] longLongValue];
        long long requestedRead=[opts[@"timeout"] longLongValue];
        if(requestedConnect>0)connectMs=(int)MIN(5000LL,MAX(250LL,requestedConnect));
        int readMs=requestedRead>0?(int)MIN(15000LL,MAX(500LL,requestedRead/1000)):5000;
        int latency=(int)MIN(8000LL,MAX(20LL,[opts[@"latency"] longLongValue]/1000));
        int pbkeylen = opts[@"pbkeylen"] ? [opts[@"pbkeylen"] intValue] : 0;
        int rcvbuf = opts[@"rcvbuf"] ? [opts[@"rcvbuf"] intValue] : 0;
        int tlpktdrop = opts[@"tlpktdrop"] ? ([opts[@"tlpktdrop"] intValue] != 0) : 1;
        SRTSOCKET sock=SRT_INVALID_SOCK;
        NSString *stream=opts[@"streamid"] ?: opts[@"srt_streamid"];
        NSString *pass=opts[@"passphrase"];
        int attempts=0;
        for (struct addrinfo *a=addresses;a && attempts<2;a=a->ai_next,attempts++) {
            sock=srt_create_socket();
            if (sock==SRT_INVALID_SOCK) break;
            BOOL optsOK = (srt_setsockflag(sock,SRTO_CONNTIMEO,&connectMs,sizeof(connectMs))==0 &&
                srt_setsockflag(sock,SRTO_RCVTIMEO,&recvMs,sizeof(recvMs))==0 &&
                (!opts[@"latency"] || !srt_setsockflag(sock,SRTO_LATENCY,&latency,sizeof(latency))) &&
                (!opts[@"pbkeylen"] || ((pbkeylen==16||pbkeylen==24||pbkeylen==32) && !srt_setsockflag(sock,SRTO_PBKEYLEN,&pbkeylen,sizeof(pbkeylen)))) &&
                (rcvbuf<=0 || !srt_setsockflag(sock,SRTO_RCVBUF,&rcvbuf,sizeof(rcvbuf))) &&
                (!opts[@"tlpktdrop"] || !srt_setsockflag(sock,SRTO_TLPKTDROP,&tlpktdrop,sizeof(tlpktdrop))) &&
                (!stream.length || !srt_setsockflag(sock,SRTO_STREAMID,stream.UTF8String,(int)[stream lengthOfBytesUsingEncoding:NSUTF8StringEncoding])) &&
                (!pass.length || !srt_setsockflag(sock,SRTO_PASSPHRASE,pass.UTF8String,(int)[pass lengthOfBytesUsingEncoding:NSUTF8StringEncoding])));
            if (optsOK) {
                if (isListener) {
                    if (srt_bind(sock, a->ai_addr, a->ai_addrlen) == 0 && srt_listen(sock, 1) == 0) {
                        struct sockaddr_storage peer; int plen = sizeof(peer);
                        SRTSOCKET accepted = srt_accept(sock, (struct sockaddr *)&peer, &plen);
                        srt_close(sock);
                        sock = accepted;
                        if (sock != SRT_INVALID_SOCK) break;
                    }
                } else {
                    if (isRendezvous) {
                        int rdv = 1;
                        srt_setsockflag(sock, SRTO_RENDEZVOUS, &rdv, sizeof(rdv));
                        srt_bind(sock, a->ai_addr, a->ai_addrlen);
                    }
                    if (srt_connect(sock, a->ai_addr, a->ai_addrlen) == 0) break;
                }
            }
            if (sock != SRT_INVALID_SOCK) srt_close(sock);
            sock=SRT_INVALID_SOCK;
        }
        freeaddrinfo(addresses);
        if (sock==SRT_INVALID_SOCK) return -1;
        Receiver *r=calloc(1,sizeof(*r));
        if (!r) { srt_close(sock); return -1; }
        atomic_init(&r->cancelled,false);
        r->maxTimeouts=(readMs+recvMs-1)/recvMs;
        r->socket=sock;
        *info=(mpv_stream_cb_info){.cookie=r,.read_fn=readLive,.close_fn=closeLive,.cancel_fn=cancelLive};
        return 0;
    }
}

__attribute__((visibility("default"))) int mpv_cctv_register_srt(mpv_handle *ctx) {
    static dispatch_once_t once;
    static int status;
    dispatch_once(&once, ^{status=srt_startup();});
    return status<0 ? -1 : mpv_stream_cb_add_ro(ctx,"cctvsrt",NULL,openLive);
}
