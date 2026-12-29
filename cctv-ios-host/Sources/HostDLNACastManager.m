#import "HostDLNACastManager.h"
#import "HostGlassActionSheetViewController.h"
#import "HostTheme.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

static NSString * const kHostDLNAAVTransportType = @"urn:schemas-upnp-org:service:AVTransport:1";

static NSString *HostDLNAEscapeXML(NSString *value) {
    if (!value.length) return @"";
    NSMutableString *out = [value mutableCopy];
    [out replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, out.length)];
    [out replaceOccurrencesOfString:@"'" withString:@"&apos;" options:0 range:NSMakeRange(0, out.length)];
    return out;
}

static NSString *HostDLNAFormatHMS(NSTimeInterval seconds) {
    NSInteger total = MAX(0, (NSInteger)llround(isfinite(seconds) ? seconds : 0));
    return [NSString stringWithFormat:@"%02ld:%02ld:%02ld", (long)(total / 3600), (long)((total % 3600) / 60), (long)(total % 60)];
}

static NSTimeInterval HostDLNAParseHMS(NSString *text) {
    NSArray<NSString *> *parts = [[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsSeparatedByString:@":"];
    if (parts.count != 3) return 0;
    return MAX(0, parts[0].doubleValue * 3600.0 + parts[1].doubleValue * 60.0 + parts[2].doubleValue);
}

static NSString * _Nullable HostDLNAExtractTag(NSString *xml, NSString *tagName) {
    NSString *open = [NSString stringWithFormat:@"<%@", tagName];
    NSRange start = [xml rangeOfString:open options:NSCaseInsensitiveSearch];
    if (start.location == NSNotFound) return nil;
    NSRange gt = [xml rangeOfString:@">" options:0 range:NSMakeRange(start.location, xml.length - start.location)];
    if (gt.location == NSNotFound) return nil;
    NSString *close = [NSString stringWithFormat:@"</%@>", tagName];
    NSRange end = [xml rangeOfString:close options:NSCaseInsensitiveSearch range:NSMakeRange(NSMaxRange(gt), xml.length - NSMaxRange(gt))];
    if (end.location == NSNotFound) return nil;
    return [xml substringWithRange:NSMakeRange(NSMaxRange(gt), end.location - NSMaxRange(gt))];
}

@implementation HostDLNADevice
- (instancetype)initWithUDN:(NSString *)udn
               friendlyName:(NSString *)friendlyName
                locationURL:(NSURL *)locationURL
                 controlURL:(NSURL *)controlURL
                serviceType:(NSString *)serviceType {
    if ((self = [super init])) {
        _udn = [udn copy];
        _friendlyName = [friendlyName copy];
        _locationURL = locationURL;
        _controlURL = controlURL;
        _serviceType = [serviceType copy];
    }
    return self;
}
@end

static const NSUInteger kHostDLNAMaxLocations = 32;
static const NSUInteger kHostDLNAMaxDescriptionBytes = 256 * 1024;
static const NSUInteger kHostDLNAMaxElementTextLength = 8192;

@interface HostDLNABoundedFetch : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, assign) BOOL exceeded;
@property (nonatomic, copy) void (^completion)(NSData * _Nullable data, NSError * _Nullable error);
@end

