#import "MeleePadNativeHost.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

#include <atomic>
#include <cstdio>
#include <dlfcn.h>
#include <vector>

#import "MeleePadControllerMapping.h"
#import "MeleePadDiagnostics.h"
#import "MeleePadSettings.h"
#include "pc/engine.h"

/* The engine is a separate, locally built library: it contains game code
 * compiled from the decompilation, so the published app never carries it
 * (scripts/package-public-ios-ipa.sh). */
static NSString *const MeleePadNativeEngineFileName = @"gGALE01r2_native.dylib";
static NSString *const MeleePadNativeEngineResources = @"NativeEngine";
/* Developer override: "recomp" keeps v1.02 on the translated module. */
static NSString *const MeleePadEngineDefaultsKey = @"MeleePadEngine";

namespace {

struct EngineAPI {
    int (*run)(const MeleeEngineConfig *);
    void (*stop)(void);
    bool (*running)(void);
    void (*setSurfaceSize)(uint32_t, uint32_t, uint32_t, uint32_t, float);
    void (*setBackgrounded)(bool);
    void (*setPaused)(bool);
    void (*setPad)(int, const MeleeEnginePad *);
    void (*setRenderScale)(float);
    void (*setAspectMode)(int);
    void (*setUnlockAll)(bool);
    double (*fps)(void);
    uint32_t (*frameCount)(void);
    uint32_t (*pendingPipelines)(void);
    uint32_t (*gameState)(void);
    void (*framebufferSize)(uint32_t *, uint32_t *);
};

NSString *EnginePath() {
    return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:MeleePadNativeEngineFileName];
}

const EngineAPI *LoadEngine() {
    static EngineAPI api;
    static bool loaded = false;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *library = dlopen(EnginePath().fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (library == nullptr) {
            MeleePadLog(@"native engine load failed: %s", dlerror());
            return;
        }
#define MELEEPAD_ENGINE_SYMBOL(field, name) \
        api.field = reinterpret_cast<decltype(api.field)>(dlsym(library, name))
        MELEEPAD_ENGINE_SYMBOL(run, "melee_engine_run");
        MELEEPAD_ENGINE_SYMBOL(stop, "melee_engine_stop");
        MELEEPAD_ENGINE_SYMBOL(running, "melee_engine_running");
        MELEEPAD_ENGINE_SYMBOL(setSurfaceSize, "melee_engine_set_surface_size");
        MELEEPAD_ENGINE_SYMBOL(setBackgrounded, "melee_engine_set_backgrounded");
        MELEEPAD_ENGINE_SYMBOL(setPaused, "melee_engine_set_paused");
        MELEEPAD_ENGINE_SYMBOL(setPad, "melee_engine_set_pad");
        MELEEPAD_ENGINE_SYMBOL(setRenderScale, "melee_engine_set_render_scale");
        MELEEPAD_ENGINE_SYMBOL(setAspectMode, "melee_engine_set_aspect_mode");
        MELEEPAD_ENGINE_SYMBOL(setUnlockAll, "melee_engine_set_unlock_all");
        MELEEPAD_ENGINE_SYMBOL(fps, "melee_engine_fps");
        MELEEPAD_ENGINE_SYMBOL(frameCount, "melee_engine_frame_count");
        MELEEPAD_ENGINE_SYMBOL(pendingPipelines, "melee_engine_pending_pipelines");
        MELEEPAD_ENGINE_SYMBOL(gameState, "melee_engine_game_state");
        MELEEPAD_ENGINE_SYMBOL(framebufferSize, "melee_engine_framebuffer_size");
#undef MELEEPAD_ENGINE_SYMBOL
        loaded = api.run && api.stop && api.running && api.setSurfaceSize && api.setBackgrounded &&
                 api.setPaused && api.setPad && api.setRenderScale && api.setAspectMode &&
                 api.setUnlockAll && api.fps && api.frameCount && api.pendingPipelines &&
                 api.gameState && api.framebufferSize;
        if (!loaded)
            MeleePadLog(@"native engine is missing entry points");
    });
    return loaded ? &api : nullptr;
}

/* Aurora initializes once per process and remembers the thread that did it,
 * so every session runs on this one thread, with a stack like the game's
 * own main thread. */
