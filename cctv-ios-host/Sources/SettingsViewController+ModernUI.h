#import "SettingsViewController.h"

NS_ASSUME_NONNULL_BEGIN

@interface SettingsViewController (ModernUI)

- (NSString *)modern_liveSummarySubtitleForSection:(NSDictionary *)section;
- (BOOL)modern_isRowModifiedFromDefault:(NSDictionary *)row;
- (NSUInteger)modern_modifiedCountInSection:(NSDictionary *)section;
- (NSUInteger)modern_totalModifiedCountAcrossSections:(NSArray<NSDictionary *> *)sections;
- (NSString *)modern_synonymKeywordsForRow:(NSDictionary *)row;
- (void)modern_presentPresetsSheetFromSourceView:(nullable UIView *)sourceView;
- (NSString *)modern_pinnedChannelsSummaryText;
- (void)modern_confirmClearPinnedChannels;
- (unsigned long long)modern_jarCacheBytesSync;

@end

NS_ASSUME_NONNULL_END
