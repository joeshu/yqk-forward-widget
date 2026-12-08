#import <XCTest/XCTest.h>
#import "MediaBrowserViewController.h"
#import "MediaMetadataCache.h"
#import "MediaAPIClient.h"
#import "MediaFeedView.h"

@interface MediaBrowserViewController (LoadingTests)
- (void)loadHome;
- (void)loadListing:(BOOL)append;
- (void)refreshMediaContent;
- (void)setHomeMode:(BOOL)homeMode;
- (void)rebuildHomeModulesNow;
- (NSArray *)mediaFeedSections;
@end

@interface CountingMediaClient : MediaAPIClient
@property(nonatomic,strong) NSMutableArray<NSDictionary *> *calls;
@property(nonatomic,strong) NSMutableArray *pending;
@property(nonatomic,copy) dispatch_block_t onCall;
@end
@implementation CountingMediaClient
- (instancetype)init {if((self=[super init])){_calls=[NSMutableArray array];_pending=[NSMutableArray array];}return self;}
- (void)cancel {}
- (void)call:(NSString *)operation arguments:(NSDictionary *)arguments correlationID:(NSString *)correlationID completion:(void (^)(id,NSError *))completion {
    [self.calls addObject:@{@"operation":operation,@"arguments":[arguments copy]}];
    [self.pending addObject:[completion copy]];
    if(self.onCall)self.onCall();
}
- (void)finish:(NSDictionary *)result {
    void (^completion)(id,NSError *)=self.pending.firstObject;
    [self.pending removeObjectAtIndex:0];completion(result,nil);
}
@end

// Test the actual request/cache methods with presentation replaced by a small
// fixture. No source activation, network, poster or service runtime is started.
@interface LoadingBrowser : MediaBrowserViewController
@property(nonatomic,copy) dispatch_block_t onReady;
@property(nonatomic,copy) NSArray *providedSections;
@property(nonatomic) NSUInteger sectionBuildCount;
@end
@implementation LoadingBrowser
- (void)loadView {self.view=[[UIView alloc] initWithFrame:CGRectMake(0,0,390,844)];}
- (void)viewDidLoad {
    MediaFeedView *feed=[[MediaFeedView alloc] initWithFrame:CGRectMake(0,0,390,844)];
    [self setValue:feed forKey:@"grid"];[self setValue:feed forKey:@"homeScroll"];
    [self setValue:[UILabel new] forKey:@"readinessStageLabel"];
    [self setValue:[UIButton buttonWithType:UIButtonTypeSystem] forKey:@"moreButton"];
    [self setValue:[NSMutableDictionary dictionary] forKey:@"selectedFilters"];
    [self setValue:@1 forKey:@"page"];[self setValue:@"" forKey:@"keyword"];
    [self setHomeMode:YES];
}
- (void)updateSelectionControls {}
- (void)cancelHomeShelfLoads {}
- (void)notifyDisplayModeChanged {}
- (void)refreshHomeModules {}
- (void)updateHomeGridLayout {}
- (void)updateMediaFeedInsets {}
- (void)restoreHomeScrollOffsetIfNeeded {}
- (void)applyHomeResult:(NSDictionary *)result {[self setValue:result forKey:@"homeResult"];[self setValue:result[@"items"] forKey:@"items"];}
- (void)showMessage:(NSString *)message loading:(BOOL)loading {if(!loading&&self.onReady)self.onReady();}
- (NSArray *)mediaFeedSections {self.sectionBuildCount++;return self.providedSections?:@[];}
@end

@interface DelayedMetadataLookup : MediaMetadataCache
@property(nonatomic,strong) dispatch_semaphore_t releaseRead;
@property BOOL readOnMain;
@end
@implementation DelayedMetadataLookup
- (id)resultForSource:(NSDictionary *)source operation:(NSString *)operation arguments:(NSDictionary *)arguments maximumAge:(NSTimeInterval)maximumAge isStale:(BOOL *)stale {
    self.readOnMain=NSThread.isMainThread;
    dispatch_semaphore_wait(self.releaseRead,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC));
    if(stale)*stale=NO;return @{@"items":@[]};
}
@end