NSThread *gEngineThread;
NSCondition *gEngineCondition;
dispatch_block_t gPendingSession;
std::atomic<bool> gSessionActive{false};
std::atomic<bool> gStopRequested{false};
MeleeEnginePad gPads[4];
std::atomic<bool> gModernCStickHorizontal{false};

void StartEngineThread() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gEngineCondition = [[NSCondition alloc] init];
        gEngineThread = [[NSThread alloc] initWithBlock:^{
            for (;;) {
                [gEngineCondition lock];
                while (gPendingSession == nil)
                    [gEngineCondition wait];
                dispatch_block_t session = gPendingSession;
                gPendingSession = nil;
                [gEngineCondition unlock];
                @autoreleasepool {
                    session();
                }
                [gEngineCondition lock];
                gSessionActive.store(false);
                [gEngineCondition broadcast];
                [gEngineCondition unlock];
            }
        }];
        gEngineThread.name = @"Melee native engine";
        gEngineThread.stackSize = 16 << 20;
        gEngineThread.qualityOfService = NSQualityOfServiceUserInteractive;
        [gEngineThread start];
    });
}

MeleeEnginePad EnginePad(MeleePadInputState input, bool connected) {
    MeleeEnginePad pad = {};
    pad.buttons = input.buttons;
    pad.stick_x = input.stickX;
    pad.stick_y = input.stickY;
    // The translated module receives the same flip in its pipe encoder.
    pad.substick_x = gModernCStickHorizontal.load() ? static_cast<int8_t>(-input.cStickX)
                                                   : input.cStickX;
    pad.substick_y = input.cStickY;
    pad.trigger_l = input.triggerL;
    pad.trigger_r = input.triggerR;
    pad.connected = connected;
    return pad;
}

/* Device testing without touching the screen: when MeleePad is launched with
 * MELEEPAD_NATIVE_INPUT_SCRIPT=<file in Documents>, player one follows that
 * file instead of touch and controllers. Each line is
 *   <milliseconds> <buttons|-> [stickX stickY [cStickX cStickY [L R]]]
 * with buttons such as A+START. Copying a new file to the device restarts it;
 * once it ends, ordinary input returns. Unset, nothing here runs. */
struct ScriptStep {
    double seconds;
    MeleePadInputState input;
};

uint16_t ScriptButtons(NSString *field) {
    static NSDictionary<NSString *, NSNumber *> *names = @{
        @"A": @(MeleePadButtonA), @"B": @(MeleePadButtonB), @"X": @(MeleePadButtonX),
        @"Y": @(MeleePadButtonY), @"Z": @(MeleePadButtonZ), @"L": @(MeleePadButtonL),
        @"R": @(MeleePadButtonR), @"START": @(MeleePadButtonStart),
        @"UP": @(MeleePadButtonDpadUp), @"DOWN": @(MeleePadButtonDpadDown),
        @"LEFT": @(MeleePadButtonDpadLeft), @"RIGHT": @(MeleePadButtonDpadRight),
    };
    uint16_t buttons = 0;
    for (NSString *name in [field.uppercaseString componentsSeparatedByString:@"+"])
        buttons |= names[name].unsignedShortValue;
    return buttons;
}

class InputScript {
public:
    bool Apply(MeleePadInputState *input) {
        static NSString *name = NSProcessInfo.processInfo.environment[@"MELEEPAD_NATIVE_INPUT_SCRIPT"];
        if (name.length == 0)
            return false;
        const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastCheck_ > 0.25) {
            lastCheck_ = now;
            Reload([NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)
                       .firstObject stringByAppendingPathComponent:name], now);
        }
        double elapsed = now - started_;
        for (const ScriptStep &step : steps_) {
            if (elapsed < step.seconds) {
                *input = step.input;
                return true;
            }
            elapsed -= step.seconds;
        }
        return false;
    }

