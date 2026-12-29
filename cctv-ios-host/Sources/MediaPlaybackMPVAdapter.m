#import "HostStreamPolicy.h"
#import "HostAudioSessionCoordinator.h"
#import "MediaPlaybackMPVAdapter.h"
#import "HostMPVLifecycle.h"
#import "RuntimeDiagnostics.h"
#import <AVFoundation/AVFoundation.h>
#import "HostPictureInPictureCoordinator.h"
#import <AVKit/AVKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import "HostMemoryBudgetCoordinator.h"
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <math.h>
#import <stdatomic.h>
#import <stdint.h>
#import <string.h>

NSString * const MediaPlaybackMPVAdapterErrorDomain = @"CCTVHost.MediaPlaybackMPVAdapter";

@interface MediaPlaybackMPVRelayStatusDelegate : NSObject <NSURLSessionTaskDelegate>
@end

@implementation MediaPlaybackMPVRelayStatusDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

/// S2/S3：MPV 首帧与 seek 的真实证据口径。
/// - 视频首帧只在观测到视频轨道（video-params 宽/高 > 0）且播放重启或
///   time-pos 前进时报告；time-pos 前进而无视频轨道不算视频首帧。
/// - 纯音频：time-pos 超过 1.0 秒仍无视频轨道时报 audio-only（见
///   MediaPlaybackCicadaAdapterDelegate 的 cicadaAdapterDidStartAudioOnly:），
///   视频随后出现仍可再报视频首帧。
/// - seek：每个请求有独立 id + 目标 + 3 秒 deadline；重启或 time-pos 落在
///   目标 ±1.0 秒内才完成一次，超时/取消/停止/失败完成 NO。
/// - 首帧预算暂停时冻结（与 Cicada adapter 的 firstFrameRemaining 同款）。
static NSTimeInterval const MediaPlaybackMPVFirstFrameTimeout = 20.0;
static NSTimeInterval const MediaPlaybackMPVSeekTimeout = 3.0;
static NSTimeInterval const MediaPlaybackMPVAudioOnlyPositionThreshold = 1.0;
static NSTimeInterval const MediaPlaybackMPVSeekPositionTolerance = 1.0;
static const int MediaPlaybackMPVLoadingFailed = -13;
// T20/S4：高频事件（time-pos / cache-speed / demuxer-cache-time）向主队
// 列合并的窗口：约 4Hz（方案 §8.1）。终态、首帧、seek 完成、缓冲状态
// 变化不受此窗口影响，始终即时派发。
// T20：命令队列重入守卫 key——runOnCommandQueueSync 在队列上调用时
// 直接执行，不 dispatch_sync（否则自锁）。
static const void *kMediaPlaybackMPVCommandQueueKey = &kMediaPlaybackMPVCommandQueueKey;
static const void *kMediaPlaybackMPVPiPRenderQueueKey = &kMediaPlaybackMPVPiPRenderQueueKey;
static NSTimeInterval const MediaPlaybackMPVEventCoalesceInterval = 0.25;
// If the consumer takes this long to exit, wake it again. The handle
// remains alive until the background teardown confirms consumer exit.
static int const MediaPlaybackMPVDestroyEventExitTimeoutMs = 2000;

// ---- Minimal libmpv v2 C ABI declarations (loaded dynamically via dlopen RTLD_LOCAL) ----
typedef struct mpv_handle mpv_handle;

typedef enum {
    MPV_FORMAT_NONE       = 0,
    MPV_FORMAT_STRING     = 1,
    MPV_FORMAT_FLAG       = 3,
    MPV_FORMAT_INT64      = 4,
    MPV_FORMAT_DOUBLE     = 5,
    MPV_FORMAT_NODE       = 6,
    MPV_FORMAT_NODE_ARRAY = 7,
    MPV_FORMAT_NODE_MAP   = 8,
    MPV_FORMAT_BYTE_ARRAY = 9,
} cctv_mpv_format;

typedef enum {
    MPV_EVENT_NONE             = 0,
    MPV_EVENT_SHUTDOWN         = 1,
    MPV_EVENT_START_FILE       = 6,
    MPV_EVENT_END_FILE         = 7,
    MPV_EVENT_FILE_LOADED      = 8,
    MPV_EVENT_SEEK             = 20,
    MPV_EVENT_PLAYBACK_RESTART = 21,
    MPV_EVENT_PROPERTY_CHANGE  = 22,
} cctv_mpv_event_id;

typedef enum {
    MPV_END_FILE_REASON_EOF      = 0,
    MPV_END_FILE_REASON_STOP     = 2,
    MPV_END_FILE_REASON_QUIT     = 3,
    MPV_END_FILE_REASON_ERROR    = 4,
    MPV_END_FILE_REASON_REDIRECT = 5,
} cctv_mpv_end_file_reason;

typedef struct {
    const char *name;
    cctv_mpv_format format;
    void *data;
} cctv_mpv_event_property;

typedef struct {
    int reason;
    int error;
    int64_t playlist_entry_id;
    int64_t playlist_insert_id;
    int playlist_insert_num_entries;
} cctv_mpv_event_end_file;

typedef struct {
    cctv_mpv_event_id event_id;
    int error;
    uint64_t reply_userdata;
    void *data;
} cctv_mpv_event;

typedef unsigned long (*mpv_client_api_version_fn)(void);
typedef const char * (*mpv_error_string_fn)(int error);
typedef void (*mpv_free_fn)(void *data);
typedef mpv_handle * (*mpv_create_fn)(void);
typedef int (*mpv_initialize_fn)(mpv_handle *ctx);
typedef void (*mpv_terminate_destroy_fn)(mpv_handle *ctx);
typedef int (*mpv_set_option_fn)(mpv_handle *ctx, const char *name, cctv_mpv_format format, void *data);
typedef int (*mpv_set_option_string_fn)(mpv_handle *ctx, const char *name, const char *data);
typedef int (*mpv_command_fn)(mpv_handle *ctx, const char **args);
typedef int (*mpv_command_async_fn)(mpv_handle *ctx, uint64_t reply_userdata, const char **args);
typedef struct {
    void *data;
    size_t size;
} cctv_mpv_byte_array;
typedef struct cctv_mpv_node_list cctv_mpv_node_list;
typedef struct {
    union {
        char *string;
        int flag;
        int64_t int64;
        double double_;
        cctv_mpv_node_list *list;
        cctv_mpv_byte_array *ba;
    } u;
    cctv_mpv_format format;
} cctv_mpv_node;
struct cctv_mpv_node_list {
    int num;
    cctv_mpv_node *values;
    char **keys;
};
typedef int (*mpv_command_ret_fn)(mpv_handle *ctx, const char **args, cctv_mpv_node *result);
typedef void (*mpv_free_node_contents_fn)(cctv_mpv_node *node);
typedef int (*mpv_set_property_fn)(mpv_handle *ctx, const char *name, cctv_mpv_format format, void *data);
typedef int (*mpv_set_property_string_fn)(mpv_handle *ctx, const char *name, const char *data);
typedef int (*mpv_get_property_fn)(mpv_handle *ctx, const char *name, cctv_mpv_format format, void *data);
typedef char * (*mpv_get_property_string_fn)(mpv_handle *ctx, const char *name);
typedef int (*mpv_observe_property_fn)(mpv_handle *ctx, uint64_t reply_userdata, const char *name, cctv_mpv_format format);
typedef cctv_mpv_event * (*mpv_wait_event_fn)(mpv_handle *ctx, double timeout);
typedef void (*mpv_wakeup_fn)(mpv_handle *ctx);

// ---- libmpv v2 render.h ABI (optional symbols for T24 CPU-only PiP frame feeding) ----
typedef struct mpv_render_context mpv_render_context;
typedef struct {
    int type;
    void *data;
} cctv_mpv_render_param;
static const int CCTV_MPV_RENDER_PARAM_INVALID    = 0;
static const int CCTV_MPV_RENDER_PARAM_API_TYPE   = 1;
static const int CCTV_MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME = 12;
static const int CCTV_MPV_RENDER_PARAM_SW_SIZE    = 17;
static const int CCTV_MPV_RENDER_PARAM_SW_FORMAT  = 18;
static const int CCTV_MPV_RENDER_PARAM_SW_STRIDE  = 19;
static const int CCTV_MPV_RENDER_PARAM_SW_POINTER = 20;
static const uint64_t CCTV_MPV_RENDER_UPDATE_FRAME = 1ULL;
typedef int (*mpv_render_context_create_fn)(mpv_render_context **res, mpv_handle *mpv, cctv_mpv_render_param *params);
typedef int (*mpv_render_context_render_fn)(mpv_render_context *ctx, cctv_mpv_render_param *params);
typedef void (*mpv_render_context_free_fn)(mpv_render_context *ctx);
typedef uint64_t (*mpv_render_context_update_fn)(mpv_render_context *ctx);

typedef struct {
    BOOL loaded;
    void *handle;
    mpv_client_api_version_fn client_api_version;
    mpv_error_string_fn error_string;
    mpv_free_fn free_mem;
    mpv_create_fn create;
    mpv_initialize_fn initialize;
    mpv_terminate_destroy_fn terminate_destroy;
    mpv_set_option_fn set_option;
    mpv_set_option_string_fn set_option_string;
    mpv_command_fn command;
    mpv_command_async_fn command_async;
    mpv_command_ret_fn command_ret;
    mpv_free_node_contents_fn free_node_contents;
    mpv_set_property_fn set_property;
    mpv_set_property_string_fn set_property_string;
    mpv_get_property_fn get_property;
    mpv_get_property_string_fn get_property_string;
    mpv_observe_property_fn observe_property;
    mpv_wait_event_fn wait_event;
    mpv_wakeup_fn wakeup;
    // Optional T24 software render symbols (NULL if absent in binary)
    mpv_render_context_create_fn render_context_create;
    mpv_render_context_render_fn render_context_render;
    mpv_render_context_free_fn render_context_free;
    mpv_render_context_update_fn render_context_update;
} CCTVMPVSymbolTable;

static NSString *gCCTVMPVUnavailableReason = nil;

static const CCTVMPVSymbolTable *CCTVMPVLoadSymbols(void) {
    static CCTVMPVSymbolTable table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *privateFrameworks = NSBundle.mainBundle.privateFrameworksPath;
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        if (privateFrameworks.length) {
            [candidates addObject:[privateFrameworks stringByAppendingPathComponent:@"CCTVMPVCore.framework/CCTVMPVCore"]];
        }
        NSString *bundleFrameworks = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/CCTVMPVCore.framework/CCTVMPVCore"];
        if (bundleFrameworks.length && ![candidates containsObject:bundleFrameworks]) {
            [candidates addObject:bundleFrameworks];
        }
        [candidates addObject:@"@rpath/CCTVMPVCore.framework/CCTVMPVCore"];

        void *dl = NULL;
        for (NSString *path in candidates) {
            // RTLD_LOCAL keeps every internal FFmpeg/libass/OpenSSL symbol isolated
            // from CNPlayerSDK (IJK FFmpeg), alivcffmpeg, and Python.framework.
            dl = dlopen(path.UTF8String, RTLD_NOW | RTLD_LOCAL);
            if (dl) break;
        }
        if (!dl) {
            const char *dlErr = dlerror();
            gCCTVMPVUnavailableReason = dlErr ? [NSString stringWithFormat:@"CCTVMPVCore 加载失败(%s)", dlErr] : @"CCTVMPVCore 未打包或无法加载";
            NSLog(@"[CCTVHost] MPV dlopen failed: %s", dlErr ? dlErr : "unknown");
            return;
        }

#define LOAD_MPV_SYM(field, sym) table.field = dlsym(dl, sym); if (!table.field) { const char *dlErr = dlerror(); gCCTVMPVUnavailableReason = [NSString stringWithFormat:@"CCTVMPVCore 缺少符号 %s", sym]; NSLog(@"[CCTVHost] MPV dlsym(%s) failed: %s", sym, dlErr ? dlErr : "unknown"); dlclose(dl); memset(&table, 0, sizeof(table)); return; }
        LOAD_MPV_SYM(client_api_version, "mpv_client_api_version");
        LOAD_MPV_SYM(error_string, "mpv_error_string");
        LOAD_MPV_SYM(free_mem, "mpv_free");
        LOAD_MPV_SYM(create, "mpv_create");
        LOAD_MPV_SYM(initialize, "mpv_initialize");
        LOAD_MPV_SYM(terminate_destroy, "mpv_terminate_destroy");
        LOAD_MPV_SYM(set_option, "mpv_set_option");
        LOAD_MPV_SYM(set_option_string, "mpv_set_option_string");
        LOAD_MPV_SYM(command, "mpv_command");
        LOAD_MPV_SYM(command_async, "mpv_command_async");
        LOAD_MPV_SYM(set_property, "mpv_set_property");
        LOAD_MPV_SYM(set_property_string, "mpv_set_property_string");
        LOAD_MPV_SYM(get_property, "mpv_get_property");
        LOAD_MPV_SYM(get_property_string, "mpv_get_property_string");
        LOAD_MPV_SYM(observe_property, "mpv_observe_property");
        LOAD_MPV_SYM(wait_event, "mpv_wait_event");
        LOAD_MPV_SYM(wakeup, "mpv_wakeup");
#undef LOAD_MPV_SYM
        // Optional T24 software render symbols & screenshot-raw node symbols: non-fatal if absent.
        table.command_ret = dlsym(dl, "mpv_command_ret");
        table.free_node_contents = dlsym(dl, "mpv_free_node_contents");
        table.render_context_create = dlsym(dl, "mpv_render_context_create");
        table.render_context_render = dlsym(dl, "mpv_render_context_render");
        table.render_context_free = dlsym(dl, "mpv_render_context_free");
        table.render_context_update = dlsym(dl, "mpv_render_context_update");

        unsigned long apiVersion = table.client_api_version();
        if (apiVersion < (2UL << 16)) {
            gCCTVMPVUnavailableReason = [NSString stringWithFormat:@"libmpv ABI 版本过旧(0x%lx)", apiVersion];
            dlclose(dl);
            memset(&table, 0, sizeof(table));
            return;
        }
        gCCTVMPVUnavailableReason = nil;
        table.handle = dl;
        table.loaded = YES;
    });
    return table.loaded ? &table : NULL;
}

// ---- CAMetalLayer-backed rendering view for libmpv gpu-next / MoltenVK ----
@interface CCTVMPVMetalLayerView : UIView
@end

@implementation CCTVMPVMetalLayerView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
- (id<CAAction>)actionForLayer:(CALayer *)layer forKey:(NSString *)event {
    // MoltenVK changes CAMetalLayer swapchain properties on its render thread.
    // This view has no implicit animations, so don't route those changes through
    // UIView's default delegate callback, which asserts that it runs on main.
    (void)layer;
    (void)event;
    return (id<CAAction>)NSNull.null;
}
- (instancetype)initWithFrame:(CGRect)frame {
    CGRect initialFrame = (frame.size.width > 0 && frame.size.height > 0) ? frame : CGRectMake(0, 0, 1, 1);
    if ((self = [super initWithFrame:initialFrame])) {
        self.backgroundColor = UIColor.blackColor;
        CGFloat scale = UIScreen.mainScreen.scale > 0 ? UIScreen.mainScreen.scale : 2.0;
        self.contentScaleFactor = scale;
        CAMetalLayer *metalLayer = (CAMetalLayer *)self.layer;
        metalLayer.contentsScale = scale;
        metalLayer.framebufferOnly = YES;
        metalLayer.drawableSize = CGSizeMake(MAX(2,ceil(initialFrame.size.width * scale)), MAX(2,ceil(initialFrame.size.height * scale)));
        NSString *hdrMode = [[NSUserDefaults standardUserDefaults] stringForKey:@"cctv.mpvHDRMode.v1"] ?: @"auto";
        if (![hdrMode isEqualToString:@"sdr"]) {
            metalLayer.wantsExtendedDynamicRangeContent = YES;
            metalLayer.pixelFormat = MTLPixelFormatRGBA16Float;
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
            if (cs) {
                metalLayer.colorspace = cs;
                CGColorSpaceRelease(cs);
            }
        }
    }
    return self;
}
- (void)syncMetalDrawableMetrics {
    UIWindow *window=self.window;
    if(!window)return;
    // Ignore transient UIKit layout sizes. MoltenVK can still use its own
    // 1x1 surface update to finish outstanding presentations at teardown.
    CGSize boundsSize=self.bounds.size;
    if(!isfinite(boundsSize.width)||!isfinite(boundsSize.height)||boundsSize.width<=1||boundsSize.height<=1)return;
    CAMetalLayer *metalLayer = (CAMetalLayer *)self.layer;
    CGFloat scale=window.screen.scale;
    if(!isfinite(scale)||scale<=0)scale=2.0;
    CGSize drawableSize=CGSizeMake(ceil(boundsSize.width*scale),ceil(boundsSize.height*scale));
    if(self.contentScaleFactor==scale&&metalLayer.contentsScale==scale&&CGSizeEqualToSize(metalLayer.drawableSize,drawableSize))return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if(self.contentScaleFactor!=scale)self.contentScaleFactor=scale;
    if(metalLayer.contentsScale!=scale)metalLayer.contentsScale=scale;
    if(!CGSizeEqualToSize(metalLayer.drawableSize,drawableSize))metalLayer.drawableSize=drawableSize;
    [CATransaction commit];
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) [self syncMetalDrawableMetrics];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self syncMetalDrawableMetrics];
    CGRect bounds = self.bounds;
    BOOL needsUpdate = NO;
    for (CALayer *sublayer in self.layer.sublayers) {
        if ([sublayer isKindOfClass:AVSampleBufferDisplayLayer.class] && !CGRectEqualToRect(sublayer.frame, bounds)) {
            needsUpdate = YES;
            break;
        }
    }
    if (!needsUpdate) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (CALayer *sublayer in self.layer.sublayers) {
        if ([sublayer isKindOfClass:AVSampleBufferDisplayLayer.class] && !CGRectEqualToRect(sublayer.frame, bounds)) {
            sublayer.frame = bounds;
        }
    }
    [CATransaction commit];
}
@end

