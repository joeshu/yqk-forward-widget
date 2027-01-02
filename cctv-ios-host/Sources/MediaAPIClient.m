#import "MediaAPIClient.h"
#import "MediaSP360Adapter.h"
#import "MediaApp3QAdapter.h"
#import "MediaJARSource.h"
#import "MediaJARRuntime.h"
#import "MediaPlaybackHeaders.h"
#import "RuntimeDiagnostics.h"
#import "TVBoxCatalogStore.h"
#import "PyHost.h"
#import "HostSyncRequest.h"
#import "HostPublicDestination.h"
#import <objc/message.h>

static void MediaAPIRecordAdaptationMonitor(NSString *operation, NSDictionary *source, NSString *provider, NSDictionary *arguments, id result, NSError *error, NSInteger elapsedMs) {
    Class cls = NSClassFromString(@"MediaAdaptationMonitor");
    if (!cls) return;
    SEL sharedSel = NSSelectorFromString(@"shared");
    if (![cls respondsToSelector:sharedSel]) return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    id monitor = [cls performSelector:sharedSel];
#pragma clang diagnostic pop
    SEL recSel = NSSelectorFromString(@"recordAPICallWithOperation:source:provider:arguments:result:error:elapsedMs:");
    if (monitor && [monitor respondsToSelector:recSel]) {
        ((void (*)(id, SEL, NSString *, NSDictionary *, NSString *, NSDictionary *, id, NSError *, NSInteger))objc_msgSend)(monitor, recSel, operation ?: @"unknown", source, provider, arguments, result, error, elapsedMs);
    }
}
#import <QuartzCore/QuartzCore.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>

BOOL MediaSourceUsesNativeCatalogAPI(NSDictionary *source) {
    NSString *protocol=[source[@"protocol"] isKindOfClass:NSString.class]?source[@"protocol"]:@"";
    return [protocol isEqual:@"tvbox-api"]||[protocol isEqual:@"maccms-api"]||[protocol isEqual:@"douban-index"]||[protocol isEqual:@"jar-bridge"];
}

@interface MediaCMSXMLNode : NSObject
@property(nonatomic,copy) NSString *name;
@property(nonatomic,copy) NSDictionary *attributes;
@property(nonatomic,strong) NSMutableString *text;
@property(nonatomic,strong) NSMutableArray<MediaCMSXMLNode *> *children;
@end
@implementation MediaCMSXMLNode
- (instancetype)init { if((self=[super init])){_text=[NSMutableString string];_children=[NSMutableArray array];_attributes=@{};}return self; }
@end

@interface MediaCMSXMLReader : NSObject <NSXMLParserDelegate>
@property(nonatomic,strong) MediaCMSXMLNode *root;
@property(nonatomic,strong) NSMutableArray<MediaCMSXMLNode *> *stack;
@property(nonatomic) NSUInteger nodeCount;
@property(nonatomic) NSUInteger textBytes;
@property(nonatomic) BOOL exceededLimit;
@end
@implementation MediaCMSXMLReader
- (instancetype)init { if((self=[super init]))_stack=[NSMutableArray array];return self; }
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)element namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qualifiedName attributes:(NSDictionary<NSString *,NSString *> *)attributes {
    if(++self.nodeCount>50000){self.exceededLimit=YES;[parser abortParsing];return;}
    MediaCMSXMLNode *node=[MediaCMSXMLNode new];node.name=element.lowercaseString;node.attributes=attributes?:@{};
    if(self.stack.lastObject)[self.stack.lastObject.children addObject:node];else self.root=node;
    [self.stack addObject:node];
}
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string { NSUInteger bytes=[string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];if(self.textBytes+bytes>1024*1024||(self.stack.lastObject.text.length+string.length)>256*1024){self.exceededLimit=YES;[parser abortParsing];return;}self.textBytes+=bytes;if(self.stack.lastObject)[self.stack.lastObject.text appendString:string]; }
- (void)parser:(NSXMLParser *)parser foundCDATA:(NSData *)CDATABlock { if(self.textBytes+CDATABlock.length>1024*1024){self.exceededLimit=YES;[parser abortParsing];return;}NSString *value=[[NSString alloc] initWithData:CDATABlock encoding:NSUTF8StringEncoding];if(value.length&&self.stack.lastObject&&(self.stack.lastObject.text.length+value.length)<=256*1024){self.textBytes+=CDATABlock.length;[self.stack.lastObject.text appendString:value];}else if(value.length){self.exceededLimit=YES;[parser abortParsing];} }
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)element namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qualifiedName { if(self.stack.count)[self.stack removeLastObject]; }
- (NSData *)parser:(NSXMLParser *)parser resolveExternalEntityName:(NSString *)name systemID:(NSString *)systemID { return nil; }
@end

static MediaCMSXMLNode *MediaCMSChild(MediaCMSXMLNode *node,NSString *name) { for(MediaCMSXMLNode *child in node.children)if([child.name isEqual:name.lowercaseString])return child;return nil; }
static NSString *MediaCMSText(MediaCMSXMLNode *node) { return [node.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]?:@""; }
static NSDictionary *MediaCMSVideo(MediaCMSXMLNode *node) {
    NSMutableDictionary *row=[NSMutableDictionary dictionary];
    for(MediaCMSXMLNode *child in node.children){
        if([child.name isEqual:@"dl"]){NSMutableArray *flags=[NSMutableArray array],*payloads=[NSMutableArray array];for(MediaCMSXMLNode *dd in child.children)if([dd.name isEqual:@"dd"]){NSString *flag=[dd.attributes[@"flag"] isKindOfClass:NSString.class]?dd.attributes[@"flag"]:@"";NSString *payload=MediaCMSText(dd);if(!payload.length)continue;[flags addObject:flag.length?flag:[NSString stringWithFormat:@"线路 %lu",(unsigned long)flags.count+1]];[payloads addObject:payload];}if(flags.count){row[@"vod_play_from"]=[flags componentsJoinedByString:@"$$$"];row[@"vod_play_url"]=[payloads componentsJoinedByString:@"$$$"];}continue;}
        NSString *text=MediaCMSText(child);if(text.length)row[child.name]=text;
    }
    if(!row[@"vod_id"]&&row[@"id"])row[@"vod_id"]=row[@"id"];
    if(!row[@"vod_name"]&&row[@"name"])row[@"vod_name"]=row[@"name"];
    if(!row[@"vod_pic"]&&row[@"pic"])row[@"vod_pic"]=row[@"pic"];
    if(!row[@"vod_content"]&&row[@"des"])row[@"vod_content"]=row[@"des"];
    return row;
}
static NSDictionary *MediaCMSXMLObject(NSData *data,NSError **error) {
    MediaCMSXMLReader *reader=[MediaCMSXMLReader new];NSXMLParser *parser=[[NSXMLParser alloc] initWithData:data];parser.delegate=reader;parser.shouldResolveExternalEntities=NO;parser.externalEntityResolvingPolicy=NSXMLParserResolveExternalEntitiesNever;
    if(![parser parse]||!reader.root){if(error)*error=reader.exceededLimit?[NSError errorWithDomain:@"CCTVHostMacCMS" code:2 userInfo:@{NSLocalizedDescriptionKey:@"MacCMS XML 节点或文本超过安全上限"}]:(parser.parserError?:[NSError errorWithDomain:@"CCTVHostMacCMS" code:1 userInfo:@{NSLocalizedDescriptionKey:@"MacCMS XML 内容无法解析"}]);return nil;}
    MediaCMSXMLNode *rss=[reader.root.name isEqual:@"rss"]?reader.root:MediaCMSChild(reader.root,@"rss");if(!rss){if(error)*error=[NSError errorWithDomain:@"CCTVHostMacCMS" code:3 userInfo:@{NSLocalizedDescriptionKey:@"XML 可以解析，但根节点不是 MacCMS rss 格式"}];return nil;}
    MediaCMSXMLNode *list=MediaCMSChild(rss,@"list");NSMutableDictionary *result=[NSMutableDictionary dictionary];NSMutableArray *items=[NSMutableArray array];
    for(MediaCMSXMLNode *child in list.children)if([child.name isEqual:@"video"])[items addObject:MediaCMSVideo(child)];
    result[@"list"]=items;
    NSDictionary *attrs=list.attributes?:@{};if(attrs[@"page"] )result[@"page"]=attrs[@"page"];if(attrs[@"pagecount"])result[@"pagecount"]=attrs[@"pagecount"];if(attrs[@"pagesize"])result[@"limit"]=attrs[@"pagesize"];if(attrs[@"recordcount"])result[@"total"]=attrs[@"recordcount"];
    MediaCMSXMLNode *classNode=MediaCMSChild(rss,@"class");NSMutableArray *categories=[NSMutableArray array];
    for(MediaCMSXMLNode *child in classNode.children){NSString *identifier=child.attributes[@"type_id"]?:child.attributes[@"id"]?:child.attributes[@"tid"];NSString *name=child.attributes[@"type_name"]?:child.attributes[@"name"]?:MediaCMSText(child);if(identifier.length&&name.length)[categories addObject:@{@"type_id":identifier,@"type_name":name}];}
    if(categories.count)result[@"class"]=categories;
    NSString *message=MediaCMSText(MediaCMSChild(rss,@"msg"));if(message.length)result[@"msg"]=message;
    if(!list&&!categories.count&&!message.length){if(error)*error=[NSError errorWithDomain:@"CCTVHostMacCMS" code:4 userInfo:@{NSLocalizedDescriptionKey:@"MacCMS XML 中没有可识别的 list 或 class 节点"}];return nil;}
    return result;
}
static id MediaSanitizedJSONObjectWithData(NSData *data,NSError **error) {
    if(!data.length)return nil;
    NSError *firstError=nil;
    id object=[NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:&firstError];
    if(object)return object;
    NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if(!text){
        NSStringEncoding gbk=CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        text=[[NSString alloc] initWithData:data encoding:gbk];
    }
    if(!text){if(error)*error=firstError;return nil;}
    if([text hasPrefix:@"\uFEFF"])text=[text substringFromIndex:1];
    NSString *trimmed=[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if([trimmed hasPrefix:@"<?xml"]||[trimmed hasPrefix:@"<rss"]){if(error)*error=firstError;return nil;}
    NSRange firstBrace=[trimmed rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"{["]];
    if(firstBrace.location!=NSNotFound&&firstBrace.location>0&&firstBrace.location<2048){
        NSString *prefix=[[trimmed substringToIndex:firstBrace.location] lowercaseString];
        if(![prefix containsString:@"<html"]&&![prefix containsString:@"<!doctype"])trimmed=[trimmed substringFromIndex:firstBrace.location];
    }
    NSUInteger trimmedLen=trimmed.length;
    unichar *buf=trimmedLen?(unichar *)malloc(trimmedLen*sizeof(unichar)):NULL;
    NSString *clean=trimmed;
    if(buf){
        [trimmed getCharacters:buf range:NSMakeRange(0,trimmedLen)];
        NSUInteger outLen=0;
        for(NSUInteger i=0;i<trimmedLen;i++){
            unichar ch=buf[i];
            if(ch<0x20&&ch!='\n'&&ch!='\r'&&ch!='\t')continue;
            buf[outLen++]=ch;
        }
        clean=[[NSString alloc] initWithCharacters:buf length:outLen];
        free(buf);
    }
    NSData *cleanData=[clean dataUsingEncoding:NSUTF8StringEncoding];
    if(!cleanData.length){if(error)*error=firstError;return nil;}
    return [NSJSONSerialization JSONObjectWithData:cleanData options:NSJSONReadingFragmentsAllowed error:error];
}