@implementation HostDLNABoundedFetch
- (instancetype)initWithCompletion:(void (^)(NSData * _Nullable, NSError * _Nullable))completion {
    if ((self = [super init])) {
        _buffer = [NSMutableData data];
        _completion = [completion copy];
    }
    return self;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    completionHandler(nil);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if (response.expectedContentLength > (long long)kHostDLNAMaxDescriptionBytes) {
        self.exceeded = YES;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (self.exceeded) return;
    if (self.buffer.length + data.length > kHostDLNAMaxDescriptionBytes) {
        self.exceeded = YES;
        [task cancel];
        return;
    }
    [self.buffer appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    void (^cb)(NSData * _Nullable, NSError * _Nullable) = self.completion;
    self.completion = nil;
    if (cb) {
        if (error || self.exceeded) cb(nil, error);
        else cb([self.buffer copy], nil);
    }
    [session finishTasksAndInvalidate];
}
@end

@interface HostDLNADescriptionParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, strong) NSMutableString *currentText;
@property (nonatomic, copy) NSString *friendlyName;
@property (nonatomic, copy) NSString *udn;
@property (nonatomic, assign) BOOL inService;
@property (nonatomic, copy) NSString *serviceType;
@property (nonatomic, copy) NSString *serviceControlURL;
@property (nonatomic, copy) NSString *matchedServiceType;
@property (nonatomic, copy) NSString *matchedControlURL;
- (nullable HostDLNADevice *)parseData:(NSData *)data locationURL:(NSURL *)locationURL;
@end

@implementation HostDLNADescriptionParser

- (nullable HostDLNADevice *)parseData:(NSData *)data locationURL:(NSURL *)locationURL {
    if (!data.length || data.length > kHostDLNAMaxDescriptionBytes || !locationURL) return nil;
    self.currentText = [NSMutableString string];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
    parser.shouldResolveExternalEntities = NO;
    if (@available(iOS 13.0, *)) {
        parser.externalEntityResolvingPolicy = NSXMLParserResolveExternalEntitiesNever;
    }
    parser.delegate = self;
    [parser parse];
    if (!self.matchedControlURL.length) return nil;
    NSURL *control = [NSURL URLWithString:self.matchedControlURL relativeToURL:locationURL].absoluteURL;
    NSString *ctrlScheme = control.scheme.lowercaseString ?: @"";
    NSString *locScheme = locationURL.scheme.lowercaseString ?: @"";
    NSNumber *ctrlPort = control.port ?: ([ctrlScheme isEqualToString:@"https"] ? @443 : @80);
    NSNumber *locPort = locationURL.port ?: ([locScheme isEqualToString:@"https"] ? @443 : @80);
    if (!control || !control.host.length ||
        (![ctrlScheme isEqualToString:@"http"] && ![ctrlScheme isEqualToString:@"https"]) ||
        ![ctrlScheme isEqualToString:locScheme] ||
        ![control.host.lowercaseString isEqualToString:(locationURL.host.lowercaseString ?: @"")] ||
        ![ctrlPort isEqualToNumber:locPort]) {
        return nil;
    }
    NSString *name = self.friendlyName.length ? self.friendlyName : (locationURL.host ?: @"DLNA 设备");
    NSString *udn = self.udn.length ? self.udn : locationURL.absoluteString;
    NSString *svc = self.matchedServiceType.length ? self.matchedServiceType : kHostDLNAAVTransportType;
    if ([svc rangeOfString:@"^urn:[A-Za-z0-9._:-]+$" options:NSRegularExpressionSearch].location == NSNotFound) {
        svc = kHostDLNAAVTransportType;
    }
    return [[HostDLNADevice alloc] initWithUDN:udn friendlyName:name locationURL:locationURL controlURL:control serviceType:svc];
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    [self.currentText setString:@""];
    NSString *local = [elementName componentsSeparatedByString:@":"].lastObject ?: elementName;
    if ([local isEqualToString:@"service"]) {
        self.inService = YES;
        self.serviceType = @"";
        self.serviceControlURL = @"";
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (!string.length || self.currentText.length >= kHostDLNAMaxElementTextLength) return;
    NSUInteger remaining = kHostDLNAMaxElementTextLength - self.currentText.length;
    if (string.length <= remaining) [self.currentText appendString:string];
    else [self.currentText appendString:[string substringToIndex:remaining]];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName {
    NSString *local = [elementName componentsSeparatedByString:@":"].lastObject ?: elementName;
    NSString *trimmed = [self.currentText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([local isEqualToString:@"friendlyName"] && !self.friendlyName.length && trimmed.length) {
        self.friendlyName = trimmed;
    } else if ([local isEqualToString:@"UDN"] && !self.udn.length && trimmed.length) {
        self.udn = trimmed;
    } else if (self.inService && [local isEqualToString:@"serviceType"]) {
        self.serviceType = trimmed;
    } else if (self.inService && [local isEqualToString:@"controlURL"]) {
        self.serviceControlURL = trimmed;
    } else if ([local isEqualToString:@"service"]) {
        if ([self.serviceType rangeOfString:@"AVTransport" options:NSCaseInsensitiveSearch].location != NSNotFound &&
            self.serviceControlURL.length && !self.matchedControlURL.length) {
            self.matchedServiceType = self.serviceType;
            self.matchedControlURL = self.serviceControlURL;
        }
        self.inService = NO;
    }
    [self.currentText setString:@""];
}

@end

@interface HostDLNACastManager () <NSURLSessionTaskDelegate>
@property (nonatomic, strong) dispatch_queue_t discoveryQueue;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong, readwrite, nullable) HostDLNADevice *activeDevice;
@property (nonatomic, copy, readwrite) NSArray<HostDLNADevice *> *discoveredDevices;
@property (nonatomic, assign, readwrite) BOOL discovering;
- (void)fetchDescriptionsForLocations:(NSArray<NSURL *> *)locations completion:(void (^)(NSArray<HostDLNADevice *> *devices))completion;
- (void)sendSOAPAction:(NSString *)action
                  body:(NSString *)bodyXML
                device:(HostDLNADevice *)device
            completion:(nullable void (^)(NSString * _Nullable responseXML, NSError * _Nullable error))completion;
@end

@implementation HostDLNACastManager

+ (HostDLNACastManager *)shared {
    static HostDLNACastManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [HostDLNACastManager new]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _discoveryQueue = dispatch_queue_create("com.cctvhost.dlna.discovery", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 4.0;
        cfg.timeoutIntervalForResource = 6.0;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];
        _discoveredDevices = @[];
    }
    return self;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    completionHandler(nil);
}

- (void)discoverDevicesWithTimeout:(NSTimeInterval)timeout
                        completion:(void (^)(NSArray<HostDLNADevice *> *devices))completion {
    NSTimeInterval clamped = MAX(0.8, MIN(5.0, isfinite(timeout) ? timeout : 2.5));
    self.discovering = YES;
    dispatch_async(self.discoveryQueue, ^{
        NSMutableOrderedSet<NSURL *> *locations = [NSMutableOrderedSet orderedSet];
        int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (fd >= 0) {
            int reuse = 1;
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
            struct timeval tv;
            tv.tv_sec = 0;
            tv.tv_usec = 350000;
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

            struct sockaddr_in dest;
            memset(&dest, 0, sizeof(dest));
            dest.sin_family = AF_INET;
            dest.sin_port = htons(1900);
            inet_pton(AF_INET, "239.255.255.250", &dest.sin_addr);

            NSString *probe = @"M-SEARCH * HTTP/1.1\r\n"
                              @"HOST: 239.255.255.250:1900\r\n"
                              @"MAN: \"ssdp:discover\"\r\n"
                              @"MX: 2\r\n"
                              @"ST: urn:schemas-upnp-org:service:AVTransport:1\r\n\r\n";
            NSData *packet = [probe dataUsingEncoding:NSUTF8StringEncoding];
            sendto(fd, packet.bytes, packet.length, 0, (struct sockaddr *)&dest, sizeof(dest));

            CFTimeInterval deadline = CACurrentMediaTime() + clamped;
            char buffer[4096];
            while (CACurrentMediaTime() < deadline && locations.count < kHostDLNAMaxLocations) {
                struct sockaddr_in sender;
                socklen_t senderLen = sizeof(sender);
                ssize_t n = recvfrom(fd, buffer, sizeof(buffer) - 1, 0, (struct sockaddr *)&sender, &senderLen);
                if (n <= 0) continue;
                buffer[n] = '\0';
                NSString *resp = [[NSString alloc] initWithBytes:buffer length:(NSUInteger)n encoding:NSUTF8StringEncoding];
                if (!resp.length) continue;
                for (NSString *line in [resp componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                    if (locations.count >= kHostDLNAMaxLocations) break;
                    NSRange colon = [line rangeOfString:@":"];
                    if (colon.location == NSNotFound) continue;
                    NSString *key = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
                    if (![key isEqualToString:@"location"]) continue;
                    NSString *val = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    NSURL *loc = [NSURL URLWithString:val];
                    if (loc && ([loc.scheme.lowercaseString isEqualToString:@"http"] || [loc.scheme.lowercaseString isEqualToString:@"https"]) && loc.host.length) {
                        struct in_addr locAddr;
                        if (inet_pton(AF_INET, loc.host.UTF8String, &locAddr) == 1 && locAddr.s_addr == sender.sin_addr.s_addr) {
                            uint32_t ip = ntohl(locAddr.s_addr);
                            uint8_t a = (ip >> 24) & 0xff, b = (ip >> 16) & 0xff;
                            BOOL isLAN = (a == 10) || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 169 && b == 254);
                            if (isLAN) {
                                [locations addObject:loc];
                            }
                        }
                    }
                }
            }
            close(fd);
        }
        [self fetchDescriptionsForLocations:locations.array completion:completion];
    });
}

- (void)fetchDescriptionsForLocations:(NSArray<NSURL *> *)locations completion:(void (^)(NSArray<HostDLNADevice *> *devices))completion {
    if (!locations.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.discovering = NO;
            self.discoveredDevices = @[];
            if (completion) completion(@[]);
        });
        return;
    }
    dispatch_group_t group = dispatch_group_create();
    NSMutableArray<HostDLNADevice *> *found = [NSMutableArray array];
    NSMutableSet<NSString *> *seenUDNs = [NSMutableSet set];
    NSObject *lock = [NSObject new];
    for (NSURL *loc in locations) {
        dispatch_group_enter(group);
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 4.0;
        cfg.timeoutIntervalForResource = 6.0;
        HostDLNABoundedFetch *fetcher = [[HostDLNABoundedFetch alloc] initWithCompletion:^(NSData * _Nullable data, NSError * _Nullable error) {
            if (!error && data.length) {
                HostDLNADescriptionParser *parser = [HostDLNADescriptionParser new];
                HostDLNADevice *device = [parser parseData:data locationURL:loc];
                if (device) {
                    @synchronized (lock) {
                        if (![seenUDNs containsObject:device.udn]) {
                            [seenUDNs addObject:device.udn];
                            [found addObject:device];
                        }
                    }
                }
            }
            dispatch_group_leave(group);
        }];
        NSURLSession *boundedSession = [NSURLSession sessionWithConfiguration:cfg delegate:fetcher delegateQueue:nil];
        NSURLSessionDataTask *task = [boundedSession dataTaskWithURL:loc];
        [task resume];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        [found sortUsingComparator:^NSComparisonResult(HostDLNADevice *a, HostDLNADevice *b) {
            return [a.friendlyName localizedCaseInsensitiveCompare:b.friendlyName];
        }];
        self.discovering = NO;
        self.discoveredDevices = found;
        if (completion) completion(found);
    });
}

