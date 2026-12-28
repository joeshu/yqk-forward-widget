#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const CCTVTVBoxTokenPlaceholder;

NSString *CCTVDeviceLANIPv4Address(void);
NSDictionary *CCTVTVBoxTokenKeychainQuery(void);
NSURL * _Nullable CCTVURLFromPossiblyUnescapedString(NSString * _Nullable raw);
BOOL CCTVTVBoxSaveSubscriptionToken(NSString * _Nullable token);
NSString * _Nullable CCTVTVBoxTokenFromInput(NSString * _Nullable input);
NSString *CCTVTVBoxStoredSubscriptionToken(void);
NSString * _Nullable CCTVTVBoxURLByResolvingToken(NSString *url, NSString * _Nullable token);
NSString *CCTVBuildTag(void);
NSString *CCTVImportRuntimeLabel(NSString * _Nullable runtime);
NSString *CCTVImportProtocolLabel(NSString * _Nullable protocol);
NSString *CCTVSubscriptionChannelID(NSString *source, NSString *url);
NSArray<NSDictionary *> *CCTVPlaylistSnapshotRows(NSArray *channels, NSString *source);

NS_ASSUME_NONNULL_END