static NSString *MediaTVBoxString(id value) {
    if([value isKindOfClass:NSString.class])return value;
    if([value isKindOfClass:NSNumber.class])return [value stringValue];
    return @"";
}
static NSInteger MediaTVBoxInteger(id value) {
    if([value isKindOfClass:NSNumber.class]||[value isKindOfClass:NSString.class])return [value integerValue];
    return 0;
}
static BOOL MediaTVBoxBool(id value) {
    if([value isKindOfClass:NSNumber.class]||[value isKindOfClass:NSString.class])return [value boolValue];
    return NO;
}
static NSDictionary *MediaTVBoxObject(id value) {return [value isKindOfClass:NSDictionary.class]?value:@{};}
static NSArray *MediaTVBoxArray(id value) {return [value isKindOfClass:NSArray.class]?value:@[];}
static NSString *MediaTVBoxFirstString(NSDictionary *row,NSArray<NSString *> *keys) {
    for(NSString *key in keys){NSString *value=MediaTVBoxString(row[key]);if(value.length)return value;}return @"";
}
static BOOL MediaTVBoxQueryNameLooksSigned(NSString *rawName) {
    NSString *name=rawName.lowercaseString?:@"";
    NSString *compact=[[name stringByReplacingOccurrencesOfString:@"_" withString:@""] stringByReplacingOccurrencesOfString:@"-" withString:@""];
    if([name hasPrefix:@"x-amz-"]||[name hasPrefix:@"x-oss-"])return YES;
    for(NSString *marker in @[@"token",@"sign",@"auth",@"ticket",@"secret",@"credential",@"policy",@"expires",@"expire",@"deadline",@"hdnea"])
        if([compact containsString:marker])return YES;
    return [compact hasSuffix:@"key"]||[@[@"key",@"keyid",@"apikey",@"hash",@"st",@"e"] containsObject:compact];
}
static BOOL MediaTVBoxURLHasSignedQuery(NSString *value) {
    NSURLComponents *parts=[NSURLComponents componentsWithString:value?:@""];
    for(NSURLQueryItem *item in parts.queryItems?:@[])if(MediaTVBoxQueryNameLooksSigned(item.name))return YES;
    return NO;
}
static BOOL MediaTVBoxURLLooksLikeWebPage(NSString *value) {
    NSURLComponents *parts=[NSURLComponents componentsWithString:value?:@""];NSString *path=parts.percentEncodedPath?:parts.path?:@"";NSString *lastComponent=path.lastPathComponent?:@"";NSString *extension=lastComponent.pathExtension.lowercaseString?:@"";
    static NSSet<NSString *> *webExtensions;static dispatch_once_t once;dispatch_once(&once,^{webExtensions=[NSSet setWithArray:@[@"html",@"htm",@"xhtml",@"php",@"asp",@"aspx",@"jsp",@"shtml"]];});
    if([webExtensions containsObject:extension])return YES;
    if(MediaPlaybackResultSupportsNativePlayback(@{@"url":value?:@""}))return NO;
    for(NSURLQueryItem *item in parts.queryItems?:@[])if(MediaTVBoxQueryNameLooksSigned(item.name))return NO;
    // Retain the legacy web handoff for unknown URLs without signed-media hints.
    return YES;
}
static BOOL MediaTVBoxHeaderAllowed(NSString *name,NSString *value) {
    if(!name.length||name.length>128||value.length>4096)return NO;
    NSCharacterSet *controls=NSCharacterSet.controlCharacterSet;
    if([name rangeOfCharacterFromSet:controls].location!=NSNotFound||[value rangeOfCharacterFromSet:controls].location!=NSNotFound)return NO;
    static NSSet<NSString *> *reserved;static dispatch_once_t once;dispatch_once(&once,^{reserved=[NSSet setWithArray:@[@"host",@"content-length",@"transfer-encoding",@"connection",@"proxy-authorization",@"proxy-authenticate"]];});
    return ![reserved containsObject:name.lowercaseString];
}
static BOOL MediaTVBoxHeaderIsSensitive(NSString *name) {
    if(!name.length)return NO;
    NSString *compact=[[[name lowercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@""] stringByReplacingOccurrencesOfString:@"_" withString:@""];
    for(NSString *marker in @[@"authorization",@"cookie",@"token",@"apikey",@"secret",@"password",@"credential",@"signature",@"sign",@"session"])if([compact containsString:marker])return YES;
    return [compact hasSuffix:@"key"];
}
static NSDictionary *MediaTVBoxPlaybackHeaders(NSDictionary *source,NSDictionary *response) {
    NSMutableDictionary *headers=[NSMutableDictionary dictionary];
    for(NSDictionary *input in @[([source[@"header"] isKindOfClass:NSDictionary.class]?source[@"header"]:@{}),
                                 ([response[@"header"] isKindOfClass:NSDictionary.class]?response[@"header"]:@{}),
                                 ([response[@"headers"] isKindOfClass:NSDictionary.class]?response[@"headers"]:@{})]) {
        NSUInteger count=0;for(id rawKey in input){if(count++>=24)break;id rawValue=input[rawKey];if(![rawKey isKindOfClass:NSString.class]||![rawValue isKindOfClass:NSString.class])continue;NSString *key=rawKey,*value=rawValue;if(!MediaTVBoxHeaderAllowed(key,value))continue;headers[key]=value;}
    }
    id serialized=response[@"header"]?:response[@"headers"];
    if([serialized isKindOfClass:NSString.class]&&[serialized length]<=65536){
        NSString *text=serialized;NSData *data=[text dataUsingEncoding:NSUTF8StringEncoding];id decoded=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
        if([decoded isKindOfClass:NSDictionary.class]){NSUInteger count=0;for(id rawKey in decoded){if(count++>=24)break;id rawValue=decoded[rawKey];if(![rawKey isKindOfClass:NSString.class]||![rawValue isKindOfClass:NSString.class])continue;NSString *key=rawKey,*value=rawValue;if(MediaTVBoxHeaderAllowed(key,value))headers[key]=value;}}
        else {NSCharacterSet *separators=[NSCharacterSet characterSetWithCharactersInString:@"\r\n#"];NSUInteger count=0;for(NSString *part in [text componentsSeparatedByCharactersInSet:separators]){if(count++>=24)break;NSRange split=[part rangeOfString:@"$"];if(split.location==NSNotFound)split=[part rangeOfString:@":"];if(split.location==NSNotFound)continue;NSString *key=[[part substringToIndex:split.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet],*value=[[part substringFromIndex:NSMaxRange(split)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(MediaTVBoxHeaderAllowed(key,value))headers[key]=value;}}
    }
    NSString *ua=MediaTVBoxFirstString(response,@[@"UA",@"ua"]);if(ua.length&&MediaTVBoxHeaderAllowed(@"User-Agent",ua))headers[@"User-Agent"]=ua;
    return headers;
}
static NSString *MediaTVBoxResolvedPoster(NSString *value,NSDictionary *source);
static NSSet<NSString *> *MediaTVBoxReservedFilterKeys(void) {
    static NSSet<NSString *> *keys;static dispatch_once_t once;dispatch_once(&once,^{keys=[NSSet setWithArray:@[@"ac",@"t",@"pg",@"ids",@"play",@"flag",@"wd",@"quick",@"filter",@"extend",@"token",@"api_key",@"apikey"]];});return keys;
}
static NSDictionary *MediaTVBoxItem(id value,NSDictionary *source) {
    NSDictionary *row=MediaTVBoxObject(value);NSString *identifier=MediaTVBoxFirstString(row,@[@"vod_id",@"id",@"idStr",@"key"]);
    NSString *name=MediaTVBoxFirstString(row,@[@"vod_name",@"name",@"title",@"vod_title"]);
    if(!identifier.length||!name.length)return nil;
    NSMutableDictionary *item=[@{@"id":identifier,@"name":name} mutableCopy];
    NSDictionary *mapping=@{@"poster":@[@"vod_pic",@"pic",@"poster",@"cover"],@"remarks":@[@"vod_remarks",@"remarks",@"note"],@"year":@[@"vod_year",@"year"],@"area":@[@"vod_area",@"area"],@"lang":@[@"vod_lang",@"lang"],@"type":@[@"type_name",@"vod_class",@"type"],@"actor":@[@"vod_actor",@"actor"],@"director":@[@"vod_director",@"director"],@"description":@[@"vod_content",@"content",@"description"]};
    [mapping enumerateKeysAndObjectsUsingBlock:^(NSString *key,NSArray *aliases,BOOL *stop){NSString *text=MediaTVBoxFirstString(row,aliases);if(text.length)item[key]=[key isEqual:@"poster"]?MediaTVBoxResolvedPoster(text,source):text;}];
    return item;
}
static NSString *MediaTVBoxResolvedPoster(NSString *value,NSDictionary *source) {
    if(!value.length||value.length>8192)return @"";NSURLComponents *candidate=[NSURLComponents componentsWithString:value];
    if([@[@"http",@"https"] containsObject:candidate.scheme.lowercaseString]&&candidate.host.length&&!candidate.user.length&&!candidate.password.length)return value;
    NSURLComponents *api=[NSURLComponents componentsWithString:MediaTVBoxString(source[@"api"])];if(!api.host.length||![@[@"http",@"https"] containsObject:api.scheme.lowercaseString])return value;
    NSURL *base=api.URL;if(![api.path hasSuffix:@"/"])base=[base URLByDeletingLastPathComponent];NSURL *resolved=[NSURL URLWithString:value relativeToURL:base].absoluteURL;NSURLComponents *parts=[NSURLComponents componentsWithURL:resolved resolvingAgainstBaseURL:NO];
    if(![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]||!parts.host.length||parts.user.length||parts.password.length||resolved.absoluteString.length>8192)return value;return resolved.absoluteString;
}
static BOOL MediaTVBoxEpisodeAddressIsRelativeURL(NSString *value) {
    if(!value.length)return NO;
    NSString *lower=value.lowercaseString;
    if([lower hasPrefix:@"/"]||[lower hasPrefix:@"./"]||[lower hasPrefix:@"../"]||[lower hasPrefix:@"//"])return YES;
    NSString *extension=[NSURL URLWithString:value].pathExtension.lowercaseString;
    static NSSet<NSString *> *extensions;static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{extensions=[NSSet setWithArray:@[@"m3u8",@"mp4",@"m4v",@"mov",@"ts",@"flv",@"mpd",@"mp3",@"m4a"]];});
    return [extensions containsObject:extension];
}
static NSArray<NSDictionary *> *MediaTVBoxCategories(NSDictionary *root) {
    NSArray *raw=MediaTVBoxArray(root[@"class"]?:root[@"categories"]);
    NSMutableSet<NSString *> *parentIDs=[NSMutableSet set];
    for(id value in raw){
        NSDictionary *row=MediaTVBoxObject(value);
        NSString *pid=[MediaTVBoxFirstString(row,@[@"type_pid",@"pid",@"parent_id"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if(pid.length&&![pid isEqualToString:@"0"])[parentIDs addObject:pid];
    }
    NSMutableArray *categories=[NSMutableArray array];
    NSMutableArray *allCategories=[NSMutableArray array];
    for(id value in raw){
        NSDictionary *row=MediaTVBoxObject(value);
        NSString *identifier=[MediaTVBoxFirstString(row,@[@"type_id",@"id",@"tid"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *name=[MediaTVBoxFirstString(row,@[@"type_name",@"name",@"title"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if(!identifier.length||!name.length)continue;
        NSDictionary *entry=@{@"id":identifier,@"name":name};
        [allCategories addObject:entry];
        if(![parentIDs containsObject:identifier])[categories addObject:entry];
    }
    return categories.count?categories:allCategories;
}
static NSDictionary *MediaTVBoxFilters(NSDictionary *root) {
    id raw=root[@"filters"]?:root[@"filter"];
    if(![raw isKindOfClass:NSDictionary.class])return @{};
    NSMutableDictionary *result=[NSMutableDictionary dictionary];
    [(NSDictionary *)raw enumerateKeysAndObjectsUsingBlock:^(id category,id groups,BOOL *stop){
        if(![category isKindOfClass:NSString.class]||![(NSString *)category length]||![groups isKindOfClass:NSArray.class])return;
        NSMutableArray *clean=[NSMutableArray array];
        for(id candidate in groups){if(![candidate isKindOfClass:NSDictionary.class])continue;NSDictionary *group=candidate;NSString *key=MediaTVBoxFirstString(group,@[@"key",@"name"]),*name=MediaTVBoxFirstString(group,@[@"name",@"key"]);if(!key.length)continue;
            NSMutableArray *options=[NSMutableArray array];for(id rawOption in MediaTVBoxArray(group[@"value"]?:group[@"values"])){if(![rawOption isKindOfClass:NSDictionary.class])continue;NSDictionary *option=rawOption;id value=option[@"v"]?:option[@"value"];if(![value isKindOfClass:NSString.class]&&![value isKindOfClass:NSNumber.class])continue;NSString *title=MediaTVBoxFirstString(option,@[@"n",@"name"]);[options addObject:@{@"n":title.length?title:[value description],@"v":value}];}
            if(options.count)[clean addObject:@{@"key":key,@"name":name.length?name:key,@"value":options}];
        }
        if(clean.count)result[category]=clean;
    }];
    return result;
}
static NSArray<NSDictionary *> *MediaTVBoxEpisodes(NSString *playList,NSString *flag,NSDictionary *source) {
    NSMutableArray *episodes=[NSMutableArray array];NSUInteger index=0;
    NSCharacterSet *entrySeparators=[NSCharacterSet characterSetWithCharactersInString:@"#\r\n"];
    for(NSString *entry in [playList componentsSeparatedByCharactersInSet:entrySeparators]){if(!entry.length)continue;NSRange split=[entry rangeOfString:@"$"];NSString *name=nil,*address=nil;if(split.location==NSNotFound||[[entry substringToIndex:split.location] containsString:@"://"]){name=[NSString stringWithFormat:@"第 %lu 集",(unsigned long)index+1];address=entry;}else{name=[entry substringToIndex:split.location];address=[entry substringFromIndex:split.location+1];}
        name=[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];address=[address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        address=[address stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
        if([address hasPrefix:@"//"])address=[@"https:" stringByAppendingString:address];
        if(([address hasPrefix:@"http://"]||[address hasPrefix:@"https://"])&&[address containsString:@" "])address=[address stringByReplacingOccurrencesOfString:@" " withString:@"%20"];
        if(!address.length)continue;NSURLComponents *parts=[NSURLComponents componentsWithString:address];BOOL absoluteURL=[@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]&&parts.host.length;if(!absoluteURL&&MediaTVBoxEpisodeAddressIsRelativeURL(address))address=MediaTVBoxResolvedPoster(address,source);
        [episodes addObject:@{@"id":address,@"name":name.length?name:[NSString stringWithFormat:@"第 %lu 集",(unsigned long)index+1],@"lineId":flag?:@""}];index++;
    }
    return episodes;
}
static NSDictionary *MediaTVBoxDetail(NSDictionary *root,NSDictionary *arguments,NSDictionary *source) {
    id raw=MediaTVBoxArray(root[@"list"]).firstObject?:root[@"data"];
    // Some spiders return a single VOD directly or inside data.vod.
    NSDictionary *row=MediaTVBoxObject(raw);
    if(!row.count)row=root;
    if(!row[@"vod_play_url"]&&!row[@"play_url"]&&[row[@"vod"] isKindOfClass:NSDictionary.class])row=row[@"vod"];
    NSMutableDictionary *item=[(MediaTVBoxItem(row,source)?:@{@"name":@"影片详情"}) mutableCopy];if(![item[@"id"] length])item[@"id"]=MediaTVBoxString(arguments[@"id"]);
    NSString *playFrom=MediaTVBoxFirstString(row,@[@"vod_play_from",@"play_from"]),*playURL=MediaTVBoxFirstString(row,@[@"vod_play_url",@"play_url"]);
    NSArray *names=playFrom.length?[playFrom componentsSeparatedByString:@"$$$"]:@[];NSArray *groups=playURL.length?[playURL componentsSeparatedByString:@"$$$"]:@[];
    NSMutableArray *lines=[NSMutableArray array];for(NSUInteger i=0;i<groups.count;i++){NSString *flag=i<names.count?[names[i] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]:@"";if(!flag.length)flag=[NSString stringWithFormat:@"线路 %lu",(unsigned long)i+1];NSArray *episodes=MediaTVBoxEpisodes(groups[i],flag,source);if(!episodes.count)continue;[lines addObject:@{@"id":flag,@"name":flag,@"episodes":episodes}];}
    if(!lines.count){
        for(id value in MediaTVBoxArray(row[@"vod_play_list"])){
            NSDictionary *group=MediaTVBoxObject(value);
            NSString *flag=MediaTVBoxFirstString(group,@[@"flag",@"from",@"name"]);
            if(!flag.length)flag=MediaTVBoxFirstString(MediaTVBoxObject(group[@"player_info"]),@[@"from",@"show"]);
            if(!flag.length)continue;
            NSString *playlist=MediaTVBoxFirstString(group,@[@"url",@"play_url",@"vod_play_url"]);
            NSArray *episodes=MediaTVBoxEpisodes(playlist,flag,source);
            if(episodes.count)[lines addObject:@{@"id":flag,@"name":flag,@"episodes":episodes}];
        }
    }
    BOOL macCMS=[source[@"protocol"] isEqual:@"maccms-api"]||[source[@"protocol"] isEqual:@"jar-bridge"]||[source[@"_jarBridge"] boolValue];
    BOOL directType1=[source[@"tvboxType"] integerValue]==1&&!MediaTVBoxString(source[@"playUrl"]).length;
    if((macCMS||directType1)&&lines.count>1){
        NSMutableArray *nativeLines=[NSMutableArray array],*webLines=[NSMutableArray array];
        for(NSDictionary *line in lines){
            NSString *flagName=[line[@"name"] isKindOfClass:NSString.class]?[line[@"name"] lowercaseString]:@"";
            NSString *firstEpID=[line[@"episodes"] count]?MediaTVBoxString(line[@"episodes"][0][@"id"]):@"";
            NSString *lowFirstEp=firstEpID.lowercaseString;
            BOOL isDeadLiangzi=[lowFirstEp containsString:@"lzcdn"]||[lowFirstEp containsString:@"lzfile"]||[lowFirstEp containsString:@"lfthirtytwo"];
            BOOL isNative=!isDeadLiangzi&&([flagName containsString:@"m3u8"]||[flagName containsString:@"mp4"]||(firstEpID.length&&!MediaTVBoxURLLooksLikeWebPage(firstEpID)));
            if(isNative)[nativeLines addObject:line];else[webLines addObject:line];
        }
        if(nativeLines.count&&webLines.count){[nativeLines addObjectsFromArray:webLines];lines=nativeLines;}
    }
    NSMutableDictionary *detail=[item mutableCopy];detail[@"lines"]=lines;NSString *banner=MediaTVBoxFirstString(row,@[@"vod_pic_slide",@"banner"]);if(banner.length)detail[@"banner"]=banner;return detail;
}
static NSString *MediaDoubanFilterValue(NSDictionary *filters,NSString *key,NSString *fallback) {
    id value=filters[key];if([value isKindOfClass:NSString.class]&&[(NSString *)value length])return value;if([value isKindOfClass:NSNumber.class])return [value description];return fallback?:@"";
}
static NSString *MediaDoubanTags(NSDictionary *filters) {
    NSMutableArray *values=[NSMutableArray array];for(id key in filters){if(![key isKindOfClass:NSString.class]||[key isEqual:@"sort"])continue;id value=filters[key];NSString *text=[value isKindOfClass:NSString.class]?value:([value isKindOfClass:NSNumber.class]?[value description]:@"");if(text.length)[values addObject:text];}return [values componentsJoinedByString:@","];
}
static NSURLRequest *MediaDoubanRequest(NSString *operation,NSDictionary *arguments,NSError **error) {
    NSString *path=@"";NSMutableDictionary<NSString *,NSString *> *query=[@{@"apikey":@"0ac44ae016490db2204ce0a042db2916",@"count":@"20"} mutableCopy];NSInteger page=MAX(1,MIN(100,[arguments[@"page"] integerValue]));query[@"start"]=[NSString stringWithFormat:@"%ld",(long)(page-1)*20];NSDictionary *filters=[arguments[@"filters"] isKindOfClass:NSDictionary.class]?arguments[@"filters"]:@{};
    if([operation isEqual:@"home"]){path=@"/api/v2/subject_collection/subject_real_time_hotest/items";}
    else if([operation isEqual:@"search"]){NSString *keyword=MediaTVBoxString(arguments[@"keyword"]);if(!keyword.length){if(error)*error=[NSError errorWithDomain:@"CCTVHostDouban" code:1 userInfo:@{NSLocalizedDescriptionKey:@"请输入搜索关键词"}];return nil;}path=@"/api/v2/search/subjects";query[@"q"]=keyword;}
    else if([operation isEqual:@"category"]){NSString *category=MediaTVBoxString(arguments[@"categoryId"]);NSString *collection=@"";
        if([category isEqual:@"tv_hot"]||[category isEqual:@"show_hot"]){collection=MediaDoubanFilterValue(filters,@"type",category);}
        else if([category isEqual:@"rank_list_movie"]){collection=MediaDoubanFilterValue(filters,@"榜单",@"movie_real_time_hotest");}
        else if([category isEqual:@"rank_list_tv"]){collection=MediaDoubanFilterValue(filters,@"榜单",@"tv_real_time_hotest");}
        if(collection.length){path=[NSString stringWithFormat:@"/api/v2/subject_collection/%@/items",collection];}
        else if([category isEqual:@"tv"]||[category isEqual:@"tv_hot"]){path=@"/api/v2/tv/recommend";query[@"sort"]=MediaDoubanFilterValue(filters,@"sort",@"T");NSString *tags=MediaDoubanTags(filters);if(tags.length)query[@"tags"]=tags;}
        else if([category isEqual:@"hot_gaia"]){path=@"/api/v2/movie/hot_gaia";query[@"sort"]=MediaDoubanFilterValue(filters,@"sort",@"recommend");NSString *area=MediaDoubanFilterValue(filters,@"area",@"全部");query[@"area"]=area;NSString *tags=MediaDoubanTags(filters);if(tags.length)query[@"tags"]=tags;}
        else {path=@"/api/v2/movie/recommend";query[@"sort"]=MediaDoubanFilterValue(filters,@"sort",@"T");NSString *tags=MediaDoubanTags(filters);if(tags.length)query[@"tags"]=tags;}
    }else{if(error)*error=[NSError errorWithDomain:@"CCTVHostDouban" code:2 userInfo:@{NSLocalizedDescriptionKey:@"豆瓣索引只提供首页、分类和搜索，不提供独立播放地址"}];return nil;}
    NSURLComponents *parts=[NSURLComponents componentsWithString:[@"https://frodo.douban.com" stringByAppendingString:path]];NSMutableArray *items=[NSMutableArray array];for(NSString *key in [query.allKeys sortedArrayUsingSelector:@selector(compare:)])[items addObject:[NSURLQueryItem queryItemWithName:key value:query[key]?:@""]];parts.queryItems=items;NSURL *url=parts.URL;if(!url||url.absoluteString.length>8192){if(error)*error=[NSError errorWithDomain:@"CCTVHostDouban" code:3 userInfo:@{NSLocalizedDescriptionKey:@"豆瓣索引请求地址无效"}];return nil;}
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];request.HTTPMethod=@"GET";[request setValue:@"application/json, */*" forHTTPHeaderField:@"Accept"];[request setValue:@"https://servicewechat.com/wx2f9b06c1de1ccfca/84/page-frame.html" forHTTPHeaderField:@"Referer"];[request setValue:@"Mozilla/5.0 (Windows NT 6.1; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/53.0.2785.143 Safari/537.36 MicroMessenger/7.0.9.501 NetType/WIFI MiniProgramEnv/Windows WindowsWechat" forHTTPHeaderField:@"User-Agent"];return request;
}
static NSArray<NSDictionary *> *MediaDoubanItems(id raw) {
    NSDictionary *root=MediaTVBoxObject(raw);id rows=root[@"subject_collection_items"]?:root[@"items"];if([rows isKindOfClass:NSDictionary.class])rows=rows[@"items"];if(![rows isKindOfClass:NSArray.class]&&[root[@"subjects"] isKindOfClass:NSDictionary.class])rows=root[@"subjects"][@"items"];NSMutableArray *items=[NSMutableArray array];if(![rows isKindOfClass:NSArray.class])return items;
    for(id value in (NSArray *)rows){NSDictionary *outer=MediaTVBoxObject(value);if([outer[@"target_type"] isKindOfClass:NSString.class]&&[outer[@"target_type"] isEqual:@"chart"])continue;NSDictionary *row=[outer[@"target"] isKindOfClass:NSDictionary.class]?outer[@"target"]:outer;NSString *title=MediaTVBoxFirstString(row,@[@"title",@"name"]);if(!title.length)continue;NSDictionary *pic=MediaTVBoxObject(row[@"pic"]);NSString *poster=MediaTVBoxFirstString(pic,@[@"normal",@"large"]);if(!poster.length)poster=MediaTVBoxFirstString(row,@[@"cover_url",@"cover"]);NSDictionary *rating=MediaTVBoxObject(row[@"rating"]);NSString *subtitle=MediaTVBoxFirstString(row,@[@"card_subtitle",@"abstract",@"description"]);NSString *score=MediaTVBoxFirstString(rating,@[@"value"]);if(!subtitle.length&&score.length)subtitle=[NSString stringWithFormat:@"评分 %@",score];NSMutableDictionary *normalized=[@{@"vod_id":[NSString stringWithFormat:@"msearch:###%@###%@",title,poster],@"vod_name":title,@"vod_pic":poster?:@"",@"vod_remarks":subtitle?:@"",@"vod_content":MediaTVBoxFirstString(row,@[@"abstract",@"description"])?:@""} mutableCopy];NSString *year=MediaTVBoxString(row[@"year"]);if(year.length)normalized[@"vod_year"]=year;NSDictionary *item=MediaTVBoxItem(normalized,@{});if(item)[items addObject:item];}
    return items;
}
static id MediaDoubanNormalize(NSString *operation,NSDictionary *arguments,id raw) {
    if([operation isEqual:@"capabilities"])return @{@"engine":@"Douban metadata index (native iOS adapter)",@"protocol":@"douban-index",@"capabilities":@[@"home",@"category",@"search"]};
    if([operation isEqual:@"providers"])return @[];
    if([operation isEqual:@"detail"]||[operation isEqual:@"play"])return @{@"error":@"此豆瓣源只提供片名索引，请使用“跨来源搜索”在已导入点播源中查找可播放线路"};
    NSDictionary *root=MediaTVBoxObject(raw);NSArray *items=MediaDoubanItems(root);NSInteger page=MAX(1,[arguments[@"page"] integerValue]);NSDictionary *subjects=MediaTVBoxObject(root[@"subjects"]);id totalValue=root[@"total"]?:root[@"count"]?:subjects[@"total"];NSInteger total=[totalValue respondsToSelector:@selector(integerValue)]?[totalValue integerValue]:0;NSInteger pageCount=total>0?(total+19)/20:page+(items.count>=20?1:0);NSMutableDictionary *result=[@{@"items":items,@"page":@(page),@"pageCount":@(MAX(page,pageCount)),@"hasMore":@(page<pageCount)} mutableCopy];
    if([operation isEqual:@"home"]){result[@"categories"]=@[@{@"id":@"hot_gaia",@"name":@"热门电影"},@{@"id":@"tv_hot",@"name":@"热播剧集"},@{@"id":@"show_hot",@"name":@"热播综艺"},@{@"id":@"movie",@"name":@"电影筛选"},@{@"id":@"tv",@"name":@"电视筛选"},@{@"id":@"rank_list_movie",@"name":@"电影榜单"},@{@"id":@"rank_list_tv",@"name":@"电视剧榜单"}];result[@"filters"]=@{};}
    return result;
}
static id MediaJARBridgeNormalize(NSString *operation,NSDictionary *arguments,NSDictionary *source,id raw);
static id MediaTVBoxNormalize(NSString *operation,NSDictionary *arguments,NSDictionary *source,id raw) {
    if([source[@"protocol"] isEqual:@"douban-index"])return MediaDoubanNormalize(operation,arguments?:@{},raw);
    if([source[@"protocol"] isEqual:@"jar-bridge"])return MediaJARBridgeNormalize(operation,arguments?:@{},source,raw);
    NSDictionary *root=MediaTVBoxObject(raw);if([root[@"data"] isKindOfClass:NSDictionary.class]&&![root[@"list"] isKindOfClass:NSArray.class])root=root[@"data"];
    if([root[@"list"] isKindOfClass:NSDictionary.class]){NSMutableDictionary *copy=[root mutableCopy];copy[@"list"]=@[root[@"list"]];root=copy;}
    if(![root[@"list"] isKindOfClass:NSArray.class]&&[root[@"data"] isKindOfClass:NSArray.class]){NSMutableDictionary *copy=[root mutableCopy];copy[@"list"]=root[@"data"];root=copy;}
    if([root[@"class"] isKindOfClass:NSDictionary.class]){NSMutableDictionary *copy=[root mutableCopy];copy[@"class"]=@[root[@"class"]];root=copy;}
    // T05/M05：原生 TVBox 也一样——分类/搜索没有 list、首页既无 list 也无 class
    // 时，不把缺失归一化为空列表，而是返回可识别的错误，让上层按"格式不完整"处理。
    if(![source[@"protocol"] isEqual:@"maccms-api"]&&([operation isEqual:@"category"]||[operation isEqual:@"search"])&&![root[@"list"] isKindOfClass:NSArray.class])return @{@"error":@"TVBox 接口已返回，但没有识别到 list 数据"};
    if(![source[@"protocol"] isEqual:@"maccms-api"]&&[operation isEqual:@"home"]&&![root[@"list"] isKindOfClass:NSArray.class]&&![root[@"class"] isKindOfClass:NSArray.class])return @{@"error":@"TVBox 接口已返回，但没有识别到 list 或 class 数据"};
    BOOL macCMS=[source[@"protocol"] isEqual:@"maccms-api"];
    if(macCMS&&[@[@"home",@"category",@"search",@"detail"] containsObject:operation]&&![root[@"list"] isKindOfClass:NSArray.class]&&![root[@"class"] isKindOfClass:NSArray.class]){NSString *message=MediaTVBoxFirstString(root,@[@"msg",@"message",@"errMsg"]);return @{@"error":message.length?message:@"MacCMS JSON 已返回，但没有识别到 list 或 class 数据"};}
    if([operation isEqual:@"capabilities"])return @{@"engine":macCMS?@"MacCMS JSON/XML API":@"TVBox JSON API",@"protocol":source[@"protocol"]?:@"tvbox-api",@"capabilities":@[@"home",@"category",@"search",@"detail",@"play"]};
    if([operation isEqual:@"providers"])return @[@{@"id":@"",@"name":source[@"name"]?: (macCMS?@"MacCMS 站点":@"TVBox 站点")}];
    if([operation isEqual:@"home"]){NSMutableArray *items=[NSMutableArray array];for(id row in MediaTVBoxArray(root[@"list"])) {NSDictionary *item=MediaTVBoxItem(row,source);if(item)[items addObject:item];}NSInteger pageCount=MediaTVBoxInteger(root[@"pagecount"]);if(pageCount<1)pageCount=MediaTVBoxInteger(root[@"pageCount"]);NSInteger page=MAX(1,MediaTVBoxInteger(root[@"page"]));return @{@"categories":MediaTVBoxCategories(root),@"items":items,@"filters":MediaTVBoxFilters(root),@"hasMore":@(pageCount>page),@"page":@(page),@"pageCount":@(pageCount)};}
    if([operation isEqual:@"category"]||[operation isEqual:@"search"]){NSMutableArray *items=[NSMutableArray array];for(id row in MediaTVBoxArray(root[@"list"])) {NSDictionary *item=MediaTVBoxItem(row,source);if(item)[items addObject:item];}NSInteger page=MAX(1,MediaTVBoxInteger(arguments[@"page"]));NSInteger pageCount=MediaTVBoxInteger(root[@"pagecount"]);if(pageCount<1)pageCount=MediaTVBoxInteger(root[@"pageCount"]);if(pageCount<1){NSInteger total=MediaTVBoxInteger(root[@"total"]),limit=MediaTVBoxInteger(root[@"limit"]);if(total>0&&limit>0)pageCount=(total+limit-1)/limit;}if(pageCount<1)pageCount=page;return @{@"items":items,@"hasMore":@(page<pageCount),@"page":@(page),@"pageCount":@(pageCount)};}
    if([operation isEqual:@"detail"])return MediaTVBoxDetail(root,arguments,source);
    if([operation isEqual:@"play"]){
        NSDictionary *headers=MediaTVBoxPlaybackHeaders(source,root);
        if(macCMS){NSString *url=MediaTVBoxString(arguments[@"id"]);if(!url.length)return @{@"error":@"MacCMS 分集没有播放地址"};BOOL webPage=MediaTVBoxURLLooksLikeWebPage(url);NSMutableDictionary *result=[@{@"url":url,@"originalURL":url,@"parse":@(webPage),@"jx":@0,@"headers":headers} mutableCopy];for(NSString *key in @[@"format",@"contentType",@"mimeType",@"mediaType"])if([root[key] isKindOfClass:NSString.class])result[key]=root[key];NSString *extension=[NSURL URLWithString:url].pathExtension.lowercaseString?:@"";BOOL explicitWebPage=[@[@"html",@"htm",@"xhtml",@"php",@"asp",@"aspx",@"jsp",@"shtml"] containsObject:extension];BOOL cicada=MediaPlaybackResultSupportsCicada(result);if(!explicitWebPage&&MediaPlaybackResultSupportsNativePlayback(result))webPage=NO;BOOL native=!webPage&&(MediaPlaybackResultSupportsNativePlayback(result)||MediaTVBoxURLHasSignedQuery(url));if(cicada)result[@"playbackEngine"]=@"cicada";else if(native)result[@"playbackEngine"]=@"avplayer";result[@"parse"]=@(webPage);result[@"nativePlayable"]=@(native);result[@"directMedia"]=@(!webPage&&MediaPlaybackResultIsDirectMedia(result));result[@"requiresWebPlayback"]=@(webPage||!native);return result;}
        if([source[@"tvboxType"] integerValue]==1||(source[@"tvboxType"]!=nil&&[source[@"tvboxType"] integerValue]==0)){NSString *url=MediaTVBoxString(arguments[@"id"]);NSString *prefix=MediaTVBoxString(source[@"playUrl"]);if(!url.length)return @{@"error":@"TVBox type 1 没有返回分集地址"};NSMutableDictionary *result=[@{@"url":[prefix stringByAppendingString:url],@"parse":@(prefix.length>0),@"headers":headers} mutableCopy];BOOL cicada=MediaPlaybackResultSupportsCicada(result),native=MediaPlaybackResultSupportsNativePlayback(result);if(cicada)result[@"playbackEngine"]=@"cicada";else if(native)result[@"playbackEngine"]=@"avplayer";result[@"nativePlayable"]=@(native);result[@"directMedia"]=@(MediaPlaybackResultIsDirectMedia(result));result[@"requiresWebPlayback"]=@(prefix.length>0&&!native);return result;}
        id rawURL=root[@"url"];NSString *prefix=MediaTVBoxFirstString(root,@[@"playUrl"]);
        NSMutableArray<NSDictionary *> *alternates=[NSMutableArray array];NSString *url=@"";
        if([rawURL isKindOfClass:NSString.class]){url=[prefix stringByAppendingString:[rawURL stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]];}
        else if([rawURL isKindOfClass:NSArray.class]){NSArray *values=rawURL;
            if(values.count&&[values.firstObject isKindOfClass:NSDictionary.class]){
                NSUInteger count=MIN(values.count,32);for(NSUInteger index=0;index<count;index++){NSDictionary *choice=MediaTVBoxObject(values[index]);NSString *name=MediaTVBoxFirstString(choice,@[@"name",@"n",@"quality"]),*address=MediaTVBoxFirstString(choice,@[@"url",@"value",@"v"]);address=[address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(!address.length)continue;NSMutableDictionary *alternate=[@{@"name":name.length?name:[NSString stringWithFormat:@"清晰度 %lu",(unsigned long)index+1],@"url":[prefix stringByAppendingString:address]} mutableCopy];NSMutableDictionary *choiceHeaders=[headers mutableCopy];[choiceHeaders addEntriesFromDictionary:MediaTVBoxPlaybackHeaders(@{},choice)];if(choiceHeaders.count)alternate[@"headers"]=choiceHeaders;[alternates addObject:alternate];}
            }else{NSUInteger count=MIN(values.count-(values.count%2),32);for(NSUInteger index=0;index<count;index+=2){NSString *name=MediaTVBoxString(values[index]),*address=MediaTVBoxString(values[index+1]);address=[address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(!address.length)continue;NSMutableDictionary *alternate=[@{@"name":name.length?name:[NSString stringWithFormat:@"清晰度 %lu",(unsigned long)(index/2+1)],@"url":[prefix stringByAppendingString:address]} mutableCopy];if(headers.count)alternate[@"headers"]=headers;[alternates addObject:alternate];}}
            url=alternates.firstObject[@"url"]?:@"";}
        if(!url.length){NSString *message=MediaTVBoxFirstString(root,@[@"msg",@"message",@"errMsg"]);return @{ @"error":message.length?message:@"TVBox API 没有返回播放地址" };}
        NSInteger parse=[root[@"parse"] respondsToSelector:@selector(integerValue)]?[root[@"parse"] integerValue]:0,jx=[root[@"jx"] respondsToSelector:@selector(integerValue)]?[root[@"jx"] integerValue]:0;
        NSMutableDictionary *result=[@{@"url":url,@"parse":@(parse),@"jx":@(jx),@"playUrl":prefix,@"headers":headers} mutableCopy];for(NSString *key in @[@"format",@"contentType",@"mimeType",@"mediaType"])if([root[key] isKindOfClass:NSString.class])result[key]=root[key];BOOL cicada=MediaPlaybackResultSupportsCicada(result),native=MediaPlaybackResultSupportsNativePlayback(result);if(cicada)result[@"playbackEngine"]=@"cicada";else if(native)result[@"playbackEngine"]=@"avplayer";result[@"nativePlayable"]=@(native);result[@"directMedia"]=@(MediaPlaybackResultIsDirectMedia(result));result[@"requiresWebPlayback"]=@((parse>0||jx>0||prefix.length>0)&&!native);if(alternates.count>1)result[@"alternates"]=alternates;
        return result;
    }
    return root;
}

static NSString *MediaParserEncodeValue(NSString *value) {
    NSCharacterSet *allowed=[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed]?:@"";
}
static NSString *MediaParserRequestURL(NSDictionary *parser,NSString *mediaURL) {
    NSString *template=[parser[@"url"] isKindOfClass:NSString.class]?parser[@"url"]:@"";
    if(!template.length||template.length>8192||!mediaURL.length||mediaURL.length>8192)return @"";
    NSString *encoded=MediaParserEncodeValue(mediaURL),*result=template;BOOL replaced=NO;
    for(NSString *placeholder in @[@"{url}",@"$url",@"%s"]){if([result containsString:placeholder]){result=[result stringByReplacingOccurrencesOfString:placeholder withString:encoded];replaced=YES;}}
    if(!replaced){
        NSURLComponents *base=[NSURLComponents componentsWithString:result];BOOL filled=NO;NSMutableArray *items=[NSMutableArray array];
        for(NSURLQueryItem *item in base.queryItems?:@[]){if(!filled&&([item.name caseInsensitiveCompare:@"url"]==NSOrderedSame||[item.name caseInsensitiveCompare:@"v"]==NSOrderedSame||[item.name caseInsensitiveCompare:@"target"]==NSOrderedSame||[item.name caseInsensitiveCompare:@"link"]==NSOrderedSame)&&(!item.value.length||[item.value isEqual:@"{url}"]||[item.value isEqual:@"$url"])){[items addObject:[NSURLQueryItem queryItemWithName:item.name value:mediaURL]];filled=YES;}else[items addObject:item];}
        if(!filled)[items addObject:[NSURLQueryItem queryItemWithName:@"url" value:mediaURL]];base.queryItems=items;result=base.URL.absoluteString?:@"";
    }
    NSURLComponents *parts=[NSURLComponents componentsWithString:result];
    if(!parts||![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]||!parts.host.length||parts.user.length||parts.password.length||result.length>16384)return @"";
    return parts.URL.absoluteString?:@"";
}
static NSDictionary *MediaParserObjectWithURL(id value,NSUInteger depth) {
    if(depth>6)return nil;
    if([value isKindOfClass:NSString.class]){
        NSString *candidate=[[[(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"] stringByReplacingOccurrencesOfString:@"\\u002f" withString:@"/"];
        if(([candidate hasPrefix:@"aHR0cHM6Ly"]||[candidate hasPrefix:@"aHR0cDovL"])&&candidate.length>=16&&candidate.length<=4096){
            NSData *b64=[[NSData alloc] initWithBase64EncodedString:candidate options:NSDataBase64DecodingIgnoreUnknownCharacters];
            NSString *dec=b64?[[NSString alloc] initWithData:b64 encoding:NSUTF8StringEncoding]:nil;
            if([dec hasPrefix:@"http://"]||[dec hasPrefix:@"https://"])candidate=dec;
        }
        NSURLComponents *parts=[NSURLComponents componentsWithString:candidate];
        if([@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]&&parts.host.length&&!parts.user.length&&!parts.password.length)return @{ @"url":candidate };
        if([candidate containsString:@"player_aaaa"]){
            static NSRegularExpression *paRegex;static dispatch_once_t paOnce;
            dispatch_once(&paOnce,^{paRegex=[NSRegularExpression regularExpressionWithPattern:@"player_aaaa\\s*=\\s*(\\{[^\\n;]+\\})" options:NSRegularExpressionCaseInsensitive error:NULL];});
            NSTextCheckingResult *paMatch=[paRegex firstMatchInString:candidate options:0 range:NSMakeRange(0,candidate.length)];
            if(paMatch&&paMatch.numberOfRanges>1){
                NSString *jsonStr=[candidate substringWithRange:[paMatch rangeAtIndex:1]];
                NSData *jData=[jsonStr dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *paObj=jData?[NSJSONSerialization JSONObjectWithData:jData options:0 error:NULL]:nil;
                if([paObj isKindOfClass:NSDictionary.class]&&[paObj[@"url"] isKindOfClass:NSString.class]){
                    NSString *paURL=paObj[@"url"];
                    NSInteger enc=[paObj[@"encrypt"] respondsToSelector:@selector(integerValue)]?[paObj[@"encrypt"] integerValue]:0;
                    if(enc==1)paURL=[paURL stringByRemovingPercentEncoding]?:paURL;
                    else if(enc==2){
                        NSData *b64=[[NSData alloc] initWithBase64EncodedString:paURL options:NSDataBase64DecodingIgnoreUnknownCharacters];
                        NSString *dec=b64?[[NSString alloc] initWithData:b64 encoding:NSUTF8StringEncoding]:nil;
                        if(dec.length)paURL=[dec stringByRemovingPercentEncoding]?:dec;
                    }
                    paURL=[paURL stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
                    NSURLComponents *paParts=[NSURLComponents componentsWithString:paURL];
                    if([@[@"http",@"https"] containsObject:paParts.scheme.lowercaseString]&&paParts.host.length)return @{@"url":paURL};
                }
            }
        }
        // A page may contain trailers, ads and recommendation videos. An
        // arbitrary first media-looking URL does not identify this episode.
        return nil;
    }
    if([value isKindOfClass:NSArray.class]){for(id child in value){NSDictionary *found=MediaParserObjectWithURL(child,depth+1);if(found)return found;}return nil;}
    if(![value isKindOfClass:NSDictionary.class])return nil;
    NSDictionary *dictionary=value;
    for(NSString *key in @[@"url",@"playUrl",@"playurl",@"videoUrl",@"video_url",@"mediaUrl",@"src",@"m3u8",@"link",@"stream",@"vurl",@"uri"]){
        id candidate=dictionary[key];
        if([candidate isKindOfClass:NSString.class]){
            NSDictionary *found=MediaParserObjectWithURL(candidate,depth+1);
            if(found){
                NSMutableDictionary *merged=[dictionary mutableCopy];
                [merged addEntriesFromDictionary:found];
                merged[@"url"]=found[@"url"];
                return merged;
            }
        }
    }
    for(NSString *key in @[@"data",@"result",@"payload",@"response",@"play",@"video",@"info",@"stream",@"body",@"content",@"item"]){
        NSDictionary *found=MediaParserObjectWithURL(dictionary[key],depth+1);
        if(found){
            NSMutableDictionary *merged=[dictionary mutableCopy];
            [merged addEntriesFromDictionary:found];
            merged[@"url"]=found[@"url"];
            return merged;
        }
    }
    return nil;
}
static BOOL MediaParserSameOrigin(NSURL *left,NSURL *right) {
    if(!left.host.length||!right.host.length||![left.scheme.lowercaseString isEqual:right.scheme.lowercaseString]||![left.host.lowercaseString isEqual:right.host.lowercaseString])return NO;
    NSNumber *leftPort=left.port?:([left.scheme.lowercaseString isEqual:@"https"]?@443:@80),*rightPort=right.port?:([right.scheme.lowercaseString isEqual:@"https"]?@443:@80);return [leftPort isEqual:rightPort];
}
static NSString *MediaParserKind(NSDictionary *parser) {
    id raw=parser[@"type"];NSString *type=[raw respondsToSelector:@selector(stringValue)]?[raw stringValue]:([raw isKindOfClass:NSString.class]?raw:@"0");type=type.lowercaseString;
    if([@[@"0",@"web",@"html"] containsObject:type])return @"web";
    if([@[@"1",@"2",@"3",@"json",@"api"] containsObject:type])return @"api";
    return @"unknown";
}
static BOOL MediaParserResponseIsDirectMedia(NSURLResponse *response) {
    NSString *mime=response.MIMEType.lowercaseString?:@"";NSRange separator=[mime rangeOfString:@";"];if(separator.location!=NSNotFound)mime=[mime substringToIndex:separator.location];
    NSURL *url=response.URL;NSString *extension=url.pathExtension.lowercaseString?:@"";
    BOOL mediaMIME=[mime hasPrefix:@"video/"]||[mime hasPrefix:@"audio/"]||[@[@"application/vnd.apple.mpegurl",@"application/x-mpegurl",@"audio/mpegurl",@"application/dash+xml"] containsObject:mime];
    BOOL mediaExtension=[@[@"m3u8",@"m3u",@"mp4",@"m4v",@"mov",@"m4a",@"mp3",@"aac",@"ts",@"mpd"] containsObject:extension];
    if([mime isEqualToString:@"application/dash+xml"])return YES;
    if([mime containsString:@"json"]||[mime containsString:@"html"]||[mime containsString:@"xml"])return NO;
    return mediaMIME||mediaExtension;
}
static BOOL MediaParserCandidateSupportsNativePlayer(NSString *address,NSDictionary *candidate) {
    NSString *format=[MediaTVBoxString(candidate[@"format"]?:candidate[@"type"]) lowercaseString];
    NSString *mime=[MediaTVBoxString(candidate[@"contentType"]?:candidate[@"content_type"]?:candidate[@"mimeType"]?:candidate[@"mime"]) lowercaseString];
    NSMutableDictionary *descriptor=[@{@"url":address?:@""} mutableCopy];
    if(format.length)descriptor[@"format"]=format;
    if(mime.length)descriptor[@"mimeType"]=mime;
    return MediaPlaybackResultSupportsNativePlayback(descriptor)||MediaTVBoxURLHasSignedQuery(address);
}
static id MediaParserExtractHeaderValue(NSDictionary *parser) {
    if(![parser isKindOfClass:NSDictionary.class])return nil;
    id direct=parser[@"header"]?:parser[@"headers"];
    if(direct)return direct;
    id ext=parser[@"ext"];
    if([ext isKindOfClass:NSDictionary.class]){
        return ((NSDictionary *)ext)[@"header"]?:((NSDictionary *)ext)[@"headers"];
    }
    return nil;
}
static NSDictionary *MediaParserCleanHeaders(id value,NSURL *mediaURL,NSURL *parserURL) {
    NSMutableDictionary *candidates=[NSMutableDictionary dictionary];
    if([value isKindOfClass:NSDictionary.class]){NSUInteger count=0;for(id rawName in (NSDictionary *)value){if(count++>=32||![rawName isKindOfClass:NSString.class]||![(NSString *)rawName length]||![value[rawName] isKindOfClass:NSString.class])continue;candidates[rawName]=value[rawName];}}
    else if([value isKindOfClass:NSString.class]&&[(NSString *)value length]<=65536){NSUInteger count=0;for(NSString *part in [(NSString *)value componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\r\n#"]]){if(count++>=32)break;NSRange separator=[part rangeOfString:@"$"];if(separator.location==NSNotFound)separator=[part rangeOfString:@":"];if(separator.location==NSNotFound||separator.location==0)continue;NSString *name=[[part substringToIndex:separator.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet],*headerValue=[[part substringFromIndex:NSMaxRange(separator)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(name.length)candidates[name]=headerValue;}}
    NSMutableDictionary *result=[NSMutableDictionary dictionary];for(NSString *name in candidates){NSString *headerValue=candidates[name];if(!MediaTVBoxHeaderAllowed(name,headerValue))continue;if(MediaTVBoxHeaderIsSensitive(name)&&!MediaParserSameOrigin(mediaURL,parserURL))continue;result[name]=headerValue;}
    return result.copy;
}

@interface MediaAPIRequestContext : NSObject
@property(nonatomic,strong) NSMutableData *data;
@property(nonatomic,strong) NSURLResponse *response;
@property(nonatomic,strong) NSError *failure;
@property(nonatomic) NSUInteger redirectCount;
@property(nonatomic) BOOL parserRequest;
@property(nonatomic,copy) NSString *parserDirectURL;
@property(nonatomic,copy) NSString *parserDirectMIME;
@property(nonatomic,copy) void (^processor)(NSData *,NSURLResponse *,NSError *);
@end
@implementation MediaAPIRequestContext @end

@interface MediaAPIClient () <NSURLSessionDataDelegate>
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSURLSession *playSession;
@property(nonatomic, strong) id<NSURLSessionDataDelegate> sessionDelegateProxy;
@property(nonatomic, strong) NSURLSessionDataTask *task;
@property(nonatomic,strong) NSOperationQueue *delegateQueue;
@property(nonatomic,strong) NSLock *contextLock;
// Task identifiers are unique only within a session. Browse and play sessions
// can both issue task 1; a late cancellation must not consume a newer context.
@property(nonatomic,strong) NSMapTable<NSURLSessionTask *,MediaAPIRequestContext *> *requestContexts;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) NSInteger port;
@property(nonatomic) NSTimeInterval requestTimeout;
@property(nonatomic, copy) NSString *activeRequestID;
@property(nonatomic, copy) NSString *activeCorrelationID;
@property(nonatomic, copy) NSString *activeOperation;
@property(nonatomic, copy) NSDictionary *tvboxSource;
@property(nonatomic,strong) MediaJARRequest *jarRequest;
@property(nonatomic,copy) NSString *parserCatalogID;
@property(nonatomic,copy) NSDictionary *parserFallbackResult;
@property(nonatomic,copy) NSDictionary *parserWebFallbackResult;
@property(nonatomic,copy) NSArray<NSDictionary *> *parserAPIEntries;
@property(nonatomic,copy) void (^parserCompletion)(id,NSError *);
@property(nonatomic,copy) NSString *parserCorrelationID;
@property(nonatomic,copy) NSString *selectedParserID;
@property(nonatomic) NSUInteger parserGeneration;
@property(nonatomic,strong) NSMutableArray<NSURLSessionDataTask *> *parserTasks;
@property(nonatomic) NSUInteger parserNextIndex;
@property(nonatomic) NSUInteger parserInFlightCount;
- (void)cancelWithReason:(NSString *)reason;
- (void)cancelActiveParserTasks;
- (void)completeResult:(id)result error:(NSError *)error operation:(NSString *)operation generation:(NSUInteger)generation correlationID:(NSString *)correlationID completion:(void (^)(id,NSError *))completion;
- (void)resolveParserResult:(NSDictionary *)result generation:(NSUInteger)generation correlationID:(NSString *)correlationID completion:(void (^)(id,NSError *))completion;
- (void)tryParserAtIndex:(NSUInteger)index;
- (void)launchNextParserTasks;
- (void)finishParserWithResult:(NSDictionary *)result;
- (NSUInteger)maximumResponseBytes;
- (BOOL)sameOrigin:(NSURL *)left as:(NSURL *)right;
- (BOOL)sameCredentialScope:(NSURL *)origin as:(NSURL *)target;
@end

@interface MediaAPISessionDelegateProxy : NSObject <NSURLSessionDataDelegate>
@property(nonatomic,weak) MediaAPIClient *target;
@property(nonatomic,strong) NSLock *poolLock;
@property(nonatomic,strong) NSMapTable<NSURLSessionTask *,MediaAPIClient *> *taskOwners;
@property(nonatomic,strong) NSMutableDictionary<NSNumber *,NSURLSession *> *pooledSessions;
@property(nonatomic,strong) NSOperationQueue *poolDelegateQueue;
+ (instancetype)sharedPool;
- (NSURLSession *)sessionForTimeout:(NSTimeInterval)timeout isPlay:(BOOL)isPlay;
- (void)registerTask:(NSURLSessionTask *)task owner:(MediaAPIClient *)owner;
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request timeout:(NSTimeInterval)timeout isPlay:(BOOL)isPlay owner:(MediaAPIClient *)owner;
- (void)unregisterTask:(NSURLSessionTask *)task;
- (void)evictSession:(NSURLSession *)session;
@end
@implementation MediaAPISessionDelegateProxy
+ (instancetype)sharedPool {
    static MediaAPISessionDelegateProxy *pool;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pool=[MediaAPISessionDelegateProxy new];
        pool.poolLock=[NSLock new];
        pool.taskOwners=[NSMapTable strongToWeakObjectsMapTable];
        pool.pooledSessions=[NSMutableDictionary dictionary];
        pool.poolDelegateQueue=[NSOperationQueue new];
        pool.poolDelegateQueue.name=@"com.cctvhost.media-api.pool";
        pool.poolDelegateQueue.maxConcurrentOperationCount=1;
    });
    return pool;
}
- (NSURLSession *)sessionForTimeout:(NSTimeInterval)timeout isPlay:(BOOL)isPlay {
    NSNumber *bucket=isPlay?@(-1):@((NSInteger)llround(MIN(40,MAX(5,timeout))));
    [self.poolLock lock];
    NSURLSession *existing=self.pooledSessions[bucket];
    if(!existing){
        NSURLSessionConfiguration *configuration=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        if(isPlay){
            configuration.timeoutIntervalForRequest=120;
            configuration.timeoutIntervalForResource=125;
        }else{
            NSTimeInterval clamped=MIN(40,MAX(5,timeout));
            configuration.timeoutIntervalForRequest=clamped;
            configuration.timeoutIntervalForResource=clamped+5;
        }
        configuration.URLCache=nil;
        configuration.HTTPMaximumConnectionsPerHost=6;configuration.HTTPShouldUsePipelining=YES;
        existing=[NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:self.poolDelegateQueue];
        self.pooledSessions[bucket]=existing;
    }
    [self.poolLock unlock];
    return existing;
}
- (void)registerTask:(NSURLSessionTask *)task owner:(MediaAPIClient *)owner {
    if(!task||!owner)return;
    [self.poolLock lock];
    [self.taskOwners setObject:owner forKey:task];
    [self.poolLock unlock];
}
- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request timeout:(NSTimeInterval)timeout isPlay:(BOOL)isPlay owner:(MediaAPIClient *)owner {
    NSURLSession *session=[self sessionForTimeout:timeout isPlay:isPlay];
    NSURLSessionDataTask *task=[session dataTaskWithRequest:request];
    [self registerTask:task owner:owner];
    return task;
}
- (void)unregisterTask:(NSURLSessionTask *)task {
    if(!task)return;
    [self.poolLock lock];
    [self.taskOwners removeObjectForKey:task];
    [self.poolLock unlock];
}
- (MediaAPIClient *)ownerForTask:(NSURLSessionTask *)task {
    if(self.target)return self.target;
    if(!task)return nil;
    [self.poolLock lock];
    MediaAPIClient *owner=[self.taskOwners objectForKey:task];
    [self.poolLock unlock];
    return owner;
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    MediaAPIClient *owner=[self ownerForTask:dataTask];
    if(!owner){completionHandler(NSURLSessionResponseCancel);return;}
    [owner URLSession:session dataTask:dataTask didReceiveResponse:response completionHandler:completionHandler];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    [[self ownerForTask:dataTask] URLSession:session dataTask:dataTask didReceiveData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    MediaAPIClient *owner=[self ownerForTask:task];
    if(!owner){completionHandler(nil);return;}
    [owner URLSession:session task:task willPerformHTTPRedirection:response newRequest:request completionHandler:completionHandler];
}
- (void)evictSession:(NSURLSession *)session {
    if(!session)return;
    [self.poolLock lock];
    NSMutableArray<NSNumber *> *deadKeys=[NSMutableArray array];
    for(NSNumber *key in self.pooledSessions){
        if(self.pooledSessions[key]==session)[deadKeys addObject:key];
    }
    for(NSNumber *key in deadKeys)[self.pooledSessions removeObjectForKey:key];
    [self.poolLock unlock];
}
- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error {
    (void)error;
    [self evictSession:session];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    MediaAPIClient *owner=[self ownerForTask:task];
    [self unregisterTask:task];
    [owner URLSession:session task:task didCompleteWithError:error];
}
@end

@implementation MediaAPIClient
@synthesize playTimeoutMilliseconds = _playTimeoutMilliseconds;
- (instancetype)initWithPort:(NSInteger)port {
    NSTimeInterval savedTimeout=[[NSUserDefaults standardUserDefaults] objectForKey:@"cctv.networkTimeout.v1"]?[[NSUserDefaults standardUserDefaults] doubleForKey:@"cctv.networkTimeout.v1"]:20;
    return [self initWithPort:port requestTimeout:savedTimeout];
}
- (instancetype)initWithPort:(NSInteger)port requestTimeout:(NSTimeInterval)requestTimeout {
    if((self=[super init])){
        _port=port;
        NSTimeInterval timeout=MIN(40,MAX(5,requestTimeout));
        _requestTimeout=timeout;
        _playTimeoutMilliseconds=15000;
        _delegateQueue=[NSOperationQueue new];_delegateQueue.name=@"com.cctvhost.media-api";_delegateQueue.maxConcurrentOperationCount=1;
        _contextLock=[NSLock new];_requestContexts=[NSMapTable strongToStrongObjectsMapTable];
        MediaAPISessionDelegateProxy *pool=[MediaAPISessionDelegateProxy sharedPool];
        _sessionDelegateProxy=pool;
        _session=[pool sessionForTimeout:timeout isPlay:NO];
    }
    return self;
}
- (instancetype)initWithPort:(NSInteger)port catalogID:(NSString *)catalogID {
    if((self=[self initWithPort:port]))_parserCatalogID=[catalogID copy];
    return self;
}
- (void)setPlayTimeoutMilliseconds:(NSInteger)playTimeoutMilliseconds {
    _playTimeoutMilliseconds=playTimeoutMilliseconds>0?MIN(120000,MAX(1000,playTimeoutMilliseconds)):15000;
}
- (NSURLSession *)sessionForOperation:(NSString *)operation {
    if(![operation isEqual:@"play"])return self.session;
    if(!self.playSession){
        self.playSession=[[MediaAPISessionDelegateProxy sharedPool] sessionForTimeout:120 isPlay:YES];
    }
    return self.playSession;
}
- (NSURLSessionDataTask *)dataTaskForOperation:(NSString *)operation request:(NSURLRequest *)request {
    MediaAPISessionDelegateProxy *pool=[MediaAPISessionDelegateProxy sharedPool];
    NSURLSession *session=[self sessionForOperation:operation];
    NSURLSessionDataTask *task=nil;
    @try {
        task=[session dataTaskWithRequest:request];
    } @catch (NSException *exception) {
        (void)exception;
        [pool evictSession:session];
        BOOL isPlay=[operation isEqual:@"play"];
        NSURLSession *fresh=[pool sessionForTimeout:isPlay?120:self.requestTimeout isPlay:isPlay];
        if(isPlay)self.playSession=fresh;else self.session=fresh;
        task=[fresh dataTaskWithRequest:request];
    }
    [pool registerTask:task owner:self];
    return task;
}
- (instancetype)initWithTVBoxSource:(NSDictionary *)source {
    // TVBox/MacCMS 也走网络超时偏好（默认 20 秒，夹取 5–40 秒），不再写死 20 秒。
    NSTimeInterval savedTimeout=[[NSUserDefaults standardUserDefaults] objectForKey:@"cctv.networkTimeout.v1"]?[[NSUserDefaults standardUserDefaults] doubleForKey:@"cctv.networkTimeout.v1"]:20;
    if((self=[self initWithPort:0 requestTimeout:savedTimeout])){_tvboxSource=[source copy];_parserCatalogID=[source[@"catalogID"] isKindOfClass:NSString.class]?source[@"catalogID"]:([source[@"tvboxCatalogID"] isKindOfClass:NSString.class]?source[@"tvboxCatalogID"]:@"");}
    return self;
}
- (NSUInteger)maximumResponseBytes {return self.tvboxSource?8*1024*1024:2*1024*1024;}
- (BOOL)sameOrigin:(NSURL *)left as:(NSURL *)right {
    if(!left||!right)return NO;
    NSURLComponents *a=[NSURLComponents componentsWithURL:left resolvingAgainstBaseURL:NO],*b=[NSURLComponents componentsWithURL:right resolvingAgainstBaseURL:NO];if(!a||!b||![a.scheme.lowercaseString isEqual:b.scheme.lowercaseString]||![a.host.lowercaseString isEqual:b.host.lowercaseString])return NO;
    NSNumber *aPort=a.port?:([a.scheme.lowercaseString isEqual:@"https"]?@443:@80),*bPort=b.port?:([b.scheme.lowercaseString isEqual:@"https"]?@443:@80);return [aPort isEqual:bPort];
}
- (BOOL)sameCredentialScope:(NSURL *)origin as:(NSURL *)target {
    if(!origin||!target)return NO;
    if([self sameOrigin:origin as:target])return YES;
    NSURLComponents *a=[NSURLComponents componentsWithURL:origin resolvingAgainstBaseURL:NO],*b=[NSURLComponents componentsWithURL:target resolvingAgainstBaseURL:NO];if(!a||!b||![a.scheme.lowercaseString isEqual:@"http"]||![b.scheme.lowercaseString isEqual:@"https"]||![a.host.lowercaseString isEqual:b.host.lowercaseString])return NO;
    NSNumber *aPort=a.port?:@80,*bPort=b.port?:@443;return [aPort isEqual:@80]&&[bPort isEqual:@443];
}
- (void)cancelActiveParserTasks {
    NSArray<NSURLSessionDataTask *> *tasks=[self.parserTasks copy];
    [self.parserTasks removeAllObjects];
    self.parserInFlightCount=0;
    if(tasks.count){
        [self.contextLock lock];
        for(NSURLSessionDataTask *t in tasks)[self.requestContexts removeObjectForKey:t];
        [self.contextLock unlock];
        MediaAPISessionDelegateProxy *pool=[MediaAPISessionDelegateProxy sharedPool];
        for(NSURLSessionDataTask *t in tasks){[pool unregisterTask:t];[t cancel];}
    }
}
- (void)cancelWithReason:(NSString *)reason {
    if(self.task && self.activeRequestID.length){
        NSMutableDictionary *fields=[@{@"request_id":self.activeRequestID,
                                        @"operation":self.activeOperation?:@"unknown",
                                        @"port":@(self.port),
                                        @"reason":reason?:@"caller_cancelled"} mutableCopy];
        if(self.activeCorrelationID.length)fields[@"correlation_id"]=self.activeCorrelationID;
        [RuntimeDiagnostics.shared recordEvent:@"media_api_cancelled" category:@"media_api" fields:fields];
    }
    [self.jarRequest cancel];self.jarRequest=nil;
    self.generation++;
    self.parserCompletion=nil;self.parserFallbackResult=nil;self.parserWebFallbackResult=nil;self.parserAPIEntries=nil;self.parserCorrelationID=nil;self.selectedParserID=nil;
    [self cancelActiveParserTasks];
    if(self.task){
        [self.contextLock lock];[self.requestContexts removeObjectForKey:self.task];[self.contextLock unlock];
        [[MediaAPISessionDelegateProxy sharedPool] unregisterTask:self.task];
    }
    [self.task cancel];
    self.task=nil;
    self.activeRequestID=nil;
    self.activeCorrelationID=nil;
    self.activeOperation=nil;
}
- (void)cancel { [self cancelWithReason:@"caller_cancelled"]; }
- (void)dealloc {
    [self.jarRequest cancel];
    [self cancelActiveParserTasks];
    if(self.task)[[MediaAPISessionDelegateProxy sharedPool] unregisterTask:self.task];
    [self.task cancel];
}
- (void)completeResult:(id)result error:(NSError *)error operation:(NSString *)operation generation:(NSUInteger)generation correlationID:(NSString *)correlationID completion:(void (^)(id,NSError *))completion {
    if(generation!=self.generation)return;
    NSDictionary *dictionary=[result isKindOfClass:NSDictionary.class]?result:nil;
    BOOL manualSelection=self.selectedParserID.length>0;
    NSString *playURL=[dictionary[@"originalURL"] isKindOfClass:NSString.class]?dictionary[@"originalURL"]:([dictionary[@"url"] isKindOfClass:NSString.class]?dictionary[@"url"]:@"");
    NSURLComponents *playComponents=[NSURLComponents componentsWithString:playURL];
    NSString *playHost=playComponents.host.lowercaseString?:@"";
    BOOL isFixtureWatchPage=[playURL.lowercaseString containsString:@"/fixture/"]||[playURL.lowercaseString containsString:@"fixture-"];
    BOOL officialWatchPage=[playComponents.scheme.lowercaseString isEqual:@"https"]&&
        [@[@"youku.com",@"www.youku.com",@"v.youku.com",@"m.youku.com",@"v.qq.com",@"m.v.qq.com"] containsObject:playHost]&&isFixtureWatchPage;
    BOOL asksForParser=[operation isEqual:@"play"]&&dictionary&&!officialWatchPage&&(manualSelection||MediaTVBoxBool(dictionary[@"requiresWebPlayback"])||MediaTVBoxBool(dictionary[@"webPlayback"])||MediaTVBoxBool(dictionary[@"parse"])||MediaTVBoxBool(dictionary[@"jx"]))&&!MediaPlaybackResultSupportsNativePlayback(dictionary);
    if(!error&&asksForParser){[self resolveParserResult:dictionary generation:generation correlationID:correlationID completion:completion];return;}
    if(completion)completion(result,error);
}
static BOOL MediaParserMatchesVIPPlatform(NSDictionary *parser, NSString *mediaURL) {
    NSString *low=mediaURL.lowercaseString?:@"";
    NSArray<NSString *> *targetFlags=nil;
    if([low containsString:@"youku.com"])targetFlags=@[@"youku",@"优酷"];
    else if([low containsString:@"qq.com"])targetFlags=@[@"qq",@"腾讯",@"qqlive"];
    else if([low containsString:@"iqiyi.com"]||[low containsString:@"qiyi.com"])targetFlags=@[@"qiyi",@"iqiyi",@"爱奇艺",@"奇艺"];
    else if([low containsString:@"mgtv.com"]||[low containsString:@"imgo.tv"])targetFlags=@[@"mgtv",@"imgo",@"芒果"];
    else if([low containsString:@"bilibili.com"])targetFlags=@[@"bilibili",@"bili",@"哔哩"];
    if(!targetFlags.count)return YES;
    NSDictionary *ext=[parser[@"ext"] isKindOfClass:NSDictionary.class]?parser[@"ext"]:nil;
    id rawFlags=ext[@"flag"]?:parser[@"flag"];
    NSMutableArray<NSString *> *declared=[NSMutableArray array];
    if([rawFlags isKindOfClass:NSArray.class]){for(id f in (NSArray *)rawFlags)if([f isKindOfClass:NSString.class])[declared addObject:[(NSString *)f lowercaseString]];}
    else if([rawFlags isKindOfClass:NSString.class]&&[(NSString *)rawFlags length]){for(NSString *f in [(NSString *)rawFlags componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@",;| "]])if(f.length)[declared addObject:f.lowercaseString];}
    if(!declared.count)return YES;
    for(NSString *tf in targetFlags){for(NSString *df in declared){if([df containsString:tf]||[tf containsString:df])return YES;}}
    return NO;
}
- (void)resolveParserResult:(NSDictionary *)result generation:(NSUInteger)generation correlationID:(NSString *)correlationID completion:(void (^)(id,NSError *))completion {
    NSString *mediaURL=[result[@"url"] isKindOfClass:NSString.class]?result[@"url"]:@"";
    NSURLComponents *mediaParts=[NSURLComponents componentsWithString:mediaURL];
    if(!mediaURL.length||mediaURL.length>8192||![@[@"http",@"https"] containsObject:mediaParts.scheme.lowercaseString]||!mediaParts.host.length||mediaParts.user.length||mediaParts.password.length){if(completion)completion(result,nil);return;}
    NSString *catalogID=self.parserCatalogID?:([self.tvboxSource[@"catalogID"] isKindOfClass:NSString.class]?self.tvboxSource[@"catalogID"]:([self.tvboxSource[@"tvboxCatalogID"] isKindOfClass:NSString.class]?self.tvboxSource[@"tvboxCatalogID"]:@""));
    catalogID=[catalogID stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    // An unscoped source must never inherit parser endpoints from whichever
    // TVBox collection happened to be imported most recently.
    if(!catalogID.length){if(completion)completion(result,nil);return;}
    NSArray<NSDictionary *> *available=[TVBoxCatalogStore playbackParsersForCatalogID:catalogID];NSMutableArray *apiParsers=[NSMutableArray array],*fallbackAPIParsers=[NSMutableArray array];NSDictionary *webParser=nil,*selectedParser=nil;
    for(NSDictionary *parser in available){
        if(self.selectedParserID.length&&[parser[@"id"] isEqual:self.selectedParserID])selectedParser=parser;
        if(!self.selectedParserID.length&&[MediaParserKind(parser) isEqual:@"api"]){
            if(MediaParserMatchesVIPPlatform(parser,mediaURL)&&apiParsers.count<4)[apiParsers addObject:parser];
            else if(fallbackAPIParsers.count<2)[fallbackAPIParsers addObject:parser];
        } else if(!self.selectedParserID.length&&!webParser&&[MediaParserKind(parser) isEqual:@"web"]){
            webParser=parser;
        }
    }
    if(!self.selectedParserID.length&&!apiParsers.count&&fallbackAPIParsers.count)[apiParsers addObjectsFromArray:fallbackAPIParsers];
    if(self.selectedParserID.length){
        NSString *kind=selectedParser?MediaParserKind(selectedParser):@"";
        if(!selectedParser||![@[@"api",@"web"] containsObject:kind]){
            if(completion)completion(nil,[NSError errorWithDomain:@"CCTVHostMediaParser" code:10 userInfo:@{NSLocalizedDescriptionKey:@"所选解析器不属于当前资源合集或已失效，请重新选择解析器"}]);return;
        }
        if([kind isEqual:@"web"])webParser=selectedParser;
        else [apiParsers addObject:selectedParser];
    }
    if(!apiParsers.count&&!webParser){if(completion)completion(result,nil);return;}
    [apiParsers sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){NSInteger sa=MediaParserScoreForEntry(a),sb=MediaParserScoreForEntry(b);return sa>sb?NSOrderedAscending:(sa<sb?NSOrderedDescending:NSOrderedSame);}];self.parserGeneration=generation;self.parserFallbackResult=[result copy];self.parserAPIEntries=apiParsers.copy;self.parserCorrelationID=[correlationID copy];self.parserCompletion=[completion copy];self.parserWebFallbackResult=nil;
    if(webParser){NSString *webURL=MediaParserRequestURL(webParser,mediaURL);if(webURL.length){NSMutableDictionary *webResult=[@{@"url":webURL,@"originalURL":webURL,@"parse":@YES,@"jx":@YES,@"requiresWebPlayback":@YES,@"parserName":webParser[@"name"]?:@"资源合集解析"} mutableCopy];NSDictionary *webHeaders=MediaParserCleanHeaders(MediaParserExtractHeaderValue(webParser),[NSURL URLWithString:webURL],[NSURL URLWithString:webURL]);if(webHeaders.count)webResult[@"headers"]=webHeaders;self.parserWebFallbackResult=webResult.copy;}}
    [RuntimeDiagnostics.shared recordEvent:@"media_parser_resolution_started" category:@"playback" fields:@{@"correlation_id":correlationID?:@"",@"parser_api_count":@(apiParsers.count),@"web_parser_available":@(self.parserWebFallbackResult!=nil),@"source_host":mediaParts.host.lowercaseString?:@""}];
    if(!apiParsers.count){[self finishParserWithResult:self.parserWebFallbackResult?:self.parserFallbackResult];return;}
    [self tryParserAtIndex:0];
}
static NSMutableDictionary<NSString *, NSNumber *> *MediaParserSuccessScoreCache(void) {
    static NSMutableDictionary<NSString *, NSNumber *> *scores=nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{scores=[NSMutableDictionary dictionary];});
    return scores;
}
static NSInteger MediaParserScoreForEntry(NSDictionary *parser) {
    NSString *u=[parser[@"url"] isKindOfClass:NSString.class]?parser[@"url"]:@"";
    if(!u.length)return 0;
    @synchronized(MediaParserSuccessScoreCache()){
        return [MediaParserSuccessScoreCache()[u] integerValue];
    }
}
static void MediaParserRecordOutcome(NSDictionary *parser, BOOL succeeded) {
    NSString *u=[parser[@"url"] isKindOfClass:NSString.class]?parser[@"url"]:@"";
    if(!u.length)return;
    @synchronized(MediaParserSuccessScoreCache()){
        NSInteger cur=[MediaParserSuccessScoreCache()[u] integerValue];
        MediaParserSuccessScoreCache()[u]=@(MAX(-30,MIN(100,cur+(succeeded?10:-3))));
    }
}
- (void)finishParserWithResult:(NSDictionary *)result {
    [self cancelActiveParserTasks];
    void (^completion)(id,NSError *)=self.parserCompletion;NSString *correlationID=self.parserCorrelationID?:@"";
    BOOL resolved=result&&![result[@"requiresWebPlayback"] boolValue]&&[result[@"nativePlayable"] boolValue];
    [RuntimeDiagnostics.shared recordEvent:@"media_parser_resolution_finished" category:@"playback" fields:@{@"correlation_id":correlationID,@"resolved_native_media":@(resolved),@"fallback_to_web_or_source":@(!resolved),@"parser_name":result[@"parserName"]?:@""}];
    self.parserCompletion=nil;self.parserFallbackResult=nil;self.parserWebFallbackResult=nil;self.parserAPIEntries=nil;self.parserCorrelationID=nil;
    self.task=nil;self.activeRequestID=nil;self.activeCorrelationID=nil;self.activeOperation=nil;
    if(completion){if(!result)completion(nil,[NSError errorWithDomain:@"CCTVHostMediaParser" code:11 userInfo:@{NSLocalizedDescriptionKey:@"所选解析器未返回可播放媒体，已停止解析；请手动切换解析器"}]);else completion(result,nil);}
}
- (void)tryParserAtIndex:(NSUInteger)index {
    NSUInteger generation=self.parserGeneration;if(generation!=self.generation||!self.parserCompletion)return;
    [self cancelActiveParserTasks];
    if(!self.parserTasks)self.parserTasks=[NSMutableArray array];
    self.parserNextIndex=index;
    self.parserInFlightCount=0;
    [self launchNextParserTasks];
}
- (void)launchNextParserTasks {
    NSUInteger generation=self.parserGeneration;if(generation!=self.generation||!self.parserCompletion)return;
    NSUInteger maxConcurrent=self.selectedParserID.length?1:3;
    while(self.parserInFlightCount<maxConcurrent&&self.parserNextIndex<self.parserAPIEntries.count){
        NSUInteger currentIndex=self.parserNextIndex++;
        NSDictionary *parser=self.parserAPIEntries[currentIndex];NSString *original=[self.parserFallbackResult[@"url"] isKindOfClass:NSString.class]?self.parserFallbackResult[@"url"]:@"";NSString *target=MediaParserRequestURL(parser,original);NSURL *targetURL=[NSURL URLWithString:target];
        if(!targetURL||!([@[@"http",@"https"] containsObject:targetURL.scheme.lowercaseString])||!targetURL.host.length||targetURL.user.length||targetURL.password.length)continue;
        NSTimeInterval maxProbeTimeout=self.selectedParserID.length?8.0:3.2;
        NSTimeInterval timeout=MIN(maxProbeTimeout,MAX(1.0,self.playTimeoutMilliseconds/1000.0));NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:targetURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];request.HTTPMethod=@"GET";[request setValue:@"application/json, text/plain, */*" forHTTPHeaderField:@"Accept"];
        NSDictionary *requestHeaders=MediaParserCleanHeaders(MediaParserExtractHeaderValue(parser),targetURL,targetURL);for(NSString *name in requestHeaders)[request setValue:requestHeaders[name] forHTTPHeaderField:name];
        self.activeRequestID=NSUUID.UUID.UUIDString.lowercaseString;self.activeCorrelationID=self.parserCorrelationID;self.activeOperation=@"parse_resolver";
        MediaAPIRequestContext *context=[MediaAPIRequestContext new];context.data=[NSMutableData data];context.parserRequest=YES;__weak typeof(self) weakSelf=self;__weak MediaAPIRequestContext *weakContext=context;NSString *parserName=parser[@"name"]?:@"解析接口";
        __block __weak NSURLSessionDataTask *weakTask=nil;
        context.processor=^(NSData *data,NSURLResponse *response,NSError *networkError){MediaAPIRequestContext *requestContext=weakContext;if(!requestContext)return;dispatch_async(dispatch_get_main_queue(),^{MediaAPIClient *owner=weakSelf;if(!owner||owner.generation!=generation||!owner.parserCompletion)return;NSURLSessionDataTask *finishedTask=weakTask;if(finishedTask)[owner.parserTasks removeObject:finishedTask];if(owner.parserInFlightCount>0)owner.parserInFlightCount--;if(owner.task==finishedTask)owner.task=owner.parserTasks.firstObject;NSDictionary *resolved=nil;
                if(requestContext.parserDirectURL.length){NSURL *directURL=[NSURL URLWithString:requestContext.parserDirectURL];NSMutableDictionary *native=[@{@"url":requestContext.parserDirectURL,@"originalURL":requestContext.parserDirectURL,@"format":requestContext.parserDirectMIME?:@"",@"nativePlayable":@YES,@"directMedia":@YES,@"parse":@0,@"jx":@0,@"requiresWebPlayback":@NO,@"parserName":parserName} mutableCopy];if(![native[@"format"] length])[native removeObjectForKey:@"format"];native[@"playbackEngine"]=MediaPlaybackResultSupportsCicada(native)?@"cicada":@"avplayer";NSDictionary *mediaHeaders=MediaParserCleanHeaders(MediaParserExtractHeaderValue(parser),directURL,targetURL);if(mediaHeaders.count)native[@"headers"]=mediaHeaders;resolved=native.copy;}
                else if(!networkError&&[response isKindOfClass:NSHTTPURLResponse.class]&&[(NSHTTPURLResponse *)response statusCode]>=200&&[(NSHTTPURLResponse *)response statusCode]<300&&data.length<=1024*1024){id payload=[NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL];if(!payload){NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];payload=text;}NSDictionary *found=MediaParserObjectWithURL(payload,0);NSString *address=[found[@"url"] isKindOfClass:NSString.class]?found[@"url"]:@"";NSURL *candidateURL=[NSURL URLWithString:address];NSString *pathExt=candidateURL.pathExtension.lowercaseString?:@"";NSString *format=[found[@"format"] isKindOfClass:NSString.class]?[(NSString *)found[@"format"] lowercaseString]:([found[@"type"] isKindOfClass:NSString.class]?[(NSString *)found[@"type"] lowercaseString]:@"");BOOL isDirectStream=MediaParserCandidateSupportsNativePlayer(address,found);BOOL page=(!isDirectStream&&([@[@"html",@"htm",@"php",@"asp",@"aspx",@"jsp"] containsObject:pathExt]||MediaTVBoxBool(found[@"parse"])||MediaTVBoxBool(found[@"jx"])||[@[@"web",@"html",@"page"] containsObject:format]));if(address.length&&!page&&isDirectStream){NSURL *mediaURL=[NSURL URLWithString:address];NSMutableDictionary *candidate=[found mutableCopy];candidate[@"url"]=address;candidate[@"originalURL"]=address;candidate[@"parse"]=@0;candidate[@"jx"]=@0;candidate[@"requiresWebPlayback"]=@NO;candidate[@"directMedia"]=@YES;candidate[@"nativePlayable"]=@YES;candidate[@"parserName"]=parserName;if(format.length)candidate[@"format"]=format;candidate[@"playbackEngine"]=MediaPlaybackResultSupportsCicada(candidate)?@"cicada":@"avplayer";NSDictionary *mediaHeaders=MediaParserCleanHeaders(found[@"headers"]?:found[@"header"],mediaURL,targetURL);if(mediaHeaders.count)candidate[@"headers"]=mediaHeaders;else[candidate removeObjectForKey:@"headers"];resolved=candidate.copy;}}
                MediaParserRecordOutcome(parser,resolved!=nil);if(resolved){[RuntimeDiagnostics.shared recordEvent:@"media_parser_endpoint_succeeded" category:@"playback" fields:@{@"correlation_id":owner.parserCorrelationID?:@"",@"parser_name":parserName,@"parser_host":targetURL.host.lowercaseString?:@"",@"native_media":@YES}];[owner finishParserWithResult:resolved];}else{[RuntimeDiagnostics.shared recordEvent:@"media_parser_endpoint_failed" category:@"playback" fields:@{@"correlation_id":owner.parserCorrelationID?:@"",@"parser_name":parserName,@"parser_host":targetURL.host.lowercaseString?:@"",@"failure_stage":networkError?@"network_or_timeout":@"unrecognized_result",@"error_code":@(networkError.code)}];[owner launchNextParserTasks];}
            });};
        self.parserInFlightCount++;
        [self.delegateQueue addOperationWithBlock:^{
            BOOL allowed=HostURLIsPublicDestinationInline(targetURL);
            dispatch_async(dispatch_get_main_queue(),^{
                MediaAPIClient *owner=weakSelf;if(!owner||owner.generation!=generation||!owner.parserCompletion)return;
                if(!allowed){
                    if(owner.parserInFlightCount>0)owner.parserInFlightCount--;
                    [owner launchNextParserTasks];
                    return;
                }
                NSURLSessionDataTask *task=[owner dataTaskForOperation:@"play" request:request];
                weakTask=task;
                [owner.parserTasks addObject:task];
                owner.task=task;
                [owner.contextLock lock];[owner.requestContexts setObject:context forKey:task];[owner.contextLock unlock];
                [task resume];
            });
        }];
    }
    if(self.parserInFlightCount==0&&self.parserNextIndex>=self.parserAPIEntries.count){
        NSDictionary *fallback=self.selectedParserID.length?self.parserWebFallbackResult:(self.parserWebFallbackResult?:self.parserFallbackResult);
        [self finishParserWithResult:fallback];
    }
}
static NSDictionary *MediaJARBridgeDefaultConfigForAPI(NSString *api) {
    if(![api isKindOfClass:NSString.class]||!api.length)return @{};
    NSString *low=api.lowercaseString;
    if([low hasPrefix:@"com.github.catvod.spider."]){
        low=[@"csp_" stringByAppendingString:[low substringFromIndex:[@"com.github.catvod.spider." length]]];
    }
    static NSDictionary<NSString *,NSDictionary *> *defaults=nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{
        defaults=@{
            @"csp_sikv4k":@{@"url":@"https://www.4kvm.net"},
            @"csp_gz":@{@"url":@"https://api.cj7wq4.com",@"site":@[@"https://api.cj7wq4.com",@"https://apinew.uozvr.com",@"https://api.w32z7vtd.com"],@"dataKey":@"mvXBSW7ekreItNsT",@"dataIv":@"2U3IrJL8szAKp0Fj"},
            @"csp_duoduo":@{@"url":@"https://dduotv01.top",@"dataKey":@"8f3d2a1c7b6e5d4c9a0b1f2e3d4c5b6a"},
            @"csp_gulu":@{@"url":@"http://103.45.132.22:19987"},
            @"csp_hetun":@{@"url":@"https://az1-1456692500.cos.ap-guangzhou.myqcloud.com/az1.txt",@"dataKey":@"ed5fdsgucxumegqa",@"dataIv":@"OC1A06E197EF10CF3F6058CA7A803B5E"},
            @"csp_huayi":@{@"url":@"http://43.240.158.154:18004",@"dataKey":@"ed5fdsgucxumegqa",@"dataIv":@"OC1A06E197EF10CF3F6058CA7A803B5E"},
            @"csp_juzhi":@{@"url":@"https://gdsaj.hzhcbkj.cn",@"dataKey":@"11GK2we32144LO&hilUITB)FMd1khdaF",@"dataIv":@"OC1A06E197EF10CF3F6058CA7A803B5E"},
            @"csp_piandi":@{@"url":@"https://dongpian17.com"},
            @"csp_yingtan":@{@"url":@"http://cms.lyyytv.cn",@"dataKey":@"wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy",@"dataIv":@"wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy"},
            @"csp_kishuto":@{@"url":@"http://cms.lyyytv.cn",@"dataKey":@"wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy",@"dataIv":@"wP5bvxoc3yv7FoBQENFZuAF0EUYr4LTy"},
            @"csp_fengye4k":@{@"url":@"https://www.cd-zj.com",@"site":@[@"https://www.cd-zj.com",@"https://maihaolian.com",@"https://fgsrg.hzqingshan.com",@"https://zzrs.mfdyvip.com"]},
            @"csp_juxiafan":@{@"url":@"http://manian.juxiafan.com",@"site":@[@"http://manian.juxiafan.com",@"http://195.225.24.128:6213",@"http://jugaoqing.com",@"http://194.147.100.155:7744"],@"dataKey":@"kZ6fT8oF6oM8eX6lF7eH2rJ3pW7gW0kC"},
            @"csp_shanzha4k":@{@"url":@"http://43.248.128.122:578"},
            @"csp_daishu":@{@"url":@"https://dsystv.com"},
            @"csp_dongmanbashi":@{@"url":@"https://dm845.com"},
            @"csp_dbku":@{@"url":@"https://api.dbokutv.com",@"site":@[@"https://api.dbokutv.com",@"https://www.dbku.tv",@"https://w.duboku.io"]},
            @"csp_fandazi":@{@"url":@"https://fdzys.com"},
            @"csp_fourkmp":@{@"url":@"https://4k-av.com"},
            @"csp_jbd":@{@"url":@"https://m.jiabaide.cn",@"dataKey":@"cb808529bae6b6be45ecfab29a4889bc"},
            @"csp_jianpian":@{@"url":@"https://api.ztcgi.com",@"site":@[@"https://api.ztcgi.com",@"https://ev5356.970xw.com",@"https://api.ubj83.com"]},
            @"csp_nongmin":@{@"url":@"https://vip.wwgz.cn:5200",@"site":@[@"https://vip.wwgz.cn:5200",@"https://www.wwgz.cn"]},
            @"csp_nmvod":@{@"url":@"https://vip.wwgz.cn:5200",@"site":@[@"https://vip.wwgz.cn:5200",@"https://api.wwgz.cn:520"]},
            @"csp_rejutv":@{@"url":@"https://www.rjtvw.com"},
            @"csp_saohuo":@{@"url":@"http://shapp.us"},
            @"csp_tegou":@{@"url":@"https://www.tegou.me"},
            @"csp_yunbo":@{@"url":@"http://app.tuxianimg.com",@"dataKey":@"MickwrKuMickwrKu",@"dataIv":@"MickwrKuMickwrKu"},
            @"csp_wftv":@{@"url":@"https://www.wangfei.tv"},
            @"csp_yingxiang":@{@"url":@"https://www.yxxq51.cc",@"site":@[@"https://www.yxxq51.cc",@"https://www.yxxq52.cc",@"https://www.yxxq53.cc",@"https://www.yxxq.top"]},
            @"csp_zjdr":@{@"url":@"https://cj.lziapi.com/api.php/provide/vod/at/json/",@"site":@[@"https://cj.lziapi.com/api.php/provide/vod/at/json/",@"https://cj.ffzyapi.com/api.php/provide/vod/at/json/",@"https://api.zuidapi.com/api.php/provide/vod/at/json/"]},
            @"csp_zhuiying":@{@"url":@"https://zhuiying3.cc"},
            @"csp_luoxuetv":@{@"url":@"https://tv.lxyy.club"},
            @"csp_pansearch":@{@"url":@"https://www.wogg.net",@"site":@[@"https://www.wogg.net",@"https://wogg.xxooo.cf",@"https://123.666291.xyz"]},
            @"csp_hongguo":@{@"url":@"https://hongguoduanju.com"},
            @"csp_ddrk":@{@"url":@"https://ddys.mov"},
            @"csp_kuaikan":@{@"url":@"https://www.kuaikanys.net"},
            @"csp_auete":@{@"url":@"https://auete.pro"},
            @"csp_dygang":@{@"url":@"https://www.dygangs.me"},
            @"csp_ttian":@{@"url":@"http://tt.ysdqjs.cn"},
            @"csp_xdai":@{@"url":@"http://111.180.198.40:1110",@"dataKey":@"asgcxhjkts124573",@"dataIv":@"asgcxhjkts124573"},
            @"csp_qiji":@{@"url":@"http://172.83.156.150:1010"},
            @"csp_qiao2":@{@"url":@"https://fs-im-kefu.7moor-fs1.com/ly/4d2c3f00-7d4c-11e5-af15-41bf63ae4ea0/1745208060258/cksp.txt"},
            @"csp_muou":@{@"url":@"http://gw.mcyan.cn"},
            @"csp_jpys":@{@"url":@"https://www.hskjjglo.com"},
            @"csp_bdys01":@{@"url":@"https://v.xlys.ltd.ua"},
            @"csp_lib":@{@"url":@"https://www.libvio.cc"},
            @"csp_zxzj":@{@"url":@"https://www.zxzjys.com"},
            @"csp_czsapp":@{@"url":@"https://www.czzy77.com"},
            @"csp_ai":@{@"url":@"http://175.178.80.209/mb/api.php/provide/vod/"},
        };
    });
    return defaults[low]?:@{};
}
static NSDictionary *MediaJARBridgeJSONDictionary(id raw) {
    if([raw isKindOfClass:NSDictionary.class])return raw;
    if([raw isKindOfClass:NSData.class]){
        id res=[NSJSONSerialization JSONObjectWithData:(NSData *)raw options:0 error:NULL];
        if([res isKindOfClass:NSDictionary.class])return res;
    }
    if([raw isKindOfClass:NSString.class]){
        NSString *str=[(NSString *)raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if([str.lowercaseString hasPrefix:@"7lj763gg"]){
            NSString *decoded=[TVBoxCatalogStore decodeQiaojiExtString:str];
            if(decoded.length)str=decoded;
        }
        if([str containsString:@"|"]&&([str.lowercaseString hasPrefix:@"http://"]||[str.lowercaseString hasPrefix:@"https://"])){
            NSArray<NSString *> *parts=[str componentsSeparatedByString:@"|"];
            NSMutableDictionary *pipeDict=[NSMutableDictionary dictionary];
            pipeDict[@"url"]=parts[0];
            if(parts.count>=2&&[parts[1] length]>=8&&([parts[1] length]==16||[parts[1] length]==24||[parts[1] length]==32)){
                pipeDict[@"dataKey"]=parts[1];
                pipeDict[@"dataIv"]=(parts.count>=3&&([parts[2] length]==16||[parts[2] length]==24||[parts[2] length]==32))?parts[2]:parts[1];
            }
            return pipeDict.copy;
        }
        NSData *data=[str dataUsingEncoding:NSUTF8StringEncoding];
        id res=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
        if([res isKindOfClass:NSDictionary.class])return res;
    }
    return @{};
}
static NSString * const MediaJARBridgeMirrorDefaultsKey = @"cctv.jarBridgeMirrorCache.v1";
static NSMutableDictionary<NSString *,NSString *> *MediaJARBridgeMirrorCache(void) {
    static NSMutableDictionary<NSString *,NSString *> *cache=nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{
        NSDictionary *saved=[NSUserDefaults.standardUserDefaults dictionaryForKey:MediaJARBridgeMirrorDefaultsKey];
        cache=[saved isKindOfClass:NSDictionary.class]?[saved mutableCopy]:[NSMutableDictionary dictionary];
    });
    return cache;
}
static NSString *MediaJARBridgeLookupMirror(NSString *txtURL) {
    if(!txtURL.length)return @"";
    @synchronized(MediaJARBridgeMirrorCache()){
        return MediaJARBridgeMirrorCache()[txtURL]?:@"";
    }
}
static void MediaJARBridgeSaveMirror(NSString *txtURL,NSString *resolvedURL) {
    if(!txtURL.length||!resolvedURL.length)return;
    NSDictionary *snapshot=nil;
    @synchronized(MediaJARBridgeMirrorCache()){
        NSMutableDictionary *cache=MediaJARBridgeMirrorCache();
        if([cache[txtURL] isEqualToString:resolvedURL])return;
        if(cache.count>=128){
            NSArray *keys=cache.allKeys;
            [cache removeObjectsForKeys:[keys subarrayWithRange:NSMakeRange(0,MAX((NSUInteger)1,keys.count/4))]];
        }
        cache[txtURL]=resolvedURL;
        snapshot=[cache copy];
    }
    if(snapshot)[NSUserDefaults.standardUserDefaults setObject:snapshot forKey:MediaJARBridgeMirrorDefaultsKey];
}
static NSString *MediaJARBridgeExtractTxtMirrorURL(id candidate) {
    if([candidate isKindOfClass:NSArray.class]){
        for(id item in (NSArray *)candidate){
            NSString *u=MediaJARBridgeExtractTxtMirrorURL(item);
            if(u.length)return u;
        }
        return @"";
    }
    if([candidate isKindOfClass:NSDictionary.class]){
        NSDictionary *dict=(NSDictionary *)candidate;
        return MediaJARBridgeExtractTxtMirrorURL(@[dict[@"url"]?:@"",dict[@"host"]?:@"",dict[@"site"]?:@""]);
    }
    if(![candidate isKindOfClass:NSString.class])return @"";
    NSString *rawStr=[(NSString *)candidate stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if([rawStr.lowercaseString hasPrefix:@"7lj763gg"]){
        NSString *decoded=[TVBoxCatalogStore decodeQiaojiExtString:rawStr];
        if(decoded.length)rawStr=decoded;
    }
    NSCharacterSet *seps=[NSCharacterSet characterSetWithCharactersInString:@",;| \t\r\n"];
    for(NSString *part in [rawStr componentsSeparatedByCharactersInSet:seps]){
        NSString *trimmed=[part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *low=trimmed.lowercaseString;
        if(([low hasPrefix:@"http://"]||[low hasPrefix:@"https://"])&&![low containsString:@"127.0.0.1:9978"]&&[low hasSuffix:@".txt"]){
            return trimmed;
        }
    }
    return @"";
}
static NSArray<NSString *> *MediaJARBridgeCandidateURLs(id candidate) {
    NSMutableArray<NSString *> *results=[NSMutableArray array];
    if([candidate isKindOfClass:NSArray.class]){
        for(id item in (NSArray *)candidate){
            for(NSString *u in MediaJARBridgeCandidateURLs(item)){
                if(![results containsObject:u])[results addObject:u];
            }
        }
        return results.copy;
    }
    if([candidate isKindOfClass:NSDictionary.class]){
        NSDictionary *dict=(NSDictionary *)candidate;
        return MediaJARBridgeCandidateURLs(@[dict[@"url"]?:@"",dict[@"host"]?:@"",dict[@"site"]?:@"",dict[@"sites"]?:@"",dict[@"api"]?:@"",dict[@"domain"]?:@"",dict[@"domains"]?:@""]);
    }
    if(![candidate isKindOfClass:NSString.class])return @[];
    NSString *rawStr=[(NSString *)candidate stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!rawStr.length)return @[];
    if([rawStr.lowercaseString hasPrefix:@"7lj763gg"]){
        NSString *decoded=[TVBoxCatalogStore decodeQiaojiExtString:rawStr];
        if(decoded.length)rawStr=decoded;
    }
    if([rawStr hasPrefix:@"{"]||[rawStr hasPrefix:@"["]){
        NSData *jsonData=[rawStr dataUsingEncoding:NSUTF8StringEncoding];
        id jsonObj=jsonData?[NSJSONSerialization JSONObjectWithData:jsonData options:0 error:NULL]:nil;
        if(jsonObj)return MediaJARBridgeCandidateURLs(jsonObj);
    }
    if(![rawStr.lowercaseString containsString:@"http://"]&&![rawStr.lowercaseString containsString:@"https://"]&&rawStr.length>=16&&rawStr.length<=4096){
        NSData *b64=[[NSData alloc] initWithBase64EncodedString:rawStr options:NSDataBase64DecodingIgnoreUnknownCharacters];
        NSString *dec=b64.length?[[NSString alloc] initWithData:b64 encoding:NSUTF8StringEncoding]:nil;
        if(dec.length&&([dec.lowercaseString containsString:@"http://"]||[dec.lowercaseString containsString:@"https://"])){
            rawStr=dec;
        }
    }
    NSCharacterSet *seps=[NSCharacterSet characterSetWithCharactersInString:@",;| \t\r\n\"'<>[]()"];
    for(NSString *part in [rawStr componentsSeparatedByCharactersInSet:seps]){
        NSString *trimmed=[part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        while([trimmed hasSuffix:@"/"])trimmed=[trimmed substringToIndex:trimmed.length-1];
        NSString *low=trimmed.lowercaseString;
        if(![low hasPrefix:@"http://"]&&![low hasPrefix:@"https://"])continue;
        if([low hasSuffix:@"/static/js/playerconfig.js"]){
            trimmed=[trimmed substringToIndex:trimmed.length-[@"/static/js/playerconfig.js" length]];
            low=trimmed.lowercaseString;
        }
        if([low containsString:@"127.0.0.1:9978"]||[low hasSuffix:@".json"]||[low hasSuffix:@".js"]||[low hasSuffix:@".py"]||[low hasSuffix:@".jar"]||[low hasSuffix:@".png"]||[low hasSuffix:@".jpg"])continue;
        if([low hasSuffix:@".txt"]){
            NSString *resolved=MediaJARBridgeLookupMirror(trimmed);
            if(resolved.length&&![results containsObject:resolved])[results addObject:resolved];
            continue;
        }
        for(NSString *suffix in @[@"/api.php/app",@"/api.php/provide/vod",@"/api.php/v1.vod",@"/app/bn/v2",@"/app/bn",@"/webcloud/relay.php?url="]){
            if([low hasSuffix:suffix]){trimmed=[trimmed substringToIndex:trimmed.length-suffix.length];break;}
        }
        while([trimmed hasSuffix:@"/"])trimmed=[trimmed substringToIndex:trimmed.length-1];
        if(trimmed.length&&![results containsObject:trimmed])[results addObject:trimmed];
    }
    return results.copy;
}
static NSString *MediaJARBridgeFirstValidURL(id candidate) {
    return MediaJARBridgeCandidateURLs(candidate).firstObject?:@"";
}
static NSMutableDictionary<NSString *,NSString *> *MediaJARBridgeWorkingBaseMap(void) {
    static NSMutableDictionary<NSString *,NSString *> *map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{map=[NSMutableDictionary dictionary];});
    return map;
}
static NSString *MediaJARBridgeSourceCacheKey(NSDictionary *source) {
    // Site IDs/names may repeat in independent catalogs or edited configs.
    NSDictionary *identity=@{@"id":source[@"id"]?:@"",@"catalogID":source[@"catalogID"]?:source[@"tvboxCatalogID"]?:@"",@"api":source[@"api"]?:@"",@"options":source[@"options"]?:@"",@"header":source[@"header"]?:@{},@"headers":source[@"headers"]?:@{},@"jar":source[@"jar"]?:@{},@"manifest":source[@"manifest"]?:@{}};
    if(![NSJSONSerialization isValidJSONObject:identity])return @"";
    NSData *data=[NSJSONSerialization dataWithJSONObject:identity options:NSJSONWritingSortedKeys error:NULL];
    if(!data.length)return @"";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];CC_SHA256(data.bytes,(CC_LONG)data.length,digest);
    NSMutableString *key=[NSMutableString string];for(NSUInteger i=0;i<CC_SHA256_DIGEST_LENGTH;i++)[key appendFormat:@"%02x",digest[i]];
    return key;
}
static void MediaJARBridgeSaveWorkingBase(NSDictionary *source,NSString *base) {
    if(!source||!base.length)return;
    NSString *key=MediaJARBridgeSourceCacheKey(source);
    if(key.length)@synchronized(MediaJARBridgeWorkingBaseMap()){MediaJARBridgeWorkingBaseMap()[key]=base;}
}
static NSArray<NSString *> *MediaJARBridgeCandidatesForSource(NSDictionary *source) {
    id rawOptions=source[@"options"];
    NSDictionary *cfg=MediaJARBridgeJSONDictionary(rawOptions);
    NSDictionary *fallbackCfg=MediaJARBridgeDefaultConfigForAPI(source[@"api"]);
    NSMutableArray<NSString *> *list=[NSMutableArray array];
    NSString *key=MediaJARBridgeSourceCacheKey(source);
    NSString *cached=nil;
    @synchronized(MediaJARBridgeWorkingBaseMap()){cached=MediaJARBridgeWorkingBaseMap()[key];}
    NSArray *configured=MediaJARBridgeCandidateURLs(@[cfg[@"url"]?:@"",cfg[@"host"]?:@"",cfg[@"site"]?:@"",cfg[@"sites"]?:@"",rawOptions?:@""]);
    if(!configured.count&&fallbackCfg.count){
        configured=MediaJARBridgeCandidateURLs(fallbackCfg);
    }
    if(cached.length&&[configured containsObject:cached])[list addObject:cached];
    for(NSString *u in configured){if(u.length&&![list containsObject:u])[list addObject:u];}
    return list.copy;
}
static NSURLRequest *MediaJARBridgeMacCMSFallbackRequest(NSString *cmsAPI,NSString *operation,NSDictionary *arguments) {
    NSURLComponents *parts=[NSURLComponents componentsWithString:cmsAPI];
    NSMutableDictionary<NSString *,NSString *> *values=[NSMutableDictionary dictionary];
    if([operation isEqual:@"home"]){
        NSString *overrideAC=[arguments[@"_maccms_ac"] isKindOfClass:NSString.class]?arguments[@"_maccms_ac"]:@"";
        values[@"ac"]=overrideAC.length?overrideAC:@"videolist";
    }else if([operation isEqual:@"category"]){
        values[@"ac"]=@"videolist";
        NSString *tid=MediaTVBoxString(arguments[@"categoryId"]);
        if(tid.length)values[@"t"]=tid;
        values[@"pg"]=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
    }else if([operation isEqual:@"search"]){
        values[@"ac"]=@"videolist";
        values[@"wd"]=MediaTVBoxString(arguments[@"keyword"]);
        values[@"pg"]=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
    }else if([operation isEqual:@"detail"]){
        values[@"ac"]=@"detail";
        values[@"ids"]=MediaTVBoxString(arguments[@"id"]);
    }else if([operation isEqual:@"play"]){
        NSString *playID=MediaTVBoxString(arguments[@"id"]);
        if([playID hasPrefix:@"http://"]||[playID hasPrefix:@"https://"]){
            NSMutableURLRequest *directReq=[NSMutableURLRequest requestWithURL:[NSURL URLWithString:playID] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
            directReq.HTTPMethod=@"GET";
            [directReq setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
            return directReq;
        }
        values[@"ac"]=@"detail";
        values[@"ids"]=playID;
    }
    NSMutableArray *query=[NSMutableArray array];
    for(NSString *key in [values.allKeys sortedArrayUsingSelector:@selector(compare:)]){
        [query addObject:[NSURLQueryItem queryItemWithName:key value:values[key]?:@""]];
    }
    parts.queryItems=query;
    NSMutableURLRequest *req=[NSMutableURLRequest requestWithURL:parts.URL?:[NSURL URLWithString:cmsAPI] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    req.HTTPMethod=@"GET";
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json, application/xml, text/xml, */*" forHTTPHeaderField:@"Accept"];
    return req;
}
static NSData *MediaJARBridgeTryDecryptData(NSData *data,NSDictionary *source) {
    if(!data.length)return nil;
    NSDictionary *cfg=MediaJARBridgeJSONDictionary(source[@"options"]);
    NSDictionary *defaultCfg=MediaJARBridgeDefaultConfigForAPI(source[@"api"]);
    NSString *keyStr=MediaTVBoxFirstString(cfg,@[@"dataKey",@"siteKey",@"key"]);
    if(!keyStr.length)keyStr=MediaTVBoxFirstString(defaultCfg,@[@"dataKey",@"siteKey",@"key"]);
    NSString *ivStr=MediaTVBoxFirstString(cfg,@[@"dataIv",@"listKey",@"iv"]);
    if(!ivStr.length)ivStr=MediaTVBoxFirstString(defaultCfg,@[@"dataIv",@"listKey",@"iv"]);
    if(!keyStr.length)return nil;
    if(!ivStr.length)ivStr=keyStr;
    NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    text=[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!text.length)return nil;
    if([text hasPrefix:@"{"]){
        NSDictionary *outer=MediaJARBridgeJSONDictionary(text);
        if([outer[@"data"] isKindOfClass:NSString.class]&&[(NSString *)outer[@"data"] length]>24){
            text=[(NSString *)outer[@"data"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        }
    }
    NSData *cipherData=[[NSData alloc] initWithBase64EncodedString:text options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if(!cipherData.length)return nil;
    NSMutableArray<NSData *> *keyCandidates=[NSMutableArray array];
    NSData *utf8Key=[keyStr dataUsingEncoding:NSUTF8StringEncoding];
    if(utf8Key.length){
        NSMutableData *k16=[NSMutableData dataWithLength:kCCKeySizeAES128];
        memcpy(k16.mutableBytes,utf8Key.bytes,MIN(utf8Key.length,(NSUInteger)kCCKeySizeAES128));
        [keyCandidates addObject:k16];
        if(utf8Key.length>=kCCKeySizeAES256){
            NSMutableData *k32=[NSMutableData dataWithLength:kCCKeySizeAES256];
            memcpy(k32.mutableBytes,utf8Key.bytes,kCCKeySizeAES256);
            [keyCandidates addObject:k32];
        }
    }
    if(keyStr.length==32&&[keyStr rangeOfString:@"^[0-9A-Fa-f]{32}$" options:NSRegularExpressionSearch].location!=NSNotFound){
        NSMutableData *hexKey=[NSMutableData dataWithCapacity:16];
        for(NSUInteger i=0;i<32;i+=2){
            unsigned int byteVal=0;
            [[NSScanner scannerWithString:[keyStr substringWithRange:NSMakeRange(i,2)]] scanHexInt:&byteVal];
            uint8_t b=(uint8_t)byteVal;
            [hexKey appendBytes:&b length:1];
        }
        [keyCandidates addObject:hexKey];
    }
    NSMutableArray<NSData *> *ivCandidates=[NSMutableArray array];
    NSData *utf8IV=[ivStr dataUsingEncoding:NSUTF8StringEncoding];
    if(utf8IV.length){
        NSMutableData *iv16=[NSMutableData dataWithLength:kCCBlockSizeAES128];
        memcpy(iv16.mutableBytes,utf8IV.bytes,MIN(utf8IV.length,(NSUInteger)kCCBlockSizeAES128));
        [ivCandidates addObject:iv16];
    }
    NSData *b64IV=[[NSData alloc] initWithBase64EncodedString:ivStr options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if(b64IV.length>=8){
        NSMutableData *iv16=[NSMutableData dataWithLength:kCCBlockSizeAES128];
        memcpy(iv16.mutableBytes,b64IV.bytes,MIN(b64IV.length,(NSUInteger)kCCBlockSizeAES128));
        [ivCandidates addObject:iv16];
    }
    size_t bufferSize=cipherData.length+kCCBlockSizeAES128;
    void *buffer=malloc(bufferSize);
    if(!buffer)return nil;
    for(NSData *kData in keyCandidates){
        for(NSData *iData in ivCandidates){
            size_t numBytesDecrypted=0;
            CCCryptorStatus status=CCCrypt(kCCDecrypt,kCCAlgorithmAES128,kCCOptionPKCS7Padding,kData.bytes,kData.length,iData.bytes,cipherData.bytes,cipherData.length,buffer,bufferSize,&numBytesDecrypted);
            if(status==kCCSuccess&&numBytesDecrypted>0){
                const uint8_t *bytes=(const uint8_t *)buffer;
                if(bytes[0]=='{'||bytes[0]=='['){
                    return [NSData dataWithBytesNoCopy:buffer length:numBytesDecrypted freeWhenDone:YES];
                }
            }
        }
        size_t ecbDecrypted=0;
        CCCryptorStatus ecbStatus=CCCrypt(kCCDecrypt,kCCAlgorithmAES128,kCCOptionPKCS7Padding|kCCOptionECBMode,kData.bytes,kData.length,NULL,cipherData.bytes,cipherData.length,buffer,bufferSize,&ecbDecrypted);
        if(ecbStatus==kCCSuccess&&ecbDecrypted>0){
            const uint8_t *bytes=(const uint8_t *)buffer;
            if(bytes[0]=='{'||bytes[0]=='['){
                return [NSData dataWithBytesNoCopy:buffer length:ecbDecrypted freeWhenDone:YES];
            }
        }
    }
    free(buffer);
    return nil;
}
static NSURLRequest *MediaJARBridgeRequest(NSDictionary *source,NSString *operation,NSDictionary *arguments,NSError **error) {
    NSString *api=MediaTVBoxString(source[@"api"]);
    NSString *siteName=MediaTVBoxString(source[@"name"]).length?MediaTVBoxString(source[@"name"]):api;
    NSString *lowAPI=api.lowercaseString;
    if([lowAPI isEqual:@"csp_sp360"])return MediaSP360Request(operation,arguments,error);
    id rawOptions=source[@"options"];
    NSDictionary *cfg=MediaJARBridgeJSONDictionary(rawOptions);
    NSArray<NSString *> *candidates=MediaJARBridgeCandidatesForSource(source);
    if([lowAPI isEqual:@"csp_app3q"])return MediaApp3QRequest(cfg,operation,arguments,error);
    NSUInteger siteIdx=[arguments[@"_jar_site_index"] respondsToSelector:@selector(unsignedIntegerValue)]?[arguments[@"_jar_site_index"] unsignedIntegerValue]:0;
    NSString *base=candidates.count?candidates[MIN(siteIdx,candidates.count-1)]:@"";
    NSString *urlStr=@"";
    if([lowAPI containsString:@"xbpq"]||[lowAPI containsString:@"xyqhiker"]||[lowAPI containsString:@"xpath"]||[lowAPI containsString:@"music1"]){
        NSString *catTpl=MediaTVBoxString(cfg[@"分类url"]?:cfg[@"首页url"]?:cfg[@"url"]);
        if(!catTpl.length&&![operation isEqual:@"play"]){
            if(error)*error=[NSError errorWithDomain:@"CCTVHostJARBridge" code:1 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"站点「%@」（%@）配置中缺少直接可请求的 分类url/首页url（ext=%@）",siteName,api,[rawOptions description]?:@"空"]}];
            return nil;
        }
        if([operation isEqual:@"home"]||[operation isEqual:@"category"]){
            NSString *tpl=catTpl;
            NSString *tid=MediaTVBoxString(arguments[@"categoryId"]);if(!tid.length)tid=@"1";
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[[[tpl stringByReplacingOccurrencesOfString:@"{cateId}" withString:tid] stringByReplacingOccurrencesOfString:@"{catePg}" withString:pg] stringByReplacingOccurrencesOfString:@"{pg}" withString:pg];
            static NSRegularExpression *re=nil;
            static dispatch_once_t tplOnce;
            dispatch_once(&tplOnce,^{
                re=[NSRegularExpression regularExpressionWithPattern:@"\\{[a-zA-Z0-9_]+\\}" options:0 error:NULL];
            });
            if(re&&urlStr.length)urlStr=[re stringByReplacingMatchesInString:urlStr options:0 range:NSMakeRange(0,urlStr.length) withTemplate:@""];
        } else if([operation isEqual:@"search"]){
            NSString *tpl=MediaTVBoxString(cfg[@"搜索url"]?:cfg[@"search_url"]);
            if(!tpl.length){
                if(error)*error=[NSError errorWithDomain:@"CCTVHostJARBridge" code:1 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"站点「%@」（%@）未配置搜索接口地址（搜索url 为空）",siteName,api]}];
                return nil;
            }
            NSString *kw=MediaParserEncodeValue(MediaTVBoxString(arguments[@"keyword"]));
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[[[tpl stringByReplacingOccurrencesOfString:@"{wd}" withString:kw] stringByReplacingOccurrencesOfString:@"**" withString:kw] stringByReplacingOccurrencesOfString:@"{pg}" withString:pg];
        } else if([operation isEqual:@"detail"]||[operation isEqual:@"play"]){
            urlStr=MediaTVBoxString(arguments[@"id"]);
            if(![urlStr hasPrefix:@"http://"]&&![urlStr hasPrefix:@"https://"]){
                if(error)*error=[NSError errorWithDomain:@"CCTVHostJARBridge" code:1 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"站点「%@」详情/播放地址无效：%@",siteName,urlStr]}];
                return nil;
            }
        }
    } else if([lowAPI containsString:@"bili"]){
        if([operation isEqual:@"home"]){
            urlStr=@"https://api.bilibili.com/x/web-interface/popular?ps=20&pn=1";
        } else if([operation isEqual:@"category"]){
            NSString *tid=MediaParserEncodeValue(MediaTVBoxString(arguments[@"categoryId"]));
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"https://api.bilibili.com/x/web-interface/search/type?search_type=video&keyword=%@&page=%@",tid.length?tid:@"番剧",pg];
        } else if([operation isEqual:@"search"]){
            NSString *kw=MediaParserEncodeValue(MediaTVBoxString(arguments[@"keyword"]));
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"https://api.bilibili.com/x/web-interface/search/type?search_type=video&keyword=%@&page=%@",kw,pg];
        } else if([operation isEqual:@"detail"]||[operation isEqual:@"play"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            urlStr=[vid hasPrefix:@"http"]?vid:[NSString stringWithFormat:@"https://www.bilibili.com/video/%@",vid];
        }
    } else if(([lowAPI containsString:@"panweb"]||[lowAPI containsString:@"wogg"]||[lowAPI isEqual:@"csp_pansearch"]||[lowAPI isEqual:@"csp_tegou"]||[lowAPI isEqual:@"csp_wftv"]||[lowAPI isEqual:@"csp_rejutv"]||[lowAPI isEqual:@"csp_zhuiying"]||[lowAPI isEqual:@"csp_zxzj"]||[lowAPI isEqual:@"csp_lib"]||[lowAPI isEqual:@"csp_czsapp"]||[lowAPI isEqual:@"csp_bdys01"]||[lowAPI isEqual:@"csp_ddrk"]||[lowAPI isEqual:@"csp_kuaikan"]||[lowAPI isEqual:@"csp_sikv4k"]||[lowAPI isEqual:@"csp_daishu"]||[lowAPI isEqual:@"csp_dongmanbashi"]||[lowAPI isEqual:@"csp_fandazi"]||[lowAPI isEqual:@"csp_fourkmp"]||[lowAPI isEqual:@"csp_nongmin"])&&base.length){
        if([operation isEqual:@"home"]){
            urlStr=([lowAPI isEqual:@"csp_pansearch"]||[lowAPI containsString:@"panweb"]||[lowAPI containsString:@"wogg"])?[base stringByAppendingString:@"/index.php/vod/show/id/1/page/1.html"]:base;
        } else if([operation isEqual:@"category"]){
            NSString *tid=MediaTVBoxString(arguments[@"categoryId"]);if(!tid.length)tid=@"1";
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"%@/vodshow/%@--------%@---.html",base,tid,pg];
        } else if([operation isEqual:@"search"]){
            NSString *kw=MediaParserEncodeValue(MediaTVBoxString(arguments[@"keyword"]));
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"%@/vodsearch/%@----------%@---.html",base,kw,pg];
        } else if([operation isEqual:@"detail"]||[operation isEqual:@"play"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            urlStr=[vid hasPrefix:@"http"]?vid:[NSString stringWithFormat:@"%@/voddetail/%@.html",base,vid];
        }
    } else if([lowAPI isEqual:@"csp_hongguo"]&&base.length){
        if([operation isEqual:@"home"]||[operation isEqual:@"category"]){
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"%@/?page=%@",base,pg];
        } else if([operation isEqual:@"search"]){
            NSString *kw=MediaParserEncodeValue(MediaTVBoxString(arguments[@"keyword"]));
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"%@/api/search/result?aid=8662&query=%@&page=%@",base,kw,pg];
        } else if([operation isEqual:@"detail"]||[operation isEqual:@"play"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            urlStr=[vid hasPrefix:@"http"]?vid:[NSString stringWithFormat:@"%@/detail?series_id=%@",base,vid];
        }
    } else {
        if(!base.length){
            NSString *txtMirror=MediaJARBridgeExtractTxtMirrorURL(@[cfg[@"url"]?:@"",cfg[@"host"]?:@"",cfg[@"site"]?:@"",rawOptions?:@""]);
            NSString *reasonMsg=txtMirror.length?[NSString stringWithFormat:@"站点「%@」（%@）动态域名配置（%@）未能解析出有效接口地址，请检查网络或切换站点",siteName,api,txtMirror.lastPathComponent]:[NSString stringWithFormat:@"站点「%@」（%@）属于 Android JAR 封闭爬虫且未在合集 ext 中提供独立接口地址（ext 为空），无法在 iOS 上直连",siteName,api];
            if(error)*error=[NSError errorWithDomain:@"CCTVHostJARBridge" code:2 userInfo:@{NSLocalizedDescriptionKey:reasonMsg}];
            return nil;
        }
        if([base.lowercaseString hasSuffix:@".php"]||[base.lowercaseString containsString:@"/api.php/provide/vod"]||[lowAPI isEqual:@"csp_zjdr"]||[lowAPI isEqual:@"csp_ai"]){
            NSString *cmsEndpoint=[base.lowercaseString containsString:@"/api.php/provide/vod"]?base:([lowAPI isEqual:@"csp_zjdr"]?[base stringByAppendingString:@"/api.php/provide/vod/at/json/"]:([lowAPI isEqual:@"csp_ai"]?[base stringByAppendingString:@"/mb/api.php/provide/vod/"]:base));
            return MediaJARBridgeMacCMSFallbackRequest(cmsEndpoint,operation,arguments);
        }
        if([operation isEqual:@"home"]){
            urlStr=[base stringByAppendingString:@"/api.php/app/nav"];
        } else if([operation isEqual:@"category"]){
            NSString *tid=MediaTVBoxString(arguments[@"categoryId"]);if(!tid.length)tid=@"1";
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"%@/api.php/app/video?tid=%@&pg=%@&limit=20",base,tid,pg];
        } else if([operation isEqual:@"search"]){
            NSString *kw=MediaParserEncodeValue(MediaTVBoxString(arguments[@"keyword"]));
            NSString *pg=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];
            urlStr=[NSString stringWithFormat:@"%@/api.php/app/video?text=%@&pg=%@",base,kw,pg];
        } else if([operation isEqual:@"detail"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            urlStr=[NSString stringWithFormat:@"%@/api.php/app/video_detail?id=%@",base,vid];
        } else if([operation isEqual:@"play"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            urlStr=[vid hasPrefix:@"http"]?vid:[NSString stringWithFormat:@"%@/api.php/app/video_url?url=%@",base,vid];
        }
    }
    NSURL *url=urlStr.length?[NSURL URLWithString:urlStr]:nil;
    if(!url){
        if(error)*error=[NSError errorWithDomain:@"CCTVHostJARBridge" code:3 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"站点「%@」（%@）生成的请求地址无效：%@",siteName,api,urlStr]}];
        return nil;
    }
    NSMutableURLRequest *req=[NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    req.HTTPMethod=@"GET";
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json, text/html, */*" forHTTPHeaderField:@"Accept"];
    if([lowAPI containsString:@"bili"])[req setValue:@"https://www.bilibili.com/" forHTTPHeaderField:@"Referer"];
    return req;
}
static NSDictionary *MediaJARBridgeBuildPlayResult(NSString *url,NSDictionary *source,NSDictionary *extraHeaders) {
    NSString *clean=[url stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    clean=[clean stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
    NSMutableDictionary *headers=[MediaTVBoxPlaybackHeaders(source,extraHeaders?:@{}) mutableCopy];
    NSDictionary *probe=@{@"url":clean?:@""};
    BOOL isDirect=MediaPlaybackResultIsDirectMedia(probe)||MediaTVBoxURLHasSignedQuery(clean);
    BOOL isNative=isDirect||MediaPlaybackResultSupportsNativePlayback(probe);
    BOOL cicada=MediaPlaybackResultSupportsCicada(probe);
    NSMutableDictionary *res=[@{
        @"url":clean?:@"",
        @"originalURL":clean?:@"",
        @"directMedia":@(isDirect),
        @"nativePlayable":@(isNative),
        @"parse":@(!isNative),
        @"jx":@(!isNative),
        @"requiresWebPlayback":@(!isNative),
        @"playbackEngine":cicada?@"cicada":@"avplayer"
    } mutableCopy];
    if(headers.count)res[@"headers"]=headers.copy;
    return res.copy;
}
static id MediaJARBridgeNormalize(NSString *operation,NSDictionary *arguments,NSDictionary *source,id raw) {
    if([operation isEqual:@"capabilities"])return @{@"engine":@"站点接口适配 · 待读取验证",@"protocol":@"jar-bridge",@"capabilities":@[@"home",@"category",@"search",@"detail",@"play"]};
    if([operation isEqual:@"providers"])return @[@{@"id":@"",@"name":source[@"name"]?:@"JAR 站点"}];
    NSString *api=MediaTVBoxString(source[@"api"]).lowercaseString;
    if([api isEqual:@"csp_sp360"])return MediaSP360Normalize(operation,arguments,raw);
    id rawOptions=source[@"options"];
    NSDictionary *cfg=MediaJARBridgeJSONDictionary(rawOptions);
    if([api isEqual:@"csp_app3q"]){
        NSDictionary *root=MediaTVBoxObject(raw);id data=root[@"data"];NSInteger code=MediaTVBoxInteger(root[@"code"]);
        if([operation isEqual:@"play"]){
            NSString *direct=MediaTVBoxString(arguments[@"id"]);
            if(MediaPlaybackResultIsDirectMedia(@{@"url":direct}))return MediaJARBridgeBuildPlayResult(direct,source,nil);
            NSString *url=MediaTVBoxString(data);if(!url.length&&[data isKindOfClass:NSDictionary.class])url=MediaTVBoxFirstString(data,@[@"url",@"playUrl"]);
            if((code==1||code==200)&&[@[@"http",@"https"] containsObject:[NSURL URLWithString:url].scheme.lowercaseString])return MediaJARBridgeBuildPlayResult(url,source,nil);
            return @{@"error":[root[@"challenge"] isKindOfClass:NSString.class]?@"来源要求额外验证，请通过来源支持的方式完成验证后重试":(MediaTVBoxFirstString(root,@[@"msg",@"message"]).length?MediaTVBoxFirstString(root,@[@"msg",@"message"]):@"三秋未返回可播放地址")};
        }
        if(code!=200&&code!=1)return @{@"error":MediaTVBoxFirstString(root,@[@"msg",@"message"]).length?MediaTVBoxFirstString(root,@[@"msg",@"message"]):@"三秋接口未返回有效结果"};
        NSMutableDictionary *mapped=[NSMutableDictionary dictionary];
        if([operation isEqual:@"home"]){NSDictionary *home=MediaTVBoxObject(data);NSMutableArray *categories=[NSMutableArray array];for(id row in MediaTVBoxArray(home[@"categories"])){NSString *name=MediaTVBoxString(MediaTVBoxObject(row)[@"type_name"]);if(name.length)[categories addObject:@{@"type_id":name,@"type_name":name}];}mapped[@"class"]=categories;mapped[@"list"]=MediaTVBoxArray(home[@"recommend"]);}
        else mapped[@"list"]=MediaTVBoxArray(data);
        NSMutableDictionary *delegate=[source mutableCopy];delegate[@"protocol"]=@"tvbox-api";delegate[@"_jarBridge"]=@YES;
        id normalized=MediaTVBoxNormalize(operation,arguments,delegate,mapped);
        if(([@[@"category",@"search"] containsObject:operation])&&[normalized isKindOfClass:NSDictionary.class]){NSMutableDictionary *list=[normalized mutableCopy];list[@"hasMore"]=@([list[@"items"] count]>0);return list;}
        return normalized;
    }
    if([api containsString:@"bili"]){
        NSDictionary *root=MediaTVBoxObject(raw);
        NSDictionary *dataObj=MediaTVBoxObject(root[@"data"]);
        NSArray *rows=MediaTVBoxArray(dataObj[@"list"]?:dataObj[@"result"]);
        NSMutableArray *items=[NSMutableArray array];
        for(id rowVal in rows){
            NSDictionary *row=MediaTVBoxObject(rowVal);
            NSString *bvid=MediaTVBoxFirstString(row,@[@"bvid",@"aid",@"id"]);
            NSString *title=MediaTVBoxFirstString(row,@[@"title",@"name"]);
            title=[[title stringByReplacingOccurrencesOfString:@"<em class=\"keyword\">" withString:@""] stringByReplacingOccurrencesOfString:@"</em>" withString:@""];
            NSString *pic=MediaTVBoxFirstString(row,@[@"pic",@"cover"]);
            if([pic hasPrefix:@"//"])pic=[@"https:" stringByAppendingString:pic];
            if(bvid.length&&title.length)[items addObject:@{@"id":bvid,@"name":title,@"poster":pic?:@""}];
        }
        if([operation isEqual:@"home"]){
            NSArray *cats=@[@{@"id":@"番剧",@"name":@"番剧"},@{@"id":@"国创",@"name":@"国创"},@{@"id":@"纪录片",@"name":@"纪录片"},@{@"id":@"电影",@"name":@"电影"},@{@"id":@"电视剧",@"name":@"电视剧"}];
            NSDictionary *flt=[NSDictionary dictionary];
            return @{@"categories":cats,@"items":items,@"filters":flt};
        }
        if([operation isEqual:@"category"]||[operation isEqual:@"search"]){
            NSInteger page=MAX(1,[arguments[@"page"] integerValue]);
            return @{@"items":items,@"page":@(page),@"hasMore":@(items.count>=10)};
        }
        if([operation isEqual:@"detail"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            NSString *playURL=[vid hasPrefix:@"http"]?vid:[NSString stringWithFormat:@"https://www.bilibili.com/video/%@",vid];
            return @{@"id":vid,@"name":source[@"name"]?:@"B站视频",@"lines":@[@{@"id":@"bili",@"name":@"B站线路",@"episodes":@[@{@"id":playURL,@"name":@"正片"}]}]};
        }
        if([operation isEqual:@"play"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            NSString *playURL=[vid hasPrefix:@"http"]?vid:[NSString stringWithFormat:@"https://www.bilibili.com/video/%@",vid];
            return @{@"url":playURL,@"originalURL":playURL,@"parse":@1,@"jx":@1,@"requiresWebPlayback":@YES,@"headers":@{@"Referer":@"https://www.bilibili.com/"}};
        }
    }
    if([operation isEqual:@"play"]){
        if([raw isKindOfClass:NSDictionary.class]){
            NSDictionary *found=MediaParserObjectWithURL(raw,0);
            NSString *foundURL=[found[@"url"] isKindOfClass:NSString.class]?found[@"url"]:@"";
            if(foundURL.length)return MediaJARBridgeBuildPlayResult(foundURL,source,found);
        }
        NSString *html=[raw isKindOfClass:NSString.class]?raw:([raw isKindOfClass:NSData.class]?[[NSString alloc] initWithData:(NSData *)raw encoding:NSUTF8StringEncoding]:@"");
        if(html.length){
            NSString *unescaped=[html stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
            NSDictionary *found=MediaParserObjectWithURL(unescaped,0);
            NSString *foundURL=[found[@"url"] isKindOfClass:NSString.class]?found[@"url"]:@"";
            if(foundURL.length)return MediaJARBridgeBuildPlayResult(foundURL,source,nil);
        }
        NSString *argURL=MediaTVBoxString(arguments[@"id"]);
        if(argURL.length)return MediaJARBridgeBuildPlayResult(argURL,source,nil);
    }
    if(![raw isKindOfClass:NSDictionary.class]){
        NSString *html=[raw isKindOfClass:NSString.class]?raw:([raw isKindOfClass:NSData.class]?[[NSString alloc] initWithData:(NSData *)raw encoding:NSUTF8StringEncoding]:@"");
        NSArray<NSString *> *candidates=MediaJARBridgeCandidateURLs(@[cfg[@"url"]?:@"",cfg[@"host"]?:@"",cfg[@"site"]?:@"",rawOptions?:@""]);
        NSUInteger siteIdx=[arguments[@"_jar_site_index"] respondsToSelector:@selector(unsignedIntegerValue)]?[arguments[@"_jar_site_index"] unsignedIntegerValue]:0;
        NSString *baseHost=candidates.count?candidates[MIN(siteIdx,candidates.count-1)]:@"";
        NSArray *(^parseHTMLItems)(NSString *)=^NSArray *(NSString *pageHTML){
            if(!pageHTML.length)return @[];
            NSMutableArray *parsed=[NSMutableArray array];
            NSMutableSet *seen=[NSMutableSet set];
            NSString *arrRule=MediaTVBoxString(cfg[@"分类数组"]);
            NSString *sep=arrRule.length?[arrRule componentsSeparatedByString:@"&&"].firstObject:([pageHTML containsString:@"module-item"]?@"module-item":@"<li");
            NSArray *chunks=[pageHTML componentsSeparatedByString:sep];
            if(chunks.count<=2)chunks=[pageHTML componentsSeparatedByString:@"<a "];
            for(NSUInteger i=1;i<MIN(chunks.count,(NSUInteger)45);i++){
                NSString *chunk=chunks[i];
                NSString *title=@"";
                for(NSString *attr in @[@"title=\"",@"alt=\""]){
                    NSRange r=[chunk rangeOfString:attr];
                    if(r.location!=NSNotFound){
                        NSString *rest=[chunk substringFromIndex:NSMaxRange(r)];
                        NSRange endQ=[rest rangeOfString:@"\""];
                        if(endQ.location!=NSNotFound){title=[rest substringToIndex:endQ.location];if(title.length)break;}
                    }
                }
                NSString *link=@"";
                NSRange hrefR=[chunk rangeOfString:@"href=\""];
                if(hrefR.location!=NSNotFound){
                    NSString *rest=[chunk substringFromIndex:NSMaxRange(hrefR)];
                    NSRange endQ=[rest rangeOfString:@"\""];
                    if(endQ.location!=NSNotFound)link=[rest substringToIndex:endQ.location];
                }
                if([link hasPrefix:@"javascript"]||[link isEqualToString:@"#"]||[link isEqualToString:@"/"])continue;
                if([link hasPrefix:@"/"]&&baseHost.length)link=[baseHost stringByAppendingString:link];
                NSString *pic=@"";
                for(NSString *pAttr in @[@"data-src=\"",@"data-original=\"",@"src=\""]){
                    NSRange srcR=[chunk rangeOfString:pAttr];
                    if(srcR.location!=NSNotFound){
                        NSString *rest=[chunk substringFromIndex:NSMaxRange(srcR)];
                        NSRange endQ=[rest rangeOfString:@"\""];
                        if(endQ.location!=NSNotFound){pic=[rest substringToIndex:endQ.location];if(pic.length)break;}
                    }
                }
                if([pic hasPrefix:@"//"])pic=[@"https:" stringByAppendingString:pic];
                else if([pic hasPrefix:@"/"]&&baseHost.length)pic=[baseHost stringByAppendingString:pic];
                if(title.length&&link.length&&![seen containsObject:link]){
                    [seen addObject:link];
                    [parsed addObject:@{@"id":link,@"name":title,@"poster":pic?:@""}];
                }
            }
            return parsed.copy;
        };
        if([operation isEqual:@"home"]){
            NSMutableArray *cats=[NSMutableArray array];
            NSString *rawCats=MediaTVBoxString(cfg[@"分类"]);
            if(rawCats.length){
                for(NSString *item in [rawCats componentsSeparatedByString:@"#"]){
                    NSRange r=[item rangeOfString:@"$"];
                    if(r.location!=NSNotFound){
                        NSString *name=[item substringToIndex:r.location];
                        NSString *tid=[item substringFromIndex:NSMaxRange(r)];
                        [cats addObject:@{@"id":tid,@"name":name}];
                    }
                }
            }
            if(!cats.count)[cats addObjectsFromArray:@[@{@"id":@"1",@"name":@"精选"},@{@"id":@"2",@"name":@"电影"},@{@"id":@"3",@"name":@"连续剧"},@{@"id":@"4",@"name":@"动漫"}]];
            NSArray *items=parseHTMLItems(html);
            NSDictionary *flt=[NSDictionary dictionary];return @{@"categories":cats,@"items":items,@"filters":flt};
        }
        if([operation isEqual:@"category"]||[operation isEqual:@"search"]){
            NSArray *items=parseHTMLItems(html);
            NSInteger page=MAX(1,[arguments[@"page"] integerValue]);
            return @{@"items":items,@"page":@(page),@"hasMore":@(items.count>=10)};
        }
        if([operation isEqual:@"detail"]){
            NSString *vid=MediaTVBoxString(arguments[@"id"]);
            NSString *title=source[@"name"]?:@"影片详情";
            NSMutableArray *episodes=[NSMutableArray array];
            if(html.length){
                NSURL *baseURL=[NSURL URLWithString:vid];
                NSArray *aChunks=[html componentsSeparatedByString:@"<a "];
                for(NSUInteger i=1;i<MIN(aChunks.count,(NSUInteger)120);i++){
                    NSString *chunk=aChunks[i];
                    NSRange hrefR=[chunk rangeOfString:@"href=\""];
                    if(hrefR.location==NSNotFound)continue;
                    NSString *rest=[chunk substringFromIndex:NSMaxRange(hrefR)];
                    NSRange endQ=[rest rangeOfString:@"\""];
                    if(endQ.location==NSNotFound)continue;
                    NSString *href=[rest substringToIndex:endQ.location];
                    if(![href containsString:@"/play"]&&![href containsString:@".m3u8"]&&![href containsString:@".mp4"]&&![href containsString:@"vod"])continue;
                    NSRange closeBracket=[rest rangeOfString:@">"];
                    NSRange closeTag=[rest rangeOfString:@"</a>"];
                    NSString *epName=@"";
                    if(closeBracket.location!=NSNotFound&&closeTag.location!=NSNotFound&&closeTag.location>closeBracket.location){
                        epName=[[rest substringWithRange:NSMakeRange(NSMaxRange(closeBracket),closeTag.location-NSMaxRange(closeBracket))] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                    }
                    if([href hasPrefix:@"/"]&&baseURL.scheme.length&&baseURL.host.length){
                        href=[NSString stringWithFormat:@"%@://%@%@",baseURL.scheme,baseURL.host,href];
                    }
                    if(href.length)[episodes addObject:@{@"id":href,@"name":epName.length?epName:[NSString stringWithFormat:@"第 %lu 集",(unsigned long)episodes.count+1]}];
                }
            }
            if(!episodes.count)[episodes addObject:@{@"id":vid.length?vid:@"https://example.com/play.m3u8",@"name":@"第 1 集"}];
            return @{@"id":vid,@"name":title,@"lines":@[@{@"id":@"line1",@"name":@"默认线路",@"episodes":episodes}]};
        }
    }
    NSMutableDictionary *delegatedSource=[source mutableCopy]?:[NSMutableDictionary dictionary];
    delegatedSource[@"protocol"]=@"tvbox-api";
    delegatedSource[@"_jarBridge"]=@YES;
    id normalized=MediaTVBoxNormalize(operation,arguments,delegatedSource,raw);
    if([operation isEqual:@"home"]&&[normalized isKindOfClass:NSDictionary.class]){
        NSString *combined=[[NSString stringWithFormat:@"%@ %@ %@",api,source[@"name"]?:@"",source[@"catalogName"]?:@""] lowercaseString];
        BOOL isAdult=[combined containsString:@"adultdj"]||[combined containsString:@"2048"]||[combined containsString:@"成人"]||[combined containsString:@"野果"]||[combined containsString:@"橙果"]||[combined containsString:@"吃瓜"]||[combined containsString:@"chigua"]||[combined containsString:@"伦理"]||[combined containsString:@"🔞"];
        BOOL isDrama=!isAdult&&([combined containsString:@"dj"]||[combined containsString:@"短剧"]||[combined containsString:@"duanju"]||[combined containsString:@"七猫"]||[combined containsString:@"围观"]||[combined containsString:@"好看"]||[combined containsString:@"喜番"]);
        if(isAdult||isDrama){
            NSArray *cats=[normalized[@"categories"] isKindOfClass:NSArray.class]?normalized[@"categories"]:@[];
            if(cats.count>1){
                NSMutableArray *preferred=[NSMutableArray array],*others=[NSMutableArray array];
                NSArray *keywords=isAdult?@[@"福利",@"伦理",@"写真",@"热舞",@"短剧",@"解说"]:@[@"短剧",@"爽文",@"都市",@"女频",@"反转",@"古装",@"脑洞",@"年代"];
                for(NSDictionary *cat in cats){
                    NSString *cname=[cat[@"name"] isKindOfClass:NSString.class]?cat[@"name"]:@"";
                    BOOL match=NO;
                    for(NSString *kw in keywords){if([cname containsString:kw]){match=YES;break;}}
                    if(match)[preferred addObject:cat];else[others addObject:cat];
                }
                if(preferred.count){
                    [preferred addObjectsFromArray:others];
                    NSMutableDictionary *mNorm=[normalized mutableCopy];
                    mNorm[@"categories"]=preferred.copy;
                    normalized=mNorm.copy;
                }
            }
        }
    }
    return normalized;
}
- (NSURLRequest *)tvboxRequestForOperation:(NSString *)operation arguments:(NSDictionary *)arguments error:(NSError **)error {
    if([self.tvboxSource[@"protocol"] isEqual:@"douban-index"])return MediaDoubanRequest(operation,arguments?:@{},error);
    if([self.tvboxSource[@"protocol"] isEqual:@"jar-bridge"]){
        return MediaJARBridgeRequest(self.tvboxSource,operation,arguments?:@{},error);
    }
    NSString *api=MediaTVBoxString(self.tvboxSource[@"api"]);NSURLComponents *parts=[NSURLComponents componentsWithString:api];
    if(!parts||![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]||!parts.host.length||parts.user.length||parts.password.length||api.length>8192){if(error)*error=[NSError errorWithDomain:@"CCTVHostTVBoxAPI" code:1 userInfo:@{NSLocalizedDescriptionKey:@"TVBox API 地址无效"}];return nil;}
    BOOL macCMS=[self.tvboxSource[@"protocol"] isEqual:@"maccms-api"];
    NSInteger type=[self.tvboxSource[@"tvboxType"] integerValue];
    BOOL cmsStyle=macCMS||(self.tvboxSource[@"tvboxType"]!=nil&&(type==0||type==1));
    NSMutableDictionary<NSString *,NSString *> *values=[NSMutableDictionary dictionary];
    if([operation isEqual:@"home"]){
        if(!macCMS&&type==4)values[@"filter"]=@"true";
        if(cmsStyle){
            NSString *overrideAC=[arguments[@"_maccms_ac"] isKindOfClass:NSString.class]?arguments[@"_maccms_ac"]:@"";
            values[@"ac"]=overrideAC.length?overrideAC:@"videolist";
        }
    }
    else if([operation isEqual:@"search"]){values[@"wd"]=MediaTVBoxString(arguments[@"keyword"]);if(!macCMS)values[@"quick"]=@"false";values[@"pg"]=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];if(cmsStyle)values[@"ac"]=@"videolist";}
    else if([operation isEqual:@"category"]){values[@"ac"]=cmsStyle?@"videolist":@"detail";values[@"t"]=MediaTVBoxString(arguments[@"categoryId"]);values[@"pg"]=[NSString stringWithFormat:@"%ld",(long)MAX(1,[arguments[@"page"] integerValue])];NSDictionary *filters=[arguments[@"filters"] isKindOfClass:NSDictionary.class]?arguments[@"filters"]:@{};if(!macCMS&&type==4&&filters.count&&[NSJSONSerialization isValidJSONObject:filters]){values[@"filter"]=@"true";NSData *fData=[NSJSONSerialization dataWithJSONObject:filters options:0 error:NULL];if(fData.length&&fData.length<=8192)values[@"ext"]=[fData base64EncodedStringWithOptions:0];}for(id key in filters){id value=filters[key];if([key isKindOfClass:NSString.class]&&[key length]<=128&&![MediaTVBoxReservedFilterKeys() containsObject:[key lowercaseString]]&&([value isKindOfClass:NSString.class]||[value isKindOfClass:NSNumber.class])&&[value description].length<=512)values[key]=[value description];}}
    else if([operation isEqual:@"detail"]){values[@"ac"]=@"detail";values[@"ids"]=MediaTVBoxString(arguments[@"id"]);}
    else if([operation isEqual:@"play"]){values[@"play"]=MediaTVBoxString(arguments[@"id"]);values[@"flag"]=MediaTVBoxString(arguments[@"lineId"]);}
    NSString *extend=MediaTVBoxString(self.tvboxSource[@"options"]);if(extend.length)values[@"extend"]=extend;
    NSMutableArray *query=[NSMutableArray array];for(NSURLQueryItem *item in parts.queryItems?:@[])if(!values[item.name])[query addObject:item];for(NSString *key in [values.allKeys sortedArrayUsingSelector:@selector(compare:)])[query addObject:[NSURLQueryItem queryItemWithName:key value:values[key]?:@""]];parts.queryItems=query;
    NSURL *url=parts.URL;if(!url||url.absoluteString.length>16384){if(error)*error=[NSError errorWithDomain:@"CCTVHostTVBoxAPI" code:2 userInfo:@{NSLocalizedDescriptionKey:@"TVBox API 请求地址无效或过长"}];return nil;}
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];request.HTTPMethod=@"GET";
    NSDictionary *headers=[self.tvboxSource[@"header"] isKindOfClass:NSDictionary.class]?self.tvboxSource[@"header"]:@{};NSUInteger count=0;for(id rawKey in headers){if(count++>=24)break;if(![rawKey isKindOfClass:NSString.class]||![headers[rawKey] isKindOfClass:NSString.class])continue;NSString *key=rawKey,*value=headers[key];if(!MediaTVBoxHeaderAllowed(key,value))continue;[request setValue:value forHTTPHeaderField:key];}
    if(![request valueForHTTPHeaderField:@"User-Agent"])[request setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
    [request setValue:cmsStyle?@"application/json, application/xml, text/xml, */*":@"application/json, */*" forHTTPHeaderField:@"Accept"];return request;
}
- (void)call:(NSString *)operation arguments:(NSDictionary *)arguments completion:(void (^)(id,NSError *))completion {
    [self call:operation arguments:arguments correlationID:nil completion:completion];
}
- (void)call:(NSString *)operation arguments:(NSDictionary *)arguments correlationID:(NSString *)correlationID completion:(void (^)(id,NSError *))completion {
    // NSAssert 只在 Debug 生效：Release 下后台线程调用会直接跑下去并触碰主线程状态，
    // 改为切回主队列重调（一次性异步派发，不形成保留环）。
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self call:operation arguments:arguments correlationID:correlationID completion:completion];});return;}
    [self cancelWithReason:@"superseded_by_new_request"];
    self.selectedParserID=[arguments[@"parserID"] isKindOfClass:NSString.class]?arguments[@"parserID"]:@"";
    NSUInteger generation=self.generation;
    NSTimeInterval startedAt=CACurrentMediaTime();
    BOOL diagnosticsEnabled=RuntimeDiagnostics.shared.enabled;
    NSString *requestID=NSUUID.UUID.UUIDString.lowercaseString;
    self.activeRequestID=diagnosticsEnabled?requestID:nil;
    self.activeCorrelationID=diagnosticsEnabled&&correlationID.length?[correlationID copy]:nil;
    self.activeOperation=diagnosticsEnabled?([operation copy]?:@"unknown"):nil;
    if(diagnosticsEnabled){
    NSMutableDictionary *startFields=[@{@"request_id":requestID,
                                          @"operation":self.activeOperation,
                                          @"port":@(self.port),
                                          @"argument_count":@([arguments isKindOfClass:NSDictionary.class]?arguments.count:0)} mutableCopy];
    if(correlationID.length)startFields[@"correlation_id"]=correlationID;
    [RuntimeDiagnostics.shared recordEvent:@"media_api_started" category:@"media_api" fields:startFields];
    }

    if(MediaJARUsesRuntime(self.tvboxSource)&&MediaJARRuntime.available&&![@[@"capabilities",@"providers"] containsObject:operation]){
        NSDictionary *source=self.tvboxSource;
        __weak typeof(self) weakSelf=self;
        NSString *jarCacheKey=nil;
        if([@[@"home",@"category"] containsObject:operation]&&[NSJSONSerialization isValidJSONObject:arguments?:@{}]){
            NSData *ad=[NSJSONSerialization dataWithJSONObject:arguments?:@{} options:NSJSONWritingSortedKeys error:NULL];
            jarCacheKey=[NSString stringWithFormat:@"%@|%@|%@",source[@"id"]?:@"",operation,[[NSString alloc] initWithData:ad?:NSData.data encoding:NSUTF8StringEncoding]];
        }
        static NSCache *jarResultCache;static dispatch_once_t jarCacheOnce;
        dispatch_once(&jarCacheOnce,^{jarResultCache=[NSCache new];jarResultCache.countLimit=48;});
        NSDictionary *hit=jarCacheKey?[jarResultCache objectForKey:jarCacheKey]:nil;
        void (^jarDone)(id,NSError *)=^(id raw,NSError *jarFailure){
            MediaAPIClient *client=weakSelf;if(!client||client.generation!=generation)return;
            client.jarRequest=nil;
            if(jarCacheKey&&!jarFailure&&raw)[jarResultCache setObject:@{@"time":@(CACurrentMediaTime()),@"raw":raw} forKey:jarCacheKey];
            // JAR completion is delivered on main. Large episode catalogs must
            // be normalized on the API worker just like HTTP responses.
            [client.delegateQueue addOperationWithBlock:^{
            NSTimeInterval normalizeStartedAt=CACurrentMediaTime();
            NSError *failure=jarFailure;
            NSMutableDictionary *delegate=[source mutableCopy];delegate[@"protocol"]=@"tvbox-api";delegate[@"tvboxType"]=@3;
            // Only explicit playback headers returned by the spider go to its media CDN.
            delegate[@"header"]=@{};
            id result=failure?nil:MediaTVBoxNormalize(operation,arguments?:@{},delegate,raw);
            if(!failure&&[result isKindOfClass:NSDictionary.class]&&[result[@"error"] isKindOfClass:NSString.class]){NSString *spiderErr=[result[@"error"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];NSString *errDesc=spiderErr.length?[NSString stringWithFormat:@"JAR 爬虫返回的数据无法用于此操作（%@）",spiderErr]:@"JAR 爬虫返回的数据无法用于此操作";failure=[NSError errorWithDomain:@"CCTVHostJARRuntime" code:11 userInfo:@{NSLocalizedDescriptionKey:errDesc}];}
            if(diagnosticsEnabled){NSMutableDictionary *fields=[@{@"request_id":requestID,@"operation":operation?:@"unknown",@"port":@0,@"elapsed_ms":@((NSInteger)((CACurrentMediaTime()-startedAt)*1000)),@"protocol":@"jar-runtime",@"failure_stage":failure?@"jar_execution":@"none",@"error_domain":failure.domain?:@"",@"error_code":@(failure.code)} mutableCopy];if(correlationID.length)fields[@"correlation_id"]=correlationID;[RuntimeDiagnostics.shared recordEvent:failure?@"media_api_failed":@"media_api_succeeded" category:@"media_api" fields:fields];}
            NSInteger normalizeMS=(NSInteger)(MAX(0,CACurrentMediaTime()-normalizeStartedAt)*1000);
            dispatch_async(dispatch_get_main_queue(),^{
                MediaAPIClient *owner=weakSelf;if(!owner||owner.generation!=generation)return;
                if(diagnosticsEnabled)[RuntimeDiagnostics.shared recordEvent:@"media_api_normalized" category:@"media_api" fields:@{@"request_id":requestID,@"correlation_id":correlationID?:@"",@"operation":operation?:@"unknown",@"protocol":@"jar-runtime",@"normalize_ms":@(normalizeMS)}];
                owner.activeRequestID=nil;owner.activeCorrelationID=nil;owner.activeOperation=nil;
                [owner completeResult:result error:failure operation:operation generation:generation correlationID:correlationID completion:completion];
            });
            }];
        };
        if(hit&&CACurrentMediaTime()-[hit[@"time"] doubleValue]<180){
            dispatch_async(dispatch_get_main_queue(),^{jarDone(hit[@"raw"],nil);});
        }else{
            self.jarRequest=[MediaJARRuntime requestSource:source operation:operation arguments:arguments?:@{} completion:jarDone];
        }
        return;
    }

    BOOL macCMS=[self.tvboxSource[@"protocol"] isEqual:@"maccms-api"],doubanIndex=[self.tvboxSource[@"protocol"] isEqual:@"douban-index"],jarBridge=[self.tvboxSource[@"protocol"] isEqual:@"jar-bridge"];
    NSString *playArgID=MediaTVBoxString(arguments[@"id"]);
    BOOL jarDirectPlay=jarBridge&&([[self.tvboxSource[@"api"] lowercaseString] containsString:@"bili"]||[[self.tvboxSource[@"api"] lowercaseString] isEqual:@"csp_sp360"]||MediaPlaybackResultIsDirectMedia(@{@"url":playArgID})||MediaTVBoxURLHasSignedQuery(playArgID));
    BOOL localBiliDetail=jarBridge&&[operation isEqual:@"detail"]&&[[self.tvboxSource[@"api"] lowercaseString] containsString:@"bili"];
    BOOL localDirectPlay=[operation isEqual:@"play"]&&(macCMS||doubanIndex||jarDirectPlay||[self.tvboxSource[@"tvboxType"] integerValue]==1||(self.tvboxSource[@"tvboxType"]!=nil&&[self.tvboxSource[@"tvboxType"] integerValue]==0));
    BOOL localTVBoxOperation=self.tvboxSource&&([operation isEqual:@"capabilities"]||[operation isEqual:@"providers"]||localDirectPlay||localBiliDetail||(doubanIndex&&[operation isEqual:@"detail"]));
    if(localTVBoxOperation){
        id direct=MediaTVBoxNormalize(operation,arguments?:@{},self.tvboxSource,@{});
        NSDictionary *directDictionary=[direct isKindOfClass:NSDictionary.class]?direct:nil;
        NSString *directMessage=[directDictionary[@"error"] isKindOfClass:NSString.class]?directDictionary[@"error"]:nil;
        NSError *directError=directMessage.length?[NSError errorWithDomain:@"CCTVHostTVBoxAPI" code:3 userInfo:@{NSLocalizedDescriptionKey:directMessage}]:nil;
        NSString *resultType=direct?NSStringFromClass([direct class]):@"none";
        if(diagnosticsEnabled){NSMutableDictionary *fields=[@{@"request_id":requestID,@"operation":operation?:@"unknown",@"port":@(self.port),@"elapsed_ms":@((NSInteger)((CACurrentMediaTime()-startedAt)*1000)),@"http_status":@0,@"result_type":resultType,@"result_shape":resultType,@"result_has_media_url":@([directDictionary[@"url"] isKindOfClass:NSString.class]&&[directDictionary[@"url"] length]>0),@"failure_stage":directError?@"direct_url_missing":@"none",@"protocol":self.tvboxSource[@"protocol"]?:@"tvbox-api",@"error_domain":directError.domain?:@"",@"error_code":@(directError.code)} mutableCopy];if(correlationID.length)fields[@"correlation_id"]=correlationID;[RuntimeDiagnostics.shared recordEvent:directError?@"media_api_failed":@"media_api_succeeded" category:@"media_api" fields:fields];}
        self.activeRequestID=nil;self.activeCorrelationID=nil;self.activeOperation=nil;
        dispatch_async(dispatch_get_main_queue(),^{if(self.generation==generation)[self completeResult:directError?nil:direct error:directError operation:operation generation:generation correlationID:correlationID completion:completion];});
        return;
    }

    if(jarBridge&&![arguments[@"_jar_txt_resolved"] boolValue]){
        NSDictionary *jarCfg=MediaJARBridgeJSONDictionary(self.tvboxSource[@"options"]);
        NSDictionary *defCfg=MediaJARBridgeDefaultConfigForAPI(self.tvboxSource[@"api"]);
        NSArray<NSString *> *knownCandidates=MediaJARBridgeCandidateURLs(@[jarCfg[@"url"]?:@"",jarCfg[@"host"]?:@"",jarCfg[@"site"]?:@"",self.tvboxSource[@"options"]?:@"",defCfg]);
        NSString *txtMirrorURL=knownCandidates.count?@"":MediaJARBridgeExtractTxtMirrorURL(@[jarCfg[@"url"]?:@"",jarCfg[@"host"]?:@"",jarCfg[@"site"]?:@"",self.tvboxSource[@"options"]?:@"",defCfg]);
        NSURL *mirrorTarget=txtMirrorURL.length?[NSURL URLWithString:txtMirrorURL]:nil;
        if(mirrorTarget&&[@[@"http",@"https"] containsObject:mirrorTarget.scheme.lowercaseString]&&mirrorTarget.host.length&&!mirrorTarget.user.length&&!mirrorTarget.password.length){
            __weak typeof(self) weakMirrorSelf=self;
            [self.delegateQueue addOperationWithBlock:^{
                BOOL allowed=HostURLIsPublicDestinationInline(mirrorTarget);
                dispatch_async(dispatch_get_main_queue(),^{
                    MediaAPIClient *owner=weakMirrorSelf;
                    if(!owner||owner.generation!=generation)return;
                    if(!allowed){
                        NSMutableDictionary *nextArgs=[arguments mutableCopy]?:[NSMutableDictionary dictionary];
                        nextArgs[@"_jar_txt_resolved"]=@YES;
                        [owner call:operation arguments:nextArgs correlationID:correlationID completion:completion];
                        return;
                    }
                    NSMutableURLRequest *mirrorReq=[NSMutableURLRequest requestWithURL:mirrorTarget cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
                    [mirrorReq setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148" forHTTPHeaderField:@"User-Agent"];
                    MediaAPIRequestContext *mirrorCtx=[MediaAPIRequestContext new];
                    mirrorCtx.data=[NSMutableData data];
                    mirrorCtx.processor=^(NSData *mData,NSURLResponse *mResp,NSError *mErr){
                        if(!mErr&&mData.length){
                            NSString *mText=[[NSString alloc] initWithData:mData encoding:NSUTF8StringEncoding]?:@"";
                            NSString *resolved=MediaJARBridgeFirstValidURL(mText);
                            if(resolved.length)MediaJARBridgeSaveMirror(txtMirrorURL,resolved);
                        }
                        NSMutableDictionary *nextArgs=[arguments mutableCopy]?:[NSMutableDictionary dictionary];
                        nextArgs[@"_jar_txt_resolved"]=@YES;
                        dispatch_async(dispatch_get_main_queue(),^{
                            MediaAPIClient *inner=weakMirrorSelf;
                            if(inner&&inner.generation==generation)[inner call:operation arguments:nextArgs correlationID:correlationID completion:completion];
                        });
                    };
                    owner.task=[owner dataTaskForOperation:operation request:mirrorReq];
                    [owner.contextLock lock];
                    [owner.requestContexts setObject:mirrorCtx forKey:owner.task];
                    [owner.contextLock unlock];
                    [owner.task resume];
                });
            }];
            return;
        }
    }
    NSError *requestError=nil;NSURL *url=nil;NSMutableURLRequest *request=nil;
    if(self.tvboxSource){request=[[self tvboxRequestForOperation:operation arguments:arguments?:@{} error:&requestError] mutableCopy];url=request.URL;}
    else{url=[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%ld/api/v1/%@",(long)self.port,operation]];request=[NSMutableURLRequest requestWithURL:url];request.HTTPMethod=@"POST";NSDictionary *bodyArgs=[arguments isKindOfClass:NSDictionary.class]?arguments:@{};request.HTTPBody=[NSJSONSerialization isValidJSONObject:bodyArgs]?[NSJSONSerialization dataWithJSONObject:bodyArgs options:0 error:NULL]:[@"{}" dataUsingEncoding:NSUTF8StringEncoding];[request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];[request setValue:PyHostControlToken() forHTTPHeaderField:@"X-CCTVHost-Token"];[request setValue:requestID forHTTPHeaderField:@"X-CCTVHost-Request-ID"];if(correlationID.length)[request setValue:correlationID forHTTPHeaderField:@"X-CCTVHost-Correlation-ID"];}
    if(!request){NSError *failure=requestError?:[NSError errorWithDomain:@"CCTVHostMedia" code:5 userInfo:@{NSLocalizedDescriptionKey:@"无法创建资源请求"}];if(diagnosticsEnabled){NSMutableDictionary *fields=[@{@"request_id":requestID,@"operation":operation?:@"unknown",@"protocol":self.tvboxSource[@"protocol"]?:@"plugin",@"failure_stage":@"invalid_request",@"error_domain":failure.domain?:@"",@"error_code":@(failure.code),@"error_message":failure.localizedDescription?:@""} mutableCopy];if(correlationID.length)fields[@"correlation_id"]=correlationID;[RuntimeDiagnostics.shared recordEvent:@"media_api_failed" category:@"media_api" fields:fields];}self.activeRequestID=nil;self.activeCorrelationID=nil;self.activeOperation=nil;if(completion)completion(nil,failure);return;}
    request.timeoutInterval=[operation isEqual:@"play"]?self.playTimeoutMilliseconds/1000.0:self.requestTimeout;
    __weak typeof(self) weakSelf=self;
    // processor 存入 requestContexts（self 持有），块内再强引 self.tvboxSource/self.port/maximumResponseBytes
    // 会形成保留环（仅靠请求完成/40s 超时打破）；改为块前捕获局部值，彻底断开循环引用。
    NSDictionary *tvboxSource=self.tvboxSource;NSInteger port=self.port;NSUInteger maxResponseBytes=[self maximumResponseBytes];
    void (^processor)(NSData *,NSURLResponse *,NSError *)=^(NSData *data,NSURLResponse *response,NSError *networkError){
        __block NSError *failure=networkError;
        id reply=nil;
        NSError *jsonError=nil;
        NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse *)response statusCode]:0;
        NSString *pluginCode=@"";
        NSString *pluginMessage=@"";
        BOOL pluginRetryable=NO;
        NSString *failureStage=failure?@"network_or_timeout":@"none";
        if(!failure && data.length>maxResponseBytes){
            failure=[NSError errorWithDomain:@"CCTVHostMedia" code:3 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"资源服务响应超过 %lu MiB",(unsigned long)(maxResponseBytes/(1024*1024))]}];
            failureStage=@"response_too_large";
        } else if(!failure && !data.length){
            failure=[NSError errorWithDomain:@"CCTVHostMedia" code:4 userInfo:@{NSLocalizedDescriptionKey:@"资源服务返回空响应"}];
            failureStage=@"empty_response";
        } else if(!failure){
            reply=MediaSanitizedJSONObjectWithData(data,&jsonError);
            if(jsonError&&[tvboxSource[@"protocol"] isEqual:@"jar-bridge"]){
                NSData *decrypted=MediaJARBridgeTryDecryptData(data,tvboxSource);
                if(decrypted.length){
                    jsonError=nil;
                    reply=MediaSanitizedJSONObjectWithData(decrypted,&jsonError);
                }
                if(!reply){
                    NSString *html=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                    if(!html){
                        NSStringEncoding gbk=CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                        html=[[NSString alloc] initWithData:data encoding:gbk];
                    }
                    if(html.length){jsonError=nil;reply=html;}
                }
            }
            NSInteger srcType=MediaTVBoxInteger(tvboxSource[@"tvboxType"]);
            BOOL allowXML=tvboxSource&&([tvboxSource[@"protocol"] isEqual:@"maccms-api"]||[tvboxSource[@"protocol"] isEqual:@"jar-bridge"]||(tvboxSource[@"tvboxType"]!=nil&&(srcType==0||srcType==1)));
            if(jsonError&&allowXML){jsonError=nil;reply=MediaCMSXMLObject(data,&jsonError);if(!reply&&jsonError){failure=jsonError;failureStage=@"invalid_xml";}}
            else if(jsonError){failure=jsonError;failureStage=@"invalid_json";}
        }
        NSDictionary *errorPayload=[reply isKindOfClass:NSDictionary.class]&&[reply[@"error"] isKindOfClass:NSDictionary.class]?reply[@"error"]:@{};
        if([errorPayload[@"code"] isKindOfClass:NSString.class])pluginCode=errorPayload[@"code"];
        if([errorPayload[@"message"] isKindOfClass:NSString.class])pluginMessage=errorPayload[@"message"];
        pluginRetryable=[errorPayload[@"retryable"] isKindOfClass:NSNumber.class]?[errorPayload[@"retryable"] boolValue]:NO;
        if(!networkError && (status<200||status>=300)){
            NSMutableDictionary *httpInfo=[@{NSLocalizedDescriptionKey:pluginMessage.length?pluginMessage:[NSString stringWithFormat:@"资源服务返回 HTTP %ld",(long)status],@"plugin_retryable":@(pluginRetryable)} mutableCopy];
            if(pluginCode.length)httpInfo[@"plugin_error_code"]=pluginCode;
            if([errorPayload[@"request_id"] isKindOfClass:NSString.class])httpInfo[@"service_request_id"]=errorPayload[@"request_id"];
            if([errorPayload[@"stage"] isKindOfClass:NSString.class])httpInfo[@"service_failure_stage"]=errorPayload[@"stage"];
            failure=[NSError errorWithDomain:@"CCTVHostMediaHTTP" code:status userInfo:httpInfo];
            failureStage=@"http_status";
        }
        BOOL responseOK=[reply isKindOfClass:NSDictionary.class]&&[reply[@"ok"] isKindOfClass:NSNumber.class]&&[reply[@"ok"] boolValue];
        if(!failure && tvboxSource && [reply isKindOfClass:NSDictionary.class]){
            NSDictionary *rootPayload=MediaTVBoxObject(reply);NSDictionary *payload=([rootPayload[@"data"] isKindOfClass:NSDictionary.class]&&![rootPayload[@"list"] isKindOfClass:NSArray.class])?rootPayload[@"data"]:rootPayload;NSInteger apiCode=MediaTVBoxInteger(rootPayload[@"code"]);NSString *apiMessage=MediaTVBoxFirstString(rootPayload,@[@"msg",@"message",@"errMsg"]);
            BOOL hasUsablePayload=[payload[@"list"] isKindOfClass:NSArray.class]||[payload[@"class"] isKindOfClass:NSArray.class]||([payload[@"data"] isKindOfClass:NSDictionary.class]&&payload[@"data"]!=NSNull.null)||MediaTVBoxString(payload[@"url"]).length>0||MediaTVBoxString(payload[@"playUrl"]).length>0;
            // CMS forks disagree on success codes. Treat code 0 as an error only
            // when an error message is present and the response carries no usable data.
            if(rootPayload[@"code"]&&apiCode==0&&apiMessage.length&&!hasUsablePayload){failure=[NSError errorWithDomain:@"CCTVHostCatalogAPI" code:apiCode userInfo:@{NSLocalizedDescriptionKey:apiMessage}];failureStage=@"catalog_api_error";}
        }
        if(!failure && !tvboxSource && !responseOK){
            NSString *message=pluginMessage.length?pluginMessage:@"资源未返回有效结果，请查看插件日志";
            NSMutableDictionary *info=[@{NSLocalizedDescriptionKey:message} mutableCopy];
            if(pluginCode.length)info[@"plugin_error_code"]=pluginCode;
            info[@"plugin_retryable"]=@(pluginRetryable);
            if([errorPayload[@"request_id"] isKindOfClass:NSString.class])info[@"service_request_id"]=errorPayload[@"request_id"];
            if([errorPayload[@"stage"] isKindOfClass:NSString.class])info[@"service_failure_stage"]=errorPayload[@"stage"];
            failure=[NSError errorWithDomain:@"CCTVHostMedia" code:2 userInfo:info];
            failureStage=errorPayload.count?@"plugin_error":@"invalid_response_shape";
        }
        id result=tvboxSource?MediaTVBoxNormalize(operation,arguments?:@{},tvboxSource,reply):([reply isKindOfClass:NSDictionary.class]?reply[@"data"]:nil);
        if(!failure&&[result isKindOfClass:NSDictionary.class]&&[result[@"error"] isKindOfClass:NSString.class]){failure=[NSError errorWithDomain:@"CCTVHostCatalogAPI" code:3 userInfo:@{NSLocalizedDescriptionKey:result[@"error"]}];failureStage=@"catalog_api_error";}
        if(diagnosticsEnabled){
        NSMutableDictionary *fields=[@{@"request_id":requestID,
                                        @"operation":operation?:@"unknown",
                                        @"port":@(port),
                                        @"elapsed_ms":@((NSInteger)((CACurrentMediaTime()-startedAt)*1000)),
                                        @"http_status":@(status),
                                        @"response_bytes":@(data.length),
                                        @"response_mime_type":response.MIMEType?:@"",
                                        @"result_type":result?NSStringFromClass([result class]):@"none",
                                        @"failure_stage":failureStage,
                                        @"error_domain":failure.domain?:@"",
                                        @"error_code":@(failure.code)} mutableCopy];
        if([result isKindOfClass:NSDictionary.class]){
            fields[@"result_shape"]=@"dictionary";
            fields[@"result_has_media_url"]=@([result[@"url"] isKindOfClass:NSString.class]&&[result[@"url"] length]>0);
            fields[@"result_parse_mode"]=@([result[@"parse"] respondsToSelector:@selector(integerValue)]?[result[@"parse"] integerValue]:0);
            fields[@"result_alternate_count"]=@([result[@"alternates"] isKindOfClass:NSArray.class]?[result[@"alternates"] count]:0);
            NSURL *mediaURL=[result[@"url"] isKindOfClass:NSString.class]?[NSURL URLWithString:result[@"url"]]:nil;
            if(mediaURL){
                fields[@"playback_scheme"]=mediaURL.scheme.lowercaseString?:@"";
                fields[@"playback_host"]=mediaURL.host.lowercaseString?:@"";
                fields[@"playback_port"]=mediaURL.port?:@0;
                fields[@"playback_extension"]=mediaURL.pathExtension.lowercaseString?:@"";
            }
        } else if(result) fields[@"result_shape"]=NSStringFromClass([result class]);
        if(correlationID.length)fields[@"correlation_id"]=correlationID;
        if(pluginCode.length)fields[@"plugin_error_code"]=pluginCode;
        if(pluginMessage.length)fields[@"plugin_error_message"]=pluginMessage;
        if([failure.userInfo[@"service_request_id"] isKindOfClass:NSString.class])fields[@"service_request_id"]=failure.userInfo[@"service_request_id"];
        if([failure.userInfo[@"service_failure_stage"] isKindOfClass:NSString.class])fields[@"service_failure_stage"]=failure.userInfo[@"service_failure_stage"];
        if(errorPayload.count)fields[@"plugin_retryable"]=@(pluginRetryable);
        if(failure.localizedDescription.length)fields[@"error_message"]=failure.localizedDescription;
        if(![failure.domain isEqualToString:NSURLErrorDomain]||failure.code!=NSURLErrorCancelled){
            [RuntimeDiagnostics.shared recordEvent:failure?@"media_api_failed":@"media_api_succeeded" category:@"media_api" fields:fields];
        }
        }
        dispatch_async(dispatch_get_main_queue(),^{
            MediaAPIClient *client=weakSelf;
            if(!client || client.generation!=generation)return;
            client.task=nil;
            client.activeRequestID=nil;
            client.activeCorrelationID=nil;
            client.activeOperation=nil;
            NSArray<NSString *> *jarCandidates=MediaJARBridgeCandidatesForSource(tvboxSource);
            NSUInteger jarSiteIdx=[arguments[@"_jar_site_index"] respondsToSelector:@selector(unsignedIntegerValue)]?[arguments[@"_jar_site_index"] unsignedIntegerValue]:0;
            NSString *jarBase=jarCandidates.count?jarCandidates[MIN(jarSiteIdx,jarCandidates.count-1)]:@"";
            BOOL jarResultMissing=failure||([result isKindOfClass:NSDictionary.class]&&(([operation isEqual:@"home"]&&![result[@"items"] count])||(([operation isEqual:@"category"]||[operation isEqual:@"search"])&&![result[@"items"] count])||([operation isEqual:@"detail"]&&![result[@"lines"] count])));
            if([tvboxSource[@"protocol"] isEqual:@"jar-bridge"]&&!jarResultMissing&&jarBase.length){
                MediaJARBridgeSaveWorkingBase(tvboxSource,jarBase);
            }
            // Opaque category/detail IDs are scoped to the chosen station.
            // Empty/error responses must not switch protocol or station base.
            if([tvboxSource[@"protocol"] isEqual:@"jar-bridge"]&&!failure&&![operation isEqual:@"play"]&&[result isKindOfClass:NSDictionary.class]&&(([operation isEqual:@"home"]&&![result[@"items"] count])||([operation isEqual:@"detail"]&&![result[@"lines"] count]))){
                NSString *sName=MediaTVBoxString(tvboxSource[@"name"]).length?MediaTVBoxString(tvboxSource[@"name"]):MediaTVBoxString(tvboxSource[@"api"]);
                NSString *sHost=[NSURL URLWithString:jarBase].host?:jarBase;
                failure=[NSError errorWithDomain:@"CCTVHostJARBridge" code:4 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"站点「%@」（%@）未返回有效影视列表（远端返回了非标准 JSON/加密网页或源已失效）",sName,sHost.length?sHost:MediaTVBoxString(tvboxSource[@"api"])]}];
            }
            NSInteger srcType=MediaTVBoxInteger(tvboxSource[@"tvboxType"]);
            BOOL cmsStyle=tvboxSource&&([tvboxSource[@"protocol"] isEqual:@"maccms-api"]||[tvboxSource[@"protocol"] isEqual:@"jar-bridge"]||(tvboxSource[@"tvboxType"]!=nil&&(srcType==0||srcType==1)));
            BOOL needsCategories=!failure&&cmsStyle&&[operation isEqual:@"home"]&&![arguments[@"_maccms_ac"] length]&&[result isKindOfClass:NSDictionary.class]&&![result[@"categories"] count];
            if(needsCategories){
                NSMutableDictionary *listArgs=[arguments mutableCopy]?:[NSMutableDictionary dictionary];
                listArgs[@"_maccms_ac"]=@"list";
                NSMutableURLRequest *listReq=[[client tvboxRequestForOperation:@"home" arguments:listArgs error:NULL] mutableCopy];
                if(listReq){
                    listReq.timeoutInterval=client.requestTimeout;
                    MediaAPIRequestContext *listCtx=[MediaAPIRequestContext new];listCtx.data=[NSMutableData data];
                    listCtx.processor=^(NSData *listData,NSURLResponse *listResp,NSError *listErr){
                        NSMutableDictionary *merged=[result mutableCopy];
                        if(!listErr&&listData.length&&listData.length<=maxResponseBytes){
                            id listReply=MediaSanitizedJSONObjectWithData(listData,NULL)?:MediaCMSXMLObject(listData,NULL);
                            if([listReply isKindOfClass:NSDictionary.class]){
                                NSDictionary *listNorm=MediaTVBoxNormalize(@"home",listArgs,tvboxSource,listReply);
                                if([listNorm isKindOfClass:NSDictionary.class]&&[listNorm[@"categories"] count]){
                                    merged[@"categories"]=listNorm[@"categories"];
                                }
                            }
                        }
                        dispatch_async(dispatch_get_main_queue(),^{
                            MediaAPIClient *inner=weakSelf;
                            if(!inner||inner.generation!=generation)return;
                            inner.task=nil;
                            [inner completeResult:merged.copy error:nil operation:operation generation:generation correlationID:correlationID completion:completion];
                        });
                    };
                    client.task=[client dataTaskForOperation:operation request:listReq];
                    [client.contextLock lock];[client.requestContexts setObject:listCtx forKey:client.task];[client.contextLock unlock];
                    [client.task resume];
                    return;
                }
            }
            NSDictionary *monitorSource=tvboxSource?:@{@"port":@(port),@"protocol":@"local-service"};
            MediaAPIRecordAdaptationMonitor(operation?:@"unknown", monitorSource, arguments[@"provider"], arguments, result==NSNull.null?nil:result, failure, (NSInteger)((CACurrentMediaTime()-startedAt)*1000));
            [client completeResult:result==NSNull.null?nil:result error:failure operation:operation generation:generation correlationID:correlationID completion:completion];
        });
    };
    MediaAPIRequestContext *requestContext=[MediaAPIRequestContext new];requestContext.data=[NSMutableData data];requestContext.processor=processor;
    if(self.tvboxSource){
        NSURL *targetURL=request.URL;
        [self.delegateQueue addOperationWithBlock:^{
            BOOL allowed=HostURLIsPublicDestinationInline(targetURL);
            dispatch_async(dispatch_get_main_queue(),^{
                MediaAPIClient *owner=weakSelf;
                if(!owner||owner.generation!=generation)return;
                if(!allowed){
                    NSError *blockedError=[NSError errorWithDomain:@"CCTVHostTVBoxAPI" code:2 userInfo:@{NSLocalizedDescriptionKey:@"TVBox API 请求地址禁止访问内网或保留地址"}];
                    owner.activeRequestID=nil;owner.activeCorrelationID=nil;owner.activeOperation=nil;
                    if(completion)completion(nil,blockedError);
                    return;
                }
                owner.task=[owner dataTaskForOperation:operation request:request];
                [owner.contextLock lock];[owner.requestContexts setObject:requestContext forKey:owner.task];[owner.contextLock unlock];
                [owner.task resume];
            });
        }];
        return;
    }
    self.task=[self dataTaskForOperation:operation request:request];
    [self.contextLock lock];[self.requestContexts setObject:requestContext forKey:self.task];[self.contextLock unlock];
    [self.task resume];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    [self.contextLock lock];MediaAPIRequestContext *context=[self.requestContexts objectForKey:dataTask];if(context)context.response=response;[self.contextLock unlock];
    if(!context){completionHandler(NSURLSessionResponseCancel);return;}
    if(context.parserRequest&&[response isKindOfClass:NSHTTPURLResponse.class]&&[(NSHTTPURLResponse *)response statusCode]>=200&&[(NSHTTPURLResponse *)response statusCode]<300&&MediaParserResponseIsDirectMedia(response)){
        NSURL *finalURL=response.URL;NSURLComponents *parts=[NSURLComponents componentsWithURL:finalURL resolvingAgainstBaseURL:NO];
        if(parts&&[@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]&&parts.host.length&&!parts.user.length&&!parts.password.length){context.parserDirectURL=finalURL.absoluteString;context.parserDirectMIME=response.MIMEType?:@"";completionHandler(NSURLSessionResponseCancel);return;}
    }
    NSUInteger limit=context.parserRequest?1024*1024:[self maximumResponseBytes];
    if(response.expectedContentLength>0&&response.expectedContentLength>(long long)limit){context.failure=[NSError errorWithDomain:@"CCTVHostMedia" code:3 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"资源服务响应超过 %lu MiB",(unsigned long)(limit/(1024*1024))]}];completionHandler(NSURLSessionResponseCancel);return;}
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    [self.contextLock lock];MediaAPIRequestContext *context=[self.requestContexts objectForKey:dataTask];
    NSUInteger limit=context.parserRequest?1024*1024:[self maximumResponseBytes];
    if(context&&context.data.length+data.length<=limit)[context.data appendData:data];
    else if(context&&!context.failure)context.failure=[NSError errorWithDomain:@"CCTVHostMedia" code:3 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"资源服务响应超过 %lu MiB",(unsigned long)(limit/(1024*1024))]}];
    BOOL overLimit=context&&context.failure.code==3;[self.contextLock unlock];if(overLimit)[dataTask cancel];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    [self.contextLock lock];MediaAPIRequestContext *context=[self.requestContexts objectForKey:task];NSUInteger redirectCount=context?++context.redirectCount:NSUIntegerMax;[self.contextLock unlock];
    NSURLComponents *to=[NSURLComponents componentsWithURL:request.URL resolvingAgainstBaseURL:NO];
    BOOL downgrade=[response.URL.scheme.lowercaseString isEqual:@"https"]&&[to.scheme.lowercaseString isEqual:@"http"];
    BOOL valid=context&&!downgrade&&redirectCount<=5&&to.scheme.length&&[@[@"http",@"https"] containsObject:to.scheme.lowercaseString]&&to.host.length&&!to.user.length&&!to.password.length;
    if(valid){
        BOOL srcLoopback=HostURLIsLoopback(response.URL);
        BOOL dstLoopback=HostURLIsLoopback(request.URL);
        if(!(srcLoopback&&dstLoopback)&&!HostURLIsPublicDestinationInline(request.URL))valid=NO;
    }
    if(valid&&![self sameOrigin:response.URL as:request.URL]){
        NSMutableURLRequest *safe=[request mutableCopy];NSURL *sourceURL=[NSURL URLWithString:MediaTVBoxString(self.tvboxSource[@"api"])];BOOL sameHostUpgrade=!context.parserRequest&&[self sameCredentialScope:sourceURL as:response.URL]&&[self sameCredentialScope:sourceURL as:request.URL]&&[response.URL.scheme.lowercaseString isEqual:@"http"]&&[request.URL.scheme.lowercaseString isEqual:@"https"];
        NSString *method=safe.HTTPMethod.uppercaseString?:@"GET";
        if(!sameHostUpgrade&&(!([@[@"GET",@"HEAD"] containsObject:method])||safe.HTTPBody.length||safe.HTTPBodyStream))valid=NO;
        if(sameHostUpgrade){
            NSDictionary *headers=[self.tvboxSource[@"header"] isKindOfClass:NSDictionary.class]?self.tvboxSource[@"header"]:@{};
            for(id rawName in headers){if(![rawName isKindOfClass:NSString.class])continue;NSString *name=rawName;if(MediaTVBoxHeaderIsSensitive(name)&&[headers[name] isKindOfClass:NSString.class]&&MediaTVBoxHeaderAllowed(name,headers[name]))[safe setValue:headers[name] forHTTPHeaderField:name];}
        }else{
            for(NSString *name in safe.allHTTPHeaderFields?:@{})if(MediaTVBoxHeaderIsSensitive(name)||[@[@"referer",@"origin"] containsObject:name.lowercaseString])[safe setValue:nil forHTTPHeaderField:name];
        }
        request=safe;
    }
    completionHandler(valid?request:nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [self.contextLock lock];MediaAPIRequestContext *context=[self.requestContexts objectForKey:task];[self.requestContexts removeObjectForKey:task];NSData *data=[context.data copy];NSURLResponse *response=context.response;NSError *failure=context.failure?:error;void(^processor)(NSData *,NSURLResponse *,NSError *)=[context.processor copy];[self.contextLock unlock];
    if(processor)processor(data?:[NSData data],response,failure);
}
@end