- (void)sendSOAPAction:(NSString *)action
                  body:(NSString *)bodyXML
                device:(HostDLNADevice *)device
            completion:(nullable void (^)(NSString * _Nullable responseXML, NSError * _Nullable error))completion {
    if (!device || !device.controlURL) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, [NSError errorWithDomain:@"HostDLNA" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"无效的 DLNA 设备地址"}]);
            });
        }
        return;
    }
    NSString *svc = device.serviceType.length ? device.serviceType : kHostDLNAAVTransportType;
    if ([svc rangeOfString:@"^urn:[A-Za-z0-9._:-]+$" options:NSRegularExpressionSearch].location == NSNotFound) {
        svc = kHostDLNAAVTransportType;
    }
    NSString *envelope = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        @"<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
        @"<s:Body><u:%@ xmlns:u=\"%@\">%@</u:%@></s:Body></s:Envelope>",
        action, svc, bodyXML, action];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:device.controlURL];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [envelope dataUsingEncoding:NSUTF8StringEncoding];
    [req setValue:@"text/xml; charset=\"utf-8\"" forHTTPHeaderField:@"Content-Type"];
    [req setValue:[NSString stringWithFormat:@"\"%@#%@\"", svc, action] forHTTPHeaderField:@"SOAPACTION"];
    [[self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
        NSError *outErr = error;
        if (!outErr && http && (http.statusCode < 200 || http.statusCode >= 300)) {
            outErr = [NSError errorWithDomain:@"HostDLNA" code:http.statusCode userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"DLNA 请求失败 (HTTP %ld)", (long)http.statusCode]}];
        }
        if (data.length > kHostDLNAMaxDescriptionBytes) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, [NSError errorWithDomain:@"HostDLNA" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"DLNA 响应超过安全大小上限"}]); });
            return;
        }
        NSString *xml = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(xml, outErr); });
    }] resume];
}