private:
    void Reload(NSString *path, CFAbsoluteTime now) {
        NSDate *modified = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil]
            .fileModificationDate;
        if (modified == nil || [modified isEqualToDate:modified_])
            return;
        modified_ = modified;
        steps_.clear();
        NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            NSArray<NSString *> *fields = [line componentsSeparatedByCharactersInSet:
                NSCharacterSet.whitespaceCharacterSet];
            fields = [fields filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
            if (fields.count < 2 || [fields[0] hasPrefix:@"#"])
                continue;
            ScriptStep step = {fields[0].doubleValue / 1000.0, {}};
            step.input.buttons = ScriptButtons(fields[1]);
            auto value = [&](NSUInteger index) { return fields.count > index ? fields[index].intValue : 0; };
            step.input.stickX = static_cast<int8_t>(value(2));
            step.input.stickY = static_cast<int8_t>(value(3));
            step.input.cStickX = static_cast<int8_t>(value(4));
            step.input.cStickY = static_cast<int8_t>(value(5));
            step.input.triggerL = static_cast<uint8_t>(value(6));
            step.input.triggerR = static_cast<uint8_t>(value(7));
            step.input.connected = 1;
            steps_.push_back(step);
        }
        started_ = now;
        MeleePadLog(@"native input script loaded steps=%lu", (unsigned long)steps_.size());
    }

    std::vector<ScriptStep> steps_;
    NSDate *modified_;
    CFAbsoluteTime started_ = 0;
    CFAbsoluteTime lastCheck_ = 0;
};

InputScript gInputScript;

} // namespace

@implementation MeleePadNativeHost {
    CAMetalLayer *_nativeLayer;
    std::atomic<bool> *_portConnected;
    CGSize _lastSurfacePixels;
    NSInteger _renderScale;
    MeleePadAspectRatioMode _aspectMode;
}

+ (BOOL)canRunRevision:(NSInteger)revision discImagePath:(NSString *)discImagePath {
    if (revision != 2 || discImagePath.length == 0)
        return NO;
    NSString *override = NSProcessInfo.processInfo.environment[@"MELEEPAD_ENGINE"] ?:
        [NSUserDefaults.standardUserDefaults stringForKey:MeleePadEngineDefaultsKey];
    if ([override isEqualToString:@"recomp"])
        return NO;
    NSFileManager *files = NSFileManager.defaultManager;
    return [files fileExistsAtPath:discImagePath] && [files fileExistsAtPath:EnginePath()];
}

+ (BOOL)isSessionActive {
    return gSessionActive.load();
}

+ (void)publishInput:(MeleePadInputState)input port:(NSInteger)port {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr || port < 1 || port > 3)
        return;
    gPads[port] = EnginePad(input, gPads[port].connected);
    api->setPad(static_cast<int>(port), &gPads[port]);
}

- (instancetype)initWithLayer:(CAMetalLayer *)layer {
    if ((self = [super initWithLayer:layer])) {
        _nativeLayer = layer;
        _portConnected = new std::atomic<bool>[4]();
        _renderScale = [MeleePadSettings sharedSettings].renderScale;
        _aspectMode = [MeleePadSettings sharedSettings].aspectRatioMode;
        gModernCStickHorizontal.store([MeleePadSettings sharedSettings].modernCStickHorizontal);
    }
    return self;
}

- (void)dealloc {
    if (gSessionActive.load())
        [self stop];
    delete[] _portConnected;
}

- (BOOL)isRunning {
    const EngineAPI *api = LoadEngine();
    return api != nullptr && gSessionActive.load() && api->running();
}

- (void)reportSurfaceSize {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr)
        return;
    CGSize points = _nativeLayer.bounds.size;
    CGSize pixels = _nativeLayer.drawableSize;
    if (pixels.width <= 0 || pixels.height <= 0) {
        CGFloat scale = _nativeLayer.contentsScale > 0 ? _nativeLayer.contentsScale : 1.0;
        pixels = CGSizeMake(points.width * scale, points.height * scale);
    }
    if (CGSizeEqualToSize(pixels, _lastSurfacePixels))
        return;
    _lastSurfacePixels = pixels;
    float scale = points.width > 0 ? static_cast<float>(pixels.width / points.width) : 1.0f;
    api->setSurfaceSize(static_cast<uint32_t>(points.width), static_cast<uint32_t>(points.height),
                        static_cast<uint32_t>(pixels.width), static_cast<uint32_t>(pixels.height),
                        scale);
}