static NSString *CCTVMPVSanitizeHeaderValue(NSString *value) {
    NSString *clean = [value stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    clean = [clean stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    return [clean stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

enum {
    CCTVMPVReplyTimePos = 1,
    CCTVMPVReplyDuration = 2,
    CCTVMPVReplyCacheTime = 3,
    CCTVMPVReplyPausedForCache = 4,
    CCTVMPVReplyCacheSpeed = 5,
    CCTVMPVReplyVideoWidth = 6,
    CCTVMPVReplyVideoHeight = 7,
    CCTVMPVReplyVideoRotate = 8,
    CCTVMPVReplyEOFReached = 9,
    // T20：轨道数变化——轨道缓存重建的触发器（选中态变化不改总数，
    // 由 selectTrack 成功后乐观更新缓存，见 rebuildCachedTracks）。
    CCTVMPVReplyTrackListCount = 10,
    CCTVMPVReplyVideoAspect = 11,
};

@interface MediaPlaybackMPVAdapter () <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate> {
    // Terminal lifecycle core (T02/S1): heap-allocated and atomically
    // refcounted so the background teardown in destroy can outlive the
    // adapter object; the adapter holds one reference, released in dealloc.
    host_mpv_lifecycle_t *_lifecycle;
    _Atomic(BOOL) _destroyedFlag;
}
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic) NSTimeInterval networkTimeout;
@property (atomic,copy) NSString *rtspTransport;
@property (nonatomic, strong) CCTVMPVMetalLayerView *metalView;
@property (nonatomic, strong, nullable) CALayer *metalLayer;
@property (nonatomic, strong, nullable) AVSampleBufferDisplayLayer *pipDisplayLayer;
@property (nonatomic, strong, nullable) AVPictureInPictureController *pipController;
@property (nonatomic, assign, nullable) mpv_render_context *pipRenderContext;
@property (nonatomic, strong, nullable) dispatch_queue_t pipRenderQueue;
@property (nonatomic, strong, nullable) dispatch_group_t pipRenderTeardownGroup;
@property (nonatomic, strong, nullable) dispatch_source_t pipFrameTimer;
@property (nonatomic, assign, nullable) CVPixelBufferPoolRef pipPixelBufferPool;
@property (nonatomic) int pipPoolWidth;
@property (nonatomic) int pipPoolHeight;
@property (nonatomic) BOOL pipUsingSoftwareRenderContext;
@property (atomic) BOOL pipFirstFramePending;
@property (nonatomic) BOOL pipStartRequested;
@property (nonatomic) BOOL pipStarting;
@property (atomic) BOOL pipFirstFrameEnqueued;
@property (nonatomic) NSUInteger pipStartGeneration;
@property (atomic) BOOL pipBackgroundPowerSaving;
@property (nonatomic) NSUInteger pipFrameTickCount;
@property (nonatomic, copy, nullable) NSString *savedVidBeforePiP;
@property (nonatomic) MediaPlaybackCicadaAdapterState state;
@property (atomic) NSTimeInterval currentPosition;
@property (nonatomic) NSTimeInterval duration;
@property (nonatomic) NSTimeInterval bufferedPosition;
@property (nonatomic) BOOL loading;
@property (nonatomic) BOOL hasVideoTrack;
@property (nonatomic, readwrite) NSInteger lastErrorCode;
@property (nonatomic) BOOL muted;
@property (nonatomic, copy) NSString *pendingGravity;
@property (nonatomic) BOOL destroyed;
@property (nonatomic) BOOL preparedNotified;
@property (nonatomic) BOOL firstFrameNotified;
@property (nonatomic) double lastVideoAspect;
@property (nonatomic) CFTimeInterval loadPrepareStartedAt;
@property (nonatomic) CFTimeInterval loadFileIssuedAt;
@property (nonatomic) CFTimeInterval loadStartFileAt;
@property (nonatomic) CFTimeInterval loadFileLoadedAt;
@property (nonatomic) CFTimeInterval loadFirstCacheAt;
@property (nonatomic) CFTimeInterval loadFirstVideoParamsAt;
@property (nonatomic) CFTimeInterval loadFirstFrameAt;
@property (nonatomic) BOOL audioOnlyNotified;
@property (nonatomic) BOOL hasInitialPosition;
@property (nonatomic) double initialPosition;
@property (nonatomic) BOOL pausedByUser;
@property (nonatomic) BOOL seekEventObserved;
@property (nonatomic) BOOL videoDisabledForBackground;
@property (nonatomic) BOOL videoOutputNullForBackground;
@property (nonatomic, copy, nullable) NSString *savedVidBeforeBackground;
@property (nonatomic) NSTimeInterval firstFrameRemaining;
@property (nonatomic) CFTimeInterval firstFrameBudgetStarted;
@property (nonatomic) BOOL completionNotified;
@property (nonatomic) BOOL wantStartAfterPrepare;
@property (nonatomic) CGSize lastVideoSize;
@property (nonatomic) NSInteger lastVideoRotation;
@property (nonatomic, strong, nullable) NSTimer *firstFrameWatchdog;
@property (nonatomic, copy, nullable) void (^pendingSeekCompletion)(BOOL finished);
// The command queue reads this token, while only the main thread advances it.
@property (atomic) NSUInteger pendingSeekID;
@property (atomic) BOOL handlePublished;
@property (nonatomic) NSTimeInterval pendingSeekTarget;
@property (nonatomic, strong, nullable) NSTimer *seekTimeoutTimer;
@property (nonatomic, strong, nullable) NSThread *eventThread;
@property (nonatomic, strong) NSLock *mpvLock;
@property (nonatomic, assign) mpv_handle *mpvHandle;
@property (nonatomic, assign) const CCTVMPVSymbolTable *syms;
// Prepare-time snapshots captured on caller thread before dispatching to commandQueue.
@property (nonatomic, copy, nullable) NSString *prepareGravitySnapshot;
@property (nonatomic) BOOL prepareLiveHintSnapshot;
@property (nonatomic) float prepareRateSnapshot;
@property (nonatomic, readwrite) double subtitleScale;
@property (nonatomic, readwrite) double subtitleDelay;
@property (nonatomic) double prepareSubtitleScaleSnapshot;
@property (nonatomic) double prepareSubtitleDelaySnapshot;
@property (nonatomic, readwrite) double audioDelay;
@property (nonatomic, readwrite) double volumeGain;
@property (nonatomic, readwrite) BOOL audioNormalizeEnabled;
@property (nonatomic, copy, readwrite) NSString *audioChannelsMode;
@property (nonatomic, readwrite) BOOL pitchCorrectionEnabled;
@property (nonatomic, readwrite) double videoZoom;
@property (nonatomic, readwrite) NSInteger videoRotate;
@property (nonatomic, readwrite) BOOL mirrorHorizontal;
@property (nonatomic, readwrite) BOOL mirrorVertical;
@property (nonatomic, copy, readwrite) NSString *deinterlaceMode;
@property (nonatomic, readwrite) BOOL debandEnabled;
@property (nonatomic, copy, readwrite) NSString *videoAspectOverride;
@property (nonatomic, readwrite) double abLoopA;
@property (nonatomic, readwrite) double abLoopB;
@property (nonatomic, readwrite) BOOL isRecording;
@property (nonatomic, copy, nullable) NSString *savedHwdecBeforePiP;
@property (nonatomic, copy, nullable) NSArray<NSDictionary *> *cachedChapters;
@property (nonatomic) BOOL prepareMutedSnapshot;
// T20/S4：串行命令队列——全部 handle 触碰（创建/初始化/属性/命令/
// 轨道枚举/统计读取）只在这里执行，调用线程（常为主线程）不再同步
// 碰 handle。fire-and-forget 控制用 dispatch_async；需返回值的
// selectTrack / 统计读取 / addExternalSubtitle 用
// runOnCommandQueueSync（handle 未发布时走 fast path 直接返回，
// 不等队列）。destroy 的 quit/terminate 仍走 T02 原有路径，不经此队列。
@property (nonatomic, strong) dispatch_queue_t commandQueue;
// T20：轨道缓存——availableTracks 只读此缓存，不再每次枚举（旧实现
// 每读一次做约 300 次 mpv IPC 往返）。缓存只在命令队列上写
// （FILE_LOADED 与 track-list/count 变化时重建；select 成功后乐观
// 更新选中态），读经 mpvLock；元素形态与旧枚举完全一致
// （type/index/name/selected），T09 菜单验证直接复用。
@property (nonatomic, strong, nullable) NSArray<NSDictionary *> *cachedTracks;
// T20：本次 prepare 里被引擎拒绝的 option 名（仅命令队列触碰）。
// 初始化成功后一次性记 mpv_option_failed 诊断事件，不阻塞 prepare。
@property (nonatomic, strong, nullable) NSMutableArray<NSString *> *failedOptionNames;
// T20b：与 failedOptionNames 平行——每次被拒的 mpv 错误码（-5 OPTION_NOT_FOUND
// 等），与名字一一对应，随 mpv_option_failed 一起上报；下次真机日志直接给
// 出 errno，不用再靠名字猜原因。
@property (nonatomic, strong, nullable) NSMutableArray<NSNumber *> *failedOptionCodes;
// T20b：初始化前收集的非 UA/Referer 请求头（"Key: Value"，含中继要的
// X-CCTVHost-Token）。不能走 set_option 的 "http-header-fields-append"——
// "-append" 后缀只在 CLI/config 解析层（m_config_mogrify_cli_opt）处理，
// C API 的 mpv_set_option_string 是精确名查找，0.41.0 下必回 -5，头全部丢
// 掉（1.98 真机 m3u8 3/3 失败的根因）。正确做法是 initialize 之后、loadfile
// 之前用 change-list 逐条追加（见 applyPendingHTTPHeadersOnHandle:）。
@property (nonatomic, strong, nullable) NSMutableArray<NSString *> *pendingHTTPHeaderFields;
// T20：高频事件合并状态——只由事件线程读写（事件循环与 flush 共用），
// runOnMain 的 block 只按值捕获待派发的数据，不共享这些字段。
@property (nonatomic) CFTimeInterval lastPositionDispatchAt;
@property (nonatomic) double pendingPosition;
@property (nonatomic) BOOL hasPendingPosition;
@property (nonatomic) CFTimeInterval lastSpeedDispatchAt;
@property (nonatomic) double pendingSpeedBytesPerSec;
@property (nonatomic) BOOL hasPendingSpeed;
@property (nonatomic) CFTimeInterval lastCacheTimeDispatchAt;
@property (nonatomic) double pendingCacheTime;
@property (nonatomic) BOOL hasPendingCacheTime;
@property (nonatomic) double lastForwardedDuration;
@property (nonatomic) BOOL hasForwardedDuration;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *cachedMPVStats;
@property (nonatomic) CFTimeInterval cachedMPVStatsAt;
@property (nonatomic) BOOL mpvStatsRefreshInFlight;

- (void)runOnMain:(dispatch_block_t)block;
- (void)prepareHandleWithSymbols:(const CCTVMPVSymbolTable *)syms enableHardwareDecoder:(BOOL)enableHardwareDecoder;
- (void)runOnCommandQueue:(dispatch_block_t)block;
- (void)runOnCommandQueueSync:(dispatch_block_t)block;
- (void)scheduleAsyncPlaybackStatsRefreshIfNeeded;
- (void)rebuildCachedTracksOnCommandQueue;
- (NSArray<NSDictionary *> *)enumerateTracksFromHandle:(mpv_handle *)ctx syms:(const CCTVMPVSymbolTable *)syms;
- (void)updateCachedTrackSelectionForIndex:(NSInteger)index kind:(NSString *)kind selected:(BOOL)selected;
- (int)mpvSetOptionString:(mpv_handle *)ctx name:(const char *)name value:(const char *)value;
- (int)mpvSetOptionInt:(mpv_handle *)ctx name:(const char *)name value:(int64_t)value;
- (int)mpvRunCommand:(mpv_handle *)ctx args:(const char **)args recordFailureAs:(NSString *)failureName;
- (void)ensurePiPDisplayLayerAndControllerOnMain;
- (void)syncPiPTimebase;
- (void)activateSoftwareRenderContextForPiPWithGeneration:(NSUInteger)generation triggerManualStart:(BOOL)triggerManualStart;
- (void)attemptStartPiPIfReadyForGeneration:(NSUInteger)generation deadline:(CFTimeInterval)deadline;
- (void)handlePiPStartFailureWithReason:(NSString *)reason;
- (void)startPiPFramePump;
- (void)pumpSinglePiPFrameOnRenderQueue;
- (void)teardownPictureInPictureResourcesRestoringMetal:(BOOL)restoreMetal;
- (int)mpvObserveProperty:(mpv_handle *)ctx tag:(uint64_t)tag name:(const char *)name format:(int)format;
- (int)mpvSetProperty:(mpv_handle *)ctx name:(const char *)name format:(int)format value:(void *)value operation:(NSString *)operation;
- (int)mpvSetPropertyString:(mpv_handle *)ctx name:(const char *)name value:(const char *)value operation:(NSString *)operation;
- (void)recordMPVControlFailure:(NSString *)operation property:(NSString *)property;
- (void)dispatchPositionUpdate:(double)pos;
- (void)dispatchDownloadSpeedUpdate:(double)bytesPerSec;
- (void)dispatchCacheTimeUpdate:(double)buf;
- (void)flushPendingCoalescedEventsIfDue;
- (void)flushPendingPositionImmediately;
- (void)armFirstFrameWatchdog;
- (void)cancelFirstFrameWatchdog;
- (void)handleFirstFrameTimeout;
- (void)handleAudioOnlyOnMain;
- (void)maybeCompletePendingSeek;
- (void)handleSeekTimeoutForID:(NSUInteger)seekID;
- (void)configureHTTPHeadersOnHandle:(mpv_handle *)ctx;
- (void)applyPendingHTTPHeadersOnHandle:(mpv_handle *)ctx;
- (void)applyBufferOptionsOnHandle:(mpv_handle *)ctx;
- (void)applyGravity:(NSString *)gravity onHandle:(mpv_handle *)ctx;
- (void)eventLoopMain:(NSValue *)handleValue;
- (void)handleFileLoadedOnMain;
- (void)handleFirstFrameOnMain;
- (void)handleCompletionOnMain;
- (void)handleFailureWithCode:(NSInteger)code message:(NSString *)message;
- (void)handleFailureWithCode:(NSInteger)code message:(NSString *)message httpStatus:(NSInteger)httpStatus;
- (void)reportOpenFailureWithCode:(NSInteger)code message:(NSString *)message;
- (void)handleVideoGeometryUpdate;
- (void)finishPendingSeek:(BOOL)finished;
- (void)handleApplicationDidEnterBackground:(NSNotification *)note;
- (void)handleApplicationDidBecomeActive:(NSNotification *)note;
@end

@implementation MediaPlaybackMPVAdapter

static NSCache<NSString *,NSString *> *HostRTSPTransportCache(void) {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{cache=[NSCache new];cache.countLimit=32;});
    return cache;
}
static NSString *HostRTSPEndpoint(NSURL *url) {
    return [NSString stringWithFormat:@"%@:%@",url.host.lowercaseString,url.port?:@554];
}

- (BOOL)destroyed {
    return atomic_load_explicit(&_destroyedFlag, memory_order_acquire);
}

- (void)setDestroyed:(BOOL)destroyed {
    atomic_store_explicit(&_destroyedFlag, destroyed, memory_order_release);
}

+ (BOOL)isAvailable {
    return CCTVMPVLoadSymbols() != NULL;
}

+ (nullable NSString *)unavailableReason {
    if (CCTVMPVLoadSymbols() != NULL) return nil;
    return gCCTVMPVUnavailableReason ?: @"CCTVMPVCore 未打包或不可用";
}

+ (NSString *)engineDisplayName {
    return @"MPV Universal (FFmpeg 8 + VideoToolbox + libass)";
}

- (instancetype)initWithURL:(NSURL *)url
                    headers:(NSDictionary<NSString *, NSString *> *)headers
             networkTimeout:(NSTimeInterval)timeoutSeconds {
    if ((self = [super init])) {
        _url = url;
        _headers = headers ? [headers copy] : @{};
        _networkTimeout = timeoutSeconds > 0 ? timeoutSeconds : 15.0;
        _metalView = [[CCTVMPVMetalLayerView alloc] initWithFrame:CGRectMake(0, 0, 1, 1)];
        _metalView.translatesAutoresizingMaskIntoConstraints = NO;
        _metalLayer = _metalView.layer;
        _state = MediaPlaybackCicadaAdapterStateIdle;
        _rate = 1.0f;
        _subtitleScale = 1.0;
        _subtitleDelay = 0.0;
        _audioDelay = 0.0;
        _volumeGain = 100.0;
        _audioChannelsMode = @"auto";
        _pitchCorrectionEnabled = YES;
        _videoZoom = 0.0;
        _deinterlaceMode = @"auto";
        _videoAspectOverride = @"auto";
        _abLoopA = -1.0;
        _abLoopB = -1.0;
        _pendingGravity = AVLayerVideoGravityResizeAspect;
        _mpvLock = [NSLock new];
        _lifecycle = host_mpv_lifecycle_create();
        atomic_init(&_destroyedFlag, NO);
        // T20/S4：串行命令队列（见扩展注释）。
        _commandQueue = dispatch_queue_create("com.cctvhost.mpv.command", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_commandQueue, kMediaPlaybackMPVCommandQueueKey,
                                    (void *)kMediaPlaybackMPVCommandQueueKey, NULL);
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserver:self selector:@selector(handleApplicationDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(handleApplicationDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(handleMemoryBudgetTrim:) name:HostMemoryBudgetDidTrimNotification object:nil];
    }
    return self;
}

- (void)handleMemoryBudgetTrim:(NSNotification *)note {
    (void)note;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.destroyed || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        if (ctx) {
            const char *limit = strongSelf.prepareLiveHintSnapshot ? "8MiB" : "16MiB";
            [strongSelf mpvSetPropertyString:ctx name:"demuxer-max-bytes" value:limit operation:@"memoryTrim"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (void)handleApplicationDidEnterBackground:(NSNotification *)note {
    if (self.destroyed || self.videoDisabledForBackground) return;
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    // A5 后台 SIGKILL 边界证明：当 T24 软件渲染 PiP 处于活跃态时，vo 已切为 "libmpv"
    // 并采用 MPV_RENDER_API_TYPE_SW（纯 CPU 渲染写入 CVPixelBuffer → CMSampleBuffer →
    // AVSampleBufferDisplayLayer），MoltenVK/Metal 渲染管线已完全脱离，后台提交 0 个 Metal
    // GPU 命令缓冲区，故保持软件供帧与音频继续运行。
    // F6c：无论是否处于 SW PiP 活跃态，退后台前均冻结首帧看门狗预算，避免后台误触发超时。
    if(self.firstFrameWatchdog){
        self.firstFrameRemaining=MAX(0,self.firstFrameRemaining-(CACurrentMediaTime()-self.firstFrameBudgetStarted));
        [self cancelFirstFrameWatchdog];
    }
    if (self.pipController.isPictureInPictureActive || self.pipStarting || self.pipStartRequested ||
        (self.pipUsingSoftwareRenderContext && [note.name isEqualToString:UIApplicationWillResignActiveNotification])) {
        if ([note.name isEqualToString:UIApplicationDidEnterBackgroundNotification]) {
            self.pipBackgroundPowerSaving = YES;
        }
        return;
    }
    // B2：拆离「停视频渲染（vid=no）」与「停音频（pause=1）」。
    // 无论后台音频开关状态如何，均同步（0.35s 有界信号量）设置 vid=no，确保 MoltenVK/Metal
    // 在后台绝不提交新 GPU 命令缓冲区（杜绝 iOS 后台 GPU SIGKILL）。
    // 当 allowBackgroundAudio 开启时，不设置 pause=1：ao=avfoundation 仅走 CoreAudio，零 Metal 提交。
    BOOL allowBgAudio = [HostPictureInPictureCoordinator allowBackgroundAudioEnabled];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (strongSelf && host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) {
            [strongSelf.mpvLock lock];
            mpv_handle *ctx = strongSelf.mpvHandle;
            const CCTVMPVSymbolTable *syms = strongSelf.syms;
            if (ctx && syms) {
                char *curVid = syms->get_property_string(ctx, "vid");
                if (curVid) {
                    strongSelf.savedVidBeforeBackground = [NSString stringWithUTF8String:curVid];
                    syms->free_mem(curVid);
                }
                [strongSelf mpvSetPropertyString:ctx name:"vid" value:"no" operation:@"backgroundQuiesce"];
                strongSelf.videoDisabledForBackground = YES;
                if (!allowBgAudio) {
                    int flag = 1;
                    [strongSelf mpvSetProperty:ctx name:"pause" format:MPV_FORMAT_FLAG value:&flag operation:@"backgroundQuiesce"];
                }
            }
            [strongSelf.mpvLock unlock];
        }
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC))) != 0) {
        NSLog(@"[CCTVHost] MPV background quiesce timed out at 350ms; setting vid=no directly under lock");
        [self.mpvLock lock];
        mpv_handle *ctx = self.mpvHandle;
        const CCTVMPVSymbolTable *syms = self.syms;
        if (ctx && syms && host_mpv_lifecycle_command_allowed(_lifecycle)) {
            [self mpvSetPropertyString:ctx name:"vid" value:"no" operation:@"backgroundQuiesceTimeout"];
            self.videoDisabledForBackground = YES;
        }
        [self.mpvLock unlock];
    }
}

- (void)handleApplicationDidBecomeActive:(NSNotification *)note {
    (void)note;
    self.pipBackgroundPowerSaving = NO;
    BOOL needsMetalRestore = self.videoOutputNullForBackground;
    if (self.destroyed || (!self.videoDisabledForBackground && !needsMetalRestore)) return;
    self.videoDisabledForBackground = NO;
    self.videoOutputNullForBackground = NO;
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        NSString *restoreVid=strongSelf.savedVidBeforeBackground?:@"auto";
        strongSelf.savedVidBeforeBackground=nil;
        if (ctx) {
            if (needsMetalRestore) {
                if (strongSelf.metalLayer) {
                    int64_t wid = (int64_t)(uintptr_t)(__bridge void *)strongSelf.metalLayer;
                    [strongSelf mpvSetProperty:ctx name:"wid" format:MPV_FORMAT_INT64 value:&wid operation:@"foregroundRestoreWID"];
                }
                [strongSelf mpvSetPropertyString:ctx name:"vo" value:"gpu-next" operation:@"foregroundRestoreVO"];
            }
            [strongSelf mpvSetPropertyString:ctx name:"vid" value:restoreVid.UTF8String operation:@"foregroundRestore"];
        }
        [strongSelf.mpvLock unlock];
        if (needsMetalRestore) {
            dispatch_async(dispatch_get_main_queue(), ^{
                MediaPlaybackMPVAdapter *owner = weakSelf;
                if (!owner || owner.destroyed) return;
                [owner.metalView syncMetalDrawableMetrics];
                [owner syncRenderSurfaceGeometry];
            });
        }
    }];
    if(self.wantStartAfterPrepare&&self.state!=MediaPlaybackCicadaAdapterStateCompleted&&self.state!=MediaPlaybackCicadaAdapterStateFailed)[self start];
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self destroy];
    if (!NSThread.isMainThread) {
        UIView *mv = _metalView;
        _metalView = nil;
        AVSampleBufferDisplayLayer *dl = _pipDisplayLayer;
        _pipDisplayLayer = nil;
        if (mv || dl) {
            dispatch_async(dispatch_get_main_queue(), ^{
                (void)mv;
                (void)dl;
            });
        }
    }
    // Drop the adapter's own lifecycle reference; a teardown block that
    // is still waiting holds its own reference and frees the object.
    if (_lifecycle) host_mpv_lifecycle_release(_lifecycle);
}

- (UIView *)playerView {
    return self.metalView;
}

- (NSTimeInterval)firstFrameTimeout {
    return MediaPlaybackMPVFirstFrameTimeout;
}