- (void)castMediaURL:(NSURL *)mediaURL
               title:(nullable NSString *)title
            toDevice:(HostDLNADevice *)device
          completion:(nullable void (^)(BOOL success, NSError * _Nullable error))completion {
    if (!mediaURL.absoluteString.length) {
        if (completion) completion(NO, [NSError errorWithDomain:@"HostDLNA" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"当前没有可投屏的媒体地址"}]);
        return;
    }
    NSString *escURL = HostDLNAEscapeXML(mediaURL.absoluteString);
    NSString *escTitle = HostDLNAEscapeXML(title.length ? title : @"CCTVHost 视频");
    NSString *didl = [NSString stringWithFormat:
        @"<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">"
        @"<item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>%@</dc:title><upnp:class>object.item.videoItem</upnp:class>"
        @"<res protocolInfo=\"http-get:*:video/*:*\">%@</res></item></DIDL-Lite>",
        escTitle, escURL];
    NSString *body = [NSString stringWithFormat:@"<InstanceID>0</InstanceID><CurrentURI>%@</CurrentURI><CurrentURIMetaData>%@</CurrentURIMetaData>",
                      escURL, HostDLNAEscapeXML(didl)];
    [self sendSOAPAction:@"SetAVTransportURI" body:body device:device completion:^(NSString *xml, NSError *error) {
        if (error) { if (completion) completion(NO, error); return; }
        self.activeDevice = device;
        [self sendPlayToDevice:device completion:completion];
    }];
}

