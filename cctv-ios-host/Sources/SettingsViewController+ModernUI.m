#import "SettingsViewController+ModernUI.h"
#import "HostTheme.h"
#import "HostStreamPolicy.h"
#import "HostLibraryStore.h"
#import "HostGlassActionSheetViewController.h"
#import "HostToastHUD.h"
#import "HostStorageBreakdownView.h"
#import "MediaMetadataCache.h"
#import "MediaPlaybackStateStore.h"
#import "MediaAdaptationMonitor.h"
#import "ProfileStore.h"
#import "CCTVNativeRateController.h"
#import <AVFoundation/AVFoundation.h>

@interface SettingsViewController (ModernUIPrivate)
- (void)modern_applyPresetIdentifier:(NSString *)presetID;
@end

@implementation SettingsViewController (ModernUI)

- (unsigned long long)modern_jarCacheBytesSync {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (!support.length) return 0;
    NSString *jarDir = [support stringByAppendingPathComponent:@"JARRuntime"];
    NSDirectoryEnumerator *en = [NSFileManager.defaultManager enumeratorAtPath:jarDir];
    unsigned long long total = 0;
    NSString *rel = nil;
    while ((rel = [en nextObject])) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:[jarDir stringByAppendingPathComponent:rel] error:NULL];
        if ([attrs.fileType isEqualToString:NSFileTypeRegular]) {
            total += [attrs fileSize];
        }
    }
    return total;
}

- (NSString *)modern_liveSummarySubtitleForSection:(NSDictionary *)section {
    NSString *cat = [section[@"category"] isKindOfClass:NSString.class] ? section[@"category"] : @"";
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([cat isEqualToString:@"appearance"]) {
        NSString *palette = [HostThemePalette currentPalette].displayName ?: @"晨光白";
        NSInteger fontIdx = [d integerForKey:@"cctv.appFontSize.v1"];
        NSString *fontLabel = (fontIdx == 2) ? @"特大字号" : ((fontIdx == 1) ? @"大字号" : @"标准字号");
        return [NSString stringWithFormat:@"当前：%@ · %@", palette, fontLabel];
    }
    if ([cat isEqualToString:@"live"]) {
        BOOL grid = [d objectForKey:@"channelGridMode"] ? [d boolForKey:@"channelGridMode"] : YES;
        NSInteger cols = [d objectForKey:@"cctv.channelGridColumns.v1"] ? [d integerForKey:@"cctv.channelGridColumns.v1"] : 4;
        if (cols < 2 || cols > 4) cols = 4;
        BOOL bgAudio = [d objectForKey:@"allowBackgroundAudio"] ? [d boolForKey:@"allowBackgroundAudio"] : YES;
        BOOL autoPiP = [d boolForKey:@"autoPiP"];
        return [NSString stringWithFormat:@"%@ · 后台音频%@ · 画中画%@",
                grid ? [NSString stringWithFormat:@"网格 %ld 列", (long)cols] : @"列表视图",
                bgAudio ? @"开" : @"关",
                autoPiP ? @"开" : @"关"];
    }
    if ([cat isEqualToString:@"vod"]) {
        NSInteger cols = ([d integerForKey:@"cctv.mediaGridColumns.v1"] == 4) ? 4 : 3;
        BOOL autoNext = [d objectForKey:@"cctv.mediaAutoPlayNext"] ? [d boolForKey:@"cctv.mediaAutoPlayNext"] : YES;
        double rate = [d objectForKey:@"cctv.mediaPlaybackRate"] ? [d doubleForKey:@"cctv.mediaPlaybackRate"] : 1.0;
        NSString *rateTxt = (fabs(rate - 1.0) < 0.01) ? @"1.0x" : [NSString stringWithFormat:@"%.2gx", rate];
        return [NSString stringWithFormat:@"海报 %ld 列 · 连播%@ · 默认 %@", (long)cols, autoNext ? @"开" : @"关", rateTxt];
    }
    if ([cat isEqualToString:@"engine"]) {
        NSString *dec = [d stringForKey:@"cctv.mediaDecodeMode.v1"] ?: @"auto";
        NSString *decTxt = [dec isEqualToString:@"av"] ? @"优先 AV" : ([dec isEqualToString:@"mpv"] ? @"优先 MPV" : @"自动 MPV");
        NSInteger timeout = [d objectForKey:@"cctv.networkTimeout.v1"] ? [d integerForKey:@"cctv.networkTimeout.v1"] : 20;
        return [NSString stringWithFormat:@"%@ · %@ · 超时 %lds", decTxt, HostStreamModeName(), (long)timeout];
    }
    if ([cat isEqualToString:@"diagnostics"]) {
        BOOL adapt = MediaAdaptationMonitor.shared.monitoringEnabled;
        BOOL diag = [d boolForKey:@"runtimeDiagnosticsEnabled"];
        return [NSString stringWithFormat:@"适配监测%@ · 诊断模式%@", adapt ? @"开" : @"关", diag ? @"开" : @"关"];
    }
    if ([cat isEqualToString:@"privacy"]) {
        BOOL pub = [d boolForKey:@"cctv.allowPublicMediaResolvers"];
        return pub ? @"第三方公共解析：已开启（仅本机）" : @"第三方公共解析：默认关闭 · 本机隔离";
    }
    if ([cat isEqualToString:@"storage"]) {
        NSUInteger favs = [HostLibraryStore.shared allFavorites].count + [HostLibraryStore.shared.mediaFavorites count];
        NSUInteger pins = [HostLibraryStore.shared pinnedChannels].count;
        NSUInteger hist = [HostLibraryStore.shared recents].count + [MediaPlaybackStateStore.watchHistory count];
        NSDictionary *ms = MediaMetadataCache.shared.summary;
        NSString *metaSz = [NSByteCountFormatter stringFromByteCount:[ms[@"bytes"] longLongValue] countStyle:NSByteCountFormatterCountStyleMemory];
        return [NSString stringWithFormat:@"元数据 %@ · 收藏 %lu · 置顶 %lu · 历史 %lu", metaSz, (unsigned long)favs, (unsigned long)pins, (unsigned long)hist];
    }
    return [section[@"subtitle"] isKindOfClass:NSString.class] ? section[@"subtitle"] : @"";
}