@interface MediaBrowseLoadingSmokeTests : XCTestCase
@end
@implementation MediaBrowseLoadingSmokeTests
- (void)setUp {[super setUp];[MediaMetadataCache.shared clear];}
- (void)tearDown {[MediaMetadataCache.shared clear];[super tearDown];}
- (NSDictionary *)source {return @{@"id":@"loading-smoke",@"protocol":@"maccms-api",@"api":@"https://example.invalid/api",@"capabilities":@[@"home",@"category",@"search"]};}
- (NSDictionary *)result:(NSString *)identifier {return @{@"items":@[@{@"id":identifier,@"name":identifier}],@"categories":@[],@"hasMore":@NO};}
- (LoadingBrowser *)browser:(CountingMediaClient *)client {
    LoadingBrowser *page=[LoadingBrowser new];[page loadViewIfNeeded];
    [page setValue:self.source forKey:@"source"];[page setValue:@"" forKey:@"provider"];
    [page setValue:client forKey:@"client"];return page;
}
- (void)testFreshHomeAvoidsNetworkAndManualRefreshBypassesCache {
    CountingMediaClient *client=[CountingMediaClient new];LoadingBrowser *page=[self browser:client];
    [MediaMetadataCache.shared storeResult:[self result:@"cached"] forSource:self.source operation:@"home" arguments:@{}];
    XCTestExpectation *ready=[self expectationWithDescription:@"cached home"];
    page.onReady=^{[ready fulfill];};[page loadHome];[self waitForExpectations:@[ready] timeout:2];
    XCTAssertEqual(client.calls.count,0u);XCTAssertFalse([[page valueForKey:@"loading"] boolValue]);
    page.onReady=nil;
    XCTestExpectation *network=[self expectationWithDescription:@"manual refresh"];
    client.onCall=^{[network fulfill];};[page refreshMediaContent];[self waitForExpectations:@[network] timeout:2];
    XCTAssertEqual(client.calls.count,1u);XCTAssertEqualObjects(client.calls[0][@"arguments"][@"forceRefresh"],@YES);
    client.onCall=nil;[client finish:[self result:@"updated"]];
    XCTAssertEqualObjects([[page valueForKey:@"items"] firstObject][@"id"],@"updated");
}
- (void)testFreshCategoryKeepsFolderMetadataAndSuppressesDuplicateMisses {
    CountingMediaClient *client=[CountingMediaClient new];LoadingBrowser *page=[self browser:client];
    [page setHomeMode:NO];[page setValue:@"movie" forKey:@"category"];
    NSDictionary *args=@{@"page":@1,@"categoryId":@"movie",@"filters":@{}};
    NSMutableDictionary *cached=[[self result:@"cached"] mutableCopy];cached[@"categoryName"]=@"目录";cached[@"parentID"]=@"root";cached[@"parentName"]=@"上一级";
    [MediaMetadataCache.shared storeResult:cached forSource:self.source operation:@"category" arguments:args];
    XCTestExpectation *ready=[self expectationWithDescription:@"cached category"];
    page.onReady=^{[ready fulfill];};[page loadListing:NO];[self waitForExpectations:@[ready] timeout:2];
    XCTAssertEqual(client.calls.count,0u);XCTAssertEqualObjects([page valueForKey:@"categoryParentID"],@"root");
    page.onReady=nil;[MediaMetadataCache.shared removeResultForSource:self.source operation:@"category" arguments:args];
    XCTestExpectation *request=[self expectationWithDescription:@"one category request"];
    client.onCall=^{[request fulfill];};[page loadListing:NO];[page loadListing:NO];
    [self waitForExpectations:@[request] timeout:2];XCTAssertEqual(client.calls.count,1u);
    client.onCall=nil;[client finish:[self result:@"network"]];
}
- (void)testLateCacheLookupCannotReplaceChangedSource {
    CountingMediaClient *client=[CountingMediaClient new];LoadingBrowser *page=[self browser:client];
    [MediaMetadataCache.shared storeResult:[self result:@"old"] forSource:self.source operation:@"home" arguments:@{}];
    NSMutableDictionary *next=[self.source mutableCopy];next[@"api"]=@"https://example.invalid/new-api";
    [MediaMetadataCache.shared storeResult:[self result:@"new"] forSource:next operation:@"home" arguments:@{}];
    XCTestExpectation *ready=[self expectationWithDescription:@"new source wins"];page.onReady=^{[ready fulfill];};
    [page loadHome];[page setValue:next forKey:@"source"];[page loadHome];
    [self waitForExpectations:@[ready] timeout:2];
    XCTAssertEqualObjects([[page valueForKey:@"items"] firstObject][@"id"],@"new");XCTAssertEqual(client.calls.count,0u);
}
- (void)testLateListingCannotFinishOrRepeatNewerQuery {
    CountingMediaClient *client=[CountingMediaClient new];LoadingBrowser *page=[self browser:client];[page setHomeMode:NO];
    [page setValue:@"first" forKey:@"keyword"];
    XCTestExpectation *first=[self expectationWithDescription:@"first query"];
    client.onCall=^{[first fulfill];};[page loadListing:NO];[self waitForExpectations:@[first] timeout:2];
    [page setValue:@"second" forKey:@"keyword"];
    XCTestExpectation *second=[self expectationWithDescription:@"second query"];
    client.onCall=^{[second fulfill];};[page loadListing:NO];[self waitForExpectations:@[second] timeout:2];client.onCall=nil;
    [client finish:[self result:@"first"]];
    XCTAssertTrue([[page valueForKey:@"loading"] boolValue]);XCTAssertEqual(client.calls.count,2u);
    [client finish:[self result:@"second"]];
    XCTAssertFalse([[page valueForKey:@"loading"] boolValue]);XCTAssertEqualObjects([[page valueForKey:@"items"] firstObject][@"id"],@"second");
}
- (void)testCachedFirstPageRestoresFollowingPagesWithoutRefetch {
    CountingMediaClient *client=[CountingMediaClient new];LoadingBrowser *page=[self browser:client];[page setHomeMode:NO];
    [page setValue:@"movie" forKey:@"category"];[page setValue:@2 forKey:@"pendingRestorePage"];
    NSMutableDictionary *cached=[[self result:@"first-page"] mutableCopy];cached[@"hasMore"]=@YES;
    [MediaMetadataCache.shared storeResult:cached forSource:self.source operation:@"category" arguments:@{@"page":@1,@"categoryId":@"movie",@"filters":@{}}];
    XCTestExpectation *next=[self expectationWithDescription:@"restore second page"];
    client.onCall=^{[next fulfill];};[page loadListing:NO];[self waitForExpectations:@[next] timeout:2];client.onCall=nil;
    XCTAssertEqual(client.calls.count,1u);XCTAssertEqualObjects(client.calls[0][@"arguments"][@"page"],@2);
    [client finish:[self result:@"second-page"]];
    XCTAssertEqual([[page valueForKey:@"items"] count],2u);XCTAssertEqualObjects([page valueForKey:@"page"],@2);
}
- (void)testDiskSnapshotRequiresRevalidationEvenInsideFreshLifetime {
    [MediaMetadataCache.shared storeResult:[self result:@"cached"] forSource:self.source operation:@"home" arguments:@{}];
    BOOL stale=YES;XCTAssertNotNil([MediaMetadataCache.shared resultForSource:self.source operation:@"home" arguments:@{} maximumAge:3600 isStale:&stale]);XCTAssertFalse(stale);
    [MediaMetadataCache.shared evictMemoryCache];
    XCTAssertNotNil([MediaMetadataCache.shared resultForSource:self.source operation:@"home" arguments:@{} maximumAge:3600 isStale:&stale]);XCTAssertTrue(stale);
}
- (void)testCacheReadReturnsToMainWithoutBlockingIt {
    DelayedMetadataLookup *cache=[DelayedMetadataLookup new];cache.releaseRead=dispatch_semaphore_create(0);
    XCTestExpectation *done=[self expectationWithDescription:@"asynchronous cache"];
    __block BOOL returned=NO;
    [cache loadResultForSource:self.source operation:@"home" arguments:@{} maximumAge:3600 completion:^(id result,BOOL stale){
        XCTAssertTrue(NSThread.isMainThread);XCTAssertTrue(returned);XCTAssertFalse(cache.readOnMain);[done fulfill];
    }];
    returned=YES;dispatch_semaphore_signal(cache.releaseRead);[self waitForExpectations:@[done] timeout:2];
}
- (void)testHomeRebuildConstructsOnlyOneSectionsSnapshot {
    LoadingBrowser *page=[self browser:[CountingMediaClient new]];MediaFeedView *feed=[page valueForKey:@"grid"];
    page.providedSections=@[@{@"id":@"one",@"kind":@"grid",@"items":@[]}];
    __weak LoadingBrowser *weakPage=page;feed.sectionsProvider=^NSArray *{return [weakPage mediaFeedSections];};[feed reloadData];
    page.providedSections=@[@{@"id":@"two",@"kind":@"grid",@"items":@[]}];page.sectionBuildCount=0;
    [page rebuildHomeModulesNow];XCTAssertEqual(page.sectionBuildCount,1u);XCTAssertEqualObjects(feed.sections,page.providedSections);
}
@end