- (void)sendPlayToDevice:(HostDLNADevice *)device completion:(nullable void (^)(BOOL, NSError * _Nullable))completion {
    [self sendSOAPAction:@"Play" body:@"<InstanceID>0</InstanceID><Speed>1</Speed>" device:device completion:^(NSString *xml, NSError *error) {
        if (completion) completion(error == nil, error);
    }];
}

- (void)sendPauseToDevice:(HostDLNADevice *)device completion:(nullable void (^)(BOOL, NSError * _Nullable))completion {
    [self sendSOAPAction:@"Pause" body:@"<InstanceID>0</InstanceID>" device:device completion:^(NSString *xml, NSError *error) {
        if (completion) completion(error == nil, error);
    }];
}

- (void)sendStopToDevice:(HostDLNADevice *)device completion:(nullable void (^)(BOOL, NSError * _Nullable))completion {
    [self sendSOAPAction:@"Stop" body:@"<InstanceID>0</InstanceID>" device:device completion:^(NSString *xml, NSError *error) {
        if (!error && self.activeDevice == device) self.activeDevice = nil;
        if (completion) completion(error == nil, error);
    }];
}

- (void)sendSeekToSeconds:(NSTimeInterval)seconds device:(HostDLNADevice *)device completion:(nullable void (^)(BOOL, NSError * _Nullable))completion {
    NSString *body = [NSString stringWithFormat:@"<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>%@</Target>", HostDLNAFormatHMS(seconds)];
    [self sendSOAPAction:@"Seek" body:body device:device completion:^(NSString *xml, NSError *error) {
        if (completion) completion(error == nil, error);
    }];
}

- (void)queryPositionFromDevice:(HostDLNADevice *)device completion:(void (^)(NSTimeInterval, NSTimeInterval, NSError * _Nullable))completion {
    [self sendSOAPAction:@"GetPositionInfo" body:@"<InstanceID>0</InstanceID>" device:device completion:^(NSString *xml, NSError *error) {
        if (error || !xml.length) {
            if (completion) completion(0, 0, error);
            return;
        }
        NSTimeInterval rel = HostDLNAParseHMS(HostDLNAExtractTag(xml, @"RelTime") ?: @"00:00:00");
        NSTimeInterval dur = HostDLNAParseHMS(HostDLNAExtractTag(xml, @"TrackDuration") ?: @"00:00:00");
        if (completion) completion(rel, dur, nil);
    }];
}