- (void)runOnMain:(dispatch_block_t)block {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

- (void)runOnCommandQueue:(dispatch_block_t)block {
    dispatch_async(self.commandQueue, block);
}

- (void)runOnCommandQueueSync:(dispatch_block_t)block {
    // 队列上直接执行（重入守卫）；队列外 dispatch_sync 等前面的
    // 短命令排空——prepare 的 loadfile 已是 async，队列无长任务。
    if (dispatch_get_specific(kMediaPlaybackMPVCommandQueueKey)) block();
    else dispatch_sync(self.commandQueue, block);
}

// T20/S4：受检的 option/observe 调用——失败只记录（failedOptionNames
// 供 prepare 末尾一次性上报 mpv_option_failed），不改变旧的"静默
// 忽略并继续"策略；失败策略变更不在 T20 范围。
// T20b：受检的同步命令——唯一一处直接 syms->command 调用（T20 测试
// 计数为 1）；失败只记录进 failedOptionNames/failedOptionCodes，不改
// 调用方语义。loadfile 仍走 command_async（异步，不堵命令队列）。
- (int)mpvRunCommand:(mpv_handle *)ctx args:(const char **)args recordFailureAs:(NSString *)failureName {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return -1;
    int err = syms->command(ctx, args);
    if (err < 0) {
        NSLog(@"[CCTVHost] MPV command %s rejected (%d)", args[0] ?: "?", err);
        [self.failedOptionNames addObject:failureName ?: @"?"];
        [self.failedOptionCodes addObject:@(err)];
    }
    return err;
}

- (int)mpvSetOptionString:(mpv_handle *)ctx name:(const char *)name value:(const char *)value {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return -1;
    int err = syms->set_option_string(ctx, name, value);
    if (err < 0) {
        NSLog(@"[CCTVHost] MPV option %s rejected (%d)", name, err);
        [self.failedOptionNames addObject:[NSString stringWithUTF8String:name] ?: @"?"];
        [self.failedOptionCodes addObject:@(err)];
    }
    return err;
}

- (int)mpvSetOptionInt:(mpv_handle *)ctx name:(const char *)name value:(int64_t)value {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return -1;
    int64_t v = value;
    int err = syms->set_option(ctx, name, MPV_FORMAT_INT64, &v);
    if (err < 0) {
        NSLog(@"[CCTVHost] MPV option %s rejected (%d)", name, err);
        [self.failedOptionNames addObject:[NSString stringWithUTF8String:name] ?: @"?"];
        [self.failedOptionCodes addObject:@(err)];
    }
    return err;
}

- (int)mpvObserveProperty:(mpv_handle *)ctx tag:(uint64_t)tag name:(const char *)name format:(int)format {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return -1;
    int err = syms->observe_property(ctx, tag, name, format);
    if (err < 0) {
        NSLog(@"[CCTVHost] MPV observe %s rejected (%d)", name, err);
        [self.failedOptionNames addObject:[NSString stringWithFormat:@"observe:%s", name]];
        [self.failedOptionCodes addObject:@(err)];
    }
    return err;
}

// T20：受检的 set_property / set_property_string——失败记
// mpv_control_failed 诊断事件（诊断开启时）+ NSLog；调用方仍按
// 旧语义处理返回值（不新增失败分支）。
- (int)mpvSetProperty:(mpv_handle *)ctx name:(const char *)name format:(int)format value:(void *)value operation:(NSString *)operation {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return -1;
    int err = syms->set_property(ctx, name, format, value);
    if (err < 0) [self recordMPVControlFailure:operation property:[NSString stringWithUTF8String:name] ?: @"?"];
    return err;
}

- (int)mpvSetPropertyString:(mpv_handle *)ctx name:(const char *)name value:(const char *)value operation:(NSString *)operation {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return -1;
    int err = syms->set_property_string(ctx, name, value);
    if (err < 0) [self recordMPVControlFailure:operation property:[NSString stringWithUTF8String:name] ?: @"?"];
    return err;
}

- (void)recordMPVControlFailure:(NSString *)operation property:(NSString *)property {
    NSLog(@"[CCTVHost] MPV control %@ failed on %@", operation, property);
    if (RuntimeDiagnostics.shared.enabled) {
        [RuntimeDiagnostics.shared recordEvent:@"mpv_control_failed" category:@"playback" fields:@{@"engine": @"mpv", @"operation": operation ?: @"", @"property": property ?: @""}];
    }
}

+ (void)prewarmSymbolsAsync {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        (void)CCTVMPVLoadSymbols();
    });
}
- (void)syncRenderSurfaceGeometry {
    [self runOnMain:^{
        if (self.destroyed) return;
        [self.metalView syncMetalDrawableMetrics];
    }];
}
- (NSDictionary *)diagnosticVideoGeometrySnapshot {
    UIView *mv = self.metalView;
    CAMetalLayer *ml = [mv.layer isKindOfClass:CAMetalLayer.class] ? (CAMetalLayer *)mv.layer : nil;
    CGRect rf = mv ? mv.frame : CGRectZero;
    CGSize ds = ml ? ml.drawableSize : CGSizeZero;
    CGSize hs = mv.superview ? mv.superview.bounds.size : CGSizeZero;
    return @{
        @"video_params_w": @(MAX(0, (NSInteger)llround(self.lastVideoSize.width))),
        @"video_params_h": @(MAX(0, (NSInteger)llround(self.lastVideoSize.height))),
        @"video_params_rotate": @(self.lastVideoRotation),
        @"video_params_aspect": @(isfinite(self.lastVideoAspect) && self.lastVideoAspect > 0 ? self.lastVideoAspect : 0),
        @"render_view_w": @(MAX(0, (NSInteger)llround(rf.size.width))),
        @"render_view_h": @(MAX(0, (NSInteger)llround(rf.size.height))),
        @"render_view_x": @((NSInteger)llround(rf.origin.x)),
        @"render_view_y": @((NSInteger)llround(rf.origin.y)),
        @"metal_drawable_w": @(MAX(0, (NSInteger)llround(ds.width))),
        @"metal_drawable_h": @(MAX(0, (NSInteger)llround(ds.height))),
        @"metal_contents_scale": @(ml ? ml.contentsScale : 0),
        @"host_view_w": @(MAX(0, (NSInteger)llround(hs.width))),
        @"host_view_h": @(MAX(0, (NSInteger)llround(hs.height)))
    };
}
- (NSDictionary *)diagnosticLoadTimingSnapshot {
    CFTimeInterval base = self.loadPrepareStartedAt;
    NSInteger (^msSince)(CFTimeInterval) = ^NSInteger(CFTimeInterval t) {
        return (base > 0 && t >= base) ? (NSInteger)llround((t - base) * 1000.0) : -1;
    };
    return @{
        @"mpv_prepare_ms": @(msSince(self.loadFileIssuedAt)),
        @"mpv_start_file_ms": @(msSince(self.loadStartFileAt)),
        @"mpv_file_loaded_ms": @(msSince(self.loadFileLoadedAt)),
        @"mpv_first_cache_ms": @(msSince(self.loadFirstCacheAt)),
        @"mpv_first_video_params_ms": @(msSince(self.loadFirstVideoParamsAt)),
        @"mpv_first_frame_ms": @(msSince(self.loadFirstFrameAt))
    };
}
- (void)prepare {
    [self prepareWithHardwareDecoder:YES];
}

- (void)prepareWithHardwareDecoder:(BOOL)enableHardwareDecoder {
    if (self.destroyed) return;
    // Single-owner prepare (T02/S1): a second prepare while a handle is
    // live is a silent no-op instead of orphaning the first handle and
    // its event thread. Prepare after destroy is rejected the same way.
    if (!host_mpv_lifecycle_begin_prepare(_lifecycle)) return;
    const CCTVMPVSymbolTable *syms = CCTVMPVLoadSymbols();
    if (!syms) {
        host_mpv_lifecycle_abandon_prepare(_lifecycle);
        [self handleFailureWithCode:-1000 message:@"CCTVMPVCore 全能内核未打包或不可用"];
        return;
    }
    if (!self.url.absoluteString.length) {
        host_mpv_lifecycle_abandon_prepare(_lifecycle);
        [self handleFailureWithCode:-1001 message:@"播放地址为空"];
        return;
    }

    self.syms = syms;
    self.state = MediaPlaybackCicadaAdapterStatePreparing;
    self.loading = YES;
    self.preparedNotified = NO;
    self.firstFrameNotified = NO;
    self.lastVideoAspect = 0;
    self.lastVideoSize = CGSizeZero;
    self.lastVideoRotation = 0;
    self.loadPrepareStartedAt = CACurrentMediaTime();
    self.loadFileIssuedAt = 0; self.loadStartFileAt = 0; self.loadFileLoadedAt = 0;
    self.loadFirstCacheAt = 0; self.loadFirstVideoParamsAt = 0; self.loadFirstFrameAt = 0;
    self.audioOnlyNotified = NO;
    self.firstFrameRemaining = MediaPlaybackMPVFirstFrameTimeout;
    [self cancelFirstFrameWatchdog];
    [self.seekTimeoutTimer invalidate];
    self.seekTimeoutTimer = nil;
    self.pendingSeekCompletion = nil;
    self.pendingSeekID = 0;
    self.pendingSeekTarget = 0;
    self.completionNotified = NO;
    self.hasVideoTrack = NO;
    self.failedOptionNames = [NSMutableArray array];
    self.failedOptionCodes = [NSMutableArray array];
    self.pendingHTTPHeaderFields = [NSMutableArray array];
    self.hasForwardedDuration = NO;
    self.hasInitialPosition = NO;
    self.initialPosition = 0;
    self.pausedByUser = NO;
    self.seekEventObserved = NO;
    if (!self.metalLayer && NSThread.isMainThread) {
        self.metalLayer = self.metalView.layer;
    }
    [self.mpvLock lock];
    self.prepareGravitySnapshot = [self.pendingGravity copy];
    self.prepareLiveHintSnapshot = self.liveStreamHint;
    self.prepareRateSnapshot = self.rate;
    self.prepareMutedSnapshot = self.muted;
    self.prepareSubtitleScaleSnapshot = self.subtitleScale;
    self.prepareSubtitleDelaySnapshot = self.subtitleDelay;
    [self.mpvLock unlock];

    // T20/S4：创建句柄、全部 set_option、initialize、observe 与 loadfile
    // 不再在调用线程（常为主线程）同步执行——mpv_initialize 与网络
    // open 都可能耗时。重活进串行命令队列；状态复位已在上面完成，
    // 失败仍经 handleFailure（主线程）上报，语义与旧同步版一致。
    // loadfile 改 command_async：命令队列永不因网络 open 而堵住，
    // 加载失败由 MPV_EVENT_END_FILE（ERROR）上报（原同步 loadErr
    // 路径只剩句柄本身被拒的极少数情况）。
    __block BOOL inBackground = NO;
    if (NSThread.isMainThread) {
        inBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            inBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
        });
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.commandQueue, ^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf) return;
        // Gate 1：排队期间 destroy 可能已认领 teardown（此时 lifecycle
        // 不再是 PREPARED，destroy 认领时句柄尚未发布、已直接收尾）——
        // 此时绝不创建句柄，静默返回；不要调 abandon_prepare（teardown
        // 已归 destroy 所有）。
        if (host_mpv_lifecycle_state(strongSelf->_lifecycle) != HOST_MPV_LC_PREPARED) return;
        [strongSelf prepareHandleWithSymbols:syms enableHardwareDecoder:enableHardwareDecoder inBackground:inBackground];
    });
}

// T20：prepare 的重活（只在命令队列上跑）。Gate 2 在 initialize 之后、
// 发布句柄之前再查一次 lifecycle：destroy 若在 init 期间认领了
// teardown，刚建好的 ctx 由本块自行 terminate_destroy（destroy 那
// 边认领时句柄还是 NULL，不会再释放它）。
- (void)prepareHandleWithSymbols:(const CCTVMPVSymbolTable *)syms enableHardwareDecoder:(BOOL)enableHardwareDecoder inBackground:(BOOL)inBackground {
    mpv_handle *ctx = syms->create();
    if (!ctx) {
        host_mpv_lifecycle_abandon_prepare(_lifecycle);
        [self handleFailureWithCode:-1002 message:@"无法创建 libmpv 播放上下文"];
        return;
    }

    // Video output: Metal via libplacebo + MoltenVK (CAMetalLayer wid captured on main thread)
    CALayer *metalLayer = self.metalLayer;
    int64_t wid = (int64_t)(uintptr_t)(__bridge void *)metalLayer;
    [self mpvSetOptionInt:ctx name:"wid" value:wid];
    [self mpvSetOptionString:ctx name:"vo" value:"gpu-next"];
    [self mpvSetOptionString:ctx name:"gpu-api" value:"vulkan"];
    [self mpvSetOptionString:ctx name:"gpu-context" value:"moltenvk"];
    if (inBackground) {
        [self mpvSetOptionString:ctx name:"vid" value:"no"];
        self.videoDisabledForBackground = YES;
    }
    [self mpvSetOptionString:ctx name:"ao" value:"avfoundation"];
    [self mpvSetOptionString:ctx name:"hwdec" value:(enableHardwareDecoder ? "videotoolbox" : "no")];
    [self mpvSetOptionString:ctx name:"hwdec-codecs" value:"all"];
    [self mpvSetOptionString:ctx name:"deinterlace" value:"auto"];
    [self mpvSetOptionString:ctx name:"keep-open" value:"no"];
    [self mpvSetOptionString:ctx name:"sub-auto" value:"no"];
    [self mpvSetOptionString:ctx name:"subs-with-matching-audio" value:"yes"];
    [self mpvSetOptionString:ctx name:"sub-ass" value:"yes"];
    [self mpvSetOptionString:ctx name:"sub-codepage" value:"uchardet"];
    [self mpvSetOptionString:ctx name:"sub-font" value:"PingFang SC"];
    [self mpvSetOptionString:ctx name:"pause" value:"yes"];
    NSString *hdrMode = [[NSUserDefaults standardUserDefaults] stringForKey:@"cctv.mpvHDRMode.v1"] ?: @"auto";
    if (![hdrMode isEqualToString:@"sdr"]) {
        [self mpvSetOptionString:ctx name:"target-colorspace-hint" value:"yes"];
        [self mpvSetOptionString:ctx name:"tone-mapping" value:"bt.2446a"];
        [self mpvSetOptionString:ctx name:"hdr-compute-peak" value:"yes"];
        [self mpvSetOptionString:ctx name:"gamut-mapping-mode" value:"perceptual"];
    }
    BOOL displaySync = [[NSUserDefaults standardUserDefaults] objectForKey:@"cctv.mpvDisplaySync.v1"] ? [[NSUserDefaults standardUserDefaults] boolForKey:@"cctv.mpvDisplaySync.v1"] : YES;
    if (displaySync && !self.prepareLiveHintSnapshot) {
        [self mpvSetOptionString:ctx name:"video-sync" value:"display-resample"];
    }
    BOOL diskCache = [[NSUserDefaults standardUserDefaults] boolForKey:@"cctv.mpvDiskCacheEnabled.v1"];
    if (diskCache && !self.prepareLiveHintSnapshot) {
        NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"CCTVHost/MPVCache"];
        if (cacheDir.length) {
            [[NSFileManager defaultManager] createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
            [self mpvSetOptionString:ctx name:"cache-on-disk" value:"yes"];
            [self mpvSetOptionString:ctx name:"demuxer-cache-dir" value:cacheDir.UTF8String];
        }
    }

    [self.mpvLock lock];
    NSString *gravitySnapshot = self.prepareGravitySnapshot ?: AVLayerVideoGravityResizeAspect;
    float rateSnapshot = self.prepareRateSnapshot;
    BOOL mutedSnapshot = self.prepareMutedSnapshot;
    double subScaleSnapshot = self.prepareSubtitleScaleSnapshot;
    double subDelaySnapshot = self.prepareSubtitleDelaySnapshot;
    [self.mpvLock unlock];
    if (fabs(subScaleSnapshot - 1.0) > 0.001) {
        [self mpvSetOptionString:ctx name:"sub-scale" value:[NSString stringWithFormat:@"%.2f", subScaleSnapshot].UTF8String];
    }
    if (fabs(subDelaySnapshot) > 0.001) {
        [self mpvSetOptionString:ctx name:"sub-delay" value:[NSString stringWithFormat:@"%.3f", subDelaySnapshot].UTF8String];
    }

    [self applyBufferOptionsOnHandle:ctx];
    [self configureHTTPHeadersOnHandle:ctx];
    [self applyGravity:gravitySnapshot onHandle:ctx];

    int initStatus = syms->initialize(ctx);
    BOOL srt=[self.url.scheme.lowercaseString isEqual:@"srt"];
    if (initStatus>=0 && srt) {
        int (*registerStream)(mpv_handle *)=dlsym(syms->handle,"mpv_cctv_register_srt");
        initStatus=registerStream ? registerStream(ctx) : -1;
    }
    if (initStatus < 0) {
        const char *errStr = syms->error_string(initStatus);
        NSString *msg = errStr ? [NSString stringWithUTF8String:errStr] : @"libmpv 初始化失败";
        syms->terminate_destroy(ctx);
        // Handle already released inline; no event thread was started,
        // so the lifecycle returns to IDLE (a fresh prepare may retry).
        host_mpv_lifecycle_abandon_prepare(_lifecycle);
        [self handleFailureWithCode:initStatus message:msg];
        return;
    }

    // Gate 2（见方法注释）。
    if (host_mpv_lifecycle_state(_lifecycle) != HOST_MPV_LC_PREPARED) {
        syms->terminate_destroy(ctx);
        return;
    }

    [self mpvObserveProperty:ctx tag:CCTVMPVReplyTimePos name:"time-pos" format:MPV_FORMAT_DOUBLE];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyDuration name:"duration" format:MPV_FORMAT_DOUBLE];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyCacheTime name:"demuxer-cache-time" format:MPV_FORMAT_DOUBLE];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyPausedForCache name:"paused-for-cache" format:MPV_FORMAT_FLAG];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyCacheSpeed name:"cache-speed" format:MPV_FORMAT_INT64];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyVideoWidth name:"video-params/w" format:MPV_FORMAT_INT64];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyVideoHeight name:"video-params/h" format:MPV_FORMAT_INT64];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyVideoRotate name:"video-params/rotate" format:MPV_FORMAT_INT64];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyVideoAspect name:"video-params/aspect" format:MPV_FORMAT_DOUBLE];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyEOFReached name:"eof-reached" format:MPV_FORMAT_FLAG];
    [self mpvObserveProperty:ctx tag:CCTVMPVReplyTrackListCount name:"track-list/count" format:MPV_FORMAT_INT64];

    // T20b：头在这里追加——initialize 已成、loadfile 未发，流层 open 时正好
    // 读到；失败进同一份 mpv_option_failed 报告（见下）。
    [self applyPendingHTTPHeadersOnHandle:ctx];

    // T20：初始化成功后一次性上报本次被拒的 option/observe（诊断开启
    // 时），不阻塞 prepare——被拒项只是记录，不改失败策略（旧行为是
    // 静默忽略；失败策略变更不在 T20 范围）。放 observe 之后上报，
    // observe 的失败也进同一事件。T20b：error_codes 与 options 一一对应
    // （-5 OPTION_NOT_FOUND 等），下次真机日志直接给出 errno。
    if (self.failedOptionNames.count && RuntimeDiagnostics.shared.enabled) {
        NSMutableArray<NSString *> *codes = [NSMutableArray array];
        for (NSNumber *code in self.failedOptionCodes) [codes addObject:code.stringValue];
        [RuntimeDiagnostics.shared recordEvent:@"mpv_option_failed" category:@"playback" fields:@{@"engine": @"mpv", @"options": [self.failedOptionNames componentsJoinedByString:@","], @"option_error_codes": [codes componentsJoinedByString:@","]}];
    }
    [self.failedOptionNames removeAllObjects];
    [self.failedOptionCodes removeAllObjects];

    // Hold mpvLock across final lifecycle gate, handle publication, event thread start,
    // and initial loadfile/rate/mute commands so destroy cannot interleave and UAF ctx.
    int loadErr = 0;
    [self.mpvLock lock];
    if (host_mpv_lifecycle_state(_lifecycle) != HOST_MPV_LC_PREPARED) {
        [self.mpvLock unlock];
        syms->terminate_destroy(ctx);
        return;
    }
    self.mpvHandle = ctx;
    self.handlePublished = YES;

    // Spawn dedicated background event-loop thread using weakSelf so NSThread never retains self.
    __weak typeof(self) weakSelf = self;
    host_mpv_lifecycle_t *threadLC = host_mpv_lifecycle_retain(_lifecycle);
    NSValue *handleVal = [NSValue valueWithPointer:ctx];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf eventLoopMain:handleVal];
        } else {
            host_mpv_lifecycle_note_event_thread_exited(threadLC);
        }
        host_mpv_lifecycle_release(threadLC);
    }];
    thread.name = @"com.cctvhost.mpv.events";
    self.eventThread = thread;
    host_mpv_lifecycle_note_event_thread_started(_lifecycle);
    [thread start];

    NSString *loadTarget = self.url.isFileURL ? self.url.path : self.url.absoluteString;
    if (srt) {
        loadTarget=[@"cctvsrt" stringByAppendingString:[loadTarget substringFromIndex:3]];
        // FFmpeg-style URL units are microseconds. Preserve explicit options verbatim.
        BOOL fixedLatency=NO;
        for(NSURLQueryItem *q in [NSURLComponents componentsWithURL:self.url resolvingAgainstBaseURL:NO].queryItems)
            if([q.name.lowercaseString isEqual:@"latency"])fixedLatency=YES;
        if(self.transportRetry && !fixedLatency)
            loadTarget=[loadTarget stringByAppendingFormat:@"%@latency=%d",self.url.query!=nil?@"&":@"?",self.transportRetry==1?300000:600000];
    }
    self.loadFileIssuedAt = CACurrentMediaTime();
    const char *loadCmd[] = {"loadfile", loadTarget.UTF8String, "replace", NULL};
    loadErr = syms->command_async(ctx, 0, loadCmd);
    if (loadErr >= 0) {
        if (rateSnapshot != 1.0f) {
            double speed = (double)rateSnapshot;
            [self mpvSetProperty:ctx name:"speed" format:MPV_FORMAT_DOUBLE value:&speed operation:@"setRate"];
        }
        if (mutedSnapshot) {
            int flag = 1;
            [self mpvSetProperty:ctx name:"mute" format:MPV_FORMAT_FLAG value:&flag operation:@"setMuted"];
        }
    }
    [self.mpvLock unlock];

    if (loadErr < 0) {
        const char *errStr = syms->error_string(loadErr);
        [self handleFailureWithCode:loadErr message:(errStr ? [NSString stringWithUTF8String:errStr] : @"加载媒体失败")];
        return;
    }

    // NSTimer 必须挂在有 runloop 的线程——命令队列没有 runloop，
    // 故回主线程 arm（旧语义：loadfile 发出后开始计首帧预算；pausedByUser 在方法内守卫）。
    [self runOnMain:^{ [self armFirstFrameWatchdog]; }];
}