- (BOOL)modern_isRowModifiedFromDefault:(NSDictionary *)row {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *key = [row[@"key"] isKindOfClass:NSString.class] ? row[@"key"] : @"";
    NSString *action = [row[@"action"] isKindOfClass:NSString.class] ? row[@"action"] : @"";
    if (key.length) {
        if ([row[@"appearance"] boolValue]) {
            NSString *mode = [d stringForKey:key];
            return mode.length > 0 && ![mode isEqualToString:@"light"];
        }
        if ([row[@"segmented"] boolValue]) {
            if (![d objectForKey:key]) return NO;
            return [d integerForKey:key] != [row[@"default"] integerValue];
        }
        if ([key isEqualToString:@"nativeChannelLogoEnabled"]) return [ProfileStore isChannelLogoEnabledForSource:@""];
        if ([key isEqualToString:@"nativePlayerCornerLogoEnabled"]) return [ProfileStore isPlayerCornerLogoEnabledForSource:@""];
        if ([key isEqualToString:@"nativeChannelPreviewEnabled"]) return [ProfileStore isChannelPreviewEnabledForSource:@""];
        if ([key isEqualToString:@"nativeChannelTelemetryEnabled"]) return [ProfileStore isChannelTelemetryEnabledForSource:@""];
        if (![d objectForKey:key]) return NO;
        return [d boolForKey:key] != [row[@"default"] boolValue];
    }
    if ([action isEqualToString:@"themePalette"]) {
        return ![[HostThemePalette currentPalette].identifier isEqualToString:HostThemePaletteDefaultIdentifier];
    }
    if ([action isEqualToString:@"defaultQuality"]) {
        NSString *q = [d stringForKey:@"cctv.mediaPreferredQuality.v1"] ?: @"auto";
        return ![q isEqualToString:@"auto"];
    }
    if ([action isEqualToString:@"defaultDecodeMode"]) {
        NSString *m = [d stringForKey:@"cctv.mediaDecodeMode.v1"] ?: @"auto";
        return ![m isEqualToString:@"auto"];
    }
    if ([action isEqualToString:@"defaultPlaybackRate"]) {
        double r = [d objectForKey:@"cctv.mediaPlaybackRate"] ? [d doubleForKey:@"cctv.mediaPlaybackRate"] : 1.0;
        return fabs(r - 1.0) >= 0.01;
    }
    if ([action isEqualToString:@"defaultVideoGravity"]) {
        NSString *g = [d stringForKey:@"cctv.mediaVideoGravity"] ?: AVLayerVideoGravityResizeAspect;
        return ![g isEqualToString:AVLayerVideoGravityResizeAspect];
    }
    if ([action isEqualToString:@"mpvHDRMode"]) {
        NSString *m = [d stringForKey:@"cctv.mpvHDRMode.v1"] ?: @"auto";
        return ![m isEqualToString:@"auto"];
    }
    if ([action isEqualToString:@"streamMode"]) {
        return HostCurrentStreamMode() != HostStreamAdaptive;
    }
    return NO;
}