- (void)startWithGameRoot:(NSString *)gameRoot
            discImagePath:(NSString *)discImagePath
               modulePath:(NSString *)modulePath
            userDirectory:(NSString *)userDirectory
                  onError:(void (^)(NSString *message))onError {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr) {
        if (onError)
            onError(@"This build's native engine could not be loaded.");
        return;
    }
    if (gSessionActive.load())
        return;
    // Online Play from this host still boots the translated module.
    [self rememberGameRoot:gameRoot discImagePath:discImagePath modulePath:modulePath
             userDirectory:userDirectory];

    NSError *audioSessionError = nil;
    AVAudioSession *audioSession = AVAudioSession.sharedInstance;
    [audioSession setCategory:AVAudioSessionCategoryPlayback error:&audioSessionError];
    if (!audioSessionError)
        [audioSession setActive:YES error:&audioSessionError];
    if (audioSessionError)
        MeleePadLog(@"audio session setup failed: %@", audioSessionError);
    // SDL inside the engine manages the same session; keep its category.
    setenv("SDL_AUDIO_CATEGORY", "playback", 1);

    // Same memory card as the translated module: Dolphin's GCI folder,
    // User/GC/USA/Card A. The engine looks for <user>/<region>/Card A.
    NSString *cardRoot = [userDirectory stringByAppendingPathComponent:@"GC"];
    NSString *cacheDirectory = [userDirectory stringByAppendingPathComponent:@"NativeEngine"];
    NSString *resources = [NSBundle.mainBundle.bundlePath
        stringByAppendingPathComponent:MeleePadNativeEngineResources];
    for (NSString *directory in @[cardRoot, cacheDirectory])
        [NSFileManager.defaultManager createDirectoryAtPath:directory
                                withIntermediateDirectories:YES attributes:nil error:nil];

    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    api->setRenderScale(static_cast<float>(_renderScale));
    api->setAspectMode(static_cast<int>(_aspectMode));
    api->setUnlockAll(settings.unlockAllCharactersAndStages);
    api->setBackgrounded(UIApplication.sharedApplication.applicationState == UIApplicationStateBackground);
    api->setPaused(false);
    MeleeEnginePad playerOne = {};
    playerOne.connected = true;
    gPads[0] = playerOne;
    api->setPad(0, &playerOne);
    for (int port = 1; port < 4; ++port) {
        gPads[port] = MeleeEnginePad{};
        gPads[port].connected = _portConnected[port].load();
        api->setPad(port, &gPads[port]);
    }

    CGSize points = _nativeLayer.bounds.size;
    CGSize pixels = _nativeLayer.drawableSize;
    _lastSurfacePixels = pixels;
    MeleePadLog(@"native engine session starting drawable=%@ renderScale=%ld aspect=%ld",
                NSStringFromCGSize(pixels), (long)_renderScale, (long)_aspectMode);

    NSString *disc = [discImagePath copy];
    void *layer = (__bridge_retained void *)_nativeLayer;
    void (^onFailure)(NSString *) = [onError copy];
    StartEngineThread();
    [gEngineCondition lock];
    gSessionActive.store(true);
    gStopRequested.store(false);
    gPendingSession = [^{
        MeleeEngineConfig config = {};
        config.disc_path = disc.fileSystemRepresentation;
        config.user_dir = cardRoot.fileSystemRepresentation;
        config.cache_dir = cacheDirectory.fileSystemRepresentation;
        config.resources_dir = resources.fileSystemRepresentation;
        config.metal_layer = layer;
        config.width = static_cast<uint32_t>(points.width);
        config.height = static_cast<uint32_t>(points.height);
        config.pixel_width = static_cast<uint32_t>(pixels.width);
        config.pixel_height = static_cast<uint32_t>(pixels.height);
        config.scale = points.width > 0 ? static_cast<float>(pixels.width / points.width) : 1.0f;
        config.memory_card = true;
        const int result = api->run(&config);
        CFRelease(layer);
        MeleePadLog(@"native engine session ended result=%d", result);
        // A session ends on its own only if the engine failed or quit
        // without being asked; the game view would otherwise keep its last
        // frame and look frozen.
        NSString *message = nil;
        if (result != 0)
            message = @"The native engine could not start this game image.";
        else if (!gStopRequested.load())
            message = @"The game stopped unexpectedly. Press Play to start it again.";
        if (message != nil && onFailure != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                onFailure(message);
            });
        }
    } copy];
    [gEngineCondition signal];
    [gEngineCondition unlock];
}

- (void)stop {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr || !gSessionActive.load())
        return;
    MeleePadLog(@"native engine stop requested");
    gStopRequested.store(true);
    api->setPaused(false);
    api->stop();
    [gEngineCondition lock];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:10.0];
    while (gSessionActive.load() && [gEngineCondition waitUntilDate:deadline]) {
    }
    [gEngineCondition unlock];
    if (gSessionActive.load())
        MeleePadLog(@"native engine did not stop within 10 seconds");
}