- (void)applyBufferOptionsOnHandle:(mpv_handle *)ctx {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx) return;
    NSString *timeoutStr = [NSString stringWithFormat:@"%.0f", MAX(5.0, self.networkTimeout)];
    [self mpvSetOptionString:ctx name:"network-timeout" value:timeoutStr.UTF8String];
    [self mpvSetOptionString:ctx name:"cache" value:"yes"];
    NSString *scheme=self.url.scheme.lowercaseString;
    if ([@[@"rtsp",@"rtsps"] containsObject:scheme]){
        // Never downgrade RTSPS to unencrypted UDP.
        NSString *transport=@"tcp";
        if([scheme isEqual:@"rtsp"]){
            transport=[HostRTSPTransportCache() objectForKey:HostRTSPEndpoint(self.url)]?:@"tcp";
            if(self.transportRetry==1)transport=[transport isEqual:@"tcp"]?@"udp":@"tcp";
        }
        self.rtspTransport=transport;
        [self mpvSetOptionString:ctx name:"rtsp-transport" value:transport.UTF8String];
    }
    if ([scheme isEqual:@"udp"]){
        const char *options=self.transportRetry?"overrun_nonfatal=1,timeout=6000000,fifo_size=32768":
                                                "overrun_nonfatal=1,timeout=3500000,fifo_size=16384";
        [self mpvSetOptionString:ctx name:"stream-lavf-o" value:options];
    }
    HostStreamMode mode=HostCurrentStreamMode();
    BOOL stable=mode==HostStreamStable||(mode==HostStreamAdaptive && self.transportRetry>0);
    BOOL live=self.prepareLiveHintSnapshot || [@[@"rtsp",@"rtsps",@"srt",@"udp",@"rtp"] containsObject:scheme];
    BOOL hls=[@[@"http",@"https"] containsObject:scheme] &&
        (self.hlsHint || [@[@"m3u8",@"m3u"] containsObject:self.url.pathExtension.lowercaseString?:@""]);
    if(live && !stable)[self mpvSetOptionString:ctx name:"profile" value:"low-latency"];
    if([scheme isEqual:@"udp"] && !stable && !self.transportRetry){
        // Bound initial stream analysis. Retry with full probing for sparse tables.
        [self mpvSetOptionString:ctx name:"demuxer-lavf-probesize" value:"8192"];
        [self mpvSetOptionString:ctx name:"demuxer-lavf-analyzeduration" value:"0.1"];
    }
    if(hls){
        // Parallel segment fetches compete for the initial bandwidth budget.
        [self mpvSetOptionString:ctx name:"demuxer-lavf-o" value:"http_persistent=1,http_multiple=0"];
        [self mpvSetOptionString:ctx name:"cache" value:"yes"];
        [self mpvSetOptionString:ctx name:"cache-pause" value:"yes"];
    }
    if(live||hls||mode!=HostStreamAdaptive){
        BOOL initial=stable||(hls&&mode==HostStreamAdaptive);
        const char *wait=stable?(live?"1.5":"2.0"):(mode==HostStreamFast?(live?"0.25":"0.3"):"0.5");
        [self mpvSetOptionString:ctx name:"cache-pause-initial" value:(initial?"yes":"no")];
        [self mpvSetOptionString:ctx name:"cache-pause-wait" value:wait];
    }
    if(live){
        [self mpvSetOptionString:ctx name:"demuxer-max-bytes" value:"16MiB"];
        [self mpvSetOptionString:ctx name:"demuxer-readahead-secs" value:"12"];
    } else {
        [self mpvSetOptionString:ctx name:"demuxer-max-bytes" value:"64MiB"];
        [self mpvSetOptionString:ctx name:"demuxer-readahead-secs" value:"45"];
    }
}

- (void)configureHTTPHeadersOnHandle:(mpv_handle *)ctx {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx || !self.headers.count) return;
    [self.pendingHTTPHeaderFields removeAllObjects];
    for (NSString *rawKey in self.headers) {
        if (![rawKey isKindOfClass:NSString.class]) continue;
        NSString *rawVal = [self.headers[rawKey] isKindOfClass:NSString.class] ? self.headers[rawKey] : @"";
        NSString *key = CCTVMPVSanitizeHeaderValue(rawKey);
        NSString *val = CCTVMPVSanitizeHeaderValue(rawVal);
        if (!key.length || !val.length) continue;
        if ([key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@": \t"]].location != NSNotFound) continue;
        NSString *lower = key.lowercaseString;
        if ([lower isEqualToString:@"user-agent"]) {
            [self mpvSetOptionString:ctx name:"user-agent" value:val.UTF8String];
        } else if ([lower isEqualToString:@"referer"]) {
            [self mpvSetOptionString:ctx name:"referrer" value:val.UTF8String];
        } else {
            // T20b：只收集，不在这里 set_option——"http-header-fields-append"
            // 不是 C API 可设的 option 名（-append 后缀只在 CLI 层解析），
            // set_option 必回 -5，头丢光（中继的 X-CCTVHost-Token 也丢）。
            // 其余头在 initialize 之后由 applyPendingHTTPHeadersOnHandle:
            // 经 change-list 逐条追加；逐条追加不怕值里有逗号。
            NSString *field = [NSString stringWithFormat:@"%@: %@", key, val];
            [self.pendingHTTPHeaderFields addObject:field];
        }
    }
}

// T20b：initialize 之后、loadfile 之前，把收集到的请求头逐条追加到
// http-header-fields。change-list 是命令，必须在已初始化的句柄上跑；
// 放在 loadfile 之前，流层 open 时正好读到这些头。失败记进
// failedOptionNames/failedOptionCodes，随 mpv_option_failed 一起上报。
- (void)applyPendingHTTPHeadersOnHandle:(mpv_handle *)ctx {
    const CCTVMPVSymbolTable *syms = self.syms;
    if (!syms || !ctx || !self.pendingHTTPHeaderFields.count) return;
    for (NSString *field in self.pendingHTTPHeaderFields) {
        const char *args[] = {"change-list", "http-header-fields", "append", field.UTF8String, NULL};
        [self mpvRunCommand:ctx args:args recordFailureAs:@"change-list:http-header-fields"];
    }
    [self.pendingHTTPHeaderFields removeAllObjects];
}

- (void)start {
    if (self.destroyed) return;
    self.pausedByUser = NO;
    self.wantStartAfterPrepare = YES;
    BOOL bgAudioAllowed = [HostPictureInPictureCoordinator allowBackgroundAudioEnabled];
    if (self.videoDisabledForBackground && !bgAudioAllowed) return;
    if (!self.videoDisabledForBackground) {
        if (self.preparedNotified) [self armFirstFrameWatchdog];
        else if (self.firstFrameBudgetStarted>0 && self.firstFrameRemaining<MediaPlaybackMPVFirstFrameTimeout)
            [self armFirstFrameWatchdog];
    }
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    BOOL handleLive = self.handlePublished;
    if (handleLive && (self.state == MediaPlaybackCicadaAdapterStatePaused || self.preparedNotified)) {
        self.state = MediaPlaybackCicadaAdapterStatePlaying;
    }
    [self syncPiPTimebase];
    [self.pipController invalidatePlaybackState];
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        if (ctx) {
            int flag = 0;
            [strongSelf mpvSetProperty:ctx name:"pause" format:MPV_FORMAT_FLAG value:&flag operation:@"start"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (void)pause {
    if (self.destroyed) return;
    self.pausedByUser = YES;
    self.wantStartAfterPrepare = NO;
    // S2：暂停/后台/等待用户确认时冻结首帧预算，不计启动超时（与 Cicada
    // adapter 的 firstFrameRemaining 同款；start 时按剩余预算重 arm）。
    if (self.firstFrameWatchdog) {
        self.firstFrameRemaining = MAX(0, self.firstFrameRemaining - (CACurrentMediaTime() - self.firstFrameBudgetStarted));
        [self cancelFirstFrameWatchdog];
    }
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    // UI state only. Never wait for an in-flight decoder command on the caller.
    BOOL handleLive = self.handlePublished;
    if (handleLive && self.state == MediaPlaybackCicadaAdapterStatePlaying) {
        self.state = MediaPlaybackCicadaAdapterStatePaused;
    }
    [self syncPiPTimebase];
    [self.pipController invalidatePlaybackState];
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        if (ctx) {
            int flag = 1;
            [strongSelf mpvSetProperty:ctx name:"pause" format:MPV_FORMAT_FLAG value:&flag operation:@"pause"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (void)stop {
    if (self.destroyed) return;
    self.preparedNotified = NO;
    self.wantStartAfterPrepare = NO;
    self.loading = NO;
    self.firstFrameBudgetStarted = 0;
    [self cancelFirstFrameWatchdog];
    [self finishPendingSeek:NO];
    // T20：stop 命令进命令队列（排在已发出的 seek/控制之后有序执行）；
    // 状态仍在调用方同步置 Idle（旧语义）。
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        if (ctx && syms) {
            const char *stopCmd[] = {"stop", NULL};
            syms->command_async(ctx, 0, stopCmd);
        }
        [strongSelf.mpvLock unlock];
    }];
    self.state = MediaPlaybackCicadaAdapterStateIdle;
}

- (void)destroy {
    // Single-owner, idempotent teardown (T02/S1): exactly one caller
    // owns the release; concurrent or repeated destroy calls return
    // immediately. The teardown reference keeps the lifecycle object
    // alive until the background release finishes, so this block never
    // touches the adapter itself and may outlive it.
    host_mpv_lifecycle_t *lc = host_mpv_lifecycle_retain(_lifecycle);
    if (!host_mpv_lifecycle_begin_destroy(lc)) {
        host_mpv_lifecycle_release(lc);
        return;
    }
    self.delegate = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    self.destroyed = YES;
    [self.mpvLock lock];
    self.cachedTracks = nil;
    mpv_handle *ctx = self.mpvHandle;
    const CCTVMPVSymbolTable *syms = self.syms;
    mpv_render_context *renderCtx = self.pipRenderContext;
    self.pipRenderContext = NULL;
    self.pipUsingSoftwareRenderContext = NO;
    self.pipStartRequested = NO;
    self.pipStarting = NO;
    self.pipFirstFramePending = NO;
    self.pipFirstFrameEnqueued = NO;
    self.pipStartGeneration++;
    dispatch_source_t pipTimer = self.pipFrameTimer;
    self.pipFrameTimer = nil;
    self.savedHwdecBeforePiP = nil;
    self.savedVidBeforePiP = nil;
    CVPixelBufferPoolRef pixelPool = self.pipPixelBufferPool;
    self.pipPixelBufferPool = NULL;
    self.pipPoolWidth = 0;
    self.pipPoolHeight = 0;
    AVSampleBufferDisplayLayer *pipLayer = self.pipDisplayLayer;
    self.pipDisplayLayer = nil;
    AVPictureInPictureController *pipCtrl = self.pipController;
    self.pipController = nil;
    self.handlePublished = NO;
    self.mpvHandle = NULL;
    self.eventThread = nil;
    UIView *retainedMetalView = self.metalView;
    [self.mpvLock unlock];

    if (pipTimer) dispatch_source_cancel(pipTimer);
    dispatch_queue_t pipRenderQueue = self.pipRenderQueue;

    if (NSThread.isMainThread) {
        [self cancelFirstFrameWatchdog];
        [self finishPendingSeek:NO];
        if (pipCtrl.isPictureInPictureActive) [pipCtrl stopPictureInPicture];
        pipCtrl.delegate = nil;
        [pipLayer flushAndRemoveImage];
        [pipLayer removeFromSuperlayer];
    } else {
        NSTimer *watchdog = self.firstFrameWatchdog;
        self.firstFrameWatchdog = nil;
        NSTimer *seekTimer = self.seekTimeoutTimer;
        self.seekTimeoutTimer = nil;
        void (^cb)(BOOL) = self.pendingSeekCompletion;
        self.pendingSeekCompletion = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [watchdog invalidate];
            [seekTimer invalidate];
            if (cb) cb(NO);
            if (pipCtrl.isPictureInPictureActive) [pipCtrl stopPictureInPicture];
            pipCtrl.delegate = nil;
            [pipLayer flushAndRemoveImage];
            [pipLayer removeFromSuperlayer];
        });
    }

    dispatch_group_t pipTeardownGroup = self.pipRenderTeardownGroup;
    if (ctx && syms) {
        const char *quitCmd[] = {"quit", NULL};
        syms->command_async(ctx, 0, quitCmd);
        syms->wakeup(ctx);
        // Release the handle only after the event consumer has left
        // wait_event, on a background queue so teardown never blocks
        // the caller or the UI. Keep the Metal view and its backing layer
        // alive until MoltenVK has finished destroying the swapchain.
        dispatch_queue_t destroyQueue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        void (^finishDestroy)(void) = ^{
            if (pipRenderQueue && dispatch_get_specific(kMediaPlaybackMPVPiPRenderQueueKey) == NULL) {
                dispatch_sync(pipRenderQueue, ^{});
            }
            if (pixelPool) {
                CVPixelBufferPoolRelease(pixelPool);
            }
            if (renderCtx) {
                int (*setPropStr)(mpv_handle *, const char *, const char *) = syms->set_property_string;
                if (setPropStr) setPropStr(ctx, "vo", "null");
                if (syms->render_context_free) {
                    syms->render_context_free(renderCtx);
                }
            }
            int exited = host_mpv_lifecycle_wait_event_thread_exit(lc, MediaPlaybackMPVDestroyEventExitTimeoutMs);
            if (!exited) {
                syms->wakeup(ctx);
                exited = host_mpv_lifecycle_wait_event_thread_exit(lc, MediaPlaybackMPVDestroyEventExitTimeoutMs);
                if (!exited) {
                    NSLog(@"[CCTVHost] MPV teardown deferred until the event thread exits");
                    exited = host_mpv_lifecycle_wait_event_thread_exit(lc, -1);
                }
            }
            if (exited) {
                syms->terminate_destroy(ctx);
                host_mpv_lifecycle_finish_destroy(lc);
            }
            host_mpv_lifecycle_release(lc);
            dispatch_async(dispatch_get_main_queue(), ^{ (void)retainedMetalView; });
        };
        dispatch_async(destroyQueue, ^{
            if (pipTeardownGroup && dispatch_group_wait(pipTeardownGroup, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC))) != 0) {
                NSLog(@"[CCTVHost] MPV PiP teardown wait timed out; scheduling terminate_destroy via dispatch_group_notify");
                dispatch_group_notify(pipTeardownGroup, destroyQueue, finishDestroy);
                return;
            }
            finishDestroy();
        });
    } else {
        if (renderCtx && syms && syms->render_context_free) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                if (pipRenderQueue && dispatch_get_specific(kMediaPlaybackMPVPiPRenderQueueKey) == NULL) {
                    dispatch_sync(pipRenderQueue, ^{});
                }
                if (pixelPool) CVPixelBufferPoolRelease(pixelPool);
                syms->render_context_free(renderCtx);
            });
        } else if (pixelPool) {
            CVPixelBufferPoolRelease(pixelPool);
        }
        host_mpv_lifecycle_finish_destroy(lc);
        host_mpv_lifecycle_release(lc);
    }
}

- (void)seekToTime:(NSTimeInterval)time completion:(void (^)(BOOL finished))completion {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self seekToTime:time completion:completion]; });
        return;
    }
    if (self.destroyed) {
        if (completion) completion(NO);
        return;
    }
    if (!isfinite(time) || !host_mpv_lifecycle_command_allowed(_lifecycle)) {
        if (completion) completion(NO);
        return;
    }
    // S3：新请求取消旧请求（完成 NO，一次且仅一次）；每个请求独立 id +
    // 目标 + 3 秒 deadline，过期未落点也完成 NO，不无限等待。
    // Reserve this request before notifying the previous caller. That callback
    // may synchronously start a newer seek or destroy this adapter.
    NSUInteger seekID = ++self.pendingSeekID;
    [self finishPendingSeek:NO];
    if (self.destroyed || self.pendingSeekID != seekID || !host_mpv_lifecycle_command_allowed(_lifecycle)) {
        if (completion) completion(NO);
        return;
    }
    self.pendingSeekCompletion = completion;
    self.pendingSeekTarget = MAX(0.0, time);
    self.seekEventObserved = NO;
    __weak typeof(self) weakSelf = self;
    [self runOnMain:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.destroyed || strongSelf.pendingSeekID != seekID) return;
        [strongSelf.seekTimeoutTimer invalidate];
        strongSelf.seekTimeoutTimer = [NSTimer scheduledTimerWithTimeInterval:MediaPlaybackMPVSeekTimeout
                                                                      repeats:NO
                                                                        block:^(__unused NSTimer *timer) {
            [weakSelf handleSeekTimeoutForID:seekID];
        }];
    }];
    NSTimeInterval clamped = MAX(0.0, time);
    NSString *target = [NSString stringWithFormat:@"%.3f", clamped];
    // T20：seek 命令进命令队列（与其它控制有序执行）。命令被拒时在主线
    // 程按 seekID 守卫完成 NO——排队期间新请求可能已替换本次请求，
    // 不得误完成新请求（旧同步版无此窗口）。
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) {
            if (strongSelf) [strongSelf runOnMain:^{
                if (!strongSelf.destroyed && strongSelf.pendingSeekID == seekID) [strongSelf finishPendingSeek:NO];
            }];
            return;
        }
        [strongSelf.mpvLock lock];
        // A newer drag may have superseded this seek while the queue was busy.
        if (strongSelf.pendingSeekID != seekID) {
            [strongSelf.mpvLock unlock];
            return;
        }
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        int err = -1;
        if (ctx && syms) {
            const char *seekCmd[] = {"seek", target.UTF8String, "absolute+exact", NULL};
            err = syms->command_async(ctx, 0, seekCmd);
        }
        [strongSelf.mpvLock unlock];
        if (err < 0) {
            [strongSelf runOnMain:^{
                if (!strongSelf.destroyed && strongSelf.pendingSeekID == seekID) [strongSelf finishPendingSeek:NO];
            }];
        }
    }];
}

