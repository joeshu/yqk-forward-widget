#import "HostBackup.h"
#import "ProfileStore.h"
#import "HostLibraryStore.h"
#import <objc/message.h>
static NSArray<NSString *> *booleanPreferenceKeys(void){return @[@"nativeChannelsEnabled",@"resumeLastChannel",@"rememberLastChannel",@"autoLoadEPG",@"allowBackgroundAudio",@"autoPiP",@"legacyNativePlayback",@"preloadNativeChannel",@"fastNativeStartup",@"nativeSDKVerboseLogs",@"runtimeDiagnosticsEnabled",@"cctv.adaptationMonitor.enabled",@"channelGridMode",@"nativeChannelLogoEnabled",@"nativePlayerCornerLogoEnabled",@"nativeChannelPreviewEnabled",@"nativeChannelTelemetryEnabled",@"cctv.restoreLastTab.v1",@"cctv.mediaAutoPlayNext",@"cctv.mediaAutoSkipIntroOutro",@"cctv.mediaKeepScreenAwake",@"cctv.mediaEpisodeShowBadge.v1",@"cctv.mediaEpisodeAutoExpand.v1",@"media.globalSearchHistoryEnabled.v1",@"hostDarkTheme",@"cctv.mediaStatsHUDEnabled.v1",@"cctv.shortDramaLoopEnabled.v1",@"cctv.mpvDisplaySync.v1",@"cctv.liveAllowMPV.v1",@"cctv.mpvDiskCacheEnabled.v1"];}
static NSArray<NSString *> *numberPreferenceKeys(void){return @[@"cctv.mediaPlaybackRate",@"cctv.channelGridColumns.v1",@"cctv.channelSortMode.v1",@"cctv.mediaGridColumns.v1",@"cctv.mediaEpisodeLayoutStyle.v1",@"cctv.networkTimeout.v1",@"cctv.appFontSize.v1",@"cctv.streamMode.v1"];}
static NSArray<NSString *> *stringPreferenceKeys(void){return @[@"cctv.mediaVideoGravity",@"cctv.mediaPreferredQuality.v1",@"hostThemeMode",@"cctv.themeIdentifier.v1",@"cctv.mediaDecodeMode.v1",@"cctv.nativePreferredRate.v2",@"cctv.mpvHDRMode.v1"];}
#import <math.h>
static id HostBackupJSONSafeValue(id value) {
    if (!value || [value isKindOfClass:NSNull.class]) return nil;
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return isfinite([value doubleValue]) ? value : @0;
    if ([value isKindOfClass:NSDate.class]) return @([(NSDate *)value timeIntervalSince1970]);
    if ([value isKindOfClass:NSData.class]) return [(NSData *)value base64EncodedStringWithOptions:0] ?: @"";
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:[(NSArray *)value count]];
        for (id item in (NSArray *)value) {
            id safe = HostBackupJSONSafeValue(item);
            if (safe) [out addObject:safe];
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)value count]];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if (![k isKindOfClass:NSString.class]) return;
            id safe = HostBackupJSONSafeValue(v);
            if (safe) out[k] = safe;
        }];
        return out;
    }
    return [value description] ?: @"";
}
@implementation HostBackup
+ (NSArray<NSString *> *)arrayPreferenceKeys {return @[@"disabledChannelLogoSources",@"disabledPlayerCornerLogoSources",@"disabledChannelPreviewSources",@"disabledChannelTelemetrySources",@"enabledChannelLogoSources",@"enabledPlayerCornerLogoSources",@"enabledChannelPreviewSources",@"enabledChannelTelemetrySources",@"resourceUnifiedOrder",@"cctv.mediaHome.modules.v1"];}
+ (NSDictionary *)snapshot {
    NSUserDefaults *d=[NSUserDefaults standardUserDefaults];NSMutableDictionary *p=[NSMutableDictionary dictionary];
    for(NSString *k in booleanPreferenceKeys())if([d objectForKey:k])p[k]=@([d boolForKey:k]);
    for(NSString *k in numberPreferenceKeys())if([d objectForKey:k])p[k]=[d objectForKey:k];
    for(NSString *k in stringPreferenceKeys()){id v=[d stringForKey:k];if(v)p[k]=v;}
    for(NSString *k in [self arrayPreferenceKeys]){NSArray *v=[d arrayForKey:k];if([v isKindOfClass:NSArray.class])p[k]=v;}
    NSArray *subs=[d arrayForKey:@"subscriptions"]?:@[];NSMutableDictionary *profiles=[NSMutableDictionary dictionary];
    NSArray *profileKeys=@[@"name",@"epgURL",@"detectedEPGURL",@"text",@"status",@"updatedAt",@"cachedChannels",@"unsupportedProtocols",@"managedServiceID",@"tvboxCatalogID",@"tvboxLiveEntryName",@"userAgent",@"inlinePlaylist",@"importFingerprint",@"importSourceFilename",@"count"];
    NSMutableOrderedSet *profileSources=[NSMutableOrderedSet orderedSetWithArray:subs];
    NSDictionary *rawMeta=[d dictionaryForKey:@"profileMetadata"];
    if([rawMeta isKindOfClass:NSDictionary.class]){
        for(id rawKey in rawMeta.allKeys){
            if([ProfileStore isSource:rawKey]||[rawKey isEqual:@"__native_cctv__"])[profileSources addObject:rawKey];
        }
    }
    if(![profileSources containsObject:@"__native_cctv__"])[profileSources addObject:@"__native_cctv__"];
    for(id rawSource in profileSources){if(![rawSource isKindOfClass:NSString.class]||![(NSString *)rawSource length])continue;if(![ProfileStore isSource:rawSource]&&![rawSource isEqual:@"__native_cctv__"])continue;NSString *s=rawSource;NSDictionary *m=[ProfileStore metadata:s];NSMutableDictionary *saved=[NSMutableDictionary dictionary];for(NSString *key in profileKeys)if(m[key])saved[key]=m[key];if(saved.count)profiles[s]=saved;}
    if(![NSJSONSerialization isValidJSONObject:p])p=[HostBackupJSONSafeValue(p) mutableCopy];
    if(![NSJSONSerialization isValidJSONObject:profiles])profiles=[HostBackupJSONSafeValue(profiles) mutableCopy];
    NSMutableArray *cleanProfileOrder=[NSMutableArray array];
    for(id s in [d arrayForKey:@"profileOrder"]?:@[])if([ProfileStore isSource:s])[cleanProfileOrder addObject:s];
    NSMutableArray *cleanDisabledSubs=[NSMutableArray array];
    for(id s in [d arrayForKey:@"disabledSubscriptions"]?:@[])if([ProfileStore isSource:s])[cleanDisabledSubs addObject:s];
    NSArray *pinnedChannels=[HostLibraryStore.shared pinnedChannels]?:([d arrayForKey:@"cctv.pinnedChannels.v1"]?:@[]);
    NSMutableDictionary *snap=[@{@"format":@"CCTVHost",@"version":@3,@"subscriptions":subs,@"favorites":[HostLibraryStore.shared allFavorites]?:@[],@"pinnedChannels":pinnedChannels,@"profiles":profiles,@"profileOrder":cleanProfileOrder,@"disabledSubscriptions":cleanDisabledSubs,@"epgMappings":[d dictionaryForKey:@"epgMappings"]?:@{},@"preferences":p} mutableCopy];
    NSMutableArray *catalogs=[NSMutableArray array],*dependencies=[NSMutableArray array];
    Class catalogStoreCls = NSClassFromString(@"TVBoxCatalogStore");
    NSArray *catalogSource = [catalogStoreCls respondsToSelector:NSSelectorFromString(@"catalogs")]
        ? ((NSArray *(*)(id, SEL))objc_msgSend)(catalogStoreCls, NSSelectorFromString(@"catalogs"))
        : ([d arrayForKey:@"tvboxCatalogs"] ?: @[]);
    for(id value in catalogSource) {
        if(![value isKindOfClass:NSDictionary.class]||![value[@"id"] isKindOfClass:NSString.class]||![value[@"id"] length])continue;
        NSMutableDictionary *catalog=[value mutableCopy];[catalog removeObjectForKey:@"_sourceConfigData"];
        if([NSJSONSerialization isValidJSONObject:catalog]&&[NSPropertyListSerialization propertyList:catalog isValidForFormat:NSPropertyListBinaryFormat_v1_0])[catalogs addObject:catalog];
        else{
            NSString *depID=value[@"id"];if(depID.length>256)depID=[depID substringToIndex:256];
            NSString *depName=[value[@"name"] isKindOfClass:NSString.class]?value[@"name"]:@"资源合集";if(depName.length>512)depName=[depName substringToIndex:512];
            [dependencies addObject:@{@"kind":@"catalog",@"id":depID,@"name":depName}];
        }
    }
    for(id service in [d arrayForKey:@"pythonServices"]?:@[]) {
        if(![service isKindOfClass:NSDictionary.class]||![service[@"id"] isKindOfClass:NSString.class]||![service[@"id"] length]||[service[@"builtin"] boolValue])continue;
        NSString *svcID=service[@"id"];if(svcID.length>256)svcID=[svcID substringToIndex:256];
        NSString *svcName=[service[@"name"] isKindOfClass:NSString.class]?service[@"name"]:@"脚本资源";if(svcName.length>512)svcName=[svcName substringToIndex:512];
        [dependencies addObject:@{@"kind":@"service",@"id":svcID,@"name":svcName}];
    }
    snap[@"catalogs"]=catalogs;snap[@"resourceDependencies"]=dependencies;
    NSArray *recents=[HostLibraryStore.shared recents];
    if([recents isKindOfClass:NSArray.class]&&[NSJSONSerialization isValidJSONObject:recents])snap[@"recents"]=recents;
    NSDictionary *vodFavorites=HostLibraryStore.shared.mediaFavorites;
    if([vodFavorites isKindOfClass:NSDictionary.class]&&[NSJSONSerialization isValidJSONObject:vodFavorites])snap[@"vodFavorites"]=vodFavorites;
    NSArray *watchHistory=HostLibraryStore.shared.mediaWatchHistory;
    if([watchHistory isKindOfClass:NSArray.class]){
        NSMutableArray *rows=[NSMutableArray array];
        for(id value in watchHistory){
            if(![value isKindOfClass:NSDictionary.class])continue;
            NSMutableDictionary *row=[value mutableCopy];
            if([row[@"updatedAt"] isKindOfClass:NSDate.class])row[@"updatedAt"]=@([row[@"updatedAt"] timeIntervalSince1970]);
            if([NSJSONSerialization isValidJSONObject:row])[rows addObject:row];
        }
        snap[@"watchHistory"]=rows;
    }
    NSDictionary *skipPoints=[d dictionaryForKey:@"cctv.mediaSkipPoints.v1"];
    if([skipPoints isKindOfClass:NSDictionary.class]&&[NSJSONSerialization isValidJSONObject:skipPoints])snap[@"skipPoints"]=skipPoints;
    NSDictionary *epgReminders=[d dictionaryForKey:@"cctv.epgReminders.v1"];
    if([epgReminders isKindOfClass:NSDictionary.class]&&[NSJSONSerialization isValidJSONObject:epgReminders])snap[@"epgReminders"]=epgReminders;
    if(![NSJSONSerialization isValidJSONObject:snap])return HostBackupJSONSafeValue(snap);
    return snap.copy;
}
+ (NSDictionary *)validatedBackup:(NSData *)data error:(NSError **)error {
    id root=nil;
    NSInteger version=0;
    if(!data.length||data.length>32*1024*1024)goto invalid;
    root=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if(![root isKindOfClass:NSDictionary.class])goto invalid;
    if(![root[@"version"] isKindOfClass:NSNumber.class])goto invalid;
    version=[root[@"version"] integerValue];
    if([root[@"version"] doubleValue]!=(double)version)goto invalid;
    if(![root[@"format"] isEqual:@"CCTVHost"]||(version!=1&&version!=2&&version!=3))goto invalid;
    if(![root[@"subscriptions"] isKindOfClass:NSArray.class]||![root[@"favorites"] isKindOfClass:NSArray.class]||![root[@"preferences"] isKindOfClass:NSDictionary.class])goto invalid;
    for(id u in root[@"subscriptions"])if(![ProfileStore isSource:u])goto invalid;
    for(id f in root[@"favorites"])if(![f isKindOfClass:NSString.class]||![f length]||[f length]>512)goto invalid;
    if(root[@"pinnedChannels"]){if(![root[@"pinnedChannels"] isKindOfClass:NSArray.class]||[root[@"pinnedChannels"] count]>4096)goto invalid;for(id pc in root[@"pinnedChannels"])if(![pc isKindOfClass:NSString.class]||![pc length]||[pc length]>512)goto invalid;}
    if(root[@"profiles"]){if(![root[@"profiles"] isKindOfClass:NSDictionary.class])goto invalid;for(id k in root[@"profiles"]){id v=root[@"profiles"][k];if((![ProfileStore isSource:k] && ![k isEqual:@"__native_cctv__"])||![v isKindOfClass:NSDictionary.class])goto invalid;for(id mk in v){id mv=v[mk];if((![mk isEqual:@"name"]&&![mk isEqual:@"epgURL"]&&![mk isEqual:@"detectedEPGURL"]&&![mk isEqual:@"text"]&&![mk isEqual:@"status"]&&![mk isEqual:@"updatedAt"]&&![mk isEqual:@"cachedChannels"]&&![mk isEqual:@"unsupportedProtocols"]&&![mk isEqual:@"managedServiceID"]&&![mk isEqual:@"tvboxCatalogID"]&&![mk isEqual:@"tvboxLiveEntryName"]&&![mk isEqual:@"userAgent"]&&![mk isEqual:@"inlinePlaylist"]&&![mk isEqual:@"importFingerprint"]&&![mk isEqual:@"importSourceFilename"]&&![mk isEqual:@"count"])||(([mk isEqual:@"updatedAt"]||[mk isEqual:@"count"])?![mv isKindOfClass:NSNumber.class]:([mk isEqual:@"cachedChannels"]?![mv isKindOfClass:NSArray.class]:([mk isEqual:@"unsupportedProtocols"]?![mv isKindOfClass:NSDictionary.class]:![mv isKindOfClass:NSString.class]))))goto invalid;if(([mk isEqual:@"epgURL"]||[mk isEqual:@"detectedEPGURL"])&&[mv length]&&![ProfileStore isHTTP:mv])goto invalid;}}}
    for(NSString *k in @[@"profileOrder",@"disabledSubscriptions"])if(root[k]){if(![root[k] isKindOfClass:NSArray.class])goto invalid;for(id s in root[k])if(![ProfileStore isSource:s])goto invalid;}
    if(root[@"epgMappings"]){if(![root[@"epgMappings"] isKindOfClass:NSDictionary.class])goto invalid;for(id k in root[@"epgMappings"])if(![k isKindOfClass:NSString.class]||![root[@"epgMappings"][k] isKindOfClass:NSString.class])goto invalid;}
    if(root[@"recents"]){if(![root[@"recents"] isKindOfClass:NSArray.class])goto invalid;for(id r in root[@"recents"])if(![r isKindOfClass:NSDictionary.class]||![r[@"id"] isKindOfClass:NSString.class]||![r[@"id"] length])goto invalid;}
    if(root[@"vodFavorites"]){if(![root[@"vodFavorites"] isKindOfClass:NSDictionary.class])goto invalid;for(id k in root[@"vodFavorites"]){if(![k isKindOfClass:NSString.class]||![(NSString *)k length]||![root[@"vodFavorites"][k] isKindOfClass:NSDictionary.class])goto invalid;}}
    if(root[@"watchHistory"]){if(![root[@"watchHistory"] isKindOfClass:NSArray.class])goto invalid;for(id w in root[@"watchHistory"])if(![w isKindOfClass:NSDictionary.class]||![w[@"key"] isKindOfClass:NSString.class]||![w[@"key"] length])goto invalid;}
    if(root[@"skipPoints"]){if(![root[@"skipPoints"] isKindOfClass:NSDictionary.class])goto invalid;for(id k in root[@"skipPoints"]){id sp=root[@"skipPoints"][k];if(![k isKindOfClass:NSString.class]||![(NSString *)k length]||![sp isKindOfClass:NSDictionary.class])goto invalid;for(NSString *sk in @[@"introEnd",@"outroSkip"]){id sv=sp[sk];if(sv&&![sv isKindOfClass:NSNumber.class])goto invalid;if(sv&&!isfinite([(NSNumber *)sv doubleValue]))goto invalid;}}}
    if(root[@"epgReminders"]){if(![root[@"epgReminders"] isKindOfClass:NSDictionary.class]||[root[@"epgReminders"] count]>10000)goto invalid;for(id key in root[@"epgReminders"]){id reminder=root[@"epgReminders"][key];if(![key isKindOfClass:NSString.class]||![key length]||[key length]>512||![reminder isKindOfClass:NSDictionary.class]||![reminder[@"start"] isKindOfClass:NSNumber.class]||![reminder[@"title"] isKindOfClass:NSString.class]||(reminder[@"channelName"]&&![reminder[@"channelName"] isKindOfClass:NSString.class]))goto invalid;}}
    if(root[@"catalogs"]){if(![root[@"catalogs"] isKindOfClass:NSArray.class]||[root[@"catalogs"] count]>64)goto invalid;NSMutableSet *ids=[NSMutableSet set];for(id catalog in root[@"catalogs"]){if(![catalog isKindOfClass:NSDictionary.class]||![catalog[@"id"] isKindOfClass:NSString.class]||![catalog[@"id"] length]||[catalog[@"id"] length]>256||[ids containsObject:catalog[@"id"]])goto invalid;[ids addObject:catalog[@"id"]];}}
    if(root[@"resourceDependencies"]){if(![root[@"resourceDependencies"] isKindOfClass:NSArray.class]||[root[@"resourceDependencies"] count]>4096)goto invalid;for(id item in root[@"resourceDependencies"]){if(![item isKindOfClass:NSDictionary.class]||![@[@"service",@"catalog"] containsObject:item[@"kind"]]||![item[@"id"] isKindOfClass:NSString.class]||![item[@"id"] length]||[item[@"id"] length]>256||![item[@"name"] isKindOfClass:NSString.class]||[item[@"name"] length]>512)goto invalid;}}
    {
        NSSet *boolKeys=[NSSet setWithArray:booleanPreferenceKeys()];
        NSSet *numKeys=[NSSet setWithArray:numberPreferenceKeys()];
        NSSet *strKeys=[NSSet setWithArray:stringPreferenceKeys()];
        NSSet *arrKeys=[NSSet setWithArray:[self arrayPreferenceKeys]];
        for(id k in root[@"preferences"]){
            id value=root[@"preferences"][k];
            if([boolKeys containsObject:k]){
                if(![value isKindOfClass:NSNumber.class])goto invalid;
            }else if([numKeys containsObject:k]){
                if(![value isKindOfClass:NSNumber.class]||strcmp([value objCType],@encode(BOOL))==0)goto invalid;
                if([k isEqual:@"cctv.mediaPlaybackRate"]&&([value doubleValue]<0.5||[value doubleValue]>3.0))goto invalid;
                if([k isEqual:@"cctv.channelGridColumns.v1"]&&[value integerValue]!=3&&[value integerValue]!=4)goto invalid;
                if([k isEqual:@"cctv.channelSortMode.v1"]&&([value integerValue]<0||[value integerValue]>2))goto invalid;
                if([k isEqual:@"cctv.mediaGridColumns.v1"]&&[value integerValue]!=2&&[value integerValue]!=3&&[value integerValue]!=4)goto invalid;
                if([k isEqual:@"cctv.mediaEpisodeLayoutStyle.v1"]&&([value integerValue]<0||[value integerValue]>3))goto invalid;
                if([k isEqual:@"cctv.networkTimeout.v1"]&&([value doubleValue]<5||[value doubleValue]>40))goto invalid;
                if([k isEqual:@"cctv.appFontSize.v1"]&&([value integerValue]<0||[value integerValue]>2))goto invalid;
                if([k isEqual:@"cctv.streamMode.v1"]&&([value integerValue]<0||[value integerValue]>2))goto invalid;
            }else if([strKeys containsObject:k]){
                if(![value isKindOfClass:NSString.class])goto invalid;
                if([k isEqual:@"cctv.mediaVideoGravity"]&&![@[@"AVLayerVideoGravityResizeAspect",@"AVLayerVideoGravityResizeAspectFill",@"AVLayerVideoGravityResize"] containsObject:value])goto invalid;
                if([k isEqual:@"cctv.mediaPreferredQuality.v1"]&&![@[@"auto",@"smooth",@"hd",@"uhd"] containsObject:value])goto invalid;
                if([k isEqual:@"hostThemeMode"]&&![@[@"system",@"light",@"dark"] containsObject:value])goto invalid;
                if([k isEqual:@"cctv.themeIdentifier.v1"]&&![@[@"midnight",@"obsidian",@"ocean",@"amber",@"daylight",@"snow"] containsObject:value])goto invalid;
                if([k isEqual:@"cctv.mediaDecodeMode.v1"]&&![@[@"auto",@"mpv",@"av",@"avplayer",@"cicada",@"cicada_soft",@"cicada_legacy"] containsObject:value])goto invalid;
                if([k isEqual:@"cctv.mpvHDRMode.v1"]&&![@[@"auto",@"edr",@"sdr"] containsObject:value])goto invalid;
                if([k isEqual:@"cctv.nativePreferredRate.v2"]&&[(NSString *)value length]>64)goto invalid;
            }else if([arrKeys containsObject:k]){
                if(![value isKindOfClass:NSArray.class])goto invalid;
                for(id item in (NSArray *)value)if(![item isKindOfClass:NSString.class]||![item length]||[item length]>512)goto invalid;
            }else goto invalid;
        }
    }
    if(![NSPropertyListSerialization propertyList:root isValidForFormat:NSPropertyListBinaryFormat_v1_0])goto invalid;
    return root;
invalid:
    if(error)*error=[NSError errorWithDomain:@"HostBackup" code:1 userInfo:@{NSLocalizedDescriptionKey:@"备份文件格式无效，未修改现有配置。"}];
    return nil;
}
+ (void)restore:(NSDictionary *)backup {
    [self restore:backup error:NULL];
}
+ (BOOL)restore:(NSDictionary *)backup error:(NSError **)error {
    id safeRoot = [backup isKindOfClass:NSDictionary.class] ? HostBackupJSONSafeValue(backup) : nil;
    if (![safeRoot isKindOfClass:NSDictionary.class] ||
        ![safeRoot[@"subscriptions"] isKindOfClass:NSArray.class] ||
        ![safeRoot[@"favorites"] isKindOfClass:NSArray.class] ||
        ![safeRoot[@"preferences"] isKindOfClass:NSDictionary.class] ||
        ![NSPropertyListSerialization propertyList:safeRoot isValidForFormat:NSPropertyListBinaryFormat_v1_0]) {
        if (error) *error = [NSError errorWithDomain:@"HostBackup" code:1 userInfo:@{NSLocalizedDescriptionKey:@"备份文件格式无效，未修改现有配置。"}];
        return NO;
    }
    backup = (NSDictionary *)safeRoot;
    BOOL catalogsMergedViaStore = NO;
    NSArray *preRestoreSnapshot = nil;
    NSArray *previousDefaultsCatalogs = [[NSUserDefaults standardUserDefaults] arrayForKey:@"tvboxCatalogs"];
    if ([backup[@"catalogs"] isKindOfClass:NSArray.class]) {
        Class catalogStoreCls = NSClassFromString(@"TVBoxCatalogStore");
        SEL catalogsSel = NSSelectorFromString(@"catalogs");
        if (catalogStoreCls && [catalogStoreCls respondsToSelector:catalogsSel]) {
            preRestoreSnapshot = [((NSArray *(*)(id, SEL))objc_msgSend)(catalogStoreCls, catalogsSel) copy];
        }
        SEL mergeSel = NSSelectorFromString(@"mergeBackupCatalogs:replaceExisting:error:");
        if (catalogStoreCls && [catalogStoreCls respondsToSelector:mergeSel]) {
            BOOL merged = ((BOOL (*)(id, SEL, NSArray *, BOOL, NSError **))objc_msgSend)(catalogStoreCls, mergeSel, backup[@"catalogs"], NO, error);
            if (!merged) return NO;
            catalogsMergedViaStore = YES;
        } else {
            NSUserDefaults *cd = [NSUserDefaults standardUserDefaults];
            NSMutableArray *catalogs = [[cd arrayForKey:@"tvboxCatalogs"] mutableCopy] ?: [NSMutableArray array];
            NSMutableSet *existing = [NSMutableSet set];
            for (id catalog in catalogs) if ([catalog isKindOfClass:NSDictionary.class] && [catalog[@"id"] isKindOfClass:NSString.class]) [existing addObject:catalog[@"id"]];
            for (id rawCatalog in backup[@"catalogs"]) {
                if (![rawCatalog isKindOfClass:NSDictionary.class] || ![rawCatalog[@"id"] isKindOfClass:NSString.class]) continue;
                NSDictionary *catalog = (NSDictionary *)rawCatalog;
                if (![existing containsObject:catalog[@"id"]] && catalogs.count < 64) { [catalogs addObject:catalog]; [existing addObject:catalog[@"id"]]; }
            }
            [cd setObject:catalogs forKey:@"tvboxCatalogs"];
        }
    }
    if (![ProfileStore replaceBackupMetadata:backup[@"profiles"]?:@{} error:error]) {
        if ([backup[@"catalogs"] isKindOfClass:NSArray.class]) {
            if (catalogsMergedViaStore) {
                Class catalogStoreCls = NSClassFromString(@"TVBoxCatalogStore");
                SEL mergeSel = NSSelectorFromString(@"mergeBackupCatalogs:replaceExisting:error:");
                if (catalogStoreCls && [catalogStoreCls respondsToSelector:mergeSel]) {
                    ((BOOL (*)(id, SEL, NSArray *, BOOL, NSError **))objc_msgSend)(catalogStoreCls, mergeSel, preRestoreSnapshot ?: @[], YES, NULL);
                }
            } else if (previousDefaultsCatalogs) {
                [[NSUserDefaults standardUserDefaults] setObject:previousDefaultsCatalogs forKey:@"tvboxCatalogs"];
            } else {
                [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"tvboxCatalogs"];
            }
        }
        return NO;
    }
    NSUserDefaults *d=[NSUserDefaults standardUserDefaults];[d setObject:backup[@"subscriptions"] forKey:@"subscriptions"];[d setObject:backup[@"favorites"] forKey:@"favorites"];[HostLibraryStore.shared replaceFavorites:backup[@"favorites"]];
    if([backup[@"pinnedChannels"] isKindOfClass:NSArray.class]){
        NSMutableArray *cleanPinned=[NSMutableArray array];
        for(id pc in backup[@"pinnedChannels"])if([pc isKindOfClass:NSString.class]&&[pc length]&&[pc length]<=512)[cleanPinned addObject:pc];
        [d setObject:cleanPinned forKey:@"cctv.pinnedChannels.v1"];
    }else{[d removeObjectForKey:@"cctv.pinnedChannels.v1"];}
    [d setObject:[backup[@"profileOrder"] isKindOfClass:NSArray.class]?backup[@"profileOrder"]:@[] forKey:@"profileOrder"];
    [d setObject:[backup[@"disabledSubscriptions"] isKindOfClass:NSArray.class]?backup[@"disabledSubscriptions"]:@[] forKey:@"disabledSubscriptions"];
    [d setObject:[backup[@"epgMappings"] isKindOfClass:NSDictionary.class]?backup[@"epgMappings"]:@{} forKey:@"epgMappings"];
    if([backup[@"recents"] isKindOfClass:NSArray.class])[d setObject:backup[@"recents"] forKey:@"recents"];else[d removeObjectForKey:@"recents"];
    [HostLibraryStore.shared replaceRecents:[backup[@"recents"] isKindOfClass:NSArray.class]?backup[@"recents"]:@[]];
    if([backup[@"vodFavorites"] isKindOfClass:NSDictionary.class]){[d setObject:backup[@"vodFavorites"] forKey:@"cctv.mediaFavorites.v1"];[HostLibraryStore.shared replaceMediaFavorites:backup[@"vodFavorites"]];}else{[d removeObjectForKey:@"cctv.mediaFavorites.v1"];[HostLibraryStore.shared replaceMediaFavorites:@{}];}
    if([backup[@"watchHistory"] isKindOfClass:NSArray.class]){
        NSMutableArray *rows=[NSMutableArray array];
        for(id rawEntry in backup[@"watchHistory"]){
            if(![rawEntry isKindOfClass:NSDictionary.class])continue;
            NSMutableDictionary *row=[rawEntry mutableCopy];
            if([row[@"updatedAt"] isKindOfClass:NSNumber.class])row[@"updatedAt"]=[NSDate dateWithTimeIntervalSince1970:[row[@"updatedAt"] doubleValue]];
            [rows addObject:row];
        }
        // defaults 侧存为带时间戳 NSNumber 的 JSON 可序列化形式，保持与 snapshot 一致
        NSMutableArray *defaultsRows=[NSMutableArray array];
        for(NSDictionary *entry in rows){NSMutableDictionary *row=[entry mutableCopy];if([row[@"updatedAt"] isKindOfClass:NSDate.class])row[@"updatedAt"]=@([row[@"updatedAt"] timeIntervalSince1970]);[defaultsRows addObject:row];}
        [d setObject:defaultsRows forKey:@"cctv.mediaWatchHistory.v1"];
        [HostLibraryStore.shared replaceMediaWatchHistory:rows];
    }else{[d removeObjectForKey:@"cctv.mediaWatchHistory.v1"];[HostLibraryStore.shared clearMediaWatchHistory];}
    if([backup[@"skipPoints"] isKindOfClass:NSDictionary.class])[d setObject:backup[@"skipPoints"] forKey:@"cctv.mediaSkipPoints.v1"];else[d removeObjectForKey:@"cctv.mediaSkipPoints.v1"];
    if([backup[@"epgReminders"] isKindOfClass:NSDictionary.class])[d setObject:backup[@"epgReminders"] forKey:@"cctv.epgReminders.v1"];else[d removeObjectForKey:@"cctv.epgReminders.v1"];
    NSDictionary *p=backup[@"preferences"];
    for(NSString *k in booleanPreferenceKeys())[d removeObjectForKey:k];
    for(NSString *k in numberPreferenceKeys())[d removeObjectForKey:k];
    for(NSString *k in stringPreferenceKeys())[d removeObjectForKey:k];
    for(NSString *k in [self arrayPreferenceKeys])[d removeObjectForKey:k];
    for(NSString *k in booleanPreferenceKeys())if([p[k] isKindOfClass:NSNumber.class])[d setBool:[p[k] boolValue] forKey:k];
    for(NSString *k in numberPreferenceKeys())if([p[k] isKindOfClass:NSNumber.class])[d setObject:p[k] forKey:k];
    for(NSString *k in stringPreferenceKeys())if([p[k] isKindOfClass:NSString.class])[d setObject:p[k] forKey:k];
    for(NSString *k in [self arrayPreferenceKeys])if([p[k] isKindOfClass:NSArray.class])[d setObject:p[k] forKey:k];
    [HostLibraryStore.shared markRestorePendingIfFallback];
    // T19/PERF-10：恢复直接写了 NSUserDefaults 回退键（两面写），使 LibraryStore
    // 快照失效，下次读重建——回退模式下异步写块可能先于直接写执行。
    [HostLibraryStore.shared invalidateSnapshots];
    return YES;
}
@end
