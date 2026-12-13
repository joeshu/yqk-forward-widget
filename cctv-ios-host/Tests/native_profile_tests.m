#import <Foundation/Foundation.h>
#import "M3UParser.h"
#import "XMLTVStore.h"
#import "ProfileStore.h"
#import "HostBackup.h"
#import "TVBoxCatalogStore.h"
#import "TVBoxCatalogDownloader.h"
#import "TVBoxCatalogPackageExporter.h"
#import <zlib.h>
static void check(BOOL ok,NSString *message){if(!ok){NSLog(@"FAILED %@",message);exit(1);}}
static NSData *encode(id obj){return [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL];}
static NSData *gzip(NSData *data){z_stream s={0};check(deflateInit2(&s,6,Z_DEFLATED,31,8,Z_DEFAULT_STRATEGY)==Z_OK,@"gzip init");NSMutableData *out=[NSMutableData dataWithLength:compressBound(data.length)+64];s.next_in=(Bytef *)data.bytes;s.avail_in=(uInt)data.length;s.next_out=out.mutableBytes;s.avail_out=(uInt)out.length;check(deflate(&s,Z_FINISH)==Z_STREAM_END,@"gzip fixture");out.length=s.total_out;deflateEnd(&s);return out;}
static BOOL waitUntil(BOOL (^ready)(void),double seconds){NSDate *end=[NSDate dateWithTimeIntervalSinceNow:seconds];while(!ready()&&[end timeIntervalSinceNow]>0)[NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];return ready();}
int main(int argc,const char **argv){@autoreleasepool{
    NSArray *txt=[M3UParser parse:@"新闻,#genre#\n频道甲,https://stream.test/live.m3u8\n频道乙,rtmp://stream.test/live/key" baseURL:nil];
    check(txt.count==2&&[[(M3UChannel *)txt[0] name] isEqual:@"频道甲"]&&[[(M3UChannel *)txt[0] group] isEqual:@"新闻"],@"IPTV TXT preserves group, name and RTMP entries");
    check([M3UParser parse:@"class Spider:\n    pass" baseURL:[NSURL URLWithString:@"https://source.test/script"]].count==0,@"script words cannot become relative channel URLs");
    NSArray *hls=[M3UParser parse:@"#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\na.ts\n#EXTINF:6,\nb.ts" baseURL:[NSURL URLWithString:@"https://stream.test/live.m3u8"]];
    check(hls.count==1&&[[(M3UChannel *)hls[0] url] isEqual:@"https://stream.test/live.m3u8"],@"HLS segments stay inside a single media resource");
    NSDictionary *report=[M3UParser reportForText:@"ftp://files.test/channel.ts\nsmb://nas.test/share/movie.mkv\nhttps://stream.test/a.m3u8" baseURL:nil];
    check([report[@"recognizedCount"] integerValue]==1&&[report[@"unsupportedProtocols"] count]==2,@"unsupported transports are reported, not silently counted as success");
    NSDictionary *live=[M3UParser reportForText:@"udp://239.1.1.1:1234\nrtsp://camera.test/live\nsrt://stream.test:9000?mode=caller" baseURL:nil];
    check([live[@"recognizedCount"] integerValue]==3&&[live[@"unsupportedProtocols"] count]==0,@"MPV live transports are recognized by the playlist parser");
    NSArray *streams=live[@"channels"];
    check([[(M3UChannel *)streams[1] url] isEqual:@"rtsp://camera.test/live"]&&[[(M3UChannel *)streams[2] url] isEqual:@"srt://stream.test:9000?mode=caller"],@"RTSP and SRT retain transport options");
    check([M3UParser parse:@"srt://stream.test/live\nudp://239.1.1.1" baseURL:nil].count==0,@"SRT and UDP require valid destination ports");
    M3UChannel *catchup=[M3UChannel new];catchup.url=@"https://stream.test/live";catchup.catchupMode=@"append";catchup.catchupSource=@"?utc={utc}&duration={duration}";catchup.catchupDays=7;
    NSDate *start=[NSDate dateWithTimeIntervalSinceNow:-3600];NSURL *replay=[catchup catchupURLForStart:start end:[start dateByAddingTimeInterval:1800]];
    check([replay.query containsString:@"duration=1800"],@"catchup expands the requested EPG interval");
    check(![catchup catchupURLForStart:[NSDate dateWithTimeIntervalSinceNow:-8*86400] end:start],@"catchup enforces the declared retention window");
    check(![TVBoxCatalogStore parseData:encode(@{@"list":@[@{@"vod_id":@"1",@"vod_name":@"电影"}]}) sourceURL:@"https://api.test/vod" error:NULL],@"MacCMS content list is not a TVBox site index");
    NSDictionary *inlineCatalog=[TVBoxCatalogStore parseData:encode(@{@"lives":@[@{@"name":@"直播",@"channels":@[@{@"name":@"频道",@"urls":@[@"https://stream.test/one.m3u8",@"https://stream.test/two.m3u8"]}]}]}) sourceURL:@"https://source.test/catalog.json" error:NULL];
    NSString *inlineText=inlineCatalog[@"lives"][0][@"inlinePlaylist"];check([inlineText containsString:@"one.m3u8"]&&[inlineText containsString:@"two.m3u8"],@"inline live channels retain all alternative URLs");

    NSDictionary *tvboxJSON=@{@"name":@"API fixtures",@"sites":@[
        @{@"key":@"api1",@"name":@"type one",@"api":@"https://example.com/api.php?token=visible",@"type":@1},
        @{@"key":@"api4",@"name":@"type four",@"api":@"https://example.com/api.php",@"type":@4,@"ext":@{@"region":@"cn"}},
        @{@"key":@"jar",@"name":@"jar source",@"api":@"csp_Example",@"type":@3},
        @{@"key":@"script",@"name":@"JS source",@"api":@"https://example.com/spider.js",@"type":@3},
        @{@"key":@"jar-url",@"name":@"JAR URL",@"api":@"https://example.com/csp_Example.jar",@"type":@4},
        @{@"key":@"doudou",@"name":@"豆瓣索引",@"api":@"csp_DouDou",@"type":@3}
    ]};
    NSDictionary *tvbox=[TVBoxCatalogStore parseData:encode(tvboxJSON) sourceURL:nil error:NULL];NSArray *tvboxSites=tvbox[@"sites"];check(tvboxSites.count==6,@"TVBox sites retained");check([tvboxSites[0][@"supported"] boolValue]&&[tvboxSites[0][@"apiKind"] isEqual:@"tvbox-api"],@"type 1 JSON API supported without a plugin runtime");check([tvboxSites[1][@"supported"] boolValue]&&[tvboxSites[1][@"apiKind"] isEqual:@"tvbox-api"],@"type 4 JSON API supported with ext preserved");check(![tvboxSites[2][@"supported"] boolValue]&&[tvboxSites[2][@"status"] containsString:@"JAR"],@"type 3 JAR stays unsupported");check([tvboxSites[3][@"supported"] boolValue]&&[tvboxSites[3][@"apiKind"] isEqual:@"script"],@"script sources continue through the existing importer");check(![tvboxSites[4][@"supported"] boolValue]&&[tvboxSites[4][@"status"] containsString:@"JAR"],@"JAR file URLs stay unsupported even when mislabeled type 4");check([tvboxSites[5][@"supported"] boolValue]&&[tvboxSites[5][@"apiKind"] isEqual:@"douban-index"]&&[tvboxSites[5][@"status"] containsString:@"跨点播源搜索播放"],@"csp_DouDou is recognized as a browseable metadata index rather than arbitrary executable JAR code");
    NSDictionary *macSite=@{@"key":@"mac",@"name":@"MacCMS",@"api":@"https://example.com/api.php/provide/vod/",@"type":@0};NSDictionary *basicSite=@{@"key":@"basic",@"name":@"Basic Cat",@"api":@"http://wexfnw:wexfnw@cat.example/index.js.md5",@"type":@3};NSDictionary *extended=[TVBoxCatalogStore parseData:encode(@{@"sites":@[macSite,basicSite]}) sourceURL:@"https://example.com/tvbox.json" error:NULL];check([extended[@"sites"][0][@"apiKind"] isEqual:@"maccms-api"]&&[extended[@"sites"][0][@"supported"] boolValue],@"TVBox type 0 MacCMS JSON/XML APIs use the native adapter");NSDictionary *safeBasic=extended[@"sites"][1];check([safeBasic[@"api"] isEqual:@"http://cat.example/index.js.md5"]&&[safeBasic[@"header"][@"Authorization"] isEqual:@"Basic d2V4Zm53OndleGZudw=="]&&[safeBasic[@"apiKind"] isEqual:@"script"],@"Basic Auth script URLs become credential-free URLs plus a scoped header");
    NSDictionary *pythonSite=@{@"key":@"python",@"name":@"Python source",@"api":@"https://example.com/site.py",@"type":@3};
    NSDictionary *rawCatalog=@{@"name":@"Export fixture",@"sites":@[pythonSite],@"lives":@[
        @{@"name":@"UA playlist",@"url":@"../live/list.m3u",@"type":@0,@"ua":@"Fixture Player/1.0"},
        @{@"name":@"Android live spider",@"url":@"https://example.com/live.txt",@"type":@3}
    ],@"parses":@[@{@"name":@"Web parser",@"type":@0,@"url":@"https://example.com/parse?url="}],@"rules":@[@{@"host":@"example.com"}],@"providerExtra":@{@"keep":@YES}};
    NSData *rawCatalogData=encode(rawCatalog);NSDictionary *bundle=[TVBoxCatalogStore parseData:rawCatalogData sourceURL:@"https://example.com/configs/box.json" error:NULL];
    check([bundle[@"lives"] count]==2&&[bundle[@"lives"][0][@"supported"] boolValue]&&[bundle[@"lives"][0][@"url"] isEqual:@"https://example.com/live/list.m3u"]&&[bundle[@"lives"][0][@"ua"] isEqual:@"Fixture Player/1.0"],@"relative TVBox live lists and their User-Agent are retained for batch subscription");
    check(![bundle[@"lives"][1][@"supported"] boolValue]&&[bundle[@"tvboxConfig"][@"parses"] count]==1&&[bundle[@"tvboxConfig"][@"rules"] count]==1,@"unsupported TVBox live spiders remain visible and parser/rule configuration is preserved");
    [TVBoxCatalogStore saveCatalog:bundle];NSData *exportedConfig=[TVBoxCatalogStore exportDataForCatalogID:bundle[@"id"] error:NULL];NSDictionary *exportedSingle=[NSJSONSerialization JSONObjectWithData:[TVBoxCatalogStore exportSingleResourceForCatalogID:bundle[@"id"] kind:@"site" index:0 error:NULL] options:0 error:NULL];check([exportedConfig isEqualToData:rawCatalogData]&&[exportedSingle[@"providerExtra"][@"keep"] boolValue]&&[exportedSingle[@"sites"] count]==1&&[exportedSingle[@"lives"] count]==0&&[exportedSingle[@"parses"] count]==1,@"complete collection JSON and single-site JSON preserve original provider fields");
    NSURL *testZIP=[TVBoxCatalogStore writeZIPArchiveForCatalogID:bundle[@"id"] files:@{@"scripts/site.py":[@"print('zip fixture')" dataUsingEncoding:NSUTF8StringEncoding]} error:NULL];check(testZIP&&[[NSData dataWithContentsOfURL:testZIP] length]>22,@"resource collection ZIP writes a compressed package with internal files");if(testZIP)NSLog(@"TVBOX_TEST_ZIP=%@",testZIP.path);
    NSArray *playbackParsers=[TVBoxCatalogStore playbackParsersForCatalogID:bundle[@"id"]];check(playbackParsers.count==1&&[playbackParsers[0][@"id"] isEqual:[NSString stringWithFormat:@"%@:%@",bundle[@"id"],@"0"]]&&[playbackParsers[0][@"name"] isEqual:@"Web parser"],@"imported TVBox parser endpoints retain stable IDs scoped to their collection");check([[TVBoxCatalogStore playbackParsersForCatalogID:@"missing-catalog"] count]==0&&[[TVBoxCatalogStore playbackParsersForCatalogID:nil] count]==0,@"parser lookup never borrows endpoints when a collection is missing or unscoped");
    NSMutableArray *largeSites=[NSMutableArray array];for(NSUInteger index=0;index<501;index++)[largeSites addObject:@{@"key":[NSString stringWithFormat:@"site-%lu",(unsigned long)index],@"name":@"海量站点",@"api":@"https://example.com/api",@"type":@1}];NSDictionary *largeCatalog=[TVBoxCatalogStore parseData:encode(@{@"sites":largeSites}) sourceURL:nil error:NULL];check([largeCatalog[@"sites"] count]==501,@"large TVBox catalogs keep sources above the former 500-site limit");
    NSString *source=@"https://example.com/live.m3u";NSURL *base=[NSURL URLWithString:source];
    NSString *m3u=@"#EXTM3U x-tvg-url=\"guide.xml.gz\"\n#EXTINF:-1 tvg-id=\"cctv1\" tvg-name=\"中央电视台综合频道\" group-title=\"央视\",CCTV-1\n#EXTVLCOPT:http-user-agent=Fixture Agent\n#EXTVLCOPT:http-referrer=https://ref.example/player\n#EXTVLCOPT:http-cookie=session=private\n#EXTHTTP:{\"X-Trace\":\"fixture\",\"Host\":\"evil.example\"}\nlive.m3u8\n#EXTINF:-1,Bad\nfile:///etc/passwd\n";
    NSArray *channels=[M3UParser parse:m3u baseURL:base];check(channels.count==1,@"invalid local media rejected");M3UChannel *c=channels.firstObject;check([c.url isEqual:@"https://example.com/live.m3u8"],@"relative media resolved");check([c.epgID isEqual:@"cctv1"],@"EPG id preserved");check([c.tvgName isEqual:@"中央电视台综合频道"],@"EPG display name preserved");check([c.headers[@"User-Agent"] isEqual:@"Fixture Agent"]&&[c.headers[@"Referer"] isEqual:@"https://ref.example/player"]&&[c.headers[@"Cookie"] isEqual:@"session=private"]&&[c.headers[@"X-Trace"] isEqual:@"fixture"],@"M3U VLC and EXTHTTP request headers are preserved for playback");check(!c.headers[@"Host"],@"playlist cannot override the HTTP Host header");check([[M3UParser epgURL:m3u baseURL:base] isEqual:@"https://example.com/guide.xml.gz"],@"relative XMLTV resolved");check([[M3UParser epgURL:@"\uFEFF\n# comment\n#EXTM3U tvg-url='http://localhost:8080/epg.xml'\n#EXTINF:-1,CH\nhttp://127.0.0.1:18780/live.m3u8\n" baseURL:[NSURL URLWithString:@"http://127.0.0.1:18780/all.m3u"]] isEqual:@"http://127.0.0.1:18780/epg.xml"],@"loopback EPG port is aligned to actual live service port and single-quoted multi-line header is recognized");
    NSString *orphanHeaders=@"#EXTM3U\n#EXTINF:-1,Missing URL\n#EXTVLCOPT:http-cookie=must-not-leak\n#EXTINF:-1,Next channel\nhttps://example.com/next.m3u8\n";NSArray<M3UChannel *> *isolated=[M3UParser parse:orphanHeaders baseURL:nil];M3UChannel *nextChannel=isolated.firstObject;check(isolated.count==1&&nextChannel.headers.count==0,@"orphaned headers do not leak into the next channel");
    NSString *invalidCatchup=@"#EXTM3U\n#EXTINF:-1 catchup=append catchup-source=\"?utc={utc}\" catchup-days=7,Invalid target\nfile:///private/invalid.ts\nhttps://example.com/ordinary.m3u8\n";NSArray<M3UChannel *> *catchupIsolation=[M3UParser parse:invalidCatchup baseURL:nil];check(catchupIsolation.count==1&&catchupIsolation.firstObject.catchupSource==nil&&catchupIsolation.firstObject.catchupDays==0,@"catch-up metadata on an invalid URL is discarded before the next bare URL");
    NSMutableString *largePlaylist=[NSMutableString stringWithString:@"#EXTM3U\n"];for(NSUInteger i=0;i<25001;i++)[largePlaylist appendFormat:@"#EXTINF:-1,Channel %lu\nhttps://example.com/%lu.m3u8\n",(unsigned long)i,(unsigned long)i];NSError *m3uError=nil;check([M3UParser parse:largePlaylist baseURL:nil error:&m3uError]==nil&&m3uError.code==1,@"oversized playlist is rejected so refresh can preserve the last valid snapshot");
    NSString *xml=@"<?xml version=\"1.0\"?><tv><channel id=\"cctv1\"><display-name>CCTV-1</display-name></channel><programme channel=\"cctv1\" start=\"20261023120000 +0800\" stop=\"20261023130000 +0800\"><title>News &amp; Sports</title></programme><programme channel=\"cctv1\" start=\"20261023100000 +0800\" stop=\"20261023110000 +0800\"><title>Earlier</title></programme><programme channel=\"cctv1\" start=\"bad\" stop=\"bad\"><title>Invalid</title></programme></tv>";
    NSData *data=[xml dataUsingEncoding:NSUTF8StringEncoding];NSDictionary *rows=[XMLTVStore parseData:data error:NULL];check([rows[@"cctv1"] count]==2,@"invalid programme rejected");check([rows[@"cctv-1"] isEqual:rows[@"cctv1"]],@"display-name alias supported");check([rows[@"cctv1"][0][@"title"] isEqual:@"Earlier"],@"programmes sorted by time");check([rows[@"cctv1"][1][@"start"] doubleValue]==1792728000,@"XMLTV timezone normalized to UTC");check([rows[@"cctv1"][1][@"title"] isEqual:@"News & Sports"],@"XML escapes parsed");check([[XMLTVStore parseData:gzip(data) error:NULL] isEqual:rows],@"gzip and XML equivalent");check(![XMLTVStore parseData:[@"bad" dataUsingEncoding:NSUTF8StringEncoding] error:NULL],@"malformed XML rejected");check(![XMLTVStore parseData:[gzip(data) subdataWithRange:NSMakeRange(0,12)] error:NULL],@"truncated gzip rejected");
    NSString *local=[@"local-playlist:" stringByAppendingString:NSUUID.UUID.UUIDString];check([ProfileStore isSource:local],@"local profile identifier accepted");check(![ProfileStore isSource:@"local-playlist:../../secret"],@"invalid local profile rejected");[ProfileStore update:source values:@{@"name":@"Test",@"epgURL":@"https://example.com/guide.xml"}];[ProfileStore update:local values:@{@"name":@"Local",@"text":m3u}];
    [NSUserDefaults.standardUserDefaults setObject:@[source,local] forKey:@"subscriptions"];[NSUserDefaults.standardUserDefaults setObject:@[@"cctv1"] forKey:@"favorites"];[NSUserDefaults.standardUserDefaults setObject:@[local,source] forKey:@"profileOrder"];check([[[ProfileStore orderedSources:@[source,local]] firstObject] isEqual:local],@"profile order persisted");[ProfileStore move:source offset:-1 sources:@[source,local]];check([[[ProfileStore orderedSources:@[source,local]] firstObject] isEqual:source],@"profile can move up");
    NSDictionary *snapshot=[HostBackup snapshot];check([HostBackup validatedBackup:encode(snapshot) error:NULL]!=nil,@"v2 local and remote profiles round trip");[HostBackup restore:snapshot];check([[ProfileStore metadata:local][@"text"] isEqual:m3u],@"local playlist survives restore");NSMutableDictionary *bad=[snapshot mutableCopy];bad[@"profiles"]=@{local:@{@"epgURL":@42}};check(![HostBackup validatedBackup:encode(bad) error:NULL],@"malformed metadata rejected");
    NSDictionary *v1=@{@"format":@"CCTVHost",@"version":@1,@"subscriptions":@[source],@"favorites":@[@"cctv1"],@"preferences":@{}};check([HostBackup validatedBackup:encode(v1) error:NULL]!=nil,@"v1 backup remains importable");[NSUserDefaults.standardUserDefaults setObject:@4 forKey:@"cctv.mediaGridColumns.v1"];[NSUserDefaults.standardUserDefaults setObject:@{@"old":@{@"position":@90}} forKey:@"cctv.mediaWatchHistory.v1"];[HostBackup restore:v1];check([NSUserDefaults.standardUserDefaults dictionaryForKey:@"profileMetadata"].count==0,@"v1 restore clears old profile metadata");check([NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaGridColumns.v1"]==nil&&[NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaWatchHistory.v1"]==nil,@"v1 restore replaces stored preferences and history with captured values");
    NSString *url=argc>1?[NSString stringWithUTF8String:argv[1]]:nil;
    if(url){__block BOOL done=NO;__block NSArray *guide;XMLTVStore *store=[XMLTVStore shared];[store loadSource:url channel:@"cctv1" force:YES completion:^(NSArray *r,NSError *e){check(NSThread.isMainThread,@"XMLTV callback main thread");check(!e,@"valid XMLTV downloaded");guide=r;done=YES;}];check(waitUntil(^BOOL{return done;},5),@"download completes");check(guide.count==1,@"HTTP XMLTV guide parsed");done=NO;[store loadSource:url channel:@"cctv1" force:NO completion:^(NSArray *r,NSError *e){check(r.count==1,@"fresh cached guide reused");done=YES;}];check(waitUntil(^BOOL{return done;},2),@"cache completes");
        __block NSInteger completions=0;NSString *slow=[url stringByAppendingString:@"?slow=1"];[store loadSource:slow channel:@"cctv1" force:YES completion:^(NSArray *r,NSError *e){check(e.code==NSURLErrorCancelled,@"startup cancels XMLTV");completions++;}];[store setPaused:YES];check(waitUntil(^BOOL{return completions==1;},1),@"cancellation completes once");[store setPaused:NO];waitUntil(^BOOL{return NO;},1.5);check(completions==1,@"late download cannot complete twice");
    }
    if(argc>2){__block BOOL done=NO;__block NSDictionary *downloaded=nil;__block NSError *downloadError=nil;TVBoxCatalogDownloader *downloader=[TVBoxCatalogDownloader new];[downloader loadURL:[NSURL URLWithString:[NSString stringWithUTF8String:argv[2]]] completion:^(NSDictionary *value,NSError *error){downloaded=value;downloadError=error;done=YES;}];check(waitUntil(^BOOL{return done;},5),@"redirected TVBox config download completes");check(!downloadError&&[downloaded[@"sites"][0][@"api"] containsString:@"/configs/api.php/provide/vod"],@"relative MacCMS API URLs resolve against the final redirected config URL");}
    if(argc>3){
        NSURL *base=[NSURL URLWithString:[NSString stringWithUTF8String:argv[3]]];
        NSDictionary *expected=@{@"tvbox-denied":@"HTTP 403",@"tvbox-too-large":@"超过 8 MiB",@"tvbox-empty":@"空文件"};
        for(NSString *path in expected){
            __block BOOL done=NO;
            __block NSError *downloadError=nil;
            TVBoxCatalogDownloader *downloader=[TVBoxCatalogDownloader new];
            [downloader loadURL:[base URLByAppendingPathComponent:path] completion:^(NSDictionary *value,NSError *error){
                check(value==nil,@"failed TVBox download yields no catalog");
                downloadError=error;
                done=YES;
            }];
            check(waitUntil(^BOOL{return done;},5),@"TVBox failure completes");
            check([downloadError.localizedDescription containsString:expected[path]],[NSString stringWithFormat:@"TVBox %@ expected %@, got %@",path,expected[path],downloadError.localizedDescription]);
        }
    }
    if(argc>3){NSString *base=[NSString stringWithUTF8String:argv[3]];NSDictionary *exportConfig=@{@"name":@"Exporter fixture",@"sites":@[@{@"key":@"py-fixture",@"name":@"Python fixture",@"api":[base stringByAppendingString:@"/site.py"],@"type":@3},@{@"key":@"js-fixture",@"name":@"JavaScript fixture",@"api":[base stringByAppendingString:@"/site.js.md5"],@"type":@3}]};NSDictionary *exportCatalog=[TVBoxCatalogStore parseData:encode(exportConfig) sourceURL:nil error:NULL];[TVBoxCatalogStore saveCatalog:exportCatalog];__block BOOL exportDone=NO;__block NSURL *archiveURL=nil;__block NSError *exportError=nil;TVBoxCatalogPackageExporter *exporter=[[TVBoxCatalogPackageExporter alloc] initWithCatalogID:exportCatalog[@"id"] token:nil];[exporter startWithCompletion:^(NSURL *url,NSUInteger failed,NSError *error){archiveURL=url;exportError=error;check(failed==0,@"all fixture scripts were collected");exportDone=YES;}];check(waitUntil(^BOOL{return exportDone;},10)&&archiveURL&&!exportError,@"full collection export downloads internal scripts and completes a ZIP");NSLog(@"TVBOX_EXPORTER_ZIP=%@",archiveURL.path);}
    check(![ProfileStore isChannelLogoEnabledForSource:source] && ![ProfileStore isPlayerCornerLogoEnabledForSource:source], @"channel and corner logos disabled by default");
    [ProfileStore setChannelLogoEnabled:YES forSource:source];
    [ProfileStore setPlayerCornerLogoEnabled:YES forSource:source];
    check([ProfileStore isChannelLogoEnabledForSource:source] && [ProfileStore isPlayerCornerLogoEnabledForSource:source], @"channel and corner logos can be manually enabled");
    [ProfileStore setPlayerCornerLogoEnabled:NO forSource:source];
    check([ProfileStore isChannelLogoEnabledForSource:source] && ![ProfileStore isPlayerCornerLogoEnabledForSource:source], @"corner logo can be disabled independently");
    [ProfileStore setChannelLogoEnabled:NO forSource:source];
    check(![ProfileStore isChannelLogoEnabledForSource:source] && ![ProfileStore isPlayerCornerLogoEnabledForSource:source], @"both list and corner logos can be disabled");
    [ProfileStore setChannelLogoEnabled:YES forSource:source];
    [ProfileStore setPlayerCornerLogoEnabled:YES forSource:source];
    check([[ProfileStore canonicalStationIDForChannel:@{@"name":@"CCTV-1 综合 HD"}] isEqual:@"cctv1"], @"CCTV-1 HD alias resolves to cctv1");
    check([[ProfileStore canonicalStationIDForChannel:@{@"name":@"CCTV-5+ 体育赛事"}] isEqual:@"cctv5plus"], @"CCTV-5+ alias resolves to cctv5plus");
    check([[ProfileStore canonicalStationIDForChannel:@{@"name":@"广东卫视高清"}] isEqual:@"guangdong"], @"Guangdong TV alias resolves to guangdong");
    check(![ProfileStore isChannelPreviewEnabledForSource:source] && ![ProfileStore isChannelTelemetryEnabledForSource:source], @"channel preview and telemetry disabled by default");
    [ProfileStore setChannelPreviewEnabled:YES forSource:source];
    [ProfileStore setChannelTelemetryEnabled:YES forSource:source];
    check([ProfileStore isChannelPreviewEnabledForSource:source] && [ProfileStore isChannelTelemetryEnabledForSource:source], @"channel preview and telemetry can be manually enabled");
    [ProfileStore setChannelPreviewEnabled:NO forSource:source];
    [ProfileStore setChannelTelemetryEnabled:NO forSource:source];
    check(![ProfileStore isChannelPreviewEnabledForSource:source] && ![ProfileStore isChannelTelemetryEnabledForSource:source], @"channel preview and telemetry can be disabled per source");
    NSString *migratedSource = @"https://example.com/live-v2.m3u";
    [ProfileStore setPlayerCornerLogoEnabled:NO forSource:source];
    [ProfileStore migrateResourceDisplaySettingsFromSource:source toSource:migratedSource];
    check(![ProfileStore isPlayerCornerLogoEnabledForSource:migratedSource] && ![ProfileStore isChannelPreviewEnabledForSource:migratedSource] && ![ProfileStore isChannelTelemetryEnabledForSource:migratedSource], @"migrateResourceDisplaySettingsFromSource transfers logo, preview, and telemetry states cleanly");
    [ProfileStore setChannelPreviewEnabled:YES forSource:migratedSource];
    [ProfileStore setChannelTelemetryEnabled:YES forSource:migratedSource];
    [ProfileStore setPlayerCornerLogoEnabled:YES forSource:migratedSource];
    [NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"cctv.mediaEpisodeLayoutStyle.v1"];
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"cctv.mediaEpisodeShowBadge.v1"];
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"nativeChannelPreviewEnabled"];
    NSDictionary *snap2 = [HostBackup snapshot];
    check([HostBackup validatedBackup:encode(snap2) error:NULL] != nil, @"HostBackup validates new episode layout style and channel preview/telemetry preferences");
    NSLog(@"Native profile and XMLTV tests passed");
}return 0;}