- (void)setRate:(float)rate {
    float clamped = MIN(3.0f, MAX(0.5f, isfinite(rate) ? rate : 1.0f));
    _rate = clamped;
    [self syncPiPTimebase];
    [self.pipController invalidatePlaybackState];
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        if (ctx) {
            double speed = (double)clamped;
            [strongSelf mpvSetProperty:ctx name:"speed" format:MPV_FORMAT_DOUBLE value:&speed operation:@"setRate"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (void)setMuted:(BOOL)muted {
    _muted = muted;
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        if (ctx) {
            int flag = muted ? 1 : 0;
            [strongSelf mpvSetProperty:ctx name:"mute" format:MPV_FORMAT_FLAG value:&flag operation:@"setMuted"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (BOOL)canSelectTracks {
    return host_mpv_lifecycle_command_allowed(_lifecycle);
}

- (NSArray<NSDictionary *> *)availableTracks {
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return @[];
    // T20：只读缓存（见扩展注释）——旧实现每次读都做约 300 次 mpv
    // IPC 往返（64 条 × type/id/title/lang/codec/selected），菜单
    // 打开时直接跑在主线程；现在重建只在命令队列上发生。
    [self.mpvLock lock];
    NSArray<NSDictionary *> *cached = self.cachedTracks ?: @[];
    [self.mpvLock unlock];
    return cached;
}

// T20：轨道枚举（旧 availableTracks 的本体，现只在命令队列上跑）。
// 仍是最多 64 条、同一字典形态；选中态取引擎同步值。
- (NSArray<NSDictionary *> *)enumerateTracksFromHandle:(mpv_handle *)ctx syms:(const CCTVMPVSymbolTable *)syms {
    if (!ctx || !syms) return @[];
    int64_t count = 0;
    syms->get_property(ctx, "track-list/count", MPV_FORMAT_INT64, &count);
    NSMutableArray<NSDictionary *> *tracks = [NSMutableArray array];
    for (int64_t i = 0; i < count && i < 64; i++) {
        NSString *prefix = [NSString stringWithFormat:@"track-list/%lld", i];
        char *rawType = syms->get_property_string(ctx, [prefix stringByAppendingString:@"/type"].UTF8String);
        if (!rawType) continue;
        NSString *typeStr = [NSString stringWithUTF8String:rawType] ?: @"";
        syms->free_mem(rawType);
        NSString *kind = nil;
        if ([typeStr isEqualToString:@"audio"]) kind = @"audio";
        else if ([typeStr isEqualToString:@"sub"]) kind = @"subtitle";
        else if ([typeStr isEqualToString:@"video"]) kind = @"video";
        if (!kind) continue;

        int64_t trackId = 0;
        syms->get_property(ctx, [prefix stringByAppendingString:@"/id"].UTF8String, MPV_FORMAT_INT64, &trackId);
        char *rawTitle = syms->get_property_string(ctx, [prefix stringByAppendingString:@"/title"].UTF8String);
        char *rawLang = syms->get_property_string(ctx, [prefix stringByAppendingString:@"/lang"].UTF8String);
        char *rawCodec = syms->get_property_string(ctx, [prefix stringByAppendingString:@"/codec"].UTF8String);
        NSString *title = rawTitle ? [NSString stringWithUTF8String:rawTitle] : @"";
        NSString *lang = rawLang ? [NSString stringWithUTF8String:rawLang] : @"";
        NSString *codec = rawCodec ? [NSString stringWithUTF8String:rawCodec] : @"";
        if (rawTitle) syms->free_mem(rawTitle);
        if (rawLang) syms->free_mem(rawLang);
        if (rawCodec) syms->free_mem(rawCodec);

        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (title.length) [parts addObject:title];
        if (lang.length) [parts addObject:lang.uppercaseString];
        if (codec.length) [parts addObject:codec.uppercaseString];
        NSString *display = parts.count ? [parts componentsJoinedByString:@" · "] : [NSString stringWithFormat:@"%@ #%lld", kind, trackId];
        // T09：真实选中状态（track-list/N/selected，引擎同步值），供菜单
        // 标当前选中与验证切换结果；未知时不填 BOOL、不伪造。
        int selectedFlag = 0, defaultFlag = 0, forcedFlag = 0, externalFlag = 0;
        int64_t channels = 0, sampleRate = 0;
        int selectedErr = syms->get_property(ctx, [prefix stringByAppendingString:@"/selected"].UTF8String, MPV_FORMAT_FLAG, &selectedFlag);
        syms->get_property(ctx, [prefix stringByAppendingString:@"/default"].UTF8String, MPV_FORMAT_FLAG, &defaultFlag);
        syms->get_property(ctx, [prefix stringByAppendingString:@"/forced"].UTF8String, MPV_FORMAT_FLAG, &forcedFlag);
        syms->get_property(ctx, [prefix stringByAppendingString:@"/external"].UTF8String, MPV_FORMAT_FLAG, &externalFlag);
        if ([kind isEqualToString:@"audio"]) {
            syms->get_property(ctx, [prefix stringByAppendingString:@"/demux-channel-count"].UTF8String, MPV_FORMAT_INT64, &channels);
            syms->get_property(ctx, [prefix stringByAppendingString:@"/demux-samplerate"].UTF8String, MPV_FORMAT_INT64, &sampleRate);
        }
        NSInteger encodedIndex = (NSInteger)trackId;
        if ([kind isEqualToString:@"subtitle"]) encodedIndex += 10000;
        else if ([kind isEqualToString:@"video"]) encodedIndex += 20000;
        NSMutableDictionary *entry = [@{
            @"type": kind,
            @"index": @(encodedIndex),
            @"name": display,
            @"selected": @(selectedFlag != 0),
            @"default": @(defaultFlag != 0),
            @"forced": @(forcedFlag != 0),
            @"external": @(externalFlag != 0),
        } mutableCopy];
        if (selectedErr < 0) entry[@"selected"] = @"unknown";
        if (channels > 0) entry[@"channels"] = @(channels);
        if (sampleRate > 0) entry[@"sampleRate"] = @(sampleRate);
        [tracks addObject:entry.copy];
    }
    return tracks.copy;
}

// T20：FILE_LOADED 与 track-list/count 变化时在命令队列上重建缓存
// （与控制命令串行，不与 select 的乐观更新交错）。
- (void)rebuildCachedTracksOnCommandQueue {
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        NSArray<NSDictionary *> *tracks = [strongSelf enumerateTracksFromHandle:ctx syms:syms];
        if (ctx && syms) strongSelf.cachedTracks = tracks;
        [strongSelf.mpvLock unlock];
    }];
}

// T20：select 成功后乐观更新缓存选中态——T09 验证（verifyTrack*）
// 重查 availableTracks，必须看到本次切换的结果；只改同 kind 的
// selected 位，其它字段不动。下一次重建（轨道数变化时）再与引擎
// 同步一次，收敛残余偏差。调用方已持有 mpvLock（在命令队列内原子更新）。
- (void)updateCachedTrackSelectionLockedForIndex:(NSInteger)index kind:(NSString *)kind selected:(BOOL)selected {
    NSArray<NSDictionary *> *cached = self.cachedTracks;
    if (!cached.count) return;
    NSMutableArray<NSDictionary *> *updated = [NSMutableArray arrayWithCapacity:cached.count];
    for (NSDictionary *track in cached) {
        if (![track[@"type"] isEqual:kind]) { [updated addObject:track]; continue; }
        NSMutableDictionary *copy = [track mutableCopy];
        BOOL isTarget = [track[@"index"] integerValue] == index;
        copy[@"selected"] = @(selected && isTarget);
        [updated addObject:copy];
    }
    self.cachedTracks = updated.copy;
}

- (void)updateCachedTrackSelectionForIndex:(NSInteger)index kind:(NSString *)kind selected:(BOOL)selected {
    [self.mpvLock lock];
    [self updateCachedTrackSelectionLockedForIndex:index kind:kind selected:selected];
    [self.mpvLock unlock];
}

- (BOOL)selectTrackWithIndex:(NSInteger)index {
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return NO;
    // T20：set_property 在命令队列上同步执行（runOnCommandQueueSync），
    // 返回时切换已下发——T09 验证（verifyTrack*，重查 availableTracks）
    // 的时序与旧同步版一致。句柄未发布时直接 NO，不等队列。
    // 成功后在命令队列持锁状态下原子更新缓存选中态，避免与 rebuild 交错。
    [self.mpvLock lock];
    BOOL handleLive = (self.mpvHandle != NULL);
    [self.mpvLock unlock];
    if (!handleLive) return NO;
    // T09：关闭哨兵——0 = 关闭音频轨道，10000 = 关闭字幕轨道，20000 = 关闭视频轨道
    // （mpv 的 aid/sid/vid 设为 "no"；set_property_string 同步返回即实际切换结果）。
    __block int err = -1;
    if (index == 0 || index == 10000 || index == 20000) {
        const char *prop = (index == 0) ? "aid" : (index == 10000 ? "sid" : "vid");
        NSString *kind = (index == 0) ? @"audio" : (index == 10000 ? @"subtitle" : @"video");
        [self runOnCommandQueueSync:^{
            [self.mpvLock lock];
            mpv_handle *ctx = self.mpvHandle;
            if (ctx) err = [self mpvSetPropertyString:ctx name:prop value:"no" operation:@"selectTrack"];
            [self.mpvLock unlock];
            if (err >= 0) [self updateCachedTrackSelectionForIndex:index kind:kind selected:NO];
        }];
        return err >= 0;
    }
    if (index < 0) return NO;
    const char *prop = "aid";
    int64_t trackId = index;
    NSString *kind = @"audio";
    if (index > 20000) {
        prop = "vid";
        trackId = index - 20000;
        kind = @"video";
    } else if (index > 10000) {
        prop = "sid";
        trackId = index - 10000;
        kind = @"subtitle";
    }
    [self runOnCommandQueueSync:^{
        [self.mpvLock lock];
        mpv_handle *ctx = self.mpvHandle;
        if (ctx) err = [self mpvSetProperty:ctx name:prop format:MPV_FORMAT_INT64 value:&trackId operation:@"selectTrack"];
        [self.mpvLock unlock];
        if (err >= 0) [self updateCachedTrackSelectionForIndex:index kind:kind selected:YES];
    }];
    return err >= 0;
}

- (BOOL)addExternalSubtitleURL:(NSURL *)subtitleURL {
    if (!subtitleURL.absoluteString.length || self.destroyed) return NO;
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return NO;
    // T20：唯一调用方（VC 外挂字幕）不读返回值；sub-add 进命令队列
    // 异步下发，返回值只表示"已接受下发"（与 Cicada 的约定同款）。
    // 句柄未发布时直接 NO。
    [self.mpvLock lock];
    BOOL handleLive = (self.mpvHandle != NULL);
    [self.mpvLock unlock];
    if (!handleLive) return NO;
    NSURL *urlCopy = subtitleURL;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        if (ctx && syms) {
            NSString *subTarget = urlCopy.isFileURL ? urlCopy.path : urlCopy.absoluteString;
            const char *cmd[] = {"sub-add", subTarget.UTF8String, "select", NULL};
            int err = syms->command_async(ctx, 0, cmd);
            if (err < 0) [strongSelf recordMPVControlFailure:@"addExternalSubtitle" property:@"sub-add"];
        }
        [strongSelf.mpvLock unlock];
    }];
    return YES;
}

- (void)setSubtitleScale:(double)scale {
    double clamped = isfinite(scale) ? MIN(2.5, MAX(0.5, scale)) : 1.0;
    _subtitleScale = clamped;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        if (ctx && syms) {
            double val = clamped;
            [strongSelf mpvSetProperty:ctx name:"sub-scale" format:MPV_FORMAT_DOUBLE value:&val operation:@"setSubtitleScale"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (void)setSubtitleDelay:(double)delay {
    double clamped = isfinite(delay) ? MIN(60.0, MAX(-60.0, delay)) : 0.0;
    _subtitleDelay = clamped;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        if (ctx && syms) {
            double val = clamped;
            [strongSelf mpvSetProperty:ctx name:"sub-delay" format:MPV_FORMAT_DOUBLE value:&val operation:@"setSubtitleDelay"];
        }
        [strongSelf.mpvLock unlock];
    }];
}

- (void)scheduleAsyncPlaybackStatsRefreshIfNeeded {
    if (self.destroyed || !self.handlePublished || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    @synchronized(self) {
        if (self.mpvStatsRefreshInFlight) return;
        if (self.cachedMPVStats && (CACurrentMediaTime() - self.cachedMPVStatsAt) < 0.45) return;
        self.mpvStatsRefreshInFlight = YES;
    }
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf) return;
        NSMutableDictionary<NSString *, id> *next = [NSMutableDictionary dictionary];
        if (!strongSelf.destroyed && host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) {
            [strongSelf.mpvLock lock];
            mpv_handle *ctx = strongSelf.mpvHandle;
            const CCTVMPVSymbolTable *syms = strongSelf.syms;
            if (ctx && syms) {
                double f = 0.0;
                if (syms->get_property(ctx, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &f) >= 0 && isfinite(f) && f > 0) next[@"fps"] = @(f);
                double vbr = 0.0;
                if (syms->get_property(ctx, "video-bitrate", MPV_FORMAT_DOUBLE, &vbr) >= 0 && isfinite(vbr) && vbr >= 0) next[@"videoBitrate"] = @((int64_t)llround(vbr));
                double abr = 0.0;
                if (syms->get_property(ctx, "audio-bitrate", MPV_FORMAT_DOUBLE, &abr) >= 0 && isfinite(abr) && abr >= 0) next[@"audioBitrate"] = @((int64_t)llround(abr));
                int64_t drop = -1;
                if (syms->get_property(ctx, "decoder-frame-drop-count", MPV_FORMAT_INT64, &drop) >= 0 && drop >= 0) next[@"droppedFrames"] = @(drop);
                else if (syms->get_property(ctx, "frame-drop-count", MPV_FORMAT_INT64, &drop) >= 0 && drop >= 0) next[@"droppedFrames"] = @(drop);
                double cache = -1.0;
                if (syms->get_property(ctx, "demuxer-cache-duration", MPV_FORMAT_DOUBLE, &cache) >= 0 && isfinite(cache) && cache >= 0) next[@"cacheSeconds"] = @(cache);
                double syncSec = 0.0;
                if (syms->get_property(ctx, "avsync", MPV_FORMAT_DOUBLE, &syncSec) >= 0 && isfinite(syncSec)) next[@"avsyncMs"] = @(syncSec * 1000.0);
                char *hw = syms->get_property_string(ctx, "hwdec-current");
                if (hw) {
                    NSString *s = [NSString stringWithUTF8String:hw] ?: @"";
                    syms->free_mem(hw);
                    if (s.length) next[@"hwdec"] = s;
                }
                char *vc = syms->get_property_string(ctx, "video-codec");
                if (vc) { next[@"videoCodec"] = [NSString stringWithUTF8String:vc] ?: @""; syms->free_mem(vc); }
                char *ac = syms->get_property_string(ctx, "audio-codec-name");
                if (ac) { next[@"audioCodec"] = [NSString stringWithUTF8String:ac] ?: @""; syms->free_mem(ac); }
                char *pr = syms->get_property_string(ctx, "video-params/primaries");
                if (pr) { next[@"primaries"] = [NSString stringWithUTF8String:pr] ?: @""; syms->free_mem(pr); }
                char *gm = syms->get_property_string(ctx, "video-params/gamma");
                if (gm) { next[@"gamma"] = [NSString stringWithUTF8String:gm] ?: @""; syms->free_mem(gm); }
                char *pf = syms->get_property_string(ctx, "video-params/pixelformat");
                if (pf) { next[@"pixelFormat"] = [NSString stringWithUTF8String:pf] ?: @""; syms->free_mem(pf); }
            }
            [strongSelf.mpvLock unlock];
        }
        @synchronized(strongSelf) {
            if (next.count) strongSelf.cachedMPVStats = [next copy];
            strongSelf.cachedMPVStatsAt = CACurrentMediaTime();
            strongSelf.mpvStatsRefreshInFlight = NO;
        }
    }];
}

- (NSDictionary<NSString *, id> *)playbackStatsSnapshot {
    if (self.destroyed || !self.handlePublished) return @{};
    [self scheduleAsyncPlaybackStatsRefreshIfNeeded];
    NSDictionary<NSString *, id> *cached = nil;
    @synchronized(self) {
        cached = self.cachedMPVStats;
    }
    double fps = [cached[@"fps"] doubleValue];
    double bitrateKbps = [cached[@"videoBitrate"] doubleValue] / 1000.0;
    double audioBitrateKbps = [cached[@"audioBitrate"] doubleValue] / 1000.0;
    double avsyncMs = [cached[@"avsyncMs"] doubleValue];
    int64_t dropped = [cached[@"droppedFrames"] longLongValue];
    NSString *hwRaw = [cached[@"hwdec"] isKindOfClass:NSString.class] ? cached[@"hwdec"] : @"";
    NSString *hwdecLabel = (hwRaw.length && ![hwRaw isEqualToString:@"no"] && ![hwRaw isEqualToString:@"none"]) ? @"硬解" : @"软解";
    NSString *videoCodec = [cached[@"videoCodec"] isKindOfClass:NSString.class] ? cached[@"videoCodec"] : @"";
    NSString *audioCodec = [cached[@"audioCodec"] isKindOfClass:NSString.class] ? cached[@"audioCodec"] : @"";
    NSString *primaries = [cached[@"primaries"] isKindOfClass:NSString.class] ? cached[@"primaries"] : @"";
    NSString *gamma = [cached[@"gamma"] isKindOfClass:NSString.class] ? cached[@"gamma"] : @"";
    NSString *pixelFormat = [cached[@"pixelFormat"] isKindOfClass:NSString.class] ? cached[@"pixelFormat"] : @"";
    double speedBps = 0.0;
    [self.mpvLock lock];
    speedBps = self.pendingSpeedBytesPerSec;
    [self.mpvLock unlock];
    if (bitrateKbps <= 0.1 && speedBps > 0) bitrateKbps = (speedBps * 8.0) / 1000.0;
    double ahead = (isfinite(self.bufferedPosition) && isfinite(self.currentPosition)) ? MAX(0.0, self.bufferedPosition - self.currentPosition) : 0.0;
    NSString *hdrMode = [[NSUserDefaults standardUserDefaults] stringForKey:@"cctv.mpvHDRMode.v1"] ?: @"auto";
    return @{
        @"engine": @"MPV",
        @"width": @((NSInteger)llround(self.lastVideoSize.width)),
        @"height": @((NSInteger)llround(self.lastVideoSize.height)),
        @"fps": @(fps),
        @"bitrateKbps": @(bitrateKbps),
        @"audioBitrateKbps": @(audioBitrateKbps),
        @"hwdec": hwdecLabel,
        @"droppedFrames": @(dropped),
        @"bufferAhead": @(ahead),
        @"loading": @(self.loading),
        @"videoCodec": videoCodec,
        @"audioCodec": audioCodec,
        @"primaries": primaries,
        @"gamma": gamma,
        @"pixelFormat": pixelFormat,
        @"hdrMode": hdrMode,
        @"avsyncMs": @(avsyncMs)
    };
}

- (void)applyVideoGravity:(NSString *)gravity {
    NSString *gravityCopy = [gravity ?: AVLayerVideoGravityResizeAspect copy];
    [self.mpvLock lock];
    self.pendingGravity = gravityCopy;
    self.prepareGravitySnapshot = gravityCopy;
    [self.mpvLock unlock];
    if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        if (ctx) [strongSelf applyGravity:gravityCopy onHandle:ctx];
        [strongSelf.mpvLock unlock];
    }];
}

- (void)applyGravity:(NSString *)gravity onHandle:(mpv_handle *)ctx {
    if (!ctx) return;
    if ([gravity isEqualToString:AVLayerVideoGravityResizeAspectFill]) {
        [self mpvSetPropertyString:ctx name:"keepaspect" value:"yes" operation:@"applyGravity"];
        double panscan = 1.0;
        [self mpvSetProperty:ctx name:"panscan" format:MPV_FORMAT_DOUBLE value:&panscan operation:@"applyGravity"];
    } else if ([gravity isEqualToString:AVLayerVideoGravityResize]) {
        [self mpvSetPropertyString:ctx name:"keepaspect" value:"no" operation:@"applyGravity"];
        double panscan = 0.0;
        [self mpvSetProperty:ctx name:"panscan" format:MPV_FORMAT_DOUBLE value:&panscan operation:@"applyGravity"];
    } else {
        [self mpvSetPropertyString:ctx name:"keepaspect" value:"yes" operation:@"applyGravity"];
        double panscan = 0.0;
        [self mpvSetProperty:ctx name:"panscan" format:MPV_FORMAT_DOUBLE value:&panscan operation:@"applyGravity"];
    }
}

- (void)armFirstFrameWatchdog {
    // S2：只按剩余预算 arm 一次；暂停冻结后 start 按剩余重 arm，已有
    // 计时器/已报首帧/已报纯音频/已销毁/用户暂停态时是 no-op。
    if (self.firstFrameWatchdog || self.firstFrameNotified || self.audioOnlyNotified || self.destroyed || self.pausedByUser || self.videoDisabledForBackground) return;
    __weak typeof(self) weakSelf = self;
    self.firstFrameBudgetStarted = CACurrentMediaTime();
    self.firstFrameWatchdog = [NSTimer scheduledTimerWithTimeInterval:MAX(0.01, self.firstFrameRemaining)
                                                              repeats:NO
                                                                block:^(__unused NSTimer *timer) {
        [weakSelf handleFirstFrameTimeout];
    }];
    if (!self.onSlowStartup || self.liveStreamHint) return;
    // Use the same active-play budget as the hard deadline, including pauses.
    NSTimeInterval delay=MAX(0.01,7.0-(MediaPlaybackMPVFirstFrameTimeout-self.firstFrameRemaining));
    __weak NSTimer *armedTimer=self.firstFrameWatchdog;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        MediaPlaybackMPVAdapter *owner=weakSelf;
        if (!owner || !armedTimer.valid || owner.firstFrameWatchdog!=armedTimer ||
            owner.destroyed || owner.pausedByUser || owner.videoDisabledForBackground ||
            owner.firstFrameNotified || owner.audioOnlyNotified || owner.loadFirstCacheAt>0 ||
            owner.loadFirstVideoParamsAt>0 || owner.preparedNotified) return;
        void (^handler)(void)=owner.onSlowStartup;
        owner.onSlowStartup=nil;
        if(handler)handler();
    });
}

- (void)cancelFirstFrameWatchdog {
    [self.firstFrameWatchdog invalidate];
    self.firstFrameWatchdog = nil;
}

- (void)handleFirstFrameTimeout {
    if (self.destroyed || self.firstFrameNotified || self.audioOnlyNotified) return;
    [self handleFailureWithCode:-1008 message:@"MPV 全能内核首帧渲染超时"];
}

- (void)handleAudioOnlyOnMain {
    // S2：纯音频开始——时间在前进但始终无视频轨道。不是视频首帧：
    // videoFrameReady 保持 NO；视频随后出现仍可再报首帧。
    if (self.destroyed || self.firstFrameNotified || self.audioOnlyNotified) return;
    self.audioOnlyNotified = YES;
    self.loading = NO;
    [self cancelFirstFrameWatchdog];
    id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(cicadaAdapterDidStartAudioOnly:)]) {
        [d cicadaAdapterDidStartAudioOnly:self];
    }
}

- (void)maybeCompletePendingSeek {
    // S3：只有落点在目标 ±1.0 秒内（或 seek 已触发且目标超出尾帧被钳位到 duration 附近）才算完成；无关重启不完成本次请求。
    if (!self.pendingSeekCompletion) return;
    BOOL withinTarget = fabs(self.currentPosition - self.pendingSeekTarget) <= MediaPlaybackMPVSeekPositionTolerance;
    BOOL clampedAtEnd = (self.seekEventObserved && self.duration > 0 &&
                         self.pendingSeekTarget >= self.duration - MediaPlaybackMPVSeekPositionTolerance &&
                         self.currentPosition >= self.duration - 2.0);
    if (withinTarget || clampedAtEnd) {
        [self finishPendingSeek:YES];
    }
}

- (void)handleSeekTimeoutForID:(NSUInteger)seekID {
    if (self.destroyed || self.pendingSeekID != seekID) return;
    [self finishPendingSeek:NO];
}

// T20/S4：高频事件向主线程的合并派发——三个 helper 与旧分支内的
// runOnMain block 本体完全一致，只是调用点受 250ms 窗口节流；
// 终态/首帧/seek 完成/缓冲状态变化不走这里，始终即时派发。
- (void)dispatchPositionUpdate:(double)pos {
    [self runOnMain:^{
        if (self.destroyed || !isfinite(pos) || pos < 0) return;
        if (!self.hasInitialPosition) {
            self.initialPosition = pos;
            self.hasInitialPosition = YES;
        }
        self.currentPosition = pos;
        double elapsedFromStart = MAX(0.0, pos - self.initialPosition);
        // S2：time-pos 前进 ≠ 视频首帧——只有观测到视频
        // 轨道时才报首帧；无视频轨道且相对起始 PTS 前进超过 1.0 秒
        // 时报纯音频（免疫非零 PTS 直播流误判）。
        if (!self.firstFrameNotified && self.hasVideoTrack && pos > 0.05) {
            [self handleFirstFrameOnMain];
        } else if (!self.firstFrameNotified && !self.audioOnlyNotified && !self.hasVideoTrack && pos > MediaPlaybackMPVAudioOnlyPositionThreshold && elapsedFromStart > MediaPlaybackMPVAudioOnlyPositionThreshold) {
            [self handleAudioOnlyOnMain];
        }
        // S3：仅在收到 seek 事件后（或目标不在旧位置窗口内）由 time-pos 完成 seek。
        if (self.seekEventObserved) {
            [self maybeCompletePendingSeek];
        }
        id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(cicadaAdapter:didUpdatePosition:duration:)]) {
            [d cicadaAdapter:self didUpdatePosition:self.currentPosition duration:self.duration];
        }
    }];
}

- (void)dispatchDownloadSpeedUpdate:(double)bytesPerSec {
    [self runOnMain:^{
        if (self.destroyed || bytesPerSec < 0) return;
        id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(cicadaAdapter:didUpdateDownloadSpeed:)]) {
            [d cicadaAdapter:self didUpdateDownloadSpeed:bytesPerSec * 8.0];
        }
    }];
}