- (NSUInteger)modern_modifiedCountInSection:(NSDictionary *)section {
    NSUInteger count = 0;
    for (NSDictionary *row in section[@"rows"]) {
        if ([self modern_isRowModifiedFromDefault:row]) count++;
    }
    return count;
}

- (NSUInteger)modern_totalModifiedCountAcrossSections:(NSArray<NSDictionary *> *)sections {
    NSUInteger count = 0;
    for (NSDictionary *sec in sections) {
        count += [self modern_modifiedCountInSection:sec];
    }
    return count;
}

- (NSString *)modern_synonymKeywordsForRow:(NSDictionary *)row {
    NSString *key = [row[@"key"] isKindOfClass:NSString.class] ? row[@"key"] : @"";
    NSString *action = [row[@"action"] isKindOfClass:NSString.class] ? row[@"action"] : @"";
    static NSDictionary<NSString *, NSString *> *kSynonyms = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        kSynonyms = @{
            @"autoPiP": @"pip 小窗 画中画 浮窗 后台",
            @"allowBackgroundAudio": @"后台 锁屏 听声音 音频 小窗",
            @"cctv.preferLowPowerAVPlayerPiP.v1": @"省电 发热 功耗 pip 画中画",
            @"cctv.networkTimeout.v1": @"卡顿 慢 超时 转圈 加载失败 timeout",
            @"streamMode": @"卡顿 慢 缓冲 流畅 弱网 稳定 极速",
            @"fastNativeStartup": @"秒开 卡顿 慢 起播 切台",
            @"defaultDecodeMode": @"黑屏 解码 硬解 软解 mpv avplayer 绿屏",
            @"cctv.liveAllowMPV.v1": @"直播 黑屏 mpv 解码",
            @"mpvHDRMode": @"hdr edr sdr 发灰 过曝 色彩 亮度",
            @"cctv.mpvDisplaySync.v1": @"掉帧 微卡顿 音画不同步 刷新率",
            @"cctv.mpvDiskCacheEnabled.v1": @"拖放 进度条 磁盘 缓存 大码率",
            @"themePalette": @"暗黑 深色 浅色 配色 皮肤 外观 护眼",
            @"cctv.appFontSize.v1": @"字体 大小 放大 老人 大字",
            @"clearAllCaches": @"空间 垃圾 清理 释放 内存 磁盘 瘦身",
            @"clearPinnedChannels": @"置顶 固定 频道 清理",
            @"clearSearchHistory": @"搜索 记录 历史 关键词 清理",
            @"cctv.channelGridColumns.v1": @"2列 3列 4列 大预览 网格 密度",
            @"adaptationMonitor": @"排障 报错 无法播放 站点 探测 健康",
            @"logs": @"排障 报错 崩溃 闪退 日志 反馈"
        };
    });
    if (key.length && kSynonyms[key]) return kSynonyms[key];
    if (action.length && kSynonyms[action]) return kSynonyms[action];
    return @"";
}

- (void)modern_applyPresetIdentifier:(NSString *)presetID {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *toast = @"已应用场景预设";
    if ([presetID isEqualToString:@"power_save"]) {
        [d setBool:YES forKey:@"fastNativeStartup"];
        [d setBool:YES forKey:@"cctv.preferLowPowerAVPlayerPiP.v1"];
        [d setInteger:10 forKey:@"cctv.networkTimeout.v1"];
        [d setInteger:HostStreamFast forKey:HostStreamModeKey];
        [ProfileStore setChannelLogoEnabled:NO forSource:@""];
        [ProfileStore setChannelPreviewEnabled:NO forSource:@""];
        [ProfileStore setChannelTelemetryEnabled:NO forSource:@""];
        toast = @"已切换：流畅省电预设";
    } else if ([presetID isEqualToString:@"cinema_hq"]) {
        [d setObject:@"mpv" forKey:@"cctv.mediaDecodeMode.v1"];
        [d setObject:@"uhd" forKey:@"cctv.mediaPreferredQuality.v1"];
        [d setObject:@"auto" forKey:@"cctv.mpvHDRMode.v1"];
        [d setBool:YES forKey:@"cctv.mpvDisplaySync.v1"];
        [d setInteger:HostStreamStable forKey:HostStreamModeKey];
        [CCTVNativeRateController setPreferredTierID:CCTVNativeRateTier1080P];
        toast = @"已切换：高画质影院预设";
    } else if ([presetID isEqualToString:@"diagnostics"]) {
        MediaAdaptationMonitor.shared.monitoringEnabled = YES;
        [d setBool:YES forKey:@"cctv.adaptationMonitor.enabled"];
        [d setBool:YES forKey:@"runtimeDiagnosticsEnabled"];
        [d setBool:YES forKey:@"nativeSDKVerboseLogs"];
        toast = @"已开启：排障诊断预设";
    }
    HostHapticNotifySuccess();
    [HostToastHUD showText:toast icon:@"sparkles" tint:HostAccent() inView:self.view];
    if (self.onPreferenceChanged) self.onPreferenceChanged(@"settingsPresetApplied", YES);
    SEL reloadSel = NSSelectorFromString(@"reloadThemeAppearance");
    if ([self respondsToSelector:reloadSel]) {
        ((void (*)(id, SEL))[self methodForSelector:reloadSel])(self, reloadSel);
    }
}

