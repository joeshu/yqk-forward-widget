#import "MediaPackageImporter.h"
#import "ResourceContentInspection.h"
#import "ServiceStore.h"
#import "HostSecureStore.h"
#import <JavaScriptCore/JavaScriptCore.h>
#include <zlib.h>
#include <arpa/inet.h>
#import <CommonCrypto/CommonDigest.h>

static NSUInteger const PackageArchiveLimit=24*1024*1024;
static NSUInteger const PackageFileLimit=8*1024*1024;
static NSUInteger const PackageStandaloneScriptLimit=16*1024*1024;
static NSUInteger const PackageTotalLimit=64*1024*1024;
static NSUInteger const PackageCountLimit=2048;
static BOOL PackageError(NSError **error,NSString *message){if(error)*error=[NSError errorWithDomain:@"CCTVHostPackage" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];return NO;}
// Compile for classification only. Never evaluate plugin code during import.
static BOOL PackageSourceCompilesAsScript(NSString *source){
    if(!source.length)return NO;
    JSContext *context=[JSContext new];if(!context)return NO;
    __block BOOL failed=NO;
    context.exceptionHandler=^(JSContext *ctx,JSValue *exception){failed=YES;};
    context[@"__cctvhostPackageSource"]=source;
    [context evaluateScript:@"new Function(__cctvhostPackageSource);"];
    return !failed&&context.exception==nil;
}
static BOOL PackageWriteNodeModuleType(NSString *path,NSDictionary *metadata,NSString *moduleType,NSError **error){
    if(![metadata isKindOfClass:NSDictionary.class])return YES;
    NSMutableDictionary *updated=[metadata mutableCopy];
    updated[@"type"]=[moduleType isEqual:@"esm"]?@"module":@"commonjs";
    if([updated[@"_cctvhostGeneratedModuleType"] isKindOfClass:NSString.class])updated[@"_cctvhostGeneratedModuleType"]=moduleType;
    NSData *bytes=[NSJSONSerialization dataWithJSONObject:updated options:0 error:error];
    return bytes&&[bytes writeToFile:path options:NSDataWritingAtomic error:error];
}
static BOOL PackageHasRecoverableGeneratedModuleType(NSDictionary *metadata){
    if(![metadata isKindOfClass:NSDictionary.class])return NO;
    return [metadata[@"type"] isEqual:@"module"]&&([metadata[@"_cctvhostGeneratedModuleType"] isEqual:@"esm"]||metadata.count==1);
}
static BOOL PackageMarkGeneratedModuleTypeVerified(NSString *path,NSDictionary *metadata){
    if(![metadata isKindOfClass:NSDictionary.class])return NO;
    NSMutableDictionary *updated=[metadata mutableCopy];
    updated[@"_cctvhostGeneratedModuleType"]=@"esm-verified";
    NSData *bytes=[NSJSONSerialization dataWithJSONObject:updated options:0 error:NULL];
    return bytes&&[bytes writeToFile:path options:NSDataWritingAtomic error:NULL];
}
static NSUInteger PackageScriptReadLimit(NSString *name){return [@[@"js",@"hjs",@"mjs",@"cjs"] containsObject:name.pathExtension.lowercaseString]?PackageStandaloneScriptLimit:PackageFileLimit;}
static NSUInteger PackageInputReadLimit(NSURL *file){NSString *extension=file.pathExtension.lowercaseString;if([extension isEqual:@"zip"])return PackageArchiveLimit;if([extension isEqual:@"idjplugin"])return 2*1024*1024;if([extension isEqual:@"json"])return 512*1024;if([@[@"js",@"hjs",@"mjs",@"cjs"] containsObject:extension])return PackageStandaloneScriptLimit;return PackageFileLimit;}
static uint16_t U16(const uint8_t *b,NSUInteger n){return (uint16_t)b[n]|((uint16_t)b[n+1]<<8);}
static uint32_t U32(const uint8_t *b,NSUInteger n){return (uint32_t)U16(b,n)|((uint32_t)U16(b,n+2)<<16);}
static BOOL SafeRelative(NSString *path){
    if(![path isKindOfClass:NSString.class] || !path.length || [path hasPrefix:@"/"] || [path containsString:@"\\"] || [path containsString:@":"] || [path rangeOfString:[NSString stringWithFormat:@"%C",(unichar)0]].location!=NSNotFound)return NO;
    for(NSString *part in path.pathComponents)if([part isEqual:@".."] || [part isEqual:@"."])return NO;
    return YES;
}
static NSString *PackageExportTarget(id value,BOOL preferESM,NSUInteger depth){
    if(depth>8)return nil;
    if([value isKindOfClass:NSString.class]){
        NSString *target=value;
        if([target hasPrefix:@"./"])target=[target substringFromIndex:2];
        return SafeRelative(target)?target:nil;
    }
    if([value isKindOfClass:NSArray.class]){
        for(id candidate in value){NSString *target=PackageExportTarget(candidate,preferESM,depth+1);if(target.length)return target;}
        return nil;
    }
    if(![value isKindOfClass:NSDictionary.class])return nil;
    NSDictionary *exports=value;
    if(exports[@"."]){exports=exports[@"."];if(![exports isKindOfClass:NSDictionary.class]&&![exports isKindOfClass:NSArray.class]&&![exports isKindOfClass:NSString.class])return nil;}
    else for(id key in exports)if([key isKindOfClass:NSString.class]&&[key hasPrefix:@"."])return nil; // Subpath-only exports do not define the package root.
    NSArray *conditions=preferESM?@[@"import",@"node",@"default",@"require"]:@[@"require",@"node",@"default",@"import"];
    for(NSString *condition in conditions){id candidate=exports[condition];if(candidate){NSString *target=PackageExportTarget(candidate,preferESM,depth+1);if(target.length)return target;}}
    return nil;
}
static NSData *ReadBounded(NSURL *url,NSUInteger limit,NSError **error){
    NSFileHandle *file=[NSFileHandle fileHandleForReadingFromURL:url error:error];if(!file)return nil;
    NSMutableData *bytes=[NSMutableData data];
    @try {
        while(bytes.length<=limit){NSData *part=[file readDataUpToLength:MIN((NSUInteger)65536,limit+1-bytes.length) error:error];if(!part){bytes=nil;break;}if(!part.length)break;[bytes appendData:part];}
    }@catch(NSException *exception){NSLog(@"[CCTVHost] package read raised %@",exception.name);PackageError(error,@"无法读取资源文件");bytes=nil;}
    @finally{[file closeAndReturnError:NULL];}
    if(bytes.length>limit){PackageError(error,@"资源文件超过允许的大小");return nil;}return bytes;
}
static BOOL PythonDeclaresArgument(NSString *source,NSString *argument){
    NSString *pattern=[NSString stringWithFormat:@"add_argument\\s*\\(\\s*['\"]%@['\"]",[NSRegularExpression escapedPatternForString:argument]];
    return [source rangeOfString:pattern options:NSRegularExpressionSearch].location!=NSNotFound;
}
static BOOL PackageContainsNodeCoreImport(NSString *root,NSString *pattern){
    NSRegularExpression *expression=[NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    if(!expression)return NO;
    NSDirectoryEnumerator *files=[NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:root isDirectory:YES] includingPropertiesForKeys:@[NSURLIsRegularFileKey,NSURLFileSizeKey] options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
    NSUInteger scanned=0;
    for(NSURL *url in files){
        NSString *extension=url.pathExtension.lowercaseString;
        if(![@[@"js",@"hjs",@"mjs",@"cjs"] containsObject:extension])continue;
        NSNumber *regular=nil,*size=nil;[url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:NULL];[url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
        NSUInteger length=size.unsignedIntegerValue;if(!regular.boolValue||length>PackageFileLimit||length>PackageTotalLimit-scanned)continue;
        scanned+=length;
        NSData *data=ReadBounded(url,PackageFileLimit,NULL);NSString *source=data?[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]:nil;
        if(source&&[expression firstMatchInString:source options:0 range:NSMakeRange(0,source.length)])return YES;
    }
    return NO;
}
static NSString *PackageBoundedScanWindow(NSString *source, NSUInteger windowBytes) {
    if (!source || source.length <= windowBytes * 2) return source ?: @"";
    return [NSString stringWithFormat:@"%@\n%@", [source substringToIndex:windowBytes], [source substringFromIndex:source.length - windowBytes]];
}
static BOOL MediaAPIMethodDeclaredInSource(NSString *rawSource) {
    NSString *source = PackageBoundedScanWindow(rawSource, 65536);
    // 与 JSPlugins/generic/entry.mjs 的起播校验保持一致：cctvhost.media/1 插件
    // 至少实现 home/category/search/detail/play/channels/catalog/resolve 之一，
    // 或声明 WeBox.define(...) / CatVod QuickJS / 混淆打包影视源。
    if([source rangeOfString:@"WeBox\\s*\\.\\s*define\\s*\\(" options:NSRegularExpressionSearch].location!=NSNotFound)return YES;
    if([source rangeOfString:@"(?:^|[\\s{,;.])(?:async\\s+)?(?:function\\s+)?(home|homeContent|homeVideoContent|category|categoryContent|search|searchContent|detail|detailContent|play|playerContent|channels|catalog|resolve|__jsEvalReturn)\\s*(?:\\(|:|=)" options:NSRegularExpressionSearch].location!=NSNotFound)return YES;
    if([source rangeOfString:@"(?:['\"](?:home|homeContent|homeVideoContent|category|categoryContent|search|searchContent|detail|detailContent|play|playerContent|channels|catalog|resolve)['\"]\\s*(?::|\\]\\s*=))" options:NSRegularExpressionSearch].location!=NSNotFound)return YES;
    if(source.length>=2048 && ([source rangeOfString:@"_0x[0-9a-fA-F]{2,}" options:NSRegularExpressionSearch].location!=NSNotFound || [source rangeOfString:@"eval\\s*\\(\\s*function\\s*\\(\\s*p\\s*,\\s*a\\s*,\\s*c\\s*,\\s*k" options:NSRegularExpressionSearch].location!=NSNotFound))return YES;
    return [source rangeOfString:@"(?:import\\s+(?:[^;]*?\\sfrom\\s+)?['\"]\\.|export\\s+[^;]*?\\sfrom\\s+['\"]\\.|require\\s*\\(\\s*['\"]\\.)" options:NSRegularExpressionSearch].location!=NSNotFound;
}
static NSData *PackageAdaptWeBoxScriptIfNeeded(NSData *bytes) {
    if(!bytes.length || bytes.length>PackageFileLimit)return bytes;
    NSString *text=[[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    if(!text.length)return bytes;
    if([text containsString:@"KVM_WASM_BASE64"] && ![text containsString:@"generatePlayUrlPureJS"]){
        NSString *bundlePath=[NSBundle.mainBundle pathForResource:@"webox-4kvm" ofType:@"js" inDirectory:@"BuiltinMedia"];
        NSData *bundled=bundlePath.length?[NSData dataWithContentsOfFile:bundlePath options:NSDataReadingMappedIfSafe error:NULL]:nil;
        if(bundled.length)return bundled;
    }
    return bytes;
}
static NSString *PackageMD5(NSData *data){
    unsigned char digest[CC_MD5_DIGEST_LENGTH];CC_MD5(data.bytes,(CC_LONG)data.length,digest);
    NSMutableString *value=[NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH*2];for(NSUInteger i=0;i<CC_MD5_DIGEST_LENGTH;i++)[value appendFormat:@"%02x",digest[i]];return value;
}
static BOOL PackageIDJHostPattern(NSString *host){
    if(![host isKindOfClass:NSString.class]||!host.length||host.length>255||[host containsString:@".."]||[host hasSuffix:@"."])return NO;
    NSString *domain=[host hasPrefix:@"*."]?[host substringFromIndex:2]:host;struct in_addr ipv4;struct in6_addr ipv6;if(inet_aton(domain.UTF8String,&ipv4)==1||inet_pton(AF_INET,domain.UTF8String,&ipv4)==1||inet_pton(AF_INET6,domain.UTF8String,&ipv6)==1)return NO;
    static NSRegularExpression *pattern;static dispatch_once_t once;dispatch_once(&once,^{pattern=[NSRegularExpression regularExpressionWithPattern:@"^(?:\\*\\.)?[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$" options:0 error:NULL];});
    return [pattern numberOfMatchesInString:host options:0 range:NSMakeRange(0,host.length)]==1;
}
static NSArray *PackageIDJHosts(id raw,BOOL required,NSError **error){
    if(![raw isKindOfClass:NSArray.class]||[raw count]>(NSUInteger)1024||(required&&![raw count])){PackageError(error,@"iDuanJu 插件域名权限列表无效或超过 1024 项");return nil;}
    NSMutableOrderedSet *clean=[NSMutableOrderedSet orderedSet];for(id value in raw){if(![value isKindOfClass:NSString.class]||!PackageIDJHostPattern(value)){PackageError(error,@"iDuanJu 插件声明了无效的网络域名权限");return nil;}[clean addObject:[value lowercaseString]];}
    return clean.array.copy;
}
static NSDictionary *PackageIDJMetadata(id raw,NSString *mainSource,NSError **error){
    if(![raw isKindOfClass:NSDictionary.class]||![mainSource isKindOfClass:NSString.class]||!mainSource.length||mainSource.length>2*1024*1024){PackageError(error,@"不是有效的 .idjplugin 插件包（缺少 manifest 或 main.js）");return nil;}
    NSDictionary *manifest=[raw isKindOfClass:NSDictionary.class]?raw:@{};
    if(![manifest[@"schema"] isKindOfClass:NSNumber.class]||[manifest[@"schema"] integerValue]!=1){PackageError(error,@"iDuanJu 插件 schema 版本不受支持");return nil;}
    NSString *identifier=[manifest[@"id"] isKindOfClass:NSString.class]?manifest[@"id"]:@"",*name=[manifest[@"name"] isKindOfClass:NSString.class]?manifest[@"name"]:@"",*version=[manifest[@"version"] isKindOfClass:NSString.class]?manifest[@"version"]:@"",*type=[manifest[@"type"] isKindOfClass:NSString.class]?manifest[@"type"]:@"",*entry=[manifest[@"entry"] isKindOfClass:NSString.class]?manifest[@"entry"]:@"",*integrity=[manifest[@"integrity"] isKindOfClass:NSString.class]?manifest[@"integrity"]:@"";
    if(!identifier.length||identifier.length>128||[identifier rangeOfString:@"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$" options:NSRegularExpressionSearch].location==NSNotFound||!name.length||name.length>256||!version.length||version.length>128||![@[@"video",@"shortdrama"] containsObject:type]||![entry isEqual:@"main.js"]){PackageError(error,@"iDuanJu manifest 的 ID、名称、版本、类型或入口无效");return nil;}
    NSString *expected=[integrity hasPrefix:@"sha256-"]?[integrity substringFromIndex:7]:@"";NSData *sourceData=[mainSource dataUsingEncoding:NSUTF8StringEncoding];unsigned char digest[CC_SHA256_DIGEST_LENGTH];CC_SHA256(sourceData.bytes,(CC_LONG)sourceData.length,digest);NSString *actual=[[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
    NSData *expectedBytes=[[NSData alloc] initWithBase64EncodedString:expected options:0];if(expectedBytes.length!=CC_SHA256_DIGEST_LENGTH||![actual isEqual:expected]){PackageError(error,@"iDuanJu 插件 SHA-256 完整性校验失败，未安装");return nil;}
    NSDictionary *permissions=[manifest[@"permissions"] isKindOfClass:NSDictionary.class]?manifest[@"permissions"]:nil;if(!permissions){PackageError(error,@"iDuanJu 插件缺少 permissions 声明");return nil;}
    NSArray *httpHosts=PackageIDJHosts(permissions[@"http"],YES,error);if(!httpHosts)return nil;NSArray *mediaHosts=PackageIDJHosts(permissions[@"media"]?:@[],NO,error);if(!mediaHosts)return nil;
    for(NSString *key in @[@"storage",@"cloudflare",@"login"])if(permissions[key]&&![permissions[key] isKindOfClass:NSNumber.class]){PackageError(error,@"iDuanJu 插件 permissions 字段类型无效");return nil;}
    NSArray *capabilities=[manifest[@"capabilities"] isKindOfClass:NSArray.class]?manifest[@"capabilities"]:@[];NSSet *allowedCapabilities=[NSSet setWithArray:@[@"home",@"category",@"search",@"detail",@"play"]];if(capabilities.count>16){PackageError(error,@"iDuanJu 插件能力列表过长");return nil;}NSMutableOrderedSet *cleanCapabilities=[NSMutableOrderedSet orderedSet];for(id item in capabilities){if(![item isKindOfClass:NSString.class]||![allowedCapabilities containsObject:item]){PackageError(error,@"iDuanJu 插件声明了未知能力");return nil;}[cleanCapabilities addObject:item];}for(NSString *required in @[@"home",@"category",@"search",@"detail",@"play"])if(![cleanCapabilities containsObject:required]){PackageError(error,[NSString stringWithFormat:@"iDuanJu 插件缺少 %@ 能力",required]);return nil;}
    BOOL adult=[manifest[@"adult"] respondsToSelector:@selector(boolValue)]&&[manifest[@"adult"] boolValue];id description=manifest[@"description"];
    if(description&&(![description isKindOfClass:NSString.class]||[description length]>4096)){PackageError(error,@"iDuanJu 插件说明过长或类型无效");return nil;}
    NSMutableDictionary *cleanPermissions=[@{@"http":httpHosts,@"media":mediaHosts} mutableCopy];for(NSString *key in @[@"storage",@"cloudflare",@"login"])if(permissions[key])cleanPermissions[key]=@([permissions[key] boolValue]);
    NSMutableDictionary *cleanManifest=[@{@"schema":@1,@"id":identifier,@"name":name,@"version":version,@"type":type,@"adult":@(adult),@"entry":@"main.js",@"permissions":cleanPermissions, @"capabilities":cleanCapabilities.array} mutableCopy];if([description isKindOfClass:NSString.class]&&[description length])cleanManifest[@"description"]=description;
    NSString *author=[manifest[@"author"] isKindOfClass:NSDictionary.class]&&[manifest[@"author"][ @"name"] isKindOfClass:NSString.class]?manifest[@"author"][ @"name"]:@"";if(author.length&&author.length<=256)cleanManifest[@"author"]=@{@"name":author};
    return cleanManifest.copy;
}
static NSDictionary *PackageIDJStoredMetadata(id raw,NSError **error){
    if(![raw isKindOfClass:NSDictionary.class]){PackageError(error,@"iDuanJu 插件缺少宿主权限元数据");return nil;}NSDictionary *manifest=raw;
    NSString *identifier=[manifest[@"id"] isKindOfClass:NSString.class]?manifest[@"id"]:@"",*name=[manifest[@"name"] isKindOfClass:NSString.class]?manifest[@"name"]:@"",*version=[manifest[@"version"] isKindOfClass:NSString.class]?manifest[@"version"]:@"",*type=[manifest[@"type"] isKindOfClass:NSString.class]?manifest[@"type"]:@"";
    if(![manifest[@"schema"] isKindOfClass:NSNumber.class]||[manifest[@"schema"] integerValue]!=1||!identifier.length||identifier.length>128||[identifier rangeOfString:@"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$" options:NSRegularExpressionSearch].location==NSNotFound||!name.length||name.length>256||!version.length||version.length>128||![@[@"video",@"shortdrama"] containsObject:type]||![manifest[@"entry"] isEqual:@"main.js"]){PackageError(error,@"iDuanJu 插件宿主元数据无效");return nil;}
    NSDictionary *permissions=[manifest[@"permissions"] isKindOfClass:NSDictionary.class]?manifest[@"permissions"]:nil;if(!permissions){PackageError(error,@"iDuanJu 插件缺少 permissions 声明");return nil;}NSArray *http=PackageIDJHosts(permissions[@"http"],YES,error),*media=PackageIDJHosts(permissions[@"media"]?:@[],NO,error);if(!http||!media)return nil;
    NSArray *caps=[manifest[@"capabilities"] isKindOfClass:NSArray.class]?manifest[@"capabilities"]:@[];NSSet *allowed=[NSSet setWithArray:@[@"home",@"category",@"search",@"detail",@"play"]];NSMutableOrderedSet *cleanCaps=[NSMutableOrderedSet orderedSet];for(id cap in caps){if(![cap isKindOfClass:NSString.class]||![allowed containsObject:cap]){PackageError(error,@"iDuanJu 插件宿主能力元数据无效");return nil;}[cleanCaps addObject:cap];}for(NSString *cap in @[@"home",@"category",@"search",@"detail",@"play"])if(![cleanCaps containsObject:cap]){PackageError(error,@"iDuanJu 插件缺少必要能力");return nil;}
    NSMutableDictionary *cleanPermissions=[@{@"http":http,@"media":media} mutableCopy];for(NSString *key in @[@"storage",@"cloudflare",@"login"])if(permissions[key]){if(![permissions[key] isKindOfClass:NSNumber.class]){PackageError(error,@"iDuanJu 插件 permissions 字段类型无效");return nil;}cleanPermissions[key]=@([permissions[key] boolValue]);}
    NSMutableDictionary *clean=[@{@"schema":@1,@"id":identifier,@"name":name,@"version":version,@"type":type,@"adult":@([manifest[@"adult"] boolValue]),@"entry":@"main.js",@"permissions":cleanPermissions,@"capabilities":cleanCaps.array} mutableCopy];NSString *description=[manifest[@"description"] isKindOfClass:NSString.class]?manifest[@"description"]:@"";if(description.length&&description.length<=4096)clean[@"description"]=description;NSString *author=[manifest[@"author"] isKindOfClass:NSDictionary.class]&&[manifest[@"author"][ @"name"] isKindOfClass:NSString.class]?manifest[@"author"][ @"name"]:@"";if(author.length&&author.length<=256)clean[@"author"]=@{@"name":author};return clean.copy;
}
static NSDictionary *PackageIPlayrRule(id value,NSError **error){
    if(![value isKindOfClass:NSDictionary.class]){PackageError(error,@"WeBox iPlayr 规则不是 JSON 对象");return nil;}
    NSDictionary *rule=value;NSArray *categories=[rule[@"category"] isKindOfClass:NSArray.class]?rule[@"category"]:@[];
    NSArray *required=@[@"vod_node",@"vod_title",@"vod_link_id",@"playlist_group_node",@"playlist_title",@"playlist_link_id"];
    if(!categories.count||categories.count>128){PackageError(error,@"WeBox iPlayr 规则缺少有效分类");return nil;}
    for(id category in categories){if(![category isKindOfClass:NSDictionary.class]||![category[@"title"] isKindOfClass:NSString.class]||![category[@"url0"] isKindOfClass:NSString.class]||![category[@"url1"] isKindOfClass:NSString.class]){PackageError(error,@"WeBox iPlayr 分类模板无效");return nil;}for(NSString *key in @[@"url0",@"url1"]){NSString *raw=category[key];NSURLComponents *parts=[NSURLComponents componentsWithString:raw];if(raw.length>4096||![@[@"http",@"https"] containsObject:parts.scheme.lowercaseString]||!parts.host.length||parts.user.length||parts.password.length){PackageError(error,@"WeBox iPlayr 分类地址无效");return nil;}}}
    for(NSString *field in required)if(![rule[field] isKindOfClass:NSString.class]||![rule[field] length]||[rule[field] length]>1024){PackageError(error,[NSString stringWithFormat:@"WeBox iPlayr 规则缺少 %@",field]);return nil;}
    for(NSString *field in @[@"vod_info",@"vod_score",@"vod_image_id",@"vod_image_regex",@"vod_image_url",@"vod_link_url",@"play_regex",@"play_url",@"playlist_info",@"search_vod_node",@"search_vod_title",@"search_vod_image_id",@"search_vod_image_regex",@"search_vod_image_url",@"search_vod_link_id",@"search_vod_link_url",@"search_url_other_page"])if(rule[field]&&(![rule[field] isKindOfClass:NSString.class]||[rule[field] length]>4096)){PackageError(error,[NSString stringWithFormat:@"WeBox iPlayr 字段 %@ 类型无效或过长",field]);return nil;}
    if(![rule[@"search_flag"] respondsToSelector:@selector(boolValue)]||![rule[@"search_flag"] boolValue]||![rule[@"search_url_first_page"] isKindOfClass:NSString.class]||[rule[@"search_url_first_page"] length]>4096){PackageError(error,@"WeBox iPlayr 搜索规则不完整");return nil;}
    NSString *title=[rule[@"title"] isKindOfClass:NSString.class]?rule[@"title"]:@"WeBox iPlayr 规则";if(title.length>256){PackageError(error,@"WeBox iPlayr 规则名称过长");return nil;}
    NSData *encoded=[NSJSONSerialization dataWithJSONObject:rule options:0 error:error];if(encoded.length>512*1024){PackageError(error,@"WeBox iPlayr 规则超过 512 KiB");return nil;}return rule;
}
static BOOL VerifyPackageChecksum(NSString *root,NSString *filename,NSError **error){
    NSString *checksumPath=[root stringByAppendingPathComponent:[filename stringByAppendingString:@".md5"]];
    if(![NSFileManager.defaultManager fileExistsAtPath:checksumPath])return YES;
    NSData *checksumData=ReadBounded([NSURL fileURLWithPath:checksumPath],512,error);
    NSString *text=checksumData?[[NSString alloc] initWithData:checksumData encoding:NSUTF8StringEncoding]:nil;
    NSString *token=[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    token=[[token componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] firstObject];
    if(token.length!=32||[token rangeOfString:@"^[0-9a-fA-F]{32}$" options:NSRegularExpressionSearch].location==NSNotFound)return PackageError(error,[NSString stringWithFormat:@"%@ 的 MD5 文件格式无效",filename]);
    NSString *targetPath=[root stringByAppendingPathComponent:filename];
    NSData *target=ReadBounded([NSURL fileURLWithPath:targetPath],PackageScriptReadLimit(filename),error);
    if(!target)return PackageError(error,[NSString stringWithFormat:@"%@ 的 MD5 校验文件存在，但内容文件缺失或超出大小限制",filename]);
    if(![[PackageMD5(target) lowercaseString] isEqual:token.lowercaseString])return PackageError(error,[NSString stringWithFormat:@"%@ 与 ZIP 内 MD5 校验值不一致，未导入",filename]);
    return YES;
}
static NSString *SuggestedPythonHTTPArguments(NSString *source){
    // Only pass launch flags when the imported script explicitly declares the
    // compatible argparse options. Generic Python HTTP services keep their
    // original argv so unknown flags cannot prevent them from starting.
    BOOL hasLongPort=PythonDeclaresArgument(source,@"--port");
    BOOL hasShortPort=!hasLongPort && PythonDeclaresArgument(source,@"-p");
    BOOL positional=!hasLongPort && !hasShortPort && PythonDeclaresArgument(source,@"port");
    if(!hasLongPort && !hasShortPort && !positional)return @"";
    NSMutableArray<NSString *> *arguments=[NSMutableArray array];
    if(hasLongPort)[arguments addObject:@"--port"];
    else if(hasShortPort)[arguments addObject:@"-p"];
    [arguments addObject:@"{port}"];
    if(PythonDeclaresArgument(source,@"--bind"))[arguments addObjectsFromArray:@[@"--bind",@"{bind}"]];
    else if(PythonDeclaresArgument(source,@"--host"))[arguments addObjectsFromArray:@[@"--host",@"{bind}"]];
    if(PythonDeclaresArgument(source,@"--serve"))[arguments addObject:@"--serve"];
    if(PythonDeclaresArgument(source,@"--data-dir"))[arguments addObjectsFromArray:@[@"--data-dir",@"{dataDir}"]];
    if(PythonDeclaresArgument(source,@"--cache-mb"))[arguments addObjectsFromArray:@[@"--cache-mb",@"32"]];
    if(PythonDeclaresArgument(source,@"--no-engine"))[arguments addObject:@"--no-engine"];
    // This desktop variant has perpetual heartbeat/refresh/retry loops and no
    // cooperative stop hook. Its declared 1080p mode keeps those loops dormant.
    if(PythonDeclaresArgument(source,@"--no-4k") && [source containsString:@"heartbeat-keeper"] && ![source containsString:@"_cctvhost_stop_service"])[arguments addObject:@"--no-4k"];
    return [arguments componentsJoinedByString:@"|"];
}
static BOOL ExtractZip(NSData *data,NSString *directory,NSError **error){
    const uint8_t *b=data.bytes;NSUInteger length=data.length;if(length<22)return PackageError(error,@"ZIP 文件不完整");
    NSUInteger eocd=NSNotFound,minimum=length>65557?length-65557:0;
    for(NSUInteger p=length-22;;p--){if(U32(b,p)==0x06054b50 && p+22+U16(b,p+20)==length){eocd=p;break;}if(p==minimum)break;}
    if(eocd==NSNotFound)return PackageError(error,@"未找到有效 ZIP 目录");
    NSUInteger count=U16(b,eocd+10),size=U32(b,eocd+12),offset=U32(b,eocd+16);
    if(U16(b,eocd+4)||U16(b,eocd+6)||count!=U16(b,eocd+8)||!count||count>PackageCountLimit||offset+size>eocd)return PackageError(error,@"不支持分卷、ZIP64 或包含过多文件的资源包");
    NSUInteger p=offset,total=0;NSMutableSet *names=[NSMutableSet set];NSFileManager *fm=NSFileManager.defaultManager;
    for(NSUInteger index=0;index<count;index++){
        if(p+46>offset+size || U32(b,p)!=0x02014b50)return PackageError(error,@"ZIP 目录损坏");
        NSUInteger flags=U16(b,p+8),method=U16(b,p+10),crc=U32(b,p+16),compressed=U32(b,p+20),expanded=U32(b,p+24),nameLength=U16(b,p+28),extra=U16(b,p+30),comment=U16(b,p+32),local=U32(b,p+42);
        uint32_t attributes=U32(b,p+38);NSUInteger kind=(attributes>>16)&0170000;
        if(p+46+nameLength+extra+comment>offset+size || !nameLength || flags&1 || (method!=0 && method!=8) || compressed>PackageArchiveLimit || expanded>PackageFileLimit || expanded>PackageTotalLimit-total || local>=offset || kind==0120000 || (kind && kind!=0100000 && kind!=0040000))return PackageError(error,@"ZIP 含不支持的压缩、加密、链接或超出限制的文件");
        NSData *nameData=[data subdataWithRange:NSMakeRange(p+46,nameLength)];NSString *name=[[NSString alloc] initWithData:nameData encoding:NSUTF8StringEncoding];
        if(!SafeRelative(name))return PackageError(error,@"ZIP 文件路径无效或超出资源目录");
        NSString *key=name.precomposedStringWithCanonicalMapping.lowercaseString;
        if([names containsObject:key])return PackageError(error,@"ZIP 中存在重复或大小写冲突的路径");[names addObject:key];
        BOOL isDirectory=[name hasSuffix:@"/"];
        if(kind==0040000 && !isDirectory)return PackageError(error,@"ZIP 目录类型与路径不一致");
        if(local+30>offset || U32(b,local)!=0x04034b50 || U16(b,local+8)!=method || (U16(b,local+6)&1))return PackageError(error,@"ZIP 文件头无效");
        NSUInteger localName=U16(b,local+26),body=local+30+localName+U16(b,local+28);
        if(body>offset || compressed>offset-body || localName!=nameLength || memcmp(b+local+30,nameData.bytes,nameLength)!=0)return PackageError(error,@"ZIP 数据范围或文件名不一致");
        NSString *target=[directory stringByAppendingPathComponent:name];
        if(isDirectory){if(expanded)return PackageError(error,@"ZIP 目录项大小无效");if(![fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:error])return NO;}
        else {
            NSMutableData *output=[NSMutableData dataWithLength:expanded];
            if(method==0){if(compressed!=expanded)return PackageError(error,@"ZIP 未压缩文件大小不一致");if(expanded)memcpy(output.mutableBytes,b+body,expanded);}
            else {
                uint8_t empty=0;z_stream stream={0};stream.next_in=(Bytef *)(b+body);stream.avail_in=(uInt)compressed;stream.next_out=expanded?output.mutableBytes:&empty;stream.avail_out=(uInt)MAX(expanded,(NSUInteger)1);
                if(inflateInit2(&stream,-MAX_WBITS)!=Z_OK)return PackageError(error,@"无法初始化 ZIP 解压器");int result=inflate(&stream,Z_FINISH);inflateEnd(&stream);
                if(result!=Z_STREAM_END || stream.total_out!=expanded || stream.total_in!=compressed)return PackageError(error,@"ZIP 文件解压失败或超出声明大小");
            }
            if(crc32(0L,output.bytes,(uInt)output.length)!=crc)return PackageError(error,@"ZIP 文件校验失败");
            if(![fm createDirectoryAtPath:target.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:error] || ![output writeToFile:target options:NSDataWritingAtomic error:error])return NO;
            total+=expanded;
        }
        p+=46+nameLength+extra+comment;
    }
    return p==offset+size?YES:PackageError(error,@"ZIP 目录长度不一致");
}

static id PackagePlistSafeValue(id value) {
    if (!value || value == NSNull.null) return nil;
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSData.class] || [value isKindOfClass:NSDate.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) {
        double d = [value doubleValue];
        return (isnan(d) || isinf(d)) ? nil : value;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:[(NSArray *)value count]];
        for (id item in (NSArray *)value) {
            id safe = PackagePlistSafeValue(item);
            if (safe) [out addObject:safe];
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)value count]];
        for (id k in (NSDictionary *)value) {
            if (![k isKindOfClass:NSString.class]) continue;
            id safe = PackagePlistSafeValue([(NSDictionary *)value objectForKey:k]);
            if (safe) out[k] = safe;
        }
        return out;
    }
    return nil;
}

@implementation MediaPackageImporter
+ (void)migrateLegacyRuntimeMetadata {
    @synchronized(ServiceStore.class){
    [ServiceStore services]; // Resolve sandbox-relative package paths first.
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    NSMutableArray *services=[[defaults arrayForKey:@"pythonServices"] mutableCopy];
    if(!services.count)return;
    BOOL changed=NO;
    for(NSUInteger index=0;index<services.count;index++){
        id rawService=services[index];
        if(![rawService isKindOfClass:NSDictionary.class])continue;
        NSDictionary *service=(NSDictionary *)rawService;NSDictionary *manifest=service[@"manifest"];
        NSString *root=service[@"packageRoot"];
        BOOL catpaw=[service[@"protocol"] isEqual:@"catpaw-http"];
        BOOL nodeEngine=[service[@"engine"] isEqual:@"node"];
        if([service[@"builtin"] boolValue] || (![service[@"engine"] isEqual:@"javascript"] && !nodeEngine && !catpaw) ||
           ![manifest isKindOfClass:NSDictionary.class] || ![root isKindOfClass:NSString.class] || !root.length)continue;
        if(nodeEngine){NSString *path=[root stringByAppendingPathComponent:@"package.json"];NSData *bytes=ReadBounded([NSURL fileURLWithPath:path],65536,NULL);NSDictionary *metadata=bytes?[NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL]:nil;if(!PackageHasRecoverableGeneratedModuleType(metadata))continue;}
        NSDictionary *detected=[self inspectDirectory:root error:NULL];
        if(![detected[@"runtime"] isEqual:@"node"])continue;
        NSString *packagePath=[root stringByAppendingPathComponent:@"package.json"];
        NSData *packageBytes=ReadBounded([NSURL fileURLWithPath:packagePath],65536,NULL);
        NSDictionary *packageMetadata=packageBytes?[NSJSONSerialization JSONObjectWithData:packageBytes options:0 error:NULL]:nil;
        if(PackageHasRecoverableGeneratedModuleType(packageMetadata)){
            if(![detected[@"moduleType"] isEqual:@"esm"]){if(!PackageWriteNodeModuleType(packagePath,packageMetadata,@"commonjs",NULL))continue;}
            else if(![packageMetadata[@"_cctvhostGeneratedModuleType"] isEqual:@"esm-verified"]&&!PackageMarkGeneratedModuleTypeVerified(packagePath,packageMetadata))continue;
        }
        BOOL sameMetadata=[manifest[@"runtime"] isEqual:detected[@"runtime"]]&&[manifest[@"protocol"] isEqual:detected[@"protocol"]]&&[manifest[@"moduleType"] isEqual:detected[@"moduleType"]]&&[(manifest[@"configEntry"]?:@"") isEqual:(detected[@"configEntry"]?:@"")];
        if(sameMetadata)continue;
        NSMutableDictionary *updatedManifest=[detected mutableCopy];
        [updatedManifest removeObjectForKey:@"packageRoot"];
        if(manifest[@"options"] && !updatedManifest[@"options"])updatedManifest[@"options"]=manifest[@"options"];
        NSMutableDictionary *updatedService=[service mutableCopy];
        updatedService[@"manifest"]=updatedManifest;
        updatedService[@"engine"]=updatedManifest[@"runtime"];
        updatedService[@"protocol"]=updatedManifest[@"protocol"];
        services[index]=updatedService;changed=YES;
    }
    if(changed)[defaults setObject:services forKey:@"pythonServices"];
    }
}

+ (NSDictionary *)inspectDirectory:(NSString *)directory error:(NSError **)error {
    return [self inspectDirectory:directory runtimeHint:nil error:error];
}

+ (NSDictionary *)inspectDirectory:(NSString *)directory runtimeHint:(NSString *)runtimeHint error:(NSError **)error {
    NSFileManager *fm=NSFileManager.defaultManager;NSString *root=directory;
    NSArray *visible=[[fm contentsOfDirectoryAtPath:root error:error] filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *name,NSDictionary *bindings){return ![name hasPrefix:@"."] && ![name isEqual:@"__MACOSX"];}]];
    if(visible.count==1){BOOL isDirectory=NO;NSString *nested=[root stringByAppendingPathComponent:visible.firstObject];if([fm fileExistsAtPath:nested isDirectory:&isDirectory] && isDirectory)root=nested;}
    // Local CatPaw ZIPs commonly ship index.js.md5 and index.config.js.md5.
    // Verify those claims before the package is installed or its code is run.
    NSMutableArray *verifiedLocalChecksums=[NSMutableArray array];
    for(NSString *filename in @[@"index.js",@"index.config.js"]){NSString *sidecar=[root stringByAppendingPathComponent:[filename stringByAppendingString:@".md5"]];if([fm fileExistsAtPath:sidecar]){if(!VerifyPackageChecksum(root,filename,error))return nil;[verifiedLocalChecksums addObject:filename];}}
    NSData *manifestData=ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"cctvhost.json"]],65536,NULL);
    if(!manifestData && [fm fileExistsAtPath:[root stringByAppendingPathComponent:@"cctvhost.json"]]){PackageError(error,@"cctvhost.json 无法读取或超过 64 KB");return nil;}
    id manifest=manifestData?[NSJSONSerialization JSONObjectWithData:manifestData options:0 error:NULL]:nil;
    if(manifestData && ![manifest isKindOfClass:NSDictionary.class]){PackageError(error,@"cctvhost.json 不是有效 JSON 对象");return nil;}
    NSMutableDictionary *result=[manifest?:@{} mutableCopy];
    for(NSString *key in @[@"entry",@"runtime",@"protocol",@"moduleType",@"name",@"version",@"pluginVersion"])if(result[key] && ![result[key] isKindOfClass:NSString.class]){PackageError(error,@"资源清单字段类型错误");return nil;}
    if(result[@"schemaVersion"] && (![result[@"schemaVersion"] isKindOfClass:NSNumber.class] || [result[@"schemaVersion"] integerValue]!=1)){PackageError(error,@"不支持此资源清单版本");return nil;}
    NSData *packageData=ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"package.json"]],65536,NULL);
    id package=packageData?[NSJSONSerialization JSONObjectWithData:packageData options:0 error:NULL]:nil;if(![package isKindOfClass:NSDictionary.class])package=@{};
    for(NSString *key in @[@"module",@"main",@"name",@"type",@"version"])if(package[key] && ![package[key] isKindOfClass:NSString.class]){PackageError(error,@"package.json 字段类型错误");return nil;}
    for(NSString *key in @[@"version",@"pluginVersion"])if([result[key] length]>128 || [package[@"version"] length]>128){PackageError(error,@"资源版本标识超过 128 个字符");return nil;}
    NSString *entry=result[@"entry"];
    if(!entry.length){
        NSString *exportEntry=PackageExportTarget(package[@"exports"],[package[@"type"] isEqual:@"module"],0);
        if(exportEntry.length && [fm fileExistsAtPath:[root stringByAppendingPathComponent:exportEntry]])entry=exportEntry;
        if(!entry.length)entry=package[@"module"]?:package[@"main"];
        if([entry hasPrefix:@"./"])entry=[entry substringFromIndex:2];
        if(!entry.length)for(NSString *candidate in @[@"index.js",@"index.mjs",@"index.cjs",@"src/index.js",@"src/index.mjs",@"nodejs/src/index.js",@"spider.py",@"main.py"]){if([fm fileExistsAtPath:[root stringByAppendingPathComponent:candidate]]){entry=candidate;break;}}
        if(!entry.length){NSMutableArray *candidates=[NSMutableArray array],*pythonServers=[NSMutableArray array];for(NSString *name in [fm contentsOfDirectoryAtPath:root error:NULL])if([@[@"py",@"js",@"hjs",@"mjs",@"cjs"] containsObject:name.pathExtension.lowercaseString]){[candidates addObject:name];if([name.pathExtension.lowercaseString isEqual:@"py"]){NSString *source=[[NSString alloc] initWithData:ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:name]],PackageFileLimit,NULL) encoding:NSUTF8StringEncoding];if([source containsString:@"ThreadingHTTPServer"] && PythonDeclaresArgument(source,@"--bind") && (PythonDeclaresArgument(source,@"port") || PythonDeclaresArgument(source,@"--port")))[pythonServers addObject:name];}}if(candidates.count==1)entry=candidates.firstObject;else if(pythonServers.count==1)entry=pythonServers.firstObject;}
    }
    if(!SafeRelative(entry) || ![fm fileExistsAtPath:[root stringByAppendingPathComponent:entry]]){PackageError(error,@"无法识别入口；请在 cctvhost.json 中指定 entry");return nil;}
    NSString *text=[[NSString alloc] initWithData:ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:entry]],PackageScriptReadLimit(entry),error) encoding:NSUTF8StringEncoding];if(!text.length){PackageError(error,@"入口不是有效 UTF-8 文本或文件过大");return nil;}
    if([entry.pathExtension.lowercaseString isEqual:@"hjs"]){
        id envelope=[NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
        if([envelope isKindOfClass:NSDictionary.class]&&[envelope[@"alg"] isKindOfClass:NSString.class]&&[envelope[@"cipher"] isKindOfClass:NSString.class]&&[envelope[@"iv"] isKindOfClass:NSString.class]){
            PackageError(error,@"此 HJS 是加密模块，不是 JavaScript 明文。需要发布方提供适用于 CCTVHost 的明文模块或授权解密接口；当前无法执行此加密包。");return nil;
        }
    }
    NSString *runtime=result[@"runtime"],*protocol=result[@"protocol"],*moduleType=result[@"moduleType"];
    NSString *routerPath=[entry.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"router.js"];
    if([routerPath isEqual:@"./router.js"])routerPath=@"router.js";
    NSData *routerData=ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:routerPath]],PackageFileLimit,NULL);
    NSString *routerText=[[NSString alloc] initWithData:routerData encoding:NSUTF8StringEncoding]?:@"";
    if(!routerText.length && [fm fileExistsAtPath:[root stringByAppendingPathComponent:@"src/router.js"]])routerText=[[NSString alloc] initWithData:ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"src/router.js"]],PackageFileLimit,NULL) encoding:NSUTF8StringEncoding]?:@"";
    NSString *serviceText=[NSString stringWithFormat:@"%@\n%@",text,routerText];
    NSDictionary *nanoDeclaration=nil;
    static NSRegularExpression *nanoRe=nil;
    static dispatch_once_t nanoRegexOnce;
    dispatch_once(&nanoRegexOnce,^{
        nanoRe=[NSRegularExpression regularExpressionWithPattern:@"/\\*\\s*nanoTV-declaration\\s*([\\s\\S]*?)\\s*\\*/" options:0 error:NULL];
    });
    NSTextCheckingResult *nanoMatch=[nanoRe firstMatchInString:text options:0 range:NSMakeRange(0,text.length)];
    if(nanoMatch){NSString *json=[text substringWithRange:[nanoMatch rangeAtIndex:1]];NSData *jsonData=[json dataUsingEncoding:NSUTF8StringEncoding];id parsed=jsonData?[NSJSONSerialization JSONObjectWithData:jsonData options:0 error:NULL]:nil;if([parsed isKindOfClass:NSDictionary.class])nanoDeclaration=parsed;else{PackageError(error,@"NanoTV 声明头不是有效 JSON");return nil;}}
    NSDictionary *nanoManifest=[nanoDeclaration[@"manifest"] isKindOfClass:NSDictionary.class]?nanoDeclaration[@"manifest"]:@{};
    NSArray *nanoCapabilities=[nanoManifest[@"capabilities"] isKindOfClass:NSArray.class]?nanoManifest[@"capabilities"]:@[];
    NSArray *nanoHosts=[nanoManifest[@"networkHosts"] isKindOfClass:NSArray.class]?nanoManifest[@"networkHosts"]:@[];
    BOOL nanoMetadataValid=nanoCapabilities.count>0&&nanoCapabilities.count<=32&&nanoHosts.count>0&&nanoHosts.count<=64;
    for(id value in nanoCapabilities)if(![value isKindOfClass:NSString.class]||[value length]>64)nanoMetadataValid=NO;
    NSString *hostPattern=@"^\\.?[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$";
    for(NSString *field in @[@"networkHosts",@"mediaHosts",@"mediaCredentialHosts"]){id values=nanoManifest[field];if(!values)continue;if(![values isKindOfClass:NSArray.class]||![values count]||[values count]>64){nanoMetadataValid=NO;continue;}for(id value in values)if(![value isKindOfClass:NSString.class]||[value length]>255||[value rangeOfString:hostPattern options:NSRegularExpressionSearch].location==NSNotFound)nanoMetadataValid=NO;}
    BOOL nanoEntry=[text rangeOfString:@"(?:globalThis|g)\\s*\\.\\s*nanoService\\s*=" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL nanoServiceV2=[nanoDeclaration[@"declarationVersion"] isKindOfClass:NSNumber.class]&&[nanoDeclaration[@"declarationVersion"] integerValue]==1&&[nanoManifest[@"apiVersion"] isKindOfClass:NSNumber.class]&&[nanoManifest[@"apiVersion"] integerValue]==2&&[nanoManifest[@"id"] isKindOfClass:NSString.class]&&[nanoManifest[@"id"] length]>0&&nanoMetadataValid&&[nanoCapabilities containsObject:@"http"]&&nanoEntry;
    if(nanoDeclaration && !nanoServiceV2){PackageError(error,@"NanoTV 声明不完整或版本不受支持");return nil;}
    BOOL catSpiderRoute=[serviceText rangeOfString:@"fastify\\s*\\.\\s*(?:post|route)\\s*\\(" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL catSpider=catSpiderRoute && [serviceText containsString:@"/home"] && [serviceText containsString:@"/detail"] && [serviceText containsString:@"/play"] && [serviceText rangeOfString:@"\\bmeta\\b" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL catpawStart=[text rangeOfString:@"(?:export\\s+)?(?:async\\s+)?function\\s+start\\s*\\(|(?:const|let|var)\\s+start\\s*=|export\\s*\\{[^}]*\\bstart\\b" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL catpawEntry=catpawStart && ([text containsString:@"listen"] || [text containsString:@"serverFactory"]);
    BOOL catpawRouter=[serviceText containsString:@"/config"] && [serviceText containsString:@"/spider"] && [serviceText containsString:@"video"] && [serviceText containsString:@"sites"];
    // The bundled CatPaw local package is an ESM Fastify application that
    // publishes its app as globalThis.Pans for the caller to listen on.
    BOOL catpawAppBundle=catpawRouter && [text rangeOfString:@"globalThis\\s*\\.\\s*Pans\\s*=\\s*await" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL catpawNativeHooks=[text containsString:@"catServerFactory"] && [text containsString:@"catDartServerPort"] && [text containsString:@"module.exports"];
    BOOL catpawOpen=(catpawEntry||catpawAppBundle||catpawNativeHooks)&&catpawRouter;
    BOOL hamoSourceType=[text rangeOfString:@"\\btype\\s*:\\s*'source'" options:NSRegularExpressionSearch].location!=NSNotFound || [text rangeOfString:@"\\btype\\s*:\\s*\"source\"" options:NSRegularExpressionSearch].location!=NSNotFound || [entry.pathExtension.lowercaseString isEqual:@"hjs"] || [text rangeOfString:@"(?:Hawk|Hamo)\\s*\\.\\s*define\\s*\\(" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL hamoSourceV3=[entry.pathExtension.lowercaseString isEqual:@"hjs"] || ((([text rangeOfString:@"\\bapiVersion\\s*:\\s*3\\b" options:NSRegularExpressionSearch].location!=NSNotFound && hamoSourceType) || [text rangeOfString:@"(?:Hawk|Hamo)\\s*\\.\\s*define\\s*\\(" options:NSRegularExpressionSearch].location!=NSNotFound) && ([text rangeOfString:@"(?:async\\s+)?function\\s+(?:home|category|detail|resolve|play)\\s*\\(|\\b(?:home|category|detail|resolve|play)\\s*:" options:NSRegularExpressionSearch].location!=NSNotFound));
    BOOL widgetExtractor=[text containsString:@"WidgetMetadata"] && [text containsString:@"Widget.http"] && [text rangeOfString:@"(?:async\\s+)?function\\s+loadResource\\s*\\(" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL weboxSource=[text rangeOfString:@"WeBox\\s*\\.\\s*define\\s*\\(" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL catVodMethods=[text rangeOfString:@"(?:(?:async\\s+)?(?:home|homeContent|homeVideoContent)\\s*\\(|\\b(?:home|homeContent|homeVideoContent)\\s*:\\s*(?:async\\s*)?(?:function\\b|\\())" options:NSRegularExpressionSearch].location!=NSNotFound && [text rangeOfString:@"(?:(?:async\\s+)?(?:category|categoryContent)\\s*\\(|\\b(?:category|categoryContent)\\s*:\\s*(?:async\\s*)?(?:function\\b|\\())" options:NSRegularExpressionSearch].location!=NSNotFound && [text rangeOfString:@"(?:(?:async\\s+)?(?:detail|detailContent)\\s*\\(|\\b(?:detail|detailContent)\\s*:\\s*(?:async\\s*)?(?:function\\b|\\())" options:NSRegularExpressionSearch].location!=NSNotFound && [text rangeOfString:@"(?:(?:async\\s+)?(?:play|playerContent)\\s*\\(|\\b(?:play|playerContent)\\s*:\\s*(?:async\\s*)?(?:function\\b|\\())" options:NSRegularExpressionSearch].location!=NSNotFound;
    BOOL catVodObfuscated=!weboxSource && [entry.pathExtension.lowercaseString hasSuffix:@"js"] && text.length>=2048 && ([text rangeOfString:@"_0x[0-9a-fA-F]{2,}" options:NSRegularExpressionSearch].location!=NSNotFound || [text rangeOfString:@"eval\\s*\\(\\s*function\\s*\\(\\s*p\\s*,\\s*a\\s*,\\s*c\\s*,\\s*k" options:NSRegularExpressionSearch].location!=NSNotFound);
    BOOL catVodQuickJS=!weboxSource && ((catVodMethods && ([text containsString:@"export default"] || [text containsString:@"module.exports"] || [text containsString:@"homeContent"] || [text containsString:@"playerContent"])) || [text containsString:@"__jsEvalReturn"] || catVodObfuscated);
    if(nanoServiceV2){runtime=@"node";protocol=@"nanotv-service-v2";moduleType=@"script";}
    if(!runtime.length && [entry.pathExtension.lowercaseString isEqual:@"py"])runtime=@"python";
    if([protocol isEqual:@"tvbox"] || [protocol isEqual:@"tvbox-js"] || [protocol isEqual:@"catvod-quickjs"] || [protocol isEqual:@"catvod-open-js"])protocol=@"catvod-js";
    if([protocol isEqual:@"catvod-open"])protocol=catpawOpen?@"catpaw-http":@"catvod-js";
    BOOL protocolDefaulted=NO;
    if(!protocol.length){
        if([runtime isEqual:@"python"]){protocol=[text rangeOfString:@"class Spider"].location!=NSNotFound?@"python-spider":@"python-http";}
        else if(hamoSourceV3){runtime=@"javascript";protocol=@"hamo-source-v3";}
        else if(weboxSource){if(!runtime.length)runtime=@"javascript";protocol=@"cctvhost.media/1";moduleType=@"script";}
        else if(widgetExtractor){runtime=@"node";protocol=@"widget-extractor";}
        else if(catpawOpen){runtime=@"node";protocol=@"catpaw-http";}
        else if([text containsString:@"createService"] && [text containsString:@"/config"] && [text containsString:@"/spider/"]){runtime=@"node";protocol=@"catpaw-http";}
        else if([text containsString:@"deferredRef"] && [text containsString:@"resolve"] && [text containsString:@"fetch"]){runtime=@"node";protocol=@"iptv-extractor";}
        else if([text rangeOfString:@"(?:(?:var|let|const)\\s+rule\\s*=|(?:^|[;\\n])\\s*(?:window\\.|globalThis\\.)?rule\\s*=\\s*\\{)" options:NSRegularExpressionSearch].location!=NSNotFound)protocol=@"drpy";
        else if(catSpider)protocol=@"catvod-spider";
        else if(catVodQuickJS)protocol=@"catvod-js";
        else if([text containsString:@"vod_play_from"] || [text containsString:@"vod_id"] || [text containsString:@"vod_play_url"] || [text containsString:@"playerContent"] || [text containsString:@"detailContent"] || [text containsString:@"homeContent"])protocol=@"catvod-js";
        else {protocol=@"cctvhost.media/1";protocolDefaulted=YES;}
    }
    if(protocolDefaulted && !MediaAPIMethodDeclaredInSource(text)){PackageError(error,@"未实现 cctvhost.media/1 接口：入口未定义 home/category/search/detail/play/channels/catalog/resolve 中的任一方法；若为规则配置请改用对应协议，或在 cctvhost.json 中声明 protocol");return nil;}
    if([runtime isEqual:@"python"])moduleType=@"script";
    if(!moduleType.length){
        BOOL bundledCommonJS=[text rangeOfString:@"(?:^|[;\\n}])\\s*module\\s*\\.\\s*exports\\s*=" options:NSRegularExpressionSearch].location!=NSNotFound;
        BOOL esmHint=[text rangeOfString:@"(?:^|[\\r\\n;}]|\\*/)\\s*(?:import\\s+(?:[A-Za-z0-9_$*\\{]|[\x27\\\"])|export\\s+(?:default|function|async|const|let|var|class|\\{|\\*))" options:NSRegularExpressionSearch].location!=NSNotFound;
        BOOL jsEntry=[entry.pathExtension.lowercaseString isEqual:@"js"];
        BOOL commonJSEntry=[entry.pathExtension.lowercaseString isEqual:@"cjs"];
        BOOL generatedModuleType=PackageHasRecoverableGeneratedModuleType((NSDictionary *)package);
        BOOL parsesAsScript=(jsEntry&&(esmHint||generatedModuleType||catpawAppBundle))?PackageSourceCompilesAsScript(text):NO;
        BOOL staleGeneratedNodeType=generatedModuleType&&parsesAsScript;
        BOOL esmSource=!commonJSEntry&&([entry.pathExtension.lowercaseString isEqual:@"mjs"] || ([package[@"type"] isEqual:@"module"]&&!staleGeneratedNodeType) || (catpawAppBundle && !bundledCommonJS&&!parsesAsScript) || (esmHint&&!parsesAsScript));
        BOOL commonJS=commonJSEntry || [text rangeOfString:@"(?:^|[;\\n])\\s*(?:module\\s*\\.\\s*exports|exports\\s*\\.)" options:NSRegularExpressionSearch].location!=NSNotFound;
        moduleType=esmSource?@"esm":((commonJS||bundledCommonJS)?@"commonjs":@"script");
    }
    // Explicit Node core imports need Node.js Mobile. The JSC import registry
    // contains convenience shims, not full Node APIs (notably crypto, fs,
    // http and https), so run these packages against Node's actual modules.
    NSString *nodeCorePattern=@"(?:from\\s*|import\\s*(?:\\(\\s*)?|require\\s*\\(\\s*)['\\\"](?:node:[^'\\\"]+|(?:assert|async_hooks|buffer|child_process|crypto|dgram|diagnostics_channel|dns|events|fs|http2?|https|module|net|os|path|perf_hooks|process|punycode|querystring|readline|stream|string_decoder|timers|tls|tty|url|util|v8|vm|wasi|worker_threads|zlib)(?:/(?:promises|consumers|web|types))?)['\\\"]";
    // Imports can live in a transitive helper under src/ or node_modules, not
    // only in the declared entry file. Scan the bounded package source set.
    BOOL nodeCoreImport=PackageContainsNodeCoreImport(root,nodeCorePattern);
    if(nodeCoreImport && ![protocol isEqual:@"catvod-spider"] && !hamoSourceV3 && !weboxSource)runtime=@"node";
    if(!runtime.length){
        NSDictionary *dependencies=[package[@"dependencies"] isKindOfClass:NSDictionary.class]?package[@"dependencies"]:@{};
        BOOL hasCommonJSRequire=[text rangeOfString:@"\\brequire\\s*\\(\\s*['\\\"]" options:NSRegularExpressionSearch].location!=NSNotFound;
        BOOL nodeProtocol=[@[@"drpy"] containsObject:protocol];
        // CatPaw Spider modules use the documented in-app import registry and
        // Fastify route contract.  Keep those on the bundled JSC engine even
        // when package.json lists dependencies already provided by that registry.
        BOOL catvodDependencies=YES;NSSet *jscPackages=[NSSet setWithArray:@[@"axios",@"buffer",@"cheerio",@"crypto",@"crypto-js",@"http2",@"iconv-lite",@"jpeg-js",@"qs",@"stream",@"url"]];for(NSString *name in dependencies)if(![jscPackages containsObject:name]){catvodDependencies=NO;break;}
        runtime=([@[@"catvod-spider"] containsObject:protocol] || ([protocol isEqual:@"catvod-js"]&&catvodDependencies))?@"javascript":((dependencies.count || (hasCommonJSRequire && !nodeProtocol))?@"node":@"javascript");
    }
    if(runtimeHint.length&&[@[@"idj-plugin",@"iplayr-rule"] containsObject:runtimeHint]){
        NSString *requiredProtocol=[runtimeHint isEqual:@"idj-plugin"]?@"idj1":@"iplayr-rule";if(![protocol isEqual:requiredProtocol]){PackageError(error,@"资源格式与指定适配器不匹配");return nil;}runtime=@"javascript";moduleType=@"esm";
    }else if(runtimeHint.length){
        if(![@[@"python",@"node"] containsObject:runtimeHint]){PackageError(error,@"导入运行时提示无效");return nil;}
        NSString *extension=entry.pathExtension.lowercaseString;
        if([runtimeHint isEqual:@"python"] && ![extension isEqual:@"py"]){PackageError(error,@"Python Spider 快捷导入需要以 .py 文件作为入口；ZIP 中请使用智能识别导入");return nil;}
        if([runtimeHint isEqual:@"node"] && [extension isEqual:@"py"]){PackageError(error,@"Node.js 快捷导入只适用于 JavaScript 入口；Python 文件请使用 Python Spider 导入");return nil;}
        if([runtimeHint isEqual:@"node"] && ([@[@"catvod-spider",@"hamo-source-v3",@"python-spider",@"python-http"] containsObject:protocol])){PackageError(error,@"此协议需要 JavaScriptCore 或 CPython，不能强制切换到 Node.js Mobile");return nil;}
        runtime=runtimeHint;
        if([runtime isEqual:@"python"])protocol=[text containsString:@"class Spider"]?@"python-spider":@"python-http";
    }
    if([runtime isEqual:@"python"])moduleType=@"script";
    if(![@[@"esm",@"commonjs",@"script"] containsObject:moduleType] || ([runtime isEqual:@"python"] != [entry.pathExtension.lowercaseString isEqual:@"py"])){PackageError(error,@"入口类型与运行时声明不匹配");return nil;}
    if(![@[@"python",@"javascript",@"node"] containsObject:runtime] || ![@[@"python-spider",@"python-http",@"cctvhost.media/1",@"catvod-js",@"catvod-spider",@"drpy",@"iptv-extractor",@"catpaw-http",@"widget-extractor",@"nanotv-service-v2",@"hamo-source-v3",@"idj1",@"iplayr-rule"] containsObject:protocol]){PackageError(error,@"资源声明了尚不支持的运行时或协议");return nil;}
    if([protocol isEqual:@"catvod-spider"] && ![runtime isEqual:@"javascript"]){PackageError(error,@"CatPaw JS Spider 必须使用 JavaScriptCore 运行时（runtime: javascript）");return nil;}
    // Keep a small, typed manifest: no arbitrary paths or host control fields.
    NSString *defaultName=[result[@"name"] isKindOfClass:NSString.class]?result[@"name"]:(package[@"name"]?:entry.stringByDeletingPathExtension);
    if([defaultName hasSuffix:@".webox"])defaultName=[defaultName substringToIndex:defaultName.length-6];
    if([defaultName.lowercaseString hasSuffix:@".hjs"])defaultName=[defaultName substringToIndex:defaultName.length-4];
    NSMutableDictionary *clean=[@{@"schemaVersion":@1,@"entry":entry,@"runtime":runtime,@"protocol":protocol,@"moduleType":moduleType,@"name":defaultName} mutableCopy];
    NSString *pluginVersion=[result[@"pluginVersion"] isKindOfClass:NSString.class]?result[@"pluginVersion"]:([result[@"version"] isKindOfClass:NSString.class]?result[@"version"]:([package[@"version"] isKindOfClass:NSString.class]?package[@"version"]:@""));
    if(weboxSource){
        static NSRegularExpression *weboxNameRe=nil;
        static NSRegularExpression *weboxVerRe=nil;
        static dispatch_once_t weboxMetaRegexOnce;
        dispatch_once(&weboxMetaRegexOnce,^{
            weboxNameRe=[NSRegularExpression regularExpressionWithPattern:@"WeBox\\s*\\.\\s*define\\s*\\(\\s*\\{[\\s\\S]{0,1200}?\\bname\\s*:\\s*['\"]([^'\"]{1,128})['\"]" options:0 error:NULL];
            weboxVerRe=[NSRegularExpression regularExpressionWithPattern:@"WeBox\\s*\\.\\s*define\\s*\\(\\s*\\{[\\s\\S]{0,1200}?\\bversion\\s*:\\s*['\"]([^'\"]{1,64})['\"]" options:0 error:NULL];
        });
        NSRange defLoc=[text rangeOfString:@"WeBox\\s*\\.\\s*define\\s*\\(" options:NSRegularExpressionSearch];
        NSRange scanRange=(defLoc.location!=NSNotFound)?NSMakeRange(defLoc.location,MIN(text.length-defLoc.location,(NSUInteger)4096)):NSMakeRange(0,MIN(text.length,(NSUInteger)4096));
        if(!result[@"name"]&&!package[@"name"]){
            NSTextCheckingResult *nameMatch=[weboxNameRe firstMatchInString:text options:0 range:scanRange];
            if(nameMatch&&nameMatch.numberOfRanges>1){NSString *weboxName=[[text substringWithRange:[nameMatch rangeAtIndex:1]] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];if(weboxName.length)clean[@"name"]=weboxName;}
        }
        if(!pluginVersion.length){
            NSTextCheckingResult *verMatch=[weboxVerRe firstMatchInString:text options:0 range:scanRange];
            if(verMatch&&verMatch.numberOfRanges>1)pluginVersion=[[text substringWithRange:[verMatch rangeAtIndex:1]] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        }
    }
    if(pluginVersion.length)clean[@"pluginVersion"]=pluginVersion;
    if(result[@"capabilities"]){if(![result[@"capabilities"] isKindOfClass:NSArray.class]){PackageError(error,@"capabilities 必须是字符串数组");return nil;}for(id value in result[@"capabilities"])if(![value isKindOfClass:NSString.class]){PackageError(error,@"capabilities 包含无效类型");return nil;}clean[@"capabilities"]=result[@"capabilities"];}
    else if(weboxSource||hamoSourceV3){clean[@"capabilities"]=@[@"home",@"category",@"search",@"detail",@"play"];}
    if([protocol isEqual:@"idj1"]){NSDictionary *idj=PackageIDJStoredMetadata(result[@"idjManifest"],error);if(!idj)return nil;clean[@"idjManifest"]=idj;clean[@"name"]=idj[@"name"];clean[@"pluginID"]=idj[@"id"];clean[@"pluginVersion"]=idj[@"version"];clean[@"pluginType"]=idj[@"type"];clean[@"adult"]=idj[@"adult"];clean[@"permissions"]=idj[@"permissions"];clean[@"capabilities"]=idj[@"capabilities"];}
    if([protocol isEqual:@"iplayr-rule"]){NSData *ruleData=ReadBounded([NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"rule.json"]],512*1024,error);id rule=ruleData?[NSJSONSerialization JSONObjectWithData:ruleData options:0 error:NULL]:nil;if(!PackageIPlayrRule(rule,error))return nil;clean[@"capabilities"]=@[@"home",@"category",@"search",@"detail",@"play"];NSString *ruleTitle=[rule[@"title"] isKindOfClass:NSString.class]?rule[@"title"]:nil;clean[@"name"]=ruleTitle.length?ruleTitle:(clean[@"name"]?:@"WeBox iPlayr");}
    if(nanoServiceV2){clean[@"name"]=[nanoManifest[@"name"] isKindOfClass:NSString.class]?nanoManifest[@"name"]:clean[@"name"];clean[@"capabilities"]=nanoCapabilities;clean[@"pluginVersion"]=[nanoManifest[@"version"] isKindOfClass:NSString.class]?nanoManifest[@"version"]:@"";clean[@"apiVersion"]=@2;}
    if(verifiedLocalChecksums.count)clean[@"verifiedLocalChecksums"]=verifiedLocalChecksums;
    if([result[@"options"] isKindOfClass:NSDictionary.class] || [result[@"options"] isKindOfClass:NSString.class]){
        id safeOptions=PackagePlistSafeValue(result[@"options"]);
        if(safeOptions)clean[@"options"]=safeOptions;
    }
    else if(([text containsString:@"fqnovel.com"]||[text containsString:@"snssdk.com"])&&[text containsString:@"localProxy"])clean[@"options"]=@{@"playTimeoutMs":@120000};
    else if(weboxSource)clean[@"options"]=@{@"playTimeoutMs":@45000};
    BOOL androidTVBoxIntegration=[text containsString:@"from java import"] || [text containsString:@"jclass("] || [text containsString:@"/sdcard/TV/CustomCsp"];
    if([runtime isEqual:@"python"] && androidTVBoxIntegration)clean[@"compatibilityNote"]=@"此 Python Spider 含 Android/TVBox 本地目录或 Java 界面逻辑。iOS 不提供 /sdcard、Android Activity 或向其他 TVBox 写入配置的能力；其标准影视接口仍可尝试使用。";
    clean[@"packageRoot"]=root;
    if([protocol isEqual:@"catpaw-http"] && [fm fileExistsAtPath:[root stringByAppendingPathComponent:@"index.config.js"]])clean[@"configEntry"]=@"index.config.js";
    return clean;
}
+ (NSDictionary *)importFile:(NSURL *)file error:(NSError **)error {
    return [self importFile:file companionFiles:@{} error:error];
}
+ (NSDictionary *)importFile:(NSURL *)file companionFiles:(NSDictionary<NSString *,NSData *> *)files error:(NSError **)error {
    return [self importFile:file companionFiles:files runtimeHint:nil error:error];
}
+ (NSDictionary *)importFile:(NSURL *)file companionFiles:(NSDictionary<NSString *,NSData *> *)files runtimeHint:(NSString *)runtimeHint error:(NSError **)error {
    NSData *bytes=ReadBounded(file,PackageInputReadLimit(file),error);if(!bytes)return nil;
    NSString *inputExtension=file.pathExtension.lowercaseString;BOOL idjInput=[inputExtension isEqual:@"idjplugin"],iplayrInput=[inputExtension isEqual:@"json"]&&[runtimeHint isEqual:@"iplayr-rule"];
    if(idjInput&&![runtimeHint isEqual:@"idj-plugin"]){PackageError(error,@".idjplugin 必须通过魔蚁插件清单适配器导入");return nil;}
    if([inputExtension isEqual:@"json"]&&!iplayrInput){PackageError(error,@"仅支持通过 WeBox iPlayr 规则目录选择的 JSON；普通 JSON 不是可执行影视源");return nil;}
    if([runtimeHint isEqual:@"idj-plugin"]&&!idjInput){PackageError(error,@"魔蚁插件适配器只接受 .idjplugin 包");return nil;}
    if([runtimeHint isEqual:@"iplayr-rule"]&&!iplayrInput){PackageError(error,@"WeBox iPlayr 适配器只接受 JSON 规则文件");return nil;}
    NSString *identifier=NSUUID.UUID.UUIDString,*stage=[[ServiceStore directory] stringByAppendingPathComponent:[@".import-" stringByAppendingString:identifier]];
    NSString *package=[stage stringByAppendingPathComponent:@"package"];NSFileManager *fm=NSFileManager.defaultManager;
    if(![fm createDirectoryAtPath:package withIntermediateDirectories:YES attributes:nil error:error])return nil;
    __block BOOL credentialsStored=NO;
    NSDictionary *service=nil;BOOL isArchive=[file.pathExtension.lowercaseString isEqual:@"zip"]||(bytes.length>=4&&memcmp(bytes.bytes,"PK\003\004",4)==0);
    @try {
        if(ResourceContentIsHTML(bytes)){PackageError(error,@"此文件是 HTML 网页，请导入网页中的资源直链");return nil;}
        id connection=[NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
        BOOL serverConnection=[connection isKindOfClass:NSDictionary.class]&&[connection[@"cctvhostServer"] isKindOfClass:NSNumber.class]&&[connection[@"cctvhostServer"] integerValue]==1;
        if(idjInput){
            if(![connection isKindOfClass:NSDictionary.class]){PackageError(error,@"不是有效的 .idjplugin JSON 包");return nil;}
            NSDictionary *rawIDJ=[connection[@"manifest"] isKindOfClass:NSDictionary.class]?connection[@"manifest"]:nil;NSDictionary *rawFiles=[connection[@"files"] isKindOfClass:NSDictionary.class]?connection[@"files"]:nil;NSString *mainSource=[rawFiles[@"main.js"] isKindOfClass:NSString.class]?rawFiles[@"main.js"]:nil;
            if(rawFiles.count!=1||!mainSource.length){PackageError(error,@"当前只支持单入口 main.js 的 iDuanJu 插件包");return nil;}
            NSDictionary *idj=PackageIDJMetadata(rawIDJ,mainSource,error);if(!idj)return nil;
            NSData *mainData=[mainSource dataUsingEncoding:NSUTF8StringEncoding];NSDictionary *idjHostManifest=@{@"schemaVersion":@1,@"entry":@"main.js",@"runtime":@"javascript",@"protocol":@"idj1",@"moduleType":@"esm",@"name":idj[@"name"],@"pluginVersion":idj[@"version"],@"pluginID":idj[@"id"],@"pluginType":idj[@"type"],@"adult":idj[@"adult"],@"permissions":idj[@"permissions"],@"capabilities":idj[@"capabilities"],@"idjManifest":idj};
            if(![mainData writeToFile:[package stringByAppendingPathComponent:@"main.js"] options:NSDataWritingAtomic error:error]||![[NSJSONSerialization dataWithJSONObject:idjHostManifest options:0 error:error] writeToFile:[package stringByAppendingPathComponent:@"cctvhost.json"] options:NSDataWritingAtomic error:error])return nil;
        }
        else if(iplayrInput){
            id rule=connection;NSDictionary *validated=PackageIPlayrRule(rule,error);if(!validated)return nil;NSData *ruleData=[NSJSONSerialization dataWithJSONObject:validated options:0 error:error];NSString *wrapper=@"export default {};\n";NSDictionary *ruleManifest=@{@"schemaVersion":@1,@"entry":@"index.js",@"runtime":@"javascript",@"protocol":@"iplayr-rule",@"moduleType":@"esm",@"name":validated[@"title"]?:@"WeBox iPlayr",@"capabilities":@[@"home",@"category",@"search",@"detail",@"play"]};
            if(![ruleData writeToFile:[package stringByAppendingPathComponent:@"rule.json"] options:NSDataWritingAtomic error:error]||![[wrapper dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[package stringByAppendingPathComponent:@"index.js"] options:NSDataWritingAtomic error:error]||![[NSJSONSerialization dataWithJSONObject:ruleManifest options:0 error:error] writeToFile:[package stringByAppendingPathComponent:@"cctvhost.json"] options:NSDataWritingAtomic error:error])return nil;
        }
        else if(serverConnection){
            if(![@[@"emby",@"jellyfin",@"xtream",@"webdav",@"smb",@"plex",@"alist"] containsObject:connection[@"type"]]){PackageError(error,@"不支持的媒体服务器类型");return nil;}
            NSURL *url=[connection[@"url"] isKindOfClass:NSString.class]?[NSURL URLWithString:connection[@"url"]]:nil;
            BOOL smb=[connection[@"type"] isEqual:@"smb"];
            BOOL validScheme=smb ? ([url.scheme.lowercaseString isEqual:@"smb"] && url.pathComponents.count>1) : [@[@"http",@"https"] containsObject:url.scheme.lowercaseString];
            if(!url.host.length||!validScheme||url.user.length||url.password.length){
                PackageError(error,smb?@"请填写 smb://主机/共享名，账号请填写到独立字段":@"服务器地址必须是 HTTP/HTTPS，账号请填写到独立字段");
                return nil;
            }
            NSMutableDictionary *options=[NSMutableDictionary dictionary];for(NSString *key in @[@"type",@"url",@"name",@"username",@"password",@"apiKey",@"userId"]){id value=connection[key];if(value&&(![value isKindOfClass:NSString.class]||[value length]>8192)){PackageError(error,@"服务器配置字段无效");return nil;}if(value)options[key]=value;}
            NSMutableDictionary *credentials=[NSMutableDictionary dictionary];
            for(NSString *key in @[@"username",@"password",@"apiKey",@"userId"]){
                NSString *value=options[key];
                if(value.length)credentials[key]=value;
                [options removeObjectForKey:key];
            }
            if(credentials.count){
                NSData *secret=[NSJSONSerialization dataWithJSONObject:credentials options:0 error:error];
                if(!secret || !HostSecureStoreWrite(@"media-server",identifier,secret)){PackageError(error,@"无法安全保存媒体服务器凭据，请检查设备钥匙串后重试");return nil;}
                credentialsStored=YES;
                options[@"credentialRef"]=@YES;
            }
            NSString *source=@"from host_media_servers import ServerSpider\nclass Spider(ServerSpider):\n    pass\n";
            NSDictionary *manifest=@{@"schemaVersion":@1,@"runtime":@"python",@"protocol":@"python-spider",@"moduleType":@"script",@"entry":@"server.py",@"name":options[@"name"]?:connection[@"type"],@"options":options};
            if(![[source dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[package stringByAppendingPathComponent:@"server.py"] options:NSDataWritingAtomic error:error]||![[NSJSONSerialization dataWithJSONObject:manifest options:0 error:error] writeToFile:[package stringByAppendingPathComponent:@"cctvhost.json"] options:NSDataWritingAtomic error:error])return nil;
        }
        else if(isArchive){if(!ExtractZip(bytes,package,error))return nil;}
        else {
            NSString *name=file.lastPathComponent;
            NSString *detected=ResourceContentExtension(bytes,name);
            if(![@[@"js",@"hjs",@"mjs",@"cjs",@"py"] containsObject:file.pathExtension.lowercaseString]&&[@[@"py",@"js",@"mjs",@"cjs"] containsObject:detected])name=[[name stringByDeletingPathExtension] stringByAppendingPathExtension:detected];
            if(![@[@"js",@"hjs",@"mjs",@"cjs",@"py"] containsObject:name.pathExtension.lowercaseString] || !SafeRelative(name) || bytes.length>PackageScriptReadLimit(name)){PackageError(error,@"请选择不超过 16 MiB 的 JS、Python 或 ZIP 资源文件");return nil;}
            bytes=PackageAdaptWeBoxScriptIfNeeded(bytes);
            if(![bytes writeToFile:[package stringByAppendingPathComponent:name] options:NSDataWritingAtomic error:error])return nil;
        }
        if(files.count>8){PackageError(error,@"配套配置文件过多");return nil;}
        for(NSString *name in files){
            NSData *data=files[name];
            if(![name isEqual:@"index.config.js"] || ![data isKindOfClass:NSData.class] || !data.length || data.length>65536 || [fm fileExistsAtPath:[package stringByAppendingPathComponent:name]]){PackageError(error,@"配套配置文件无效或与包内文件冲突");return nil;}
            if(![data writeToFile:[package stringByAppendingPathComponent:name] options:NSDataWritingAtomic error:error])return nil;
        }
        NSMutableDictionary *manifest=[[self inspectDirectory:package runtimeHint:runtimeHint error:error] mutableCopy];if(!manifest)return nil;
        // Imported media-server ZIPs can include passwords or API keys in the
        // manifest. Move those values to the device-only keychain before the
        // candidate is retained in the import preview or its recovery snapshot.
        NSDictionary *serverOptions=[manifest[@"options"] isKindOfClass:NSDictionary.class]?manifest[@"options"]:nil;
        BOOL serverAdapter=[manifest[@"entry"] isEqual:@"server.py"]&&[@[@"emby",@"jellyfin",@"xtream",@"webdav",@"smb"] containsObject:serverOptions[@"type"]?:@""];
        NSMutableDictionary *serverCredentials=[NSMutableDictionary dictionary];
        if(serverAdapter)for(NSString *key in @[@"username",@"password",@"apiKey",@"userId"]){
            id value=serverOptions[key];
            if(value&&(![value isKindOfClass:NSString.class]||[value length]>8192)){PackageError(error,@"媒体服务器凭据字段无效");return nil;}
            if([value isKindOfClass:NSString.class]&&[value length])serverCredentials[key]=value;
        }
        BOOL archiveContainsCredentials=NO;
        if(serverCredentials.count){
            NSData *secret=[NSJSONSerialization dataWithJSONObject:serverCredentials options:0 error:error];
            if(!secret||!HostSecureStoreWrite(@"media-server",identifier,secret)){PackageError(error,@"无法安全保存媒体服务器凭据，请检查设备钥匙串后重试");return nil;}
            credentialsStored=YES;archiveContainsCredentials=YES;
            NSMutableDictionary *safeOptions=[serverOptions mutableCopy];[safeOptions removeObjectsForKeys:@[@"username",@"password",@"apiKey",@"userId"]];safeOptions[@"credentialRef"]=@YES;
            manifest[@"options"]=safeOptions;
            NSData *safeManifest=[NSJSONSerialization dataWithJSONObject:manifest options:0 error:error];
            NSString *manifestPath=[manifest[@"packageRoot"] stringByAppendingPathComponent:@"cctvhost.json"];
            if(!safeManifest||![safeManifest writeToFile:manifestPath options:NSDataWritingAtomic error:error]){PackageError(error,@"无法安全清理媒体服务器清单，未完成导入");return nil;}
        }
        NSString *launchArguments=@"";
        NSString *playlistPath=@"";
        NSString *epgPath=@"";
        NSInteger inferredPort=0;
        if([manifest[@"runtime"] isEqual:@"python"] && [manifest[@"protocol"] isEqual:@"python-http"]){
            NSString *entryPath=[manifest[@"packageRoot"] stringByAppendingPathComponent:manifest[@"entry"]];
            NSData *entryData=ReadBounded([NSURL fileURLWithPath:entryPath],PackageFileLimit,error);
            NSString *entryText=entryData?[[NSString alloc] initWithData:entryData encoding:NSUTF8StringEncoding]:nil;
            if(entryText){
                launchArguments=SuggestedPythonHTTPArguments(entryText);
                playlistPath=[ServiceStore inferredPlaylistPathInCode:entryText]?:@"";
                epgPath=[ServiceStore inferredEPGPathInCode:entryText]?:@"";
                inferredPort=[ServiceStore inferredPortInCode:entryText];
                if([launchArguments containsString:@"--no-4k"])manifest[@"compatibilityNote"]=@"此包的设备协议线程没有停止接口。默认启用可独立关闭的 1080p 模式；iPhone 内不启动 Node/WASM 子进程，TS 缓存限 32 MB。";
            }
        }
        NSString *entryExtension=[manifest[@"entry"] pathExtension].lowercaseString;
        if([manifest[@"runtime"] isEqual:@"node"]&&![manifest[@"moduleType"] isEqual:@"esm"]){
            NSString *path=[manifest[@"packageRoot"] stringByAppendingPathComponent:@"package.json"];
            NSData *bytes=ReadBounded([NSURL fileURLWithPath:path],65536,NULL);NSDictionary *metadata=bytes?[NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL]:nil;
            if(PackageHasRecoverableGeneratedModuleType(metadata)&&!PackageWriteNodeModuleType(path,metadata,@"commonjs",error))return nil;
        }
        if([manifest[@"runtime"] isEqual:@"node"] && [manifest[@"moduleType"] isEqual:@"esm"] && [entryExtension isEqual:@"js"]){
            NSString *nodePackage=[manifest[@"packageRoot"] stringByAppendingPathComponent:@"package.json"];
            if(![fm fileExistsAtPath:nodePackage]){
                NSData *modulePackage=[NSJSONSerialization dataWithJSONObject:@{@"type":@"module",@"_cctvhostGeneratedModuleType":@"esm-verified"} options:0 error:error];
                if(!modulePackage || ![modulePackage writeToFile:nodePackage options:NSDataWritingAtomic error:error])return nil;
            }
        }
        NSString *relative=[manifest[@"packageRoot"] substringFromIndex:stage.length+1];[manifest removeObjectForKey:@"packageRoot"];
        // Never retain the original archive once its media credentials have
        // been extracted; it would otherwise remain a second cleartext copy.
        BOOL zip=isArchive&&!archiveContainsCredentials;
        if(zip && ![bytes writeToFile:[stage stringByAppendingPathComponent:@"source.zip"] options:NSDataWritingAtomic error:error])return nil;
        NSString *target=[[ServiceStore directory] stringByAppendingPathComponent:identifier];
        if(![fm moveItemAtPath:stage toPath:target error:error])return nil;
        NSMutableSet *ports=[NSMutableSet set];for(NSDictionary *existing in [ServiceStore services])[ports addObject:existing[@"port"]?:@0];
        NSInteger port=18780;while([ports containsObject:@(port)] && port<65535)port++;
        if(inferredPort>=1024&&inferredPort<=65535&&![ports containsObject:@(inferredPort)]&&![launchArguments containsString:@"{port}"]){
            port=inferredPort;
        }
        NSMutableDictionary *importedService=[@{@"id":identifier,@"name":manifest[@"name"],@"port":@(port),@"engine":manifest[@"runtime"],@"protocol":manifest[@"protocol"],@"manifest":manifest,@"packageRoot":[target stringByAppendingPathComponent:relative],@"archivePath":zip?[target stringByAppendingPathComponent:@"source.zip"]:@"",@"lan":@NO,@"updated":@(NSDate.date.timeIntervalSince1970),@"arguments":launchArguments,@"argumentsSource":@"inferred"} mutableCopy];
        if(inferredPort>=1024&&inferredPort<=65535)importedService[@"inferredPort"]=@(inferredPort);
        if([manifest[@"capabilities"] isKindOfClass:NSArray.class]&&[manifest[@"capabilities"] count])importedService[@"capabilities"]=manifest[@"capabilities"];
        if([manifest[@"protocol"] isEqual:@"nanotv-service-v2"]){importedService[@"capabilities"]=@[@"live"];importedService[@"playlistPath"]=@"/all.m3u";importedService[@"playlistPathSource"]=@"inferred";}
        else if([ServiceStore isMediaService:importedService]&&[ServiceStore isLiveMediaService:importedService]){importedService[@"playlistPath"]=@"/all.m3u";importedService[@"playlistPathSource"]=@"inferred";}
        if(playlistPath.length){importedService[@"playlistPath"]=playlistPath;importedService[@"playlistPathSource"]=@"inferred";}
        if(epgPath.length){importedService[@"epgPath"]=epgPath;importedService[@"epgPathSource"]=@"inferred";}
        service=[ServiceStore resolvedService:importedService];
    } @catch(NSException *exception){NSLog(@"[CCTVHost] package parse raised %@: %@",exception.name,exception.reason);PackageError(error,@"资源包结构或清单无效，未执行代码");return nil;}
    @finally {if([fm fileExistsAtPath:stage])[fm removeItemAtPath:stage error:NULL];if(credentialsStored && !service)HostSecureStoreDelete(@"media-server",identifier);}
    return service;
}
@end