- (void)dispatchCacheTimeUpdate:(double)buf {
    [self runOnMain:^{
        if (self.destroyed || !isfinite(buf) || buf < 0) return;
        // S5：demuxer-cache-time 是缓存末尾包的绝对媒体
        // 时间戳（缓存结束点），不是"已缓冲时长"；上层
        // 用 bufferedPosition - currentPosition 算 ahead。
        self.bufferedPosition = buf;
    }];
}

- (void)flushPendingPositionImmediately {
    if (self.hasPendingPosition) {
        self.lastPositionDispatchAt = CACurrentMediaTime();
        double pos = self.pendingPosition;
        self.hasPendingPosition = NO;
        [self dispatchPositionUpdate:pos];
    }
}

// T20：事件循环每次 wake（wait_event 返回，含 0.25s 超时空转）都调
// 一次——把窗口内攒下的最新值刷到主线程。只由事件线程调用。
- (void)flushPendingCoalescedEventsIfDue {
    CFTimeInterval now = CACurrentMediaTime();
    if (self.hasPendingPosition && now - self.lastPositionDispatchAt >= MediaPlaybackMPVEventCoalesceInterval) {
        self.lastPositionDispatchAt = now;
        double pos = self.pendingPosition;
        self.hasPendingPosition = NO;
        [self dispatchPositionUpdate:pos];
    }
    if (self.hasPendingSpeed && now - self.lastSpeedDispatchAt >= MediaPlaybackMPVEventCoalesceInterval) {
        self.lastSpeedDispatchAt = now;
        double bytesPerSec = self.pendingSpeedBytesPerSec;
        self.hasPendingSpeed = NO;
        [self dispatchDownloadSpeedUpdate:bytesPerSec];
    }
    if (self.hasPendingCacheTime && now - self.lastCacheTimeDispatchAt >= MediaPlaybackMPVEventCoalesceInterval) {
        self.lastCacheTimeDispatchAt = now;
        double buf = self.pendingCacheTime;
        self.hasPendingCacheTime = NO;
        [self dispatchCacheTimeUpdate:buf];
    }
}

- (void)eventLoopMain:(NSValue *)handleValue {
    @autoreleasepool {
        mpv_handle *ctx = (mpv_handle *)handleValue.pointerValue;
        const CCTVMPVSymbolTable *syms = self.syms;
        if (!ctx || !syms) {
            host_mpv_lifecycle_note_event_thread_exited(_lifecycle);
            return;
        }
        // Never touch the handle if teardown already claimed it: the
        // destroy path waits for this exit note before terminate_destroy,
        // so leaving here without a wait_event call is always safe
        // (covers a thread that starts after destroy was requested).
        if (!host_mpv_lifecycle_command_allowed(_lifecycle)) {
            host_mpv_lifecycle_note_event_thread_exited(_lifecycle);
            return;
        }

        while (!self.destroyed) {
            // T20：每轮一个 autoreleasepool——旧外层 pool 覆盖整个长时
            // 循环，事件 payload 的临时对象攒到线程退出才释放。
            @autoreleasepool {
                cctv_mpv_event *ev = syms->wait_event(ctx, 0.25);
                // T20：每次 wake 都刷一次攒下的高频值（含超时空转），
                // 保证最新位置/速度/缓冲在 250ms 内到达主线程。
                [self flushPendingCoalescedEventsIfDue];
                if (!ev) continue;
                if (ev->event_id == MPV_EVENT_NONE) continue;
                if (ev->event_id == MPV_EVENT_SHUTDOWN) break;

            switch (ev->event_id) {
                case MPV_EVENT_START_FILE: {
                    if (self.loadStartFileAt <= 0) self.loadStartFileAt = CACurrentMediaTime();
                    break;
                }
                case MPV_EVENT_FILE_LOADED: {
                    if (self.loadFileLoadedAt <= 0) self.loadFileLoadedAt = CACurrentMediaTime();
                    // T20：文件加载完成即重建轨道缓存（命令队列上枚举）。
                    [self rebuildCachedTracksOnCommandQueue];
                    [self runOnMain:^{ [self handleFileLoadedOnMain]; }];
                    break;
                }
                case MPV_EVENT_SEEK: {
                    [self runOnMain:^{
                        if (!self.destroyed) self.seekEventObserved = YES;
                    }];
                    break;
                }
                case MPV_EVENT_PLAYBACK_RESTART: {
                    [self flushPendingPositionImmediately];
                    [self runOnMain:^{
                        // S2：重启只证明解码器恢复输出，不证明视频画面——只有
                        // 观测到视频轨道时才算视频首帧（纯音频流的重启不报）。
                        if (self.hasVideoTrack) [self handleFirstFrameOnMain];
                        // S3：重启经 maybeCompletePendingSeek 完成本次 seek 请求。
                        [self maybeCompletePendingSeek];
                    }];
                    break;
                }
                case MPV_EVENT_END_FILE: {
                    [self flushPendingPositionImmediately];
                    cctv_mpv_event_end_file *endInfo = (cctv_mpv_event_end_file *)ev->data;
                    int reason = endInfo ? endInfo->reason : MPV_END_FILE_REASON_EOF;
                    int errCode = endInfo ? endInfo->error : 0;
                    NSString *errMsg = (errCode < 0 && syms->error_string(errCode))
                        ? [NSString stringWithUTF8String:syms->error_string(errCode)]
                        : @"播放流异常中断";
                    [self runOnMain:^{
                        if (reason == MPV_END_FILE_REASON_EOF) {
                            if (!self.preparedNotified && !self.firstFrameNotified) {
                                [self handleFailureWithCode:-1009 message:@"媒体流为空或提前结束"];
                            } else {
                                [self handleCompletionOnMain];
                            }
                        } else if (reason == MPV_END_FILE_REASON_ERROR) {
                            if (self.loadFileLoadedAt <= 0 && errCode == MediaPlaybackMPVLoadingFailed) {
                                [self reportOpenFailureWithCode:errCode message:errMsg];
                            } else {
                                [self handleFailureWithCode:errCode message:errMsg];
                            }
                        }
                    }];
                    break;
                }
                case MPV_EVENT_PROPERTY_CHANGE: {
                    cctv_mpv_event_property *prop = (cctv_mpv_event_property *)ev->data;
                    if (!prop || !prop->data) break;
                    uint64_t tag = ev->reply_userdata;
                    if (tag == CCTVMPVReplyTimePos && prop->format == MPV_FORMAT_DOUBLE) {
                        double pos = *(double *)prop->data;
                        // T20：time-pos 可达每帧一次——主线程派发节流到
                        // 4Hz，窗口内只留最新值（flush 在每次 wake 时刷）。
                        CFTimeInterval now = CACurrentMediaTime();
                        if (now - self.lastPositionDispatchAt >= MediaPlaybackMPVEventCoalesceInterval) {
                            self.lastPositionDispatchAt = now;
                            self.hasPendingPosition = NO;
                            [self dispatchPositionUpdate:pos];
                        } else {
                            self.pendingPosition = pos;
                            self.hasPendingPosition = YES;
                        }
                    } else if (tag == CCTVMPVReplyDuration && prop->format == MPV_FORMAT_DOUBLE) {
                        double dur = *(double *)prop->data;
                        // T20：时长只在变化时转发（加载/切流时变一次，
                        // 旧实现每次事件都派发主线程）。
                        if (isfinite(dur) && dur >= 0 && (!self.hasForwardedDuration || dur != self.lastForwardedDuration)) {
                            self.hasForwardedDuration = YES;
                            self.lastForwardedDuration = dur;
                            [self runOnMain:^{
                                if (self.destroyed) return;
                                self.duration = dur;
                            }];
                        }
                    } else if (tag == CCTVMPVReplyCacheTime && prop->format == MPV_FORMAT_DOUBLE) {
                        double buf = *(double *)prop->data;
                        if (self.loadFirstCacheAt <= 0 && isfinite(buf) && buf > 0) self.loadFirstCacheAt = CACurrentMediaTime();
                        // T20：与 time-pos 同款 4Hz 合并。
                        CFTimeInterval now = CACurrentMediaTime();
                        if (now - self.lastCacheTimeDispatchAt >= MediaPlaybackMPVEventCoalesceInterval) {
                            self.lastCacheTimeDispatchAt = now;
                            self.hasPendingCacheTime = NO;
                            [self dispatchCacheTimeUpdate:buf];
                        } else {
                            self.pendingCacheTime = buf;
                            self.hasPendingCacheTime = YES;
                        }
                    } else if (tag == CCTVMPVReplyPausedForCache && prop->format == MPV_FORMAT_FLAG) {
                        BOOL isBuffering = (*(int *)prop->data) != 0;
                        [self runOnMain:^{
                            if (self.destroyed) return;
                            self.loading = isBuffering;
                            id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
                            if ([d respondsToSelector:@selector(cicadaAdapter:didUpdateLoading:progress:)]) {
                                [d cicadaAdapter:self didUpdateLoading:isBuffering progress:isBuffering ? 0.5f : 1.0f];
                            }
                        }];
                    } else if (tag == CCTVMPVReplyCacheSpeed && prop->format == MPV_FORMAT_INT64) {
                        int64_t bytesPerSec = *(int64_t *)prop->data;
                        if (self.loadFirstCacheAt <= 0 && bytesPerSec > 0) self.loadFirstCacheAt = CACurrentMediaTime();
                        // T20：网速回调与 time-pos 同款 4Hz 合并。
                        CFTimeInterval now = CACurrentMediaTime();
                        if (now - self.lastSpeedDispatchAt >= MediaPlaybackMPVEventCoalesceInterval) {
                            self.lastSpeedDispatchAt = now;
                            self.hasPendingSpeed = NO;
                            [self dispatchDownloadSpeedUpdate:(double)bytesPerSec];
                        } else {
                            self.pendingSpeedBytesPerSec = (double)bytesPerSec;
                            self.hasPendingSpeed = YES;
                        }
                    } else if (tag == CCTVMPVReplyVideoWidth && prop->format == MPV_FORMAT_INT64) {
                        int64_t w = *(int64_t *)prop->data;
                        [self runOnMain:^{
                            if (self.destroyed || w <= 0) return;
                            self.hasVideoTrack = YES;
                            self.lastVideoSize = CGSizeMake((CGFloat)w, self.lastVideoSize.height);
                            [self handleVideoGeometryUpdate];
                        }];
                    } else if (tag == CCTVMPVReplyVideoHeight && prop->format == MPV_FORMAT_INT64) {
                        int64_t h = *(int64_t *)prop->data;
                        [self runOnMain:^{
                            if (self.destroyed || h <= 0) return;
                            self.hasVideoTrack = YES;
                            self.lastVideoSize = CGSizeMake(self.lastVideoSize.width, (CGFloat)h);
                            [self handleVideoGeometryUpdate];
                        }];
                    } else if (tag == CCTVMPVReplyVideoRotate && prop->format == MPV_FORMAT_INT64) {
                        int64_t rot = *(int64_t *)prop->data;
                        [self runOnMain:^{
                            if (self.destroyed) return;
                            self.lastVideoRotation = (NSInteger)rot;
                            [self handleVideoGeometryUpdate];
                        }];
                    } else if (tag == CCTVMPVReplyVideoAspect && prop->format == MPV_FORMAT_DOUBLE) {
                        double asp = *(double *)prop->data;
                        [self runOnMain:^{
                            if (self.destroyed || !isfinite(asp) || asp <= 0) return;
                            self.lastVideoAspect = asp;
                        }];
                    } else if (tag == CCTVMPVReplyEOFReached && prop->format == MPV_FORMAT_FLAG) {
                        BOOL reached = (*(int *)prop->data) != 0;
                        if (reached) [self runOnMain:^{ [self handleCompletionOnMain]; }];
                    } else if (tag == CCTVMPVReplyTrackListCount && prop->format == MPV_FORMAT_INT64) {
                        // T20：轨道数变了——重建缓存（命令队列上枚举）。
                        [self rebuildCachedTracksOnCommandQueue];
                    }
                    break;
                }
                default:
                    break;
            }
            } // per-iteration pool (T20)
        }
    }
    // Every exit path signals the destroy handshake, so the teardown
    // wait can never observe a live consumer that already left.
    host_mpv_lifecycle_note_event_thread_exited(_lifecycle);
}

- (void)handleFileLoadedOnMain {
    if (self.destroyed || self.preparedNotified) return;
    self.preparedNotified = YES;
    self.loading = NO;
    if (self.wantStartAfterPrepare) {
        [self start];
    } else {
        self.state = MediaPlaybackCicadaAdapterStatePaused;
    }
    id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(cicadaAdapterDidPrepare:)]) {
        [d cicadaAdapterDidPrepare:self];
    }
}

- (void)handleFirstFrameOnMain {
    if (self.destroyed || self.firstFrameNotified) return;
    if([self.url.scheme.lowercaseString isEqual:@"rtsp"] && self.rtspTransport.length)
        [HostRTSPTransportCache() setObject:self.rtspTransport forKey:HostRTSPEndpoint(self.url)];
    self.firstFrameNotified = YES;
    if (self.loadFirstFrameAt <= 0) self.loadFirstFrameAt = CACurrentMediaTime();
    [self.metalView syncMetalDrawableMetrics];
    self.loading = NO;
    [self cancelFirstFrameWatchdog];
    if (self.wantStartAfterPrepare) self.state = MediaPlaybackCicadaAdapterStatePlaying;
    if ([HostPictureInPictureCoordinator autoPictureInPictureEnabled] && [self isPictureInPictureSupported] && !self.pipController) {
        [self ensurePiPDisplayLayerAndControllerOnMain];
    }
    [self syncPiPTimebase];
    [self.pipController invalidatePlaybackState];
    id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(cicadaAdapterDidShowFirstFrame:)]) {
        [d cicadaAdapterDidShowFirstFrame:self];
    }
}

- (void)handleCompletionOnMain {
    if (self.destroyed || self.completionNotified) return;
    self.completionNotified = YES;
    self.loading = NO;
    [self cancelFirstFrameWatchdog];
    [self finishPendingSeek:NO];
    self.state = MediaPlaybackCicadaAdapterStateCompleted;
    id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(cicadaAdapterDidComplete:)]) {
        [d cicadaAdapterDidComplete:self];
    }
}

- (NSInteger)lastErrorCode { return _lastErrorCode; }

- (NSDictionary<NSString *, id> *)playbackStatistics {
    // S5：只填引擎真实上报的值；引擎不暴露的键是字符串 @"unknown"，
    // 绝不伪造数字。键契约见 CCTVPlaybackEngineProtocol.h 的
    // playbackStatistics 注释。
    // bufferedPosition 是 demuxer-cache-time 的原值：缓存末尾包的绝对
    // 媒体时间戳（不是"已缓冲时长"）；bufferedAheadSeconds 是它与当前
    // 位置之差，下限钳到 0。
    id hwdec = @"unknown", videoBitrate = @"unknown", audioBitrate = @"unknown";
    id fps = @"unknown", droppedFrames = @"unknown", cacheSeconds = @"unknown";
    id videoCodec = @"unknown", audioCodec = @"unknown";
    // 主线程非阻塞读取最近一次后台命令队列刷新的快照并按需触发异步刷新，
    // 避免主线程 1.5s/2.0s 定时轮询在 loadfile/seek 期间被 commandQueue 阻塞；
    // 非主线程直接调用时走命令队列同步读取最新引擎属性。
    if (NSThread.isMainThread) {
        [self scheduleAsyncPlaybackStatsRefreshIfNeeded];
        NSDictionary<NSString *, id> *cached = nil;
        @synchronized(self) {
            cached = self.cachedMPVStats;
        }
        if (cached.count) {
            if (cached[@"hwdec"]) hwdec = cached[@"hwdec"];
            if (cached[@"videoBitrate"]) videoBitrate = cached[@"videoBitrate"];
            if (cached[@"audioBitrate"]) audioBitrate = cached[@"audioBitrate"];
            if (cached[@"fps"]) fps = cached[@"fps"];
            if (cached[@"droppedFrames"]) droppedFrames = cached[@"droppedFrames"];
            if (cached[@"cacheSeconds"]) cacheSeconds = cached[@"cacheSeconds"];
            if ([cached[@"videoCodec"] isKindOfClass:NSString.class] && [cached[@"videoCodec"] length]) videoCodec = cached[@"videoCodec"];
            if ([cached[@"audioCodec"] isKindOfClass:NSString.class] && [cached[@"audioCodec"] length]) audioCodec = cached[@"audioCodec"];
        }
    } else {
        BOOL handleLive = NO;
        if (host_mpv_lifecycle_command_allowed(_lifecycle)) {
            [self.mpvLock lock];
            handleLive = (self.mpvHandle != NULL);
            [self.mpvLock unlock];
        }
        if (handleLive) {
        __block id blockHwdec = @"unknown", blockVideoBitrate = @"unknown", blockAudioBitrate = @"unknown";
        __block id blockFps = @"unknown", blockDroppedFrames = @"unknown", blockCacheSeconds = @"unknown";
        [self runOnCommandQueueSync:^{
            if (!host_mpv_lifecycle_command_allowed(_lifecycle)) return;
            [self.mpvLock lock];
            mpv_handle *ctx = self.mpvHandle;
            const CCTVMPVSymbolTable *syms = self.syms;
            if (ctx && syms) {
                char *hw = syms->get_property_string(ctx, "hwdec-current");
                if (hw) { blockHwdec = [NSString stringWithUTF8String:hw] ?: @"unknown"; syms->free_mem(hw); }
                int64_t vbr = -1;
                if (syms->get_property(ctx, "video-bitrate", MPV_FORMAT_INT64, &vbr) >= 0 && vbr >= 0) blockVideoBitrate = @(vbr);
                int64_t abr = -1;
                if (syms->get_property(ctx, "audio-bitrate", MPV_FORMAT_INT64, &abr) >= 0 && abr >= 0) blockAudioBitrate = @(abr);
                double f = 0;
                if (syms->get_property(ctx, "estimated-vf-fps", MPV_FORMAT_DOUBLE, &f) >= 0 && f > 0) blockFps = @(f);
                int64_t drop = -1;
                if (syms->get_property(ctx, "decoder-frame-drop-count", MPV_FORMAT_INT64, &drop) >= 0 && drop >= 0) blockDroppedFrames = @(drop);
                double cache = 0;
                if (syms->get_property(ctx, "demuxer-cache-duration", MPV_FORMAT_DOUBLE, &cache) >= 0 && cache >= 0) blockCacheSeconds = @(cache);
            }
            [self.mpvLock unlock];
        }];
        hwdec = blockHwdec; videoBitrate = blockVideoBitrate; audioBitrate = blockAudioBitrate;
        fps = blockFps; droppedFrames = blockDroppedFrames; cacheSeconds = blockCacheSeconds;
        }
    }
    NSTimeInterval ahead = MAX(0, self.bufferedPosition - self.currentPosition);
    return @{@"engine": @"mpv",
             @"hwdec": hwdec,
             @"videoBitrate": videoBitrate,
             @"audioBitrate": audioBitrate,
             @"fps": fps,
             @"droppedFrames": droppedFrames,
             @"cacheSeconds": cacheSeconds,
             @"videoCodec": videoCodec,
             @"audioCodec": audioCodec,
             @"width": @((NSInteger)llround(self.lastVideoSize.width)),
             @"height": @((NSInteger)llround(self.lastVideoSize.height)),
             @"bufferedPosition": @(self.bufferedPosition),
             @"bufferedAheadSeconds": @(ahead),
             @"currentPosition": @(self.currentPosition),
             @"duration": @(self.duration),
             @"state": @(self.state),
             @"stallCount": @"unknown"};
}

- (void)handleFailureWithCode:(NSInteger)code message:(NSString *)message {
    [self handleFailureWithCode:code message:message httpStatus:0];
}

- (void)reportOpenFailureWithCode:(NSInteger)code message:(NSString *)message {
    NSURL *url = self.url;
    BOOL loopback = [@[@"127.0.0.1", @"localhost", @"::1"] containsObject:url.host.lowercaseString ?: @""];
    if (!loopback || ![url.scheme.lowercaseString isEqualToString:@"http"] || ![url.path hasPrefix:@"/media/"]) {
        [self handleFailureWithCode:code message:message];
        return;
    }

    [self cancelFirstFrameWatchdog];
    // Read the relay's observed status for this exact URL. This request is
    // answered locally before the relay opens or refreshes any upstream URL.
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                          cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                      timeoutInterval:1.0];
    request.HTTPMethod = @"HEAD";
    [request setValue:@"1" forHTTPHeaderField:@"X-CCTVHost-Relay-Status-Only"];
    NSString *token = self.headers[@"X-CCTVHost-Token"];
    if (token.length) [request setValue:token forHTTPHeaderField:@"X-CCTVHost-Token"];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForResource = 1.0;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration
                                                         delegate:[MediaPlaybackMPVRelayStatusDelegate new]
                                                    delegateQueue:nil];
    __weak typeof(self) weakSelf = self;
    [[session dataTaskWithRequest:request completionHandler:^(__unused NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (id)response : nil;
        NSInteger status = !error && http.statusCode == 204
            ? [[http valueForHTTPHeaderField:@"X-CCTVHost-Relay-Upstream-Status"] integerValue] : 0;
        [weakSelf handleFailureWithCode:code message:message httpStatus:(status == 401 || status == 403) ? status : 0];
    }] resume];
    [session finishTasksAndInvalidate];
}

- (void)handleFailureWithCode:(NSInteger)code message:(NSString *)message httpStatus:(NSInteger)httpStatus {
    [self runOnMain:^{
        if (self.destroyed) return;
        self.loading = NO;
        self.lastErrorCode = code;
        [self cancelFirstFrameWatchdog];
        [self finishPendingSeek:NO];
        self.state = MediaPlaybackCicadaAdapterStateFailed;
        NSMutableDictionary *details = [@{NSLocalizedDescriptionKey: message ?: @"MPV 播放失败"} mutableCopy];
        if (httpStatus) details[@"upstream_status"] = @(httpStatus);
        NSError *err = [NSError errorWithDomain:MediaPlaybackMPVAdapterErrorDomain code:code userInfo:details];
        id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(cicadaAdapter:didFailWithError:)]) {
            [d cicadaAdapter:self didFailWithError:err];
        }
    }];
}