- (void)modern_presentPresetsSheetFromSourceView:(nullable UIView *)sourceView {
    __weak typeof(self) weakSelf = self;
    HostGlassSheetAction *power = [HostGlassSheetAction actionWithTitle:@"流畅省电模式"
                                                               subtitle:@"快速起播开 · 画中画省电开 · 10s 超时 · 关闭耗电台标/预览"
                                                                  value:@"推荐日常"
                                                                   icon:@"leaf.fill"
                                                                   tint:UIColor.systemGreenColor
                                                            destructive:NO
                                                               selected:NO
                                                                handler:^{ [weakSelf modern_applyPresetIdentifier:@"power_save"]; }];
    HostGlassSheetAction *cinema = [HostGlassSheetAction actionWithTitle:@"高画质影院模式"
                                                                subtitle:@"优先 MPV · 超清 1080P · 刷新同步开 · 稳定大缓冲"
                                                                   value:@"画质优先"
                                                                    icon:@"film.fill"
                                                                    tint:UIColor.systemIndigoColor
                                                             destructive:NO
                                                                selected:NO
                                                                 handler:^{ [weakSelf modern_applyPresetIdentifier:@"cinema_hq"]; }];
    HostGlassSheetAction *diag = [HostGlassSheetAction actionWithTitle:@"排障诊断模式"
                                                              subtitle:@"开启适配监测 + 运行诊断 + SDK 详细日志，复现问题后可导出"
                                                                 value:@"问题排查"
                                                                  icon:@"waveform.path.ecg"
                                                                  tint:UIColor.systemOrangeColor
                                                           destructive:NO
                                                              selected:NO
                                                               handler:^{ [weakSelf modern_applyPresetIdentifier:@"diagnostics"]; }];
    [HostGlassActionSheetViewController presentOn:self
                                            title:@"一键场景预设"
                                         subtitle:@"按使用场景一键组合多项播放与性能参数，随时可在设置页微调或恢复默认。"
                                        badgeText:@"3 套预设"
                                       badgeColor:HostAccent()
                                         sections:@[[HostGlassSheetSection sectionWithTitle:@"选择预设" actions:@[power, cinema, diag]]]
                                       sourceView:(sourceView ?: self.view)];
}

- (NSString *)modern_pinnedChannelsSummaryText {
    NSUInteger count = [HostLibraryStore.shared pinnedChannels].count;
    return count ? [NSString stringWithFormat:@"已置顶 %lu 个直播频道", (unsigned long)count] : @"暂无置顶频道";
}

- (void)modern_confirmClearPinnedChannels {
    NSArray<NSString *> *pinned = [HostLibraryStore.shared pinnedChannels];
    if (!pinned.count) {
        [HostToastHUD showText:@"当前没有已置顶频道" inView:self.view];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清除置顶频道？"
                                                                   message:[NSString stringWithFormat:@"将取消全部 %lu 个频道的置顶状态，收藏与观看历史会保留。", (unsigned long)pinned.count]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"清除置顶" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        for (NSString *cid in [HostLibraryStore.shared pinnedChannels].copy) {
            [HostLibraryStore.shared removePinned:cid];
        }
        SettingsViewController *owner = weakSelf;
        if (!owner) return;
        HostHapticNotifySuccess();
        [HostToastHUD showText:@"已清除全部置顶频道" icon:@"checkmark.circle.fill" tint:UIColor.systemGreenColor inView:owner.view];
        UITableView *tbl = [owner valueForKey:@"table"];
        if ([tbl isKindOfClass:UITableView.class]) [tbl reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