+ (void)presentPickerFrom:(UIViewController *)presenter
                 mediaURL:(nullable NSURL *)mediaURL
                    title:(nullable NSString *)title {
    if (!presenter) return;
    if (!mediaURL || !mediaURL.absoluteString.length) {
        HostGlassSheetAction *empty = [HostGlassSheetAction actionWithTitle:@"当前没有可投屏的视频地址" subtitle:@"请先开始播放后再尝试 DLNA 投屏" value:nil icon:@"tv.slash" tint:HostSecondaryText() destructive:NO selected:NO handler:nil];
        [HostGlassActionSheetViewController presentOn:presenter title:@"DLNA 投屏" subtitle:@"局域网 UPnP / AVTransport" badgeText:@"不可用" badgeColor:HostSecondaryText() sections:@[[HostGlassSheetSection sectionWithTitle:@"状态" actions:@[empty]]] sourceView:presenter.view];
        return;
    }
    HostDLNACastManager *mgr = HostDLNACastManager.shared;
    __weak UIViewController *weakPresenter = presenter;
    [mgr discoverDevicesWithTimeout:2.2 completion:^(NSArray<HostDLNADevice *> *devices) {
        UIViewController *vc = weakPresenter;
        if (!vc) return;
        NSMutableArray<HostGlassSheetAction *> *actions = [NSMutableArray array];
        for (HostDLNADevice *device in devices) {
            BOOL selected = (mgr.activeDevice && [mgr.activeDevice.udn isEqualToString:device.udn]);
            [actions addObject:[HostGlassSheetAction actionWithTitle:device.friendlyName
                                                            subtitle:device.controlURL.host ?: @"局域网设备"
                                                               value:(selected ? @"已连接" : @"投屏")
                                                                icon:@"tv"
                                                                tint:HostAccent()
                                                         destructive:NO
                                                            selected:selected
                                                             handler:^{
                [mgr castMediaURL:mediaURL title:title toDevice:device completion:^(BOOL ok, NSError *err) {
                    UIViewController *p = weakPresenter;
                    if (!p || ok) return;
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"DLNA 投屏失败" message:err.localizedDescription ?: @"无法连接目标设备" preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
                    [p presentViewController:alert animated:YES completion:nil];
                }];
            }]];
        }
        if (mgr.activeDevice) {
            HostDLNADevice *active = mgr.activeDevice;
            [actions addObject:[HostGlassSheetAction actionWithTitle:@"停止当前投屏"
                                                            subtitle:active.friendlyName
                                                               value:@"断开"
                                                                icon:@"stop.circle"
                                                                tint:UIColor.systemRedColor
                                                         destructive:YES
                                                            selected:NO
                                                             handler:^{ [mgr sendStopToDevice:active completion:nil]; }]];
        }
        if (!actions.count) {
            [actions addObject:[HostGlassSheetAction actionWithTitle:@"未发现局域网 DLNA 设备"
                                                            subtitle:@"请确认电视/盒子与手机在同一 Wi-Fi 且已开启投屏"
                                                               value:@"重试"
                                                                icon:@"wifi.exclamationmark"
                                                                tint:HostSecondaryText()
                                                         destructive:NO
                                                            selected:NO
                                                             handler:^{ [HostDLNACastManager presentPickerFrom:vc mediaURL:mediaURL title:title]; }]];
        }
        [HostGlassActionSheetViewController presentOn:vc
                                                title:@"DLNA 投屏"
                                             subtitle:title.length ? title : @"选择局域网播放设备"
                                            badgeText:[NSString stringWithFormat:@"发现 %lu 台", (unsigned long)devices.count]
                                           badgeColor:HostAccent()
                                             sections:@[[HostGlassSheetSection sectionWithTitle:@"可用设备" actions:actions]]
                                           sourceView:vc.view];
    }];
}

@end