- (void)handleVideoGeometryUpdate {
    if (self.loadFirstVideoParamsAt <= 0 && self.lastVideoSize.width > 0 && self.lastVideoSize.height > 0) self.loadFirstVideoParamsAt = CACurrentMediaTime();
    if (self.destroyed || self.lastVideoSize.width <= 0 || self.lastVideoSize.height <= 0) return;
    id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(cicadaAdapter:didUpdateVideoSize:rotation:)]) {
        [d cicadaAdapter:self didUpdateVideoSize:self.lastVideoSize rotation:self.lastVideoRotation];
    }
}

- (void)finishPendingSeek:(BOOL)finished {
    // S3：完成一次且只通知一次；成功才发 didSeek（与 Cicada adapter 的
    // finishPendingSeekWithFinished: 同款）。
    [self.seekTimeoutTimer invalidate];
    self.seekTimeoutTimer = nil;
    void (^cb)(BOOL) = self.pendingSeekCompletion;
    self.pendingSeekCompletion = nil;
    if (cb) cb(finished);
    [self syncPiPTimebase];
    [self.pipController invalidatePlaybackState];
    if (finished) {
        id<MediaPlaybackCicadaAdapterDelegate> d = self.delegate;
        if ([d respondsToSelector:@selector(cicadaAdapterDidSeek:)]) {
            [d cicadaAdapterDidSeek:self];
        }
    }
}

#pragma mark - AVSampleBufferDisplayLayer Picture-in-Picture Bridge (T24 / A5)

// T24/A5：基于 vo=libmpv + mpv_render_context (MPV_RENDER_API_TYPE_SW) 的纯 CPU 帧供给。
// 流程：libmpv 软件渲染 BGRA 帧 → CVPixelBuffer (CVPixelBufferPool) → CMSampleBuffer →
// AVSampleBufferDisplayLayer.enqueueSampleBuffer → AVPictureInPictureControllerContentSource。
// 帧率上限 30fps（仅在 mpv_render_context_update 报告新帧时渲染），音频继续走 ao=avfoundation。
// 后台安全：进入 PiP 时 vo 已切离 gpu-next/moltenvk，后台零 Metal GPU 命令缓冲区提交。
- (BOOL)isPictureInPictureSupported {
    if (self.destroyed || !self.hasVideoTrack) return NO;
    if (!AVPictureInPictureController.isPictureInPictureSupported) return NO;
    const CCTVMPVSymbolTable *syms = self.syms;
    return syms != NULL && syms->render_context_create != NULL && syms->render_context_render != NULL && syms->render_context_free != NULL;
}

- (BOOL)isPictureInPictureActive {
    return self.pipController.isPictureInPictureActive || self.pipStarting || self.pipStartRequested;
}

- (void)syncPiPTimebase {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf syncPiPTimebase]; });
        return;
    }
    AVSampleBufferDisplayLayer *layer = self.pipDisplayLayer;
    if (!layer) return;
    CMTimebaseRef tb = layer.controlTimebase;
    if (!tb) return;
    double pos = isfinite(self.currentPosition) && self.currentPosition > 0.0 ? self.currentPosition : 0.0;
    CMTimebaseSetTime(tb, CMTimeMakeWithSeconds(pos, 600));
    BOOL playing = (self.state == MediaPlaybackCicadaAdapterStatePlaying);
    double targetRate = playing ? (isfinite(self.rate) && self.rate > 0.0f ? (double)self.rate : 1.0) : 0.0;
    CMTimebaseSetRate(tb, targetRate);
}

- (void)ensurePiPDisplayLayerAndControllerOnMain {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf ensurePiPDisplayLayerAndControllerOnMain]; });
        return;
    }
    if (!self.pipDisplayLayer) {
        AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
        layer.frame = self.metalView.bounds;
        layer.videoGravity = AVLayerVideoGravityResizeAspect;
        layer.backgroundColor = UIColor.clearColor.CGColor;
        CMTimebaseRef tb = NULL;
        if (CMTimebaseCreateWithSourceClock(kCFAllocatorDefault, CMClockGetHostTimeClock(), &tb) == noErr && tb) {
            double pos = isfinite(self.currentPosition) && self.currentPosition > 0.0 ? self.currentPosition : 0.0;
            CMTimebaseSetTime(tb, CMTimeMakeWithSeconds(pos, 600));
            BOOL playing = (self.state == MediaPlaybackCicadaAdapterStatePlaying);
            CMTimebaseSetRate(tb, playing ? (isfinite(self.rate) && self.rate > 0.0f ? (double)self.rate : 1.0) : 0.0);
            layer.controlTimebase = tb;
            CFRelease(tb);
        }
        [self.metalView.layer addSublayer:layer];
        self.pipDisplayLayer = layer;
    }
    if (!self.pipController && self.pipDisplayLayer) {
        AVPictureInPictureControllerContentSource *source = [[AVPictureInPictureControllerContentSource alloc]
            initWithSampleBufferDisplayLayer:self.pipDisplayLayer
                            playbackDelegate:self];
        AVPictureInPictureController *pip = [[AVPictureInPictureController alloc] initWithContentSource:source];
        pip.delegate = self;
        if (@available(iOS 14.2, *)) {
            pip.canStartPictureInPictureAutomaticallyFromInline = [HostPictureInPictureCoordinator autoPictureInPictureEnabled];
        }
        self.pipController = pip;
    }
}

- (void)startPictureInPicture {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self startPictureInPicture]; });
        return;
    }
    if (![self isPictureInPictureSupported]) return;
    if (self.pipController.isPictureInPictureActive) return;

    [[HostAudioSessionCoordinator shared] activateMoviePlaybackSessionForOwner:@"mpv_pip" error:NULL];

    self.pipStartRequested = YES;
    self.pipFirstFrameEnqueued = NO;
    NSUInteger generation = ++self.pipStartGeneration;

    [self ensurePiPDisplayLayerAndControllerOnMain];
    if (!self.pipRenderQueue) {
        self.pipRenderQueue = dispatch_queue_create("com.cctvhost.mpv.pip.render", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(self.pipRenderQueue, kMediaPlaybackMPVPiPRenderQueueKey, (void *)kMediaPlaybackMPVPiPRenderQueueKey, NULL);
    }
    [self activateSoftwareRenderContextForPiPWithGeneration:generation triggerManualStart:YES];
}

- (void)activateSoftwareRenderContextForPiPWithGeneration:(NSUInteger)generation triggerManualStart:(BOOL)triggerManualStart {
    if (!self.pipRenderQueue) {
        self.pipRenderQueue = dispatch_queue_create("com.cctvhost.mpv.pip.render", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(self.pipRenderQueue, kMediaPlaybackMPVPiPRenderQueueKey, (void *)kMediaPlaybackMPVPiPRenderQueueKey, NULL);
    }
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.destroyed || !host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) return;
        [strongSelf.mpvLock lock];
        mpv_handle *ctx = strongSelf.mpvHandle;
        const CCTVMPVSymbolTable *syms = strongSelf.syms;
        mpv_render_context *renderCtx = NULL;
        if (ctx && syms && syms->render_context_create && !strongSelf.pipRenderContext) {
            char *curHwdec = syms->get_property_string(ctx, "hwdec");
            if (curHwdec) {
                strongSelf.savedHwdecBeforePiP = [NSString stringWithUTF8String:curHwdec];
                syms->free_mem(curHwdec);
            }
            char *curVid = syms->get_property_string(ctx, "vid");
            if (curVid) {
                strongSelf.savedVidBeforePiP = [NSString stringWithUTF8String:curVid];
                syms->free_mem(curVid);
            }
            // 先创建 mpv_render_context（MPV_RENDER_API_TYPE_SW），再将 vo 切换为 libmpv，
            // 否则 vo_libmpv 在缺少 render_context 时会初始化失败并关闭视频轨道。
            cctv_mpv_render_param params[] = {
                { CCTV_MPV_RENDER_PARAM_API_TYPE, (void *)"sw" },
                { CCTV_MPV_RENDER_PARAM_INVALID, NULL }
            };
            int createRC = syms->render_context_create(&renderCtx, ctx, params);
            if (createRC == 0 && renderCtx != NULL) {
                strongSelf.pipRenderContext = renderCtx;
                strongSelf.pipUsingSoftwareRenderContext = YES;
                strongSelf.pipFirstFramePending = YES;
                if ([strongSelf.savedHwdecBeforePiP isEqualToString:@"videotoolbox"] ||
                    [strongSelf.savedHwdecBeforePiP isEqualToString:@"auto"] ||
                    [strongSelf.savedHwdecBeforePiP isEqualToString:@"auto-safe"]) {
                    [strongSelf mpvSetPropertyString:ctx name:"hwdec" value:"videotoolbox-copy" operation:@"pipStartHWCopy"];
                }
                // 切离 gpu-next/moltenvk 到 libmpv，确保 PiP 期间（含后台）零 Metal GPU 提交。
                [strongSelf mpvSetPropertyString:ctx name:"vo" value:"libmpv" operation:@"pipStartSW"];
                if (!strongSelf.savedVidBeforePiP.length || [strongSelf.savedVidBeforePiP isEqualToString:@"no"]) {
                    [strongSelf mpvSetPropertyString:ctx name:"vid" value:"auto" operation:@"pipStartVidAuto"];
                }
                if (strongSelf.state != MediaPlaybackCicadaAdapterStatePlaying) {
                    const char *seekArgs[] = {"seek", "0", "relative+exact", NULL};
                    [strongSelf mpvRunCommand:ctx args:seekArgs recordFailureAs:@"pipStartRefreshFrame"];
                }
            }
        }
        BOOL readyForPiP = (strongSelf.pipRenderContext != NULL && strongSelf.pipUsingSoftwareRenderContext);
        [strongSelf.mpvLock unlock];

        dispatch_async(dispatch_get_main_queue(), ^{
            MediaPlaybackMPVAdapter *owner = weakSelf;
            if (!owner || owner.destroyed) return;
            if (triggerManualStart && owner.pipStartGeneration != generation) return;
            if (!readyForPiP) {
                [owner handlePiPStartFailureWithReason:@"sw_render_context_create_failed"];
                return;
            }
            [owner ensurePiPDisplayLayerAndControllerOnMain];
            [owner syncPiPTimebase];
            [owner startPiPFramePump];
            if (triggerManualStart) {
                [owner attemptStartPiPIfReadyForGeneration:generation deadline:(CACurrentMediaTime() + 2.5)];
            }
        });
    }];
}

- (void)attemptStartPiPIfReadyForGeneration:(NSUInteger)generation deadline:(CFTimeInterval)deadline {
    if (!NSThread.isMainThread) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf attemptStartPiPIfReadyForGeneration:generation deadline:deadline]; });
        return;
    }
    if (self.destroyed || generation != self.pipStartGeneration || !self.pipStartRequested || self.pipController.isPictureInPictureActive) {
        return;
    }
    if (self.pipFirstFrameEnqueued && self.pipController.isPictureInPicturePossible) {
        self.pipStarting = YES;
        self.pipStartRequested = NO;
        [self syncPiPTimebase];
        [self.pipController invalidatePlaybackState];
        [self.pipController startPictureInPicture];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MediaPlaybackMPVAdapter *owner = weakSelf;
            if (owner && owner.pipStartGeneration == generation && owner.pipStarting && !owner.pipController.isPictureInPictureActive) {
                [owner handlePiPStartFailureWithReason:@"system_pip_start_stalled"];
            }
        });
        return;
    }
    if (CACurrentMediaTime() >= deadline) {
        [self handlePiPStartFailureWithReason:(self.pipFirstFrameEnqueued ? @"pip_not_possible_timeout" : @"sw_first_frame_timeout")];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MediaPlaybackMPVAdapter *owner = weakSelf;
        if (!owner) return;
        [owner attemptStartPiPIfReadyForGeneration:generation deadline:deadline];
    });
}

- (void)handlePiPStartFailureWithReason:(NSString *)reason {
    [RuntimeDiagnostics.shared recordEvent:@"mpv_pip_failed" category:@"playback" fields:@{@"reason": reason ?: @"unknown"}];
    self.pipStartRequested = NO;
    self.pipStarting = NO;
    self.pipFirstFrameEnqueued = NO;
    [self teardownPictureInPictureResourcesRestoringMetal:YES];
    [self runOnMain:^{
        [NSNotificationCenter.defaultCenter postNotificationName:HostEnginePictureInPictureDidStopNotification
                                                        object:self
                                                      userInfo:@{@"failed": @YES, @"reason": reason ?: @"unknown"}];
    }];
}

- (void)stopPictureInPicture {
    if (self.pipController.isPictureInPictureActive) {
        [self.pipController stopPictureInPicture];
    } else if (self.pipUsingSoftwareRenderContext || self.pipStartRequested || self.pipStarting) {
        [self teardownPictureInPictureResourcesRestoringMetal:YES];
    }
}

- (void)startPiPFramePump {
    if (self.pipFrameTimer || !self.pipRenderQueue) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.pipRenderQueue);
    // 上限 30fps（33.3ms 间隔），避免在后台消耗过高 CPU。
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(NSEC_PER_SEC / 30), 4 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf pumpSinglePiPFrameOnRenderQueue];
    });
    self.pipFrameTimer = timer;
    dispatch_resume(timer);
}

- (void)pumpSinglePiPFrameOnRenderQueue {
    if (self.destroyed || !self.pipUsingSoftwareRenderContext) return;
    AVSampleBufferDisplayLayer *layer = self.pipDisplayLayer;
    if (!layer || !layer.isReadyForMoreMediaData) return;

    BOOL powerSave = self.pipBackgroundPowerSaving;
    self.pipFrameTickCount++;
    if (powerSave && !self.pipFirstFramePending && (self.pipFrameTickCount % 4 == 0)) {
        return;
    }

    [self.mpvLock lock];
    mpv_render_context *renderCtx = self.pipRenderContext;
    const CCTVMPVSymbolTable *syms = self.syms;
    CGSize srcSize = self.lastVideoSize;
    [self.mpvLock unlock];

    // Teardown drains pipRenderQueue synchronously before calling render_context_free,
    // so invoking render_context_update/render here without mpvLock avoids deadlock.
    if (!renderCtx || !syms || !syms->render_context_render) return;
    if (syms->render_context_update) {
        uint64_t flags = syms->render_context_update(renderCtx);
        if ((flags & CCTV_MPV_RENDER_UPDATE_FRAME) == 0) return;
    }

    int maxW = powerSave ? 854 : 1280;
    int maxH = powerSave ? 480 : 720;
    int targetW = (int)llround(srcSize.width > 0 ? srcSize.width : 640);
    int targetH = (int)llround(srcSize.height > 0 ? srcSize.height : 360);
    if (targetW > maxW) {
        targetH = (int)llround((double)targetH * ((double)maxW / (double)targetW));
        targetW = maxW;
    }
    if (targetH > maxH) {
        targetW = (int)llround((double)targetW * ((double)maxH / (double)targetH));
        targetH = maxH;
    }
    targetW = MAX(64, (targetW & ~1));
    targetH = MAX(64, (targetH & ~1));

    if (!self.pipPixelBufferPool || self.pipPoolWidth != targetW || self.pipPoolHeight != targetH) {
        if (self.pipPixelBufferPool) {
            CVPixelBufferPoolRelease(self.pipPixelBufferPool);
            self.pipPixelBufferPool = NULL;
        }
        NSDictionary *attrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(targetW),
            (id)kCVPixelBufferHeightKey: @(targetH),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        CVPixelBufferPoolRef pool = NULL;
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &pool) == kCVReturnSuccess) {
            self.pipPixelBufferPool = pool;
            self.pipPoolWidth = targetW;
            self.pipPoolHeight = targetH;
        }
    }
    if (!self.pipPixelBufferPool) return;

    CVPixelBufferRef pixelBuffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, self.pipPixelBufferPool, &pixelBuffer) != kCVReturnSuccess || !pixelBuffer) {
        return;
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, 0);
    void *baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t stride = CVPixelBufferGetBytesPerRow(pixelBuffer);
    int swSize[2] = { targetW, targetH };
    int noBlock = 0;
    cctv_mpv_render_param renderParams[] = {
        { CCTV_MPV_RENDER_PARAM_SW_SIZE, swSize },
        { CCTV_MPV_RENDER_PARAM_SW_FORMAT, (void *)"bgr0" },
        { CCTV_MPV_RENDER_PARAM_SW_STRIDE, &stride },
        { CCTV_MPV_RENDER_PARAM_SW_POINTER, baseAddr },
        { CCTV_MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &noBlock },
        { CCTV_MPV_RENDER_PARAM_INVALID, NULL }
    };
    int rc = syms->render_context_render(renderCtx, renderParams);
    if (rc >= 0 && baseAddr) {
        for (int y = 0; y < targetH; y++) {
            uint32_t *row = (uint32_t *)((uint8_t *)baseAddr + (size_t)y * stride);
            for (int x = 0; x < targetW; x++) {
                row[x] |= 0xFF000000u;
            }
        }
    }
    [self.mpvLock lock];
    self.pipFirstFramePending = NO;
    [self.mpvLock unlock];
    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

    if (rc < 0) {
        CVPixelBufferRelease(pixelBuffer);
        return;
    }

    CMVideoFormatDescriptionRef formatDesc = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, pixelBuffer, &formatDesc) != noErr || !formatDesc) {
        CVPixelBufferRelease(pixelBuffer);
        return;
    }
    CMSampleTimingInfo timing = kCMTimingInfoInvalid;
    timing.duration = CMTimeMake(1, 30);
    timing.presentationTimeStamp = layer.controlTimebase ? CMTimebaseGetTime(layer.controlTimebase) : CMTimeMakeWithSeconds(MAX(0.0, self.currentPosition), 600);
    CMSampleBufferRef sampleBuffer = NULL;
    OSStatus sbStatus = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, pixelBuffer, formatDesc, &timing, &sampleBuffer);
    CFRelease(formatDesc);
    CVPixelBufferRelease(pixelBuffer);
    if (sbStatus != noErr || !sampleBuffer) return;

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }

    if (layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [layer flush];
    }
    [layer enqueueSampleBuffer:sampleBuffer];
    CFRelease(sampleBuffer);

    if (!self.pipFirstFrameEnqueued) {
        self.pipFirstFrameEnqueued = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            MediaPlaybackMPVAdapter *owner = weakSelf;
            if (owner && owner.pipStartRequested) {
                [owner attemptStartPiPIfReadyForGeneration:owner.pipStartGeneration deadline:(CACurrentMediaTime() + 2.0)];
            }
        });
    }
}

- (void)teardownPictureInPictureResourcesRestoringMetal:(BOOL)restoreMetal {
    dispatch_source_t timer = self.pipFrameTimer;
    self.pipFrameTimer = NULL;
    if (timer) dispatch_source_cancel(timer);

    [self.mpvLock lock];
    mpv_render_context *renderCtx = self.pipRenderContext;
    self.pipRenderContext = NULL;
    self.pipStartGeneration++;
    self.pipStartRequested = NO;
    self.pipStarting = NO;
    self.pipFirstFrameEnqueued = NO;
    self.pipUsingSoftwareRenderContext = NO;
    self.pipFirstFramePending = NO;
    NSString *savedHwdec = self.savedHwdecBeforePiP;
    self.savedHwdecBeforePiP = nil;
    NSString *savedVid = self.savedVidBeforePiP;
    self.savedVidBeforePiP = nil;
    const CCTVMPVSymbolTable *syms = self.syms;
    mpv_handle *ctx = self.mpvHandle;
    [self.mpvLock unlock];

    // F6d：排空已在途的帧泵回调后再释放 render context 与 pixel buffer pool，消除竞态。
    dispatch_queue_t renderQueue = self.pipRenderQueue;
    if (renderQueue && dispatch_get_specific(kMediaPlaybackMPVPiPRenderQueueKey) == NULL) {
        dispatch_sync(renderQueue, ^{});
    }

    if (self.pipPixelBufferPool) {
        CVPixelBufferPoolRelease(self.pipPixelBufferPool);
        self.pipPixelBufferPool = NULL;
        self.pipPoolWidth = 0;
        self.pipPoolHeight = 0;
    }
    AVSampleBufferDisplayLayer *layer = self.pipDisplayLayer;
    self.pipDisplayLayer = nil;
    self.pipController = nil;
    if (layer) {
        dispatch_block_t cleanLayer = ^{
            [layer flushAndRemoveImage];
            [layer removeFromSuperlayer];
        };
        if (NSThread.isMainThread) cleanLayer(); else dispatch_async(dispatch_get_main_queue(), cleanLayer);
    }

    if (ctx && syms && !self.destroyed && host_mpv_lifecycle_command_allowed(_lifecycle)) {
        __block BOOL inBackground = NO;
        if (NSThread.isMainThread) {
            inBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
        } else {
            dispatch_sync(dispatch_get_main_queue(), ^{
                inBackground = (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
            });
        }
        if (inBackground) {
            self.videoDisabledForBackground = YES;
            self.videoOutputNullForBackground = YES;
        }
        dispatch_group_t teardownGroup = self.pipRenderTeardownGroup;
        if (!teardownGroup) {
            teardownGroup = dispatch_group_create();
            self.pipRenderTeardownGroup = teardownGroup;
        }
        if (renderCtx) dispatch_group_enter(teardownGroup);
        __weak typeof(self) weakSelf = self;
        [self runOnCommandQueue:^{
            MediaPlaybackMPVAdapter *strongSelf = weakSelf;
            if (strongSelf && !strongSelf.destroyed && host_mpv_lifecycle_command_allowed(strongSelf->_lifecycle)) {
                [strongSelf.mpvLock lock];
                mpv_handle *h = strongSelf.mpvHandle;
                if (h) {
                    // 先把 vo 切离 libmpv，再调用 render_context_free，避免 libmpv 丢弃视频轨道。
                    if (restoreMetal && !inBackground) {
                        if (savedHwdec.length) {
                            [strongSelf mpvSetPropertyString:h name:"hwdec" value:savedHwdec.UTF8String operation:@"pipStopRestoreHW"];
                        }
                        if (strongSelf.metalLayer) {
                            int64_t wid = (int64_t)(uintptr_t)(__bridge void *)strongSelf.metalLayer;
                            [strongSelf mpvSetProperty:h name:"wid" format:MPV_FORMAT_INT64 value:&wid operation:@"pipStopRestoreWID"];
                        }
                        [strongSelf mpvSetPropertyString:h name:"vo" value:"gpu-next" operation:@"pipStopRestoreMetal"];
                        NSString *restoreVid = (savedVid.length && ![savedVid isEqualToString:@"no"]) ? savedVid : @"auto";
                        [strongSelf mpvSetPropertyString:h name:"vid" value:restoreVid.UTF8String operation:@"pipStopRestoreVid"];
                    } else {
                        if (inBackground) {
                            strongSelf.videoDisabledForBackground = YES;
                            strongSelf.videoOutputNullForBackground = YES;
                            [strongSelf mpvSetPropertyString:h name:"vid" value:"no" operation:@"pipStopBackgroundGuard"];
                        }
                        [strongSelf mpvSetPropertyString:h name:"vo" value:"null" operation:@"pipStopNullVO"];
                        if (savedHwdec.length) {
                            [strongSelf mpvSetPropertyString:h name:"hwdec" value:savedHwdec.UTF8String operation:@"pipStopRestoreHW"];
                        }
                    }
                }
                [strongSelf.mpvLock unlock];
                if (renderCtx && syms->render_context_free) {
                    syms->render_context_free(renderCtx);
                }
                if (restoreMetal && !inBackground) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        MediaPlaybackMPVAdapter *owner = weakSelf;
                        if (!owner || owner.destroyed) return;
                        [owner.metalView syncMetalDrawableMetrics];
                        [owner syncRenderSurfaceGeometry];
                    });
                }
            } else if (renderCtx && syms->render_context_free) {
                syms->render_context_free(renderCtx);
            }
            if (renderCtx) dispatch_group_leave(teardownGroup);
        }];
    } else if (renderCtx && syms && syms->render_context_free) {
        syms->render_context_free(renderCtx);
    }
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    self.pipStarting = YES;
    if (!self.pipUsingSoftwareRenderContext) {
        [self activateSoftwareRenderContextForPiPWithGeneration:++self.pipStartGeneration triggerManualStart:NO];
    }
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    self.pipStarting = NO;
    self.pipStartRequested = NO;
    [self syncPiPTimebase];
    [self.pipController invalidatePlaybackState];
    [self runOnMain:^{
        [NSNotificationCenter.defaultCenter postNotificationName:HostEnginePictureInPictureDidStartNotification object:self];
    }];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    self.pipStarting = NO;
    self.pipStartRequested = NO;
    [self teardownPictureInPictureResourcesRestoringMetal:YES];
    [self runOnMain:^{
        [NSNotificationCenter.defaultCenter postNotificationName:HostEnginePictureInPictureDidStopNotification object:self];
    }];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    (void)pictureInPictureController;
    [self handlePiPStartFailureWithReason:(error.localizedDescription ?: @"pip_start_error")];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController setPlaying:(BOOL)playing {
    (void)pictureInPictureController;
    if (playing) [self start];
    else [self pause];
}

- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    if (self.liveStreamHint || self.duration <= 0) {
        return CMTimeRangeMake(kCMTimeNegativeInfinity, kCMTimePositiveInfinity);
    }
    return CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(self.duration, 600));
}

- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)pictureInPictureController {
    (void)pictureInPictureController;
    return self.state != MediaPlaybackCicadaAdapterStatePlaying;
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController didTransitionToRenderSize:(CMVideoDimensions)newRenderSize {
    (void)pictureInPictureController;
    (void)newRenderSize;
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController skipByInterval:(CMTime)skipInterval completionHandler:(void (^)(void))completionHandler {
    (void)pictureInPictureController;
    NSTimeInterval delta = CMTimeGetSeconds(skipInterval);
    NSTimeInterval target = MAX(0.0, self.currentPosition + (isfinite(delta) ? delta : 0.0));
    [self seekToTime:target completion:^(__unused BOOL finished) {
        if (completionHandler) completionHandler();
    }];
}

#pragma mark - Wave 1 Advanced Audio / Video / Chapter / Loop / Capture Controls

- (void)applyAudioFiltersOnHandle:(mpv_handle *)ctx {
    if (!ctx) return;
    NSMutableArray<NSString *> *filters = [NSMutableArray array];
    if (self.audioNormalizeEnabled) [filters addObject:@"dynaudnorm=f=150:g=15"];
    NSString *af = [filters componentsJoinedByString:@","];
    [self mpvSetPropertyString:ctx name:"af" value:af.UTF8String operation:@"applyAudioFilters"];
}

- (void)applyVideoFiltersOnHandle:(mpv_handle *)ctx {
    if (!ctx) return;
    NSMutableArray<NSString *> *filters = [NSMutableArray array];
    if (self.mirrorHorizontal) [filters addObject:@"hflip"];
    if (self.mirrorVertical) [filters addObject:@"vflip"];
    NSString *vf = [filters componentsJoinedByString:@","];
    [self mpvSetPropertyString:ctx name:"vf" value:vf.UTF8String operation:@"applyVideoFilters"];
}

- (void)setAudioDelay:(double)delay {
    double clamped = isfinite(delay) ? MIN(10.0, MAX(-10.0, delay)) : 0.0;
    _audioDelay = clamped;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) { double v = clamped; [s mpvSetProperty:s.mpvHandle name:"audio-delay" format:MPV_FORMAT_DOUBLE value:&v operation:@"setAudioDelay"]; }
        [s.mpvLock unlock];
    }];
}

- (void)setVolumeGain:(double)gain {
    double clamped = isfinite(gain) ? MIN(250.0, MAX(0.0, gain)) : 100.0;
    _volumeGain = clamped;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) { double v = clamped; [s mpvSetProperty:s.mpvHandle name:"volume" format:MPV_FORMAT_DOUBLE value:&v operation:@"setVolumeGain"]; }
        [s.mpvLock unlock];
    }];
}

- (void)setAudioNormalizeEnabled:(BOOL)enabled {
    _audioNormalizeEnabled = enabled;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        [s applyAudioFiltersOnHandle:s.mpvHandle];
        [s.mpvLock unlock];
    }];
}

- (void)setAudioChannelsMode:(NSString *)mode {
    NSString *clean = [@[@"auto", @"stereo", @"mono"] containsObject:mode] ? mode : @"auto";
    _audioChannelsMode = [clean copy];
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"audio-channels" value:clean.UTF8String operation:@"setAudioChannels"];
        [s.mpvLock unlock];
    }];
}

- (void)setPitchCorrectionEnabled:(BOOL)enabled {
    _pitchCorrectionEnabled = enabled;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"audio-pitch-correction" value:(enabled ? "yes" : "no") operation:@"setPitchCorrection"];
        [s.mpvLock unlock];
    }];
}

- (void)setVideoAspectOverride:(nullable NSString *)aspect {
    NSString *clean = aspect.length ? aspect : @"auto";
    _videoAspectOverride = [clean copy];
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) {
            const char *val = [clean isEqualToString:@"auto"] ? "-1" : clean.UTF8String;
            [s mpvSetPropertyString:s.mpvHandle name:"video-aspect-override" value:val operation:@"setVideoAspect"];
        }
        [s.mpvLock unlock];
    }];
}

- (void)setVideoZoom:(double)zoom {
    double clamped = isfinite(zoom) ? MIN(2.0, MAX(-1.0, zoom)) : 0.0;
    _videoZoom = clamped;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) { double v = clamped; [s mpvSetProperty:s.mpvHandle name:"video-zoom" format:MPV_FORMAT_DOUBLE value:&v operation:@"setVideoZoom"]; }
        [s.mpvLock unlock];
    }];
}

- (void)setVideoRotate:(NSInteger)degrees {
    NSInteger normalized = ((degrees % 360) + 360) % 360;
    _videoRotate = normalized;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) { int64_t v = normalized; [s mpvSetProperty:s.mpvHandle name:"video-rotate" format:MPV_FORMAT_INT64 value:&v operation:@"setVideoRotate"]; }
        [s.mpvLock unlock];
    }];
}

- (void)setMirrorHorizontal:(BOOL)mirrorH vertical:(BOOL)mirrorV {
    _mirrorHorizontal = mirrorH;
    _mirrorVertical = mirrorV;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        [s applyVideoFiltersOnHandle:s.mpvHandle];
        [s.mpvLock unlock];
    }];
}

- (void)setDeinterlaceMode:(NSString *)mode {
    NSString *clean = [@[@"auto", @"yes", @"no"] containsObject:mode] ? mode : @"auto";
    _deinterlaceMode = [clean copy];
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"deinterlace" value:clean.UTF8String operation:@"setDeinterlace"];
        [s.mpvLock unlock];
    }];
}

- (void)setVideoEqualizerBrightness:(double)brightness contrast:(double)contrast saturation:(double)saturation gamma:(double)gamma {
    double b = isfinite(brightness) ? MIN(100.0, MAX(-100.0, brightness)) : 0.0;
    double c = isfinite(contrast) ? MIN(100.0, MAX(-100.0, contrast)) : 0.0;
    double sat = isfinite(saturation) ? MIN(100.0, MAX(-100.0, saturation)) : 0.0;
    double g = isfinite(gamma) ? MIN(100.0, MAX(-100.0, gamma)) : 0.0;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) {
            double vb = b, vc = c, vs = sat, vg = g;
            [s mpvSetProperty:s.mpvHandle name:"brightness" format:MPV_FORMAT_DOUBLE value:&vb operation:@"setEqBrightness"];
            [s mpvSetProperty:s.mpvHandle name:"contrast" format:MPV_FORMAT_DOUBLE value:&vc operation:@"setEqContrast"];
            [s mpvSetProperty:s.mpvHandle name:"saturation" format:MPV_FORMAT_DOUBLE value:&vs operation:@"setEqSaturation"];
            [s mpvSetProperty:s.mpvHandle name:"gamma" format:MPV_FORMAT_DOUBLE value:&vg operation:@"setEqGamma"];
        }
        [s.mpvLock unlock];
    }];
}

- (void)setDebandEnabled:(BOOL)enabled {
    _debandEnabled = enabled;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"deband" value:(enabled ? "yes" : "no") operation:@"setDeband"];
        [s.mpvLock unlock];
    }];
}

- (NSArray<NSDictionary *> *)availableChapters {
    if (self.destroyed || !self.handlePublished) return @[];
    __block NSArray<NSDictionary *> *chapters = @[];
    [self runOnCommandQueueSync:^{
        if (self.destroyed || !host_mpv_lifecycle_command_allowed(self->_lifecycle)) return;
        [self.mpvLock lock];
        mpv_handle *ctx = self.mpvHandle;
        const CCTVMPVSymbolTable *syms = self.syms;
        if (ctx && syms) {
            int64_t count = 0;
            syms->get_property(ctx, "chapter-list/count", MPV_FORMAT_INT64, &count);
            NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
            for (int64_t i = 0; i < count && i < 200; i++) {
                NSString *prefix = [NSString stringWithFormat:@"chapter-list/%lld", i];
                char *rawTitle = syms->get_property_string(ctx, [prefix stringByAppendingString:@"/title"].UTF8String);
                NSString *title = rawTitle ? [NSString stringWithUTF8String:rawTitle] : [NSString stringWithFormat:@"章节 %lld", i + 1];
                if (rawTitle) syms->free_mem(rawTitle);
                double t = 0.0;
                syms->get_property(ctx, [prefix stringByAppendingString:@"/time"].UTF8String, MPV_FORMAT_DOUBLE, &t);
                [list addObject:@{@"index": @(i), @"title": title ?: @"", @"time": @(isfinite(t) ? MAX(0.0, t) : 0.0)}];
            }
            chapters = list.copy;
            self.cachedChapters = chapters;
        }
        [self.mpvLock unlock];
    }];
    return chapters;
}

- (void)selectChapterAtIndex:(NSInteger)index {
    if (index < 0 || self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) { int64_t v = index; [s mpvSetProperty:s.mpvHandle name:"chapter" format:MPV_FORMAT_INT64 value:&v operation:@"selectChapter"]; }
        [s.mpvLock unlock];
    }];
}

- (void)setABLoopA:(NSTimeInterval)seconds {
    _abLoopA = (isfinite(seconds) && seconds >= 0) ? seconds : -1.0;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    NSString *val = _abLoopA >= 0 ? [NSString stringWithFormat:@"%.3f", _abLoopA] : @"no";
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"ab-loop-a" value:val.UTF8String operation:@"setABLoopA"];
        [s.mpvLock unlock];
    }];
}

- (void)setABLoopB:(NSTimeInterval)seconds {
    _abLoopB = (isfinite(seconds) && seconds >= 0) ? seconds : -1.0;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    NSString *val = _abLoopB >= 0 ? [NSString stringWithFormat:@"%.3f", _abLoopB] : @"no";
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"ab-loop-b" value:val.UTF8String operation:@"setABLoopB"];
        [s.mpvLock unlock];
    }];
}

- (void)clearABLoop {
    [self setABLoopA:-1.0];
    [self setABLoopB:-1.0];
}

- (BOOL)selectSecondarySubtitleTrackWithIndex:(NSInteger)index {
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return NO;
    NSString *val = index >= 0 ? [NSString stringWithFormat:@"%ld", (long)(index >= 10000 ? index - 10000 : index)] : @"no";
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"secondary-sid" value:val.UTF8String operation:@"selectSecondarySub"];
        [s.mpvLock unlock];
    }];
    return YES;
}

- (void)seekToTime:(NSTimeInterval)time exact:(BOOL)exact completion:(nullable void (^)(BOOL finished))completion {
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle) || !isfinite(time)) {
        if (completion) completion(NO);
        return;
    }
    NSTimeInterval target = MAX(0.0, time);
    if (exact) {
        [self seekToTime:target completion:completion];
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        int rc = -1;
        if (s && host_mpv_lifecycle_command_allowed(s->_lifecycle)) {
            [s.mpvLock lock];
            if (s.mpvHandle && s.syms) {
                NSString *tStr = [NSString stringWithFormat:@"%.2f", target];
                const char *cmd[] = {"seek", tStr.UTF8String, "absolute+keyframes", NULL};
                rc = s.syms->command_async(s.mpvHandle, 0, cmd);
            }
            [s.mpvLock unlock];
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(rc >= 0); });
    }];
}

static UIImage *CCTVImageFromMPVScreenshotNode(const cctv_mpv_node *node) {
    if (!node || node->format != MPV_FORMAT_NODE_MAP || !node->u.list) return nil;
    int64_t width = 0, height = 0, stride = 0;
    const char *fmt = NULL;
    const cctv_mpv_byte_array *ba = NULL;
    cctv_mpv_node_list *list = node->u.list;
    for (int i = 0; i < list->num; i++) {
        const char *k = (list->keys && list->keys[i]) ? list->keys[i] : "";
        cctv_mpv_node *v = &list->values[i];
        if (strcmp(k, "w") == 0 && v->format == MPV_FORMAT_INT64) width = v->u.int64;
        else if (strcmp(k, "h") == 0 && v->format == MPV_FORMAT_INT64) height = v->u.int64;
        else if (strcmp(k, "stride") == 0 && v->format == MPV_FORMAT_INT64) stride = v->u.int64;
        else if (strcmp(k, "format") == 0 && v->format == MPV_FORMAT_STRING) fmt = v->u.string;
        else if (strcmp(k, "data") == 0 && v->format == MPV_FORMAT_BYTE_ARRAY) ba = v->u.ba;
    }
    if (width <= 0 || height <= 0 || width > 16384 || height > 16384 || !ba || !ba->data || ba->size == 0) return nil;
    size_t absStride = (size_t)(stride >= 0 ? stride : -stride);
    if (absStride < (size_t)width * 4) return nil;
    size_t required = absStride * (size_t)height;
    if (ba->size < required) return nil;

    CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst; // default bgr0
    if (fmt) {
        if (strcmp(fmt, "bgra") == 0) bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;
        else if (strcmp(fmt, "rgba") == 0) bitmapInfo = kCGBitmapByteOrder32Big | kCGImageAlphaPremultipliedLast;
        else if (strcmp(fmt, "rgb0") == 0) bitmapInfo = kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast;
    }

    NSData *pixelData = nil;
    if (stride > 0) {
        pixelData = [NSData dataWithBytes:ba->data length:required];
    } else {
        NSMutableData *flipped = [NSMutableData dataWithLength:required];
        const uint8_t *src = (const uint8_t *)ba->data;
        uint8_t *dst = (uint8_t *)flipped.mutableBytes;
        for (size_t row = 0; row < (size_t)height; row++) {
            memcpy(dst + row * absStride, src + ((size_t)height - 1 - row) * absStride, absStride);
        }
        pixelData = flipped;
    }
    if (!pixelData) return nil;

    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixelData);
    if (!provider) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGImageRef cgImg = CGImageCreate((size_t)width, (size_t)height, 8, 32, absStride, cs, bitmapInfo, provider, NULL, true, kCGRenderingIntentDefault);
    CGColorSpaceRelease(cs);
    CGDataProviderRelease(provider);
    if (!cgImg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cgImg];
    CGImageRelease(cgImg);
    return img;
}

- (void)captureScreenshotWithCompletion:(void (^)(UIImage * _Nullable image, NSError * _Nullable error))completion {
    if (!completion) return;
    if (self.destroyed || !self.handlePublished || !host_mpv_lifecycle_command_allowed(_lifecycle)) {
        completion(nil, [NSError errorWithDomain:MediaPlaybackMPVAdapterErrorDomain code:-2001 userInfo:@{NSLocalizedDescriptionKey: @"播放器未就绪"}]);
        return;
    }
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"cctv_shot_%@.png", NSUUID.UUID.UUIDString]];
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        int rc = -1;
        UIImage *img = nil;
        static const char *modes[] = {"video", "window", "subtitles"};

        // Tier 1: screenshot-raw via mpv_command_ret — 不依赖 FFmpeg PNG/JPEG 编码器，直取原始帧并由 CoreGraphics 编码
        for (int mi = 0; mi < 3 && !img; mi++) {
            if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) break;
            cctv_mpv_node result;
            memset(&result, 0, sizeof(result));
            int rawRC = -1;
            BOOL hasRawAPI = NO;
            [s.mpvLock lock];
            if (s.mpvHandle && s.syms && s.syms->command_ret && s.syms->free_node_contents) {
                hasRawAPI = YES;
                const char *cmd[] = {"screenshot-raw", modes[mi], NULL};
                rawRC = s.syms->command_ret(s.mpvHandle, cmd, &result);
            }
            [s.mpvLock unlock];
            if (!hasRawAPI) break;
            rc = rawRC;
            if (rawRC >= 0) {
                img = CCTVImageFromMPVScreenshotNode(&result);
            }
            if (s.syms && s.syms->free_node_contents) {
                s.syms->free_node_contents(&result);
            }
        }

        // Tier 2: screenshot-to-file 回退链
        for (int mi = 0; mi < 3 && !img; mi++) {
            [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
            rc = -1;
            if (s && host_mpv_lifecycle_command_allowed(s->_lifecycle)) {
                [s.mpvLock lock];
                if (s.mpvHandle && s.syms) {
                    const char *cmd[] = {"screenshot-to-file", tmpPath.UTF8String, modes[mi], NULL};
                    rc = [s mpvRunCommand:s.mpvHandle args:cmd recordFailureAs:@"screenshotToFile"];
                }
                [s.mpvLock unlock];
            }
            if (rc >= 0) {
                img = [UIImage imageWithContentsOfFile:tmpPath];
            }
        }
        [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];

        dispatch_async(dispatch_get_main_queue(), ^{
            UIImage *finalImg = img;
            // Tier 3: 兜底从渲染视图层截取，避免硬解零拷贝极端场景下完全无图
            if (!finalImg && s && s.metalView && !s.metalView.hidden && CGRectGetWidth(s.metalView.bounds) > 10 && CGRectGetHeight(s.metalView.bounds) > 10) {
                UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:s.metalView.bounds];
                finalImg = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
                    [s.metalView drawViewHierarchyInRect:s.metalView.bounds afterScreenUpdates:NO];
                }];
            }
            if (finalImg) completion(finalImg, nil);
            else completion(nil, [NSError errorWithDomain:MediaPlaybackMPVAdapterErrorDomain code:rc userInfo:@{NSLocalizedDescriptionKey: @"截图失败,请在视频播放中重试"}]);
        });
    }];
}

- (void)setPreferredPeakBitrate:(double)bitsPerSecond {
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    NSString *val = (isfinite(bitsPerSecond) && bitsPerSecond > 0) ? [NSString stringWithFormat:@"%.0f", bitsPerSecond] : @"max";
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"hls-bitrate" value:val.UTF8String operation:@"setHLSBitrate"];
        [s.mpvLock unlock];
    }];
}

- (BOOL)startRecordingToPath:(NSString *)path {
    if (!path.length || self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return NO;
    _isRecording = YES;
    NSString *copyPath = [path copy];
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"stream-record" value:copyPath.UTF8String operation:@"startRecording"];
        [s.mpvLock unlock];
    }];
    return YES;
}

- (void)stopRecording {
    _isRecording = NO;
    if (self.destroyed || !host_mpv_lifecycle_command_allowed(_lifecycle)) return;
    __weak typeof(self) weakSelf = self;
    [self runOnCommandQueue:^{
        MediaPlaybackMPVAdapter *s = weakSelf;
        if (!s || !host_mpv_lifecycle_command_allowed(s->_lifecycle)) return;
        [s.mpvLock lock];
        if (s.mpvHandle) [s mpvSetPropertyString:s.mpvHandle name:"stream-record" value:"" operation:@"stopRecording"];
        [s.mpvLock unlock];
    }];
}

@end