- (void)restartWithGameRoot:(NSString *)gameRoot
              discImagePath:(NSString *)discImagePath
                 modulePath:(NSString *)modulePath {
    [self stop];
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *userDirectory = [paths.firstObject stringByAppendingPathComponent:@"MeleePad"];
    [self startWithGameRoot:gameRoot discImagePath:discImagePath modulePath:modulePath
              userDirectory:userDirectory onError:^(NSString *message) {
        MeleePadLog(@"native engine error after restart: %@", message);
    }];
}

- (void)pauseRuntimeForSystemEvent {
    const EngineAPI *api = LoadEngine();
    if (api != nullptr)
        api->setBackgrounded(true);
}

- (void)resumeRuntimeAfterSystemEvent {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr)
        return;
    NSError *error = nil;
    [AVAudioSession.sharedInstance setActive:YES error:&error];
    if (error)
        MeleePadLog(@"audio session reactivation failed: %@", error);
    api->setBackgrounded(false);
}

- (void)publishInput:(MeleePadInputState)input {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr || !gSessionActive.load())
        return;
    [self reportSurfaceSize];
    gInputScript.Apply(&input);
    gPads[0] = EnginePad(input, true);
    api->setPad(0, &gPads[0]);
}

- (void)setControllerConnected:(BOOL)connected port:(NSInteger)port {
    if (port < 1 || port > 3)
        return;
    _portConnected[port].store(connected);
    const EngineAPI *api = LoadEngine();
    if (api == nullptr)
        return;
    gPads[port] = MeleeEnginePad{};
    gPads[port].connected = connected;
    api->setPad(static_cast<int>(port), &gPads[port]);
    MeleePadLog(@"controller port=%ld %@", (long)port + 1, connected ? @"plugged" : @"unplugged");
}

- (void)setRenderScale:(NSInteger)scale {
    _renderScale = scale;
    const EngineAPI *api = LoadEngine();
    if (api != nullptr)
        api->setRenderScale(static_cast<float>(scale));
}

- (void)setAspectRatioMode:(MeleePadAspectRatioMode)mode {
    _aspectMode = mode;
    const EngineAPI *api = LoadEngine();
    if (api != nullptr)
        api->setAspectMode(static_cast<int>(mode));
}

- (void)setModernCStickHorizontal:(BOOL)enabled {
    gModernCStickHorizontal.store(enabled);
}

- (double)currentFPS {
    const EngineAPI *api = LoadEngine();
    return api != nullptr && self.isRunning ? api->fps() : 0.0;
}

- (double)currentSpeed {
    return self.currentFPS / 60.0;
}

- (double)currentVPS {
    return self.currentFPS;
}

- (BOOL)isGameplayScene {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr || !self.isRunning)
        return NO;
    // Same routing word the translated module reads at 0x80479D30.
    return MeleePadShouldApplyRightStickSmashForRevision0GameState(api->gameState());
}

- (NSString *)currentPerformanceProfile {
    return @"native-engine";
}

- (NSString *)startupStatus {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr || !gSessionActive.load() || api->running())
        return nil;
    const uint32_t pending = api->pendingPipelines();
    return pending > 0 ? [NSString stringWithFormat:@"Preparing graphics (%u left)…", pending] : nil;
}

- (NSString *)efbResolution {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr || !self.isRunning)
        return @"";
    uint32_t width = 0;
    uint32_t height = 0;
    api->framebufferSize(&width, &height);
    return [NSString stringWithFormat:@"%ux%u", width, height];
}

- (NSString *)diagnosticSummary {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr)
        return @"engine=native unavailable";
    return [NSString stringWithFormat:@"engine=native frames=%u fps=%.1f framebuffer=%@ "
                                      @"pendingPipelines=%u drawable=%@",
            api->frameCount(), api->fps(), self.efbResolution, api->pendingPipelines(),
            NSStringFromCGSize(_nativeLayer.drawableSize)];
}

- (NSString *)takeGameplayTimingSummary {
    const EngineAPI *api = LoadEngine();
    if (api == nullptr)
        return @"engine=native";
    return [NSString stringWithFormat:@"engine=native fps=%.1f frames=%u", api->fps(),
            api->frameCount()];
}

@end
