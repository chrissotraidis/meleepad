#import "MeleePadGameViewController.h"

#import "MeleePadCoreHost.h"
#import "MeleePadNativeHost.h"
#import "MeleePadControllerMapping.h"
#import "MeleePadControllerSlots.h"
#import "MeleePadDiagnostics.h"
#import "MeleePadDiscExtractor.h"
#import "MeleePadGameOverlay.h"
#import "MeleePadInputMixer.h"
#import "MeleePadNSOGCBridge.h"
#import "MeleePadOnlinePlayViewController.h"
#import "MeleePadPublicLobbyClient.h"
#import "MeleePadSettings.h"
#import "MeleePadRevision.h"
#import "MeleePadSlippiHost.h"
#import "MeleePadTouchControlsVisibility.h"

#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <Network/Network.h>
#import <QuartzCore/QuartzCore.h>
#import <TargetConditionals.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <mach/mach.h>
#include <pthread.h>
#include <sys/resource.h>
#include <algorithm>
#include <atomic>
#include <os/lock.h>
#include <cmath>
#include <unordered_map>
#include <vector>

#include "../../scripts/slippi-replay-library.hpp"
#include "../shared/MeleePadDiscAvailability.hpp"
#include "../shared/MeleePadSlippiConnectionQuality.hpp"

static constexpr CGFloat MeleePadDrawableScale = 1.0;

static std::filesystem::path MeleePadFilePath(NSString *value) {
    const char *path = value.length > 0 ? value.fileSystemRepresentation : nullptr;
    return path != nullptr ? std::filesystem::path(path) : std::filesystem::path();
}


static uintptr_t MeleePadControllerInstanceID(GCController *controller) {
    return reinterpret_cast<uintptr_t>((__bridge void *)controller);
}

static NSString *MeleePadControllerInstanceName(uintptr_t instance) {
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)instance];
}

static GCControllerPlayerIndex MeleePadPlayerIndexForSlot(NSInteger slot) {
    switch (slot) {
    case 0: return GCControllerPlayerIndex1;
    case 1: return GCControllerPlayerIndex2;
    case 2: return GCControllerPlayerIndex3;
    case 3: return GCControllerPlayerIndex4;
    default: return GCControllerPlayerIndexUnset;
    }
}

static NSString *MeleePadThermalStateName(NSProcessInfoThermalState state) {
    switch (state) {
    case NSProcessInfoThermalStateFair: return @"fair";
    case NSProcessInfoThermalStateSerious: return @"serious";
    case NSProcessInfoThermalStateCritical: return @"critical";
    case NSProcessInfoThermalStateNominal:
    default: return @"nominal";
    }
}

typedef NS_ENUM(NSInteger, MeleePadNetworkPath) {
    MeleePadNetworkPathUnknown,
    MeleePadNetworkPathUnavailable,
    MeleePadNetworkPathCellular,
    MeleePadNetworkPathOther,
};

static NSString *MeleePadSlippiReadinessAdvice(MeleePadNetworkPath networkPath) {
    if (networkPath == MeleePadNetworkPathUnavailable)
        return @"No network path is available. Connect before Slippi matchmaking.";
    NSProcessInfo *process = NSProcessInfo.processInfo;
    if (process.isLowPowerModeEnabled)
        return @"Low Power Mode is on. Turn it off before online play for steadier timing.";
    if (process.thermalState == NSProcessInfoThermalStateSerious ||
        process.thermalState == NSProcessInfoThermalStateCritical)
        return @"This device is hot and may slow down. Let it cool before online play.";
    if (networkPath == MeleePadNetworkPathCellular)
        return @"Cellular play may be less stable. Wi-Fi or wired Ethernet is preferable for rollback matches.";
    for (AVAudioSessionPortDescription *output in AVAudioSession.sharedInstance.currentRoute.outputs) {
        NSString *port = output.portType;
        if ([port isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
            [port isEqualToString:AVAudioSessionPortBluetoothHFP] ||
            [port isEqualToString:AVAudioSessionPortBluetoothLE] ||
            [port isEqualToString:AVAudioSessionPortAirPlay])
            return @"Wireless audio can lag behind play. Use built-in or wired sound for timing-sensitive matches.";
    }
    return nil;
}

static BOOL MeleePadProcessUsage(double *cpuSeconds, double *residentMiB) {
    struct rusage usage = {};
    if (getrusage(RUSAGE_SELF, &usage) != 0)
        return NO;

    mach_task_basic_info_data_t info = {};
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                                     reinterpret_cast<task_info_t>(&info), &count);
    if (result != KERN_SUCCESS)
        return NO;

    *cpuSeconds = (double)usage.ru_utime.tv_sec + (double)usage.ru_utime.tv_usec / 1e6 +
                  (double)usage.ru_stime.tv_sec + (double)usage.ru_stime.tv_usec / 1e6;
    *residentMiB = (double)info.resident_size / (1024.0 * 1024.0);
    return YES;
}

static NSString *MeleePadTopThreadUsage(NSTimeInterval elapsed) {
    static std::unordered_map<uint64_t, double> previousCPUSeconds;
    if (elapsed <= 0.0)
        return @"unavailable";

    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t threadCount = 0;
    if (task_threads(mach_task_self(), &threads, &threadCount) != KERN_SUCCESS)
        return @"unavailable";

    struct ThreadSample {
        double percent;
        std::string name;
    };
    std::vector<ThreadSample> samples;
    std::unordered_map<uint64_t, double> currentCPUSeconds;
    for (mach_msg_type_number_t index = 0; index < threadCount; ++index) {
        thread_identifier_info_data_t identifier = {};
        mach_msg_type_number_t identifierCount = THREAD_IDENTIFIER_INFO_COUNT;
        thread_basic_info_data_t basic = {};
        mach_msg_type_number_t basicCount = THREAD_BASIC_INFO_COUNT;
        if (thread_info(threads[index], THREAD_IDENTIFIER_INFO,
                        reinterpret_cast<thread_info_t>(&identifier), &identifierCount) == KERN_SUCCESS &&
            thread_info(threads[index], THREAD_BASIC_INFO,
                        reinterpret_cast<thread_info_t>(&basic), &basicCount) == KERN_SUCCESS) {
            double total = basic.user_time.seconds + basic.user_time.microseconds / 1e6 +
                           basic.system_time.seconds + basic.system_time.microseconds / 1e6;
            currentCPUSeconds[identifier.thread_id] = total;
            auto previous = previousCPUSeconds.find(identifier.thread_id);
            if (previous != previousCPUSeconds.end() && total >= previous->second) {
                char threadName[64] = {};
                pthread_t pthread = pthread_from_mach_thread_np(threads[index]);
                if (pthread != nullptr)
                    pthread_getname_np(pthread, threadName, sizeof(threadName));
                std::string name = threadName[0] != '\0' ? threadName : "unnamed";
                samples.push_back({100.0 * (total - previous->second) / elapsed,
                                   std::move(name)});
            }
        }
        mach_port_deallocate(mach_task_self(), threads[index]);
    }
    vm_deallocate(mach_task_self(), reinterpret_cast<vm_address_t>(threads),
                  threadCount * sizeof(thread_t));
    previousCPUSeconds = std::move(currentCPUSeconds);

    std::sort(samples.begin(), samples.end(), [](const ThreadSample& left,
                                                  const ThreadSample& right) {
        return left.percent > right.percent;
    });
    NSMutableArray<NSString *> *top = [NSMutableArray array];
    for (std::size_t index = 0; index < std::min<std::size_t>(samples.size(), 3); ++index) {
        [top addObject:[NSString stringWithFormat:@"%s:%.1f",
            samples[index].name.c_str(), samples[index].percent]];
    }
    return top.count > 0 ? [top componentsJoinedByString:@","] : @"baseline";
}

static MeleePadPhysicalControllerButton MeleePadPressedFaceButtons(GCExtendedGamepad *pad) {
    uint8_t buttons = 0;
    if (pad.buttonA.isPressed) buttons |= MeleePadPhysicalControllerButtonA;
    if (pad.buttonB.isPressed) buttons |= MeleePadPhysicalControllerButtonB;
    if (pad.buttonX.isPressed) buttons |= MeleePadPhysicalControllerButtonX;
    if (pad.buttonY.isPressed) buttons |= MeleePadPhysicalControllerButtonY;
    if (pad.leftShoulder.isPressed) buttons |= MeleePadPhysicalControllerButtonLeftShoulder;
    return (MeleePadPhysicalControllerButton)buttons;
}

static NSString *MeleePadGameButtonName(uint16_t gameButton) {
    switch (gameButton) {
    case MeleePadButtonA: return @"GameCube A";
    case MeleePadButtonB: return @"GameCube B";
    case MeleePadButtonX: return @"GameCube X";
    case MeleePadButtonY: return @"GameCube Y";
    case MeleePadButtonZ: return @"GameCube Z";
    default: return @"Unknown";
    }
}

static MeleePadPhysicalControllerButton MeleePadMappedPhysicalButton(
    MeleePadControllerButtonMapping mapping, uint16_t gameButton) {
    switch (gameButton) {
    case MeleePadButtonA: return mapping.gameA;
    case MeleePadButtonB: return mapping.gameB;
    case MeleePadButtonX: return mapping.gameX;
    case MeleePadButtonY: return mapping.gameY;
    case MeleePadButtonZ: return mapping.gameZ;
    default: return (MeleePadPhysicalControllerButton)0;
    }
}

static NSString *_Nullable MeleePadSHA256ForFile(NSString *path, NSError **error, NSString **md5Result = nullptr) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (handle == nil) {
        if (error != nil) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                         code:NSFileReadNoSuchFileError
                                     userInfo:@{NSFilePathErrorKey: path}];
        }
        return nil;
    }

    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    CC_MD5_CTX md5;
    if (md5Result) CC_MD5_Init(&md5);
    while (true) {
        NSError *readError = nil;
        NSData *data = [handle readDataUpToLength:4 * 1024 * 1024 error:&readError];
        if (data == nil || readError != nil) {
            [handle closeFile];
            if (error != nil)
                *error = readError;
            return nil;
        }
        if (data.length == 0)
            break;
        CC_SHA256_Update(&context, data.bytes, (CC_LONG)data.length);
        if (md5Result) CC_MD5_Update(&md5, data.bytes, (CC_LONG)data.length);
    }
    [handle closeFile];

    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (unsigned char byte : digest)
        [hex appendFormat:@"%02x", byte];
    if (md5Result) {
        unsigned char legacyDigest[CC_MD5_DIGEST_LENGTH];
        CC_MD5_Final(legacyDigest, &md5);
        NSMutableString *legacyHex = [NSMutableString string];
        for (unsigned char byte : legacyDigest) [legacyHex appendFormat:@"%02x", byte];
        *md5Result = legacyHex;
    }
    return hex;
}

static NSUInteger MeleePadRegularFileCount(NSString *directory) {
    NSDirectoryEnumerator<NSString *> *enumerator =
        [[NSFileManager defaultManager] enumeratorAtPath:directory];
    NSUInteger count = 0;
    for (NSString *relative in enumerator) {
        BOOL isDirectory = NO;
        [[NSFileManager defaultManager]
            fileExistsAtPath:[directory stringByAppendingPathComponent:relative]
                 isDirectory:&isDirectory];
        if (!isDirectory)
            ++count;
    }
    return count;
}

/* UIView whose backing layer is a CAMetalLayer: the ModernGekko Metal video
 * backend renders directly into this layer (Dolphin owns the drawable). */
@interface MeleePadMetalSurfaceView : UIView
+ (Class)layerClass;
@end

@implementation MeleePadMetalSurfaceView
+ (Class)layerClass {
    return [CAMetalLayer class];
}
@end

@interface MeleePadGameViewController () <MeleePadGameOverlayDelegate,
    MeleePadOnlinePlayViewControllerDelegate, UIDocumentPickerDelegate>
- (void)configureController:(GCController *)controller playerSlot:(NSInteger)slot;
- (nullable GCController *)controllerForPlayerSlot:(NSInteger)slot;
- (NSArray<NSURL *> *)gameImagesInDocumentsDirectory;
- (NSString *)modulePathFromConfiguration:(NSDictionary *)configuration
                              forSlippi:(BOOL)forSlippi;
- (void)presentGameDataImport;
- (void)presentGameDataFolderImport;
- (void)playSlippiFromHome;
- (void)presentOriginalModuleSetup;
- (BOOL)checkSlippiInstallForRevision:(NSInteger)revision;
- (BOOL)hasNativeModuleForRevision:(NSInteger)revision slippi:(BOOL)slippi;
- (NSString *)availableDiscImagePathForRevision:(NSInteger)revision;
- (void)presentSlippiAccountImportAndStart:(BOOL)startAfterImport;
- (void)startSlippiFromCurrentGame;
- (void)gameOverlayRequestsExitToHome:(MeleePadGameOverlay *)overlay;
- (void)publishInputFromController:(GCController *)controller
                           gamepad:(GCExtendedGamepad *)gamepad;
- (void)reconcileControllersForReason:(NSString *)reason;
- (NSString *)resolvedImportTestPath:(NSString *)requestedPath;
- (void)startAutomatedNetplayIfRequested;
- (BOOL)importSlippiAccountFromPath:(NSString *)path error:(NSString **)error;
- (void)showGameDataSetupState;
- (NSString *)meleePadSupportRoot;
- (void)startPublicGameplayHeartbeat;
- (void)stopPublicGameplayHeartbeatReturningToLobby:(BOOL)returningToLobby;
- (void)updateSlippiConnectionBanner;
- (void)runSlippiWebProbe:(NSUInteger)index
                  samples:(NSMutableArray<NSNumber *> *)samples
                 failures:(NSUInteger)failures
                  session:(NSURLSession *)session;
@end

@implementation MeleePadGameViewController {
    MeleePadMetalSurfaceView *_gameView;
    MeleePadCoreHost *_coreHost;
    MeleePadSlippiHost *_slippiHost;
    MeleePadGameOverlay *_overlay;
    dispatch_source_t _controllerTimer;
    dispatch_queue_t _inputQueue;
    std::atomic<bool> _inputPublishPending;
    // The input queue takes the game hosts under this lock; the main thread
    // clears them under it (dropCoreHost, dropSlippiHost), so a publish never
    // takes a host that is going away.
    os_unfair_lock _inputHostLock;
    std::atomic<bool> _homeShown;  // the home screen is up (set on main)
    UILabel *_fpsLabel;
    UIView *_connectionBanner;
    UILabel *_connectionBannerText;
    MeleePadSlippiConnectionQuality _connectionQuality;
    MeleePadSlippiConnectionState _lastConnectionState;
    NSURLSession *_slippiCheckSession;
    UIAlertController *_slippiCheckAlert;
    UILabel *_bootStatusLabel;
    UIActivityIndicatorView *_bootActivityIndicator;
    UIButton *_gameDataImportButton;
    UIView *_homeView;
    uint16_t _homeButtons;  // controller buttons down at the last input tick
    UILabel *_homeStatusLabel;
    UIButton *_homeSettingsButton;
    BOOL _playRequested;
    BOOL _slippiRequested;
    BOOL _slippiAccountImportPending;
    BOOL _slippiAccountImportStartsGame;
    MeleePadControllerSlots _controllerSlots;
    NSMutableDictionary<NSNumber *, GCController *> *_configuredControllers;
    CGSize _lastLoggedDrawableSize;
    NSUInteger _performanceLogSeconds;
    double _lastPerformanceCPUSeconds;
    NSTimeInterval _lastPerformanceUptime;
    BOOL _hasPerformanceUsageBaseline;
    NSString *_lastPerformanceSummary;
    NSString *_pendingBootError;
    NSDate *_lastScreenshotMarker;
    MeleePadOnlinePlayViewController *_onlinePlayController;
    dispatch_source_t _onlinePlayPollTimer;
    dispatch_source_t _publicGameplayHeartbeatTimer;
    MeleePadPublicLobbyClient *_publicLobbyClient;
    BOOL _onlinePlaySessionRequested;
    BOOL _automatedNetplay;
    BOOL _automatedNetplayStartRequested;
    BOOL _automatedNetplayRoomCodeReported;
    nw_path_monitor_t _slippiNetworkMonitor;
    MeleePadNetworkPath _slippiNetworkPath;
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    // Super Smash Bros. Melee is a landscape game; the overlay is designed for
    // landscape like the BellPad reference (never portrait).
    return UIInterfaceOrientationMaskLandscape;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    MeleePadLog(@"viewDidLoad bounds=%@ orientation=%ld",
              NSStringFromCGRect(self.view.bounds), (long)UIDevice.currentDevice.orientation);
    MeleePadLog(@"game mode eligibility declared=%d",
              [[NSBundle.mainBundle objectForInfoDictionaryKey:@"LSSupportsGameMode"] boolValue]);
    self.view.backgroundColor = UIColor.blackColor;

    _gameView = [[MeleePadMetalSurfaceView alloc] initWithFrame:self.view.bounds];
    _gameView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_gameView];

    CAMetalLayer *layer = (CAMetalLayer *)_gameView.layer;
    layer.device = MTLCreateSystemDefaultDevice();
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.drawableSize = CGSizeMake(CGRectGetWidth(_gameView.bounds) * MeleePadDrawableScale,
                                    CGRectGetHeight(_gameView.bounds) * MeleePadDrawableScale);

    _overlay = [[MeleePadGameOverlay alloc] initWithFrame:self.view.bounds];
    _overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _overlay.delegate = self;
    [self.view addSubview:_overlay];

    _bootActivityIndicator = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _bootActivityIndicator.color = UIColor.whiteColor;
    _bootActivityIndicator.hidesWhenStopped = YES;
    [_bootActivityIndicator startAnimating];
    [self.view addSubview:_bootActivityIndicator];

    _bootStatusLabel = [UILabel new];
    _bootStatusLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    _bootStatusLabel.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightSemibold];
    _bootStatusLabel.textAlignment = NSTextAlignmentCenter;
    _bootStatusLabel.numberOfLines = 0;
    _bootStatusLabel.text = @"Preparing runtime…";
    _bootStatusLabel.accessibilityLabel = @"Preparing runtime";
    [self.view addSubview:_bootStatusLabel];

    _gameDataImportButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *importConfiguration =
        [UIButtonConfiguration filledButtonConfiguration];
    importConfiguration.title = @"Import Game Data";
    importConfiguration.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    importConfiguration.baseBackgroundColor = UIColor.systemBlueColor;
    importConfiguration.baseForegroundColor = UIColor.whiteColor;
    importConfiguration.contentInsets = NSDirectionalEdgeInsetsMake(14.0, 24.0, 14.0, 24.0);
    _gameDataImportButton.configuration = importConfiguration;
    _gameDataImportButton.accessibilityHint =
        @"Opens Files to select supported Super Smash Bros. Melee game data.";
    [_gameDataImportButton addTarget:self
                              action:@selector(presentGameDataImport)
                    forControlEvents:UIControlEventTouchUpInside];
    _gameDataImportButton.hidden = YES;
    [self.view addSubview:_gameDataImportButton];

    _configuredControllers = [NSMutableDictionary dictionary];

    _fpsLabel = [UILabel new];
    _fpsLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    _fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0
                                                      weight:UIFontWeightSemibold];
    _fpsLabel.text = @"";
    _fpsLabel.hidden = YES;
    [self.view addSubview:_fpsLabel];

    _connectionBanner = [UIView new];
    _connectionBanner.hidden = YES;
    _connectionBanner.userInteractionEnabled = NO;
    _connectionBanner.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.88];
    _connectionBanner.layer.cornerRadius = 9.0;
    _connectionBanner.layer.borderWidth = 1.0;
    _connectionBannerText = [UILabel new];
    _connectionBannerText.textColor = UIColor.whiteColor;
    _connectionBannerText.textAlignment = NSTextAlignmentCenter;
    _connectionBannerText.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    _connectionBannerText.numberOfLines = 1;
    _connectionBannerText.adjustsFontSizeToFitWidth = YES;
    _connectionBannerText.minimumScaleFactor = 0.85;
    [_connectionBanner addSubview:_connectionBannerText];
    [self.view addSubview:_connectionBanner];
    [self startFPSMonitor];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(settingsChanged:)
                                                 name:NSUserDefaultsDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(slippiAudioRouteChanged:)
                                                 name:AVAudioSessionRouteChangeNotification
                                               object:nil];
    _slippiNetworkMonitor = nw_path_monitor_create();
    __weak MeleePadGameViewController *weakSelf = self;
    nw_path_monitor_set_update_handler(_slippiNetworkMonitor, ^(nw_path_t path) {
        MeleePadNetworkPath kind = MeleePadNetworkPathUnavailable;
        if (nw_path_get_status(path) == nw_path_status_satisfied) {
            // A path can be eligible for multiple interfaces. Only call it cellular
            // when no Wi-Fi or wired route is available on that path.
            BOOL wiredOrWiFi = nw_path_uses_interface_type(path, nw_interface_type_wired) ||
                nw_path_uses_interface_type(path, nw_interface_type_wifi);
            kind = !wiredOrWiFi && nw_path_uses_interface_type(path, nw_interface_type_cellular)
                ? MeleePadNetworkPathCellular : MeleePadNetworkPathOther;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf->_slippiNetworkPath == kind) return;
            strongSelf->_slippiNetworkPath = kind;
            NSString *kindLabel = kind == MeleePadNetworkPathUnavailable ? @"unavailable"
                : kind == MeleePadNetworkPathCellular ? @"cellular-only" : @"available";
            MeleePadLog(@"Slippi device network path=%@", kindLabel);
            if (strongSelf->_homeView != nil)
                [strongSelf showHomeForRevision:MeleePadRevisionAtRoot(
                    [MeleePadSettings sharedSettings].extractedGameRoot)];
        });
    });
    nw_path_monitor_set_queue(_slippiNetworkMonitor,
        dispatch_queue_create("app.meleepad.slippi-network-readiness", DISPATCH_QUEUE_SERIAL));
    nw_path_monitor_start(_slippiNetworkMonitor);
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(userDidTakeScreenshot:)
                                                 name:UIApplicationUserDidTakeScreenshotNotification
                                               object:nil];
    // MeleePad is an app-delegate UIKit app rather than a scene-based app. These
    // legacy notifications remain the only direct external-screen signal for
    // this deployment model on iPadOS 16+.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(displayConfigurationChanged:)
                                                 name:UIScreenDidConnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(displayConfigurationChanged:)
                                                 name:UIScreenDidDisconnectNotification
                                               object:nil];
#pragma clang diagnostic pop
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(displayConfigurationChanged:)
                                                 name:UIScreenModeDidChangeNotification
                                               object:nil];
    // DEBUG hook: -meleepadImportTest <iso path> runs the full import flow.
    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    if ([arguments containsObject:@"-meleepadSlippi"]) {
        // Keep device acceptance deterministic without bypassing the normal
        // account, game-data, module, or Keychain gates.
        _slippiRequested = YES;
        _playRequested = YES;
    }
    NSUInteger importIndex = [arguments indexOfObject:@"-meleepadImportTest"];
    if (importIndex != NSNotFound && importIndex + 1 < arguments.count) {
        NSString *imagePath = [self resolvedImportTestPath:arguments[importIndex + 1]];
        NSLog(@"[MeleePad] import test requested=%@ resolved=%@", arguments[importIndex + 1], imagePath);
        [self startInputConsumer];
        [self observeControllers];
        [self importGameDataFromURL:[NSURL fileURLWithPath:imagePath]];
        return;
    }
    NSUInteger accountImportIndex =
        [arguments indexOfObject:@"-meleepadSlippiAccountImportTest"];
    if (accountImportIndex != NSNotFound && accountImportIndex + 1 < arguments.count) {
        NSString *accountPath = [self resolvedImportTestPath:arguments[accountImportIndex + 1]];
        NSString *error = nil;
        if (![self importSlippiAccountFromPath:accountPath error:&error]) {
            MeleePadLog(@"private Slippi account import failed path=%@ error=%@",
                      accountPath, error ?: @"unknown");
            [self presentBootError:error ?: @"The private Slippi account import failed."];
            return;
        }
        _slippiRequested = YES;
        _playRequested = YES;
        MeleePadLog(@"private Slippi account import completed source=app-sandbox");
    }
    [self startGameIfProvisioned];
    [self startInputConsumer];
    [self observeControllers];
    [self startAutomatedNetplayIfRequested];
    [self startExitAndPlayCycleIfRequested];
}

/* DEBUG hook: -meleepadExitPlayCycle <seconds> repeatedly runs the game for
 * that long, takes the ••• menu's Exit to Home, then presses Play again, so a
 * device can exercise restarting the game in one process without touch. */
- (void)startExitAndPlayCycleIfRequested {
    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    NSUInteger index = [arguments indexOfObject:@"-meleepadExitPlayCycle"];
    if (index == NSNotFound || index + 1 >= arguments.count)
        return;
    const double seconds = MAX(arguments[index + 1].doubleValue, 10.0);
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        MeleePadLog(@"exit-play cycle: exit to home");
        [weakSelf gameOverlayRequestsExitToHome:nil];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            MeleePadLog(@"exit-play cycle: play");
            [weakSelf playFromHome];
            [weakSelf startExitAndPlayCycleIfRequested];
        });
    });
}

- (void)startAutomatedNetplayIfRequested {
#if TARGET_OS_SIMULATOR
    NSDictionary<NSString *, NSString *> *environment = NSProcessInfo.processInfo.environment;
    NSString *role = environment[@"MELEEPAD_NETPLAY_AUTO_ROLE"].lowercaseString;
    if ([role isEqualToString:@"ui"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self gameOverlayRequestsOnlinePlay:self->_overlay];
        });
        return;
    }
    if (![role isEqualToString:@"host"] && ![role isEqualToString:@"join"])
        return;

    NSString *nickname = environment[@"MELEEPAD_NETPLAY_AUTO_NICKNAME"] ?: @"Simulator";
    NSString *address = environment[@"MELEEPAD_NETPLAY_AUTO_ADDRESS"] ?: @"127.0.0.1";
    NSInteger requestedPort = [environment[@"MELEEPAD_NETPLAY_AUTO_PORT"] integerValue];
    uint16_t port = requestedPort >= 1 && requestedPort <= UINT16_MAX
        ? (uint16_t)requestedPort : 2626;
    BOOL usingTraversal =
        [environment[@"MELEEPAD_NETPLAY_AUTO_TRAVERSAL"] boolValue];
    _automatedNetplay = YES;
    _onlinePlaySessionRequested = YES;
    MeleePadLog(@"netplay automation requested role=%@ mode=%@ port=%u", role,
              usingTraversal ? @"internet-room" : @"direct", port);

    __weak MeleePadGameViewController *weakSelf = self;
    _coreHost.onNetplayMatchStarted = ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        MeleePadLog(@"netplay automation match started");
        if (strongSelf->_onlinePlayPollTimer != nil) {
            dispatch_source_cancel(strongSelf->_onlinePlayPollTimer);
            strongSelf->_onlinePlayPollTimer = nil;
        }
    };
    _coreHost.onNetplayMatchEnded = ^{
        MeleePadLog(@"netplay automation match ended");
    };

    void (^completion)(NSString *) = ^(NSString *error) {
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        if (error.length > 0) {
            MeleePadLog(@"netplay automation failed: %@", error);
            return;
        }
        [strongSelf->_coreHost setNetplayReady:YES];
        [strongSelf startOnlinePlayPolling];
    };
    if ([role isEqualToString:@"host"]) {
        [_coreHost beginNetplayHostingWithNickname:nickname port:port
                                    usingTraversal:usingTraversal
                                   automaticBuffer:YES bufferFrames:2
                                         completion:completion];
    } else {
        [_coreHost beginNetplayJoiningAddress:address nickname:nickname port:port
                               usingTraversal:usingTraversal
                              automaticBuffer:YES bufferFrames:2
                                    completion:completion];
    }
#endif
}

// Physical-device launches cannot refer to the host's /tmp. devicectl copies
// into the app data container, whose actual temporary directory is returned by
// NSTemporaryDirectory(). Keep the command-line hook usable for both the
// Simulator's host path and the device's injected ISO.
- (NSString *)resolvedImportTestPath:(NSString *)requestedPath {
    if ([[NSFileManager defaultManager] fileExistsAtPath:requestedPath])
        return requestedPath;
    if (![requestedPath hasPrefix:@"/"]) {
        NSString *sandboxPath = [NSHomeDirectory() stringByAppendingPathComponent:requestedPath];
        if ([[NSFileManager defaultManager] fileExistsAtPath:sandboxPath])
            return sandboxPath;
    }
    NSString *prefix = @"/tmp/";
    if ([requestedPath hasPrefix:prefix]) {
        NSString *relativePath = [requestedPath substringFromIndex:prefix.length];
        NSString *sandboxPath = [NSTemporaryDirectory() stringByAppendingPathComponent:relativePath];
        if ([[NSFileManager defaultManager] fileExistsAtPath:sandboxPath])
            return sandboxPath;
    }
    return requestedPath;
}

- (BOOL)importSlippiAccountFromPath:(NSString *)path error:(NSString **)error {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
    if (size == 0 || size > 16 * 1024) {
        if (error != nullptr)
            *error = @"The private Slippi account file is missing or too large.";
        return NO;
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0 || data.length != size) {
        if (error != nullptr)
            *error = @"The private Slippi account file could not be read.";
        return NO;
    }
    if (_slippiHost == nil)
        _slippiHost = [[MeleePadSlippiHost alloc]
            initWithLayer:(CAMetalLayer *)_gameView.layer];
    NSString *storeError = nil;
    if (![_slippiHost storeAccountData:data error:&storeError]) {
        if (error != nullptr)
            *error = storeError ?: @"The private Slippi account file was rejected.";
        return NO;
    }
    NSError *removeError = nil;
    if (![fileManager removeItemAtPath:path error:&removeError]) {
        [_slippiHost removeImportedAccount];
        if (error != nullptr)
            *error = @"MeleePad stored no account because the private import file could not be removed.";
        return NO;
    }
    return YES;
}

- (NSString *)modulePathFromConfiguration:(NSDictionary *)configuration
                              forSlippi:(BOOL)forSlippi {
    NSInteger revision = [MeleePadSettings sharedSettings].gameRevision;
    NSString *key = [NSString stringWithFormat:@"r%ld", (long)revision];
    NSString *moduleMapKey = forSlippi ? @"DevSlippiModulesByRevision" :
        @"DevModulesByRevision";
    NSString *hostPath = configuration[moduleMapKey][key];
    if (hostPath.length == 0 && revision == 0)
        hostPath = configuration[forSlippi ? @"DevSlippiModulePath" : @"DevModulePath"];
    if (hostPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:hostPath])
        return hostPath;

    NSString *deviceRelativePath = nil;
    if (forSlippi) {
        deviceRelativePath = configuration[@"DeviceBundledSlippiModuleRelativePath"];
        if (deviceRelativePath.length == 0 && revision == 2)
            deviceRelativePath = @"gGALE01r2_slippi_recomp.dylib";
        if (deviceRelativePath.length == 0)
            deviceRelativePath = configuration[@"DeviceSlippiModuleRelativePath"];
    } else {
        if ([configuration[@"DeviceBundledGameRevision"] integerValue] == revision)
            deviceRelativePath = configuration[@"DeviceBundledOriginalModuleRelativePath"];
        if (deviceRelativePath.length == 0)
            deviceRelativePath = revision == 2 ? @"gGALE01r2_recomp.dylib" :
                configuration[@"DeviceModuleRelativePath"];
    }
#if !TARGET_OS_SIMULATOR
    // Legacy provisioning files may contain Simulator-only host paths.
    // Device installs always use this stable, sandbox-relative module name.
    if (deviceRelativePath.length == 0 && !forSlippi)
        deviceRelativePath = @"gGALE01_recomp.dylib";
#endif
    if (deviceRelativePath.length > 0) {
        NSString *temporaryPath =
            [NSTemporaryDirectory() stringByAppendingPathComponent:deviceRelativePath];
        if ([[NSFileManager defaultManager] fileExistsAtPath:temporaryPath])
            return temporaryPath;

        // Local device builds can carry the signed, user-generated module in
        // the app bundle when CoreDevice temporary-file uploads are unavailable.
        NSString *bundledPath =
            [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:deviceRelativePath];
        if ([[NSFileManager defaultManager] fileExistsAtPath:bundledPath])
            return bundledPath;
        return temporaryPath;
    }
    return hostPath;
}

- (void)startFPSMonitor {
    static dispatch_source_t fpsTimer;
    if (fpsTimer)
        return;
    fpsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                      dispatch_get_main_queue());
    dispatch_source_set_timer(fpsTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              1.0 * NSEC_PER_SEC, 0);
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_source_set_event_handler(fpsTimer, ^{
        [weakSelf updateFPSLabel];
    });
    dispatch_resume(fpsTimer);
}

- (void)updateFPSLabel {
    [self reconcileControllersForReason:@"periodic"];
    [self updateSlippiConnectionBanner];
    BOOL applicationActive = UIApplication.sharedApplication.applicationState ==
        UIApplicationStateActive;
    double fps = applicationActive ? [_coreHost currentFPS] : 0.0;
    if (!applicationActive) {
        _performanceLogSeconds = 0;
        _hasPerformanceUsageBaseline = NO;
    }
    if (fps > 0.0) {
        _bootStatusLabel.hidden = YES;
        [_bootActivityIndicator stopAnimating];
        if (++_performanceLogSeconds >= 10) {
            _performanceLogSeconds = 0;
            NSProcessInfo *processInfo = NSProcessInfo.processInfo;
            double cpuSeconds = 0.0;
            double residentMiB = 0.0;
            NSTimeInterval uptime = processInfo.systemUptime;
            BOOL hasUsage = MeleePadProcessUsage(&cpuSeconds, &residentMiB);
            double appCPUPercent = -1.0;
            NSTimeInterval usageInterval = 0.0;
            if (hasUsage && _hasPerformanceUsageBaseline &&
                uptime > _lastPerformanceUptime) {
                usageInterval = uptime - _lastPerformanceUptime;
                appCPUPercent = 100.0 * (cpuSeconds - _lastPerformanceCPUSeconds) /
                                usageInterval;
            }
            if (hasUsage) {
                _lastPerformanceCPUSeconds = cpuSeconds;
                _lastPerformanceUptime = uptime;
                _hasPerformanceUsageBaseline = YES;
            }
            NSString *topThreads = MeleePadTopThreadUsage(usageInterval);
            _lastPerformanceSummary = [NSString stringWithFormat:
                @"fps=%.1f vps=%.1f speedRatio=%.3f efb=%@ renderScale=%ld aspect=%ld "
                 @"thermal=%@ lowPower=%d appCPU=%.1f residentMiB=%.1f topThreads=%@",
                      fps, [_coreHost currentVPS], [_coreHost currentSpeed],
                      [_coreHost efbResolution],
                      (long)[MeleePadSettings sharedSettings].renderScale,
                      (long)[MeleePadSettings sharedSettings].aspectRatioMode,
                      MeleePadThermalStateName(processInfo.thermalState),
                      processInfo.isLowPowerModeEnabled, appCPUPercent, residentMiB,
                      topThreads];
            NSString *graphics = [[_coreHost diagnosticSummary]
                stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            MeleePadLog(@"performance %@ %@ %@", _lastPerformanceSummary,
                        [_coreHost takeGameplayTimingSummary], graphics);
        }
    } else if (_coreHost != nil && !_bootStatusLabel.hidden &&
               _bootActivityIndicator.isAnimating) {
        _performanceLogSeconds = 0;
        NSString *startup = [_coreHost startupStatus];
        _bootStatusLabel.text = startup ?: @"Waiting for first frame…";
        _bootStatusLabel.accessibilityLabel = startup ?: @"Waiting for first frame";
    }

    if (![MeleePadSettings sharedSettings].showFPSCounter) {
        _fpsLabel.hidden = YES;
        return;
    }
    if (fps > 0.0) {
        // Melee is a native 60 FPS game. Speed and VPS are retained in the
        // diagnostic telemetry rather than cluttering this overlay.
        _fpsLabel.text = [NSString stringWithFormat:@"%.1f FPS", fps];
        _fpsLabel.hidden = NO;
        NSLog(@"[MeleePad] FPS: %.1f  EFB: %@", fps, [_coreHost efbResolution]);
    } else {
        _fpsLabel.hidden = YES;
    }
}

- (void)updateSlippiConnectionBanner {
    MeleePadSlippiConnectionSample sample;
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive &&
        _homeView == nil && _slippiHost.isRunning) {
        MeleePadSlippiConnectionMetrics metrics = [_slippiHost connectionMetrics];
        sample = {metrics.connected, metrics.gameActive, metrics.pingSamples,
                  metrics.pingTotalUs, metrics.rollbackStalls};
    }
    MeleePadSlippiConnectionResult result = _connectionQuality.Update(sample);
    if (result.state != _lastConnectionState) {
        MeleePadLog(@"Slippi peer connection state=%d averageMs=%u",
                    static_cast<int>(result.state), result.average_ms);
        _lastConnectionState = result.state;
    }
    NSString *message = nil;
    UIColor *accent = UIColor.systemGreenColor;
    switch (result.state) {
    case MeleePadSlippiConnectionState::Disconnected:
        break;
    case MeleePadSlippiConnectionState::Measuring:
        // The connection check remains available in the menu; don't occupy
        // the match HUD while the first peer samples are arriving.
        break;
    case MeleePadSlippiConnectionState::Steady:
        if (_slippiNetworkPath == MeleePadNetworkPathCellular) {
            message = [NSString stringWithFormat:@"Cellular · %u ms ping", result.average_ms];
            accent = UIColor.systemOrangeColor;
        }
        break;
    case MeleePadSlippiConnectionState::HighLatency:
        message = [NSString stringWithFormat:@"High ping · %u ms", result.average_ms];
        accent = UIColor.systemOrangeColor;
        break;
    case MeleePadSlippiConnectionState::SevereLatency:
        message = [NSString stringWithFormat:@"Severe ping · %u ms", result.average_ms];
        accent = UIColor.systemRedColor;
        break;
    case MeleePadSlippiConnectionState::Stalling:
        message = @"Rollback stalls · network / device";
        accent = UIColor.systemRedColor;
        break;
    case MeleePadSlippiConnectionState::NoFreshPing:
        message = @"Peer ping unavailable";
        accent = UIColor.systemOrangeColor;
        break;
    }
    _connectionBanner.hidden = message == nil;
    _connectionBannerText.text = message;
    _connectionBanner.layer.borderColor = accent.CGColor;
    _connectionBannerText.accessibilityLabel = message;
}

- (void)userDidTakeScreenshot:(NSNotification *)notification {
    (void)notification;
    _lastScreenshotMarker = NSDate.date;
    NSString *context = [[self gameOverlayDiagnosticContext:_overlay]
        stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    MeleePadLog(@"diagnostic marker reason=user-screenshot %@", context);
}

- (void)observeControllers {
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(controllerDidConnect:)
                                                 name:GCControllerDidConnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(controllerDidDisconnect:)
                                                 name:GCControllerDidDisconnectNotification
                                               object:nil];
    [self reconcileControllersForReason:@"launch"];
    [self startNSOControllers];
    if (GCController.controllers.count == 0) {
        MeleePadLog(@"controller discovery started reason=launch");
        __weak MeleePadGameViewController *weakSelf = self;
        [GCController startWirelessControllerDiscoveryWithCompletionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{
                MeleePadGameViewController *strongSelf = weakSelf;
                if (strongSelf == nil)
                    return;
                MeleePadLog(@"controller discovery completed count=%lu",
                          (unsigned long)GCController.controllers.count);
                [strongSelf reconcileControllersForReason:@"discovery-complete"];
            });
        }];
    }
}

- (void)controllerDidConnect:(NSNotification *)notification {
    GCController *controller = notification.object;
    uintptr_t instance = MeleePadControllerInstanceID(controller);
    MeleePadLog(@"controller connected instance=%@ vendor=%@ category=%@ extended=%d count=%lu",
              MeleePadControllerInstanceName(instance),
              controller.vendorName ?: @"unknown", controller.productCategory ?: @"unknown",
              controller.extendedGamepad != nil, (unsigned long)GCController.controllers.count);
    [self reconcileControllersForReason:@"connect"];
}

- (void)controllerDidDisconnect:(NSNotification *)notification {
    GCController *controller = notification.object;
    uintptr_t instance = MeleePadControllerInstanceID(controller);
    NSInteger slot = _controllerSlots.SlotFor(instance);
    MeleePadLog(@"controller disconnected instance=%@ slot=%ld vendor=%@ count=%lu",
              MeleePadControllerInstanceName(instance), (long)(slot >= 0 ? slot + 1 : 0),
              controller.vendorName ?: @"unknown", (unsigned long)GCController.controllers.count);
    [self reconcileControllersForReason:@"disconnect"];
}

/* Analog triggers carry L/R pressure (FLUDD), the left shoulder is Z,
 * the right shoulder is medium analog R, menu is Start, and the D-pad maps
 * to D-pad bits. */
- (void)configureController:(GCController *)controller playerSlot:(NSInteger)slot {
    GCExtendedGamepad *gamepad = controller.extendedGamepad;
    if (gamepad == nil) {
        MeleePadLog(@"controller ignored instance=%@ vendor=%@ reason=no extended gamepad profile",
                  MeleePadControllerInstanceName(MeleePadControllerInstanceID(controller)),
                  controller.vendorName ?: @"unknown");
        return;
    }
    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    MeleePadLog(@"controller configured instance=%@ slot=%ld vendor=%@ category=%@ rightStickSmash=%d",
              MeleePadControllerInstanceName(MeleePadControllerInstanceID(controller)),
              (long)(slot + 1), controller.vendorName ?: @"unknown",
              controller.productCategory ?: @"unknown", settings.rightStickSmashAttacks);
    __weak MeleePadGameViewController *weakSelf = self;
    __weak GCController *weakController = controller;
    gamepad.valueChangedHandler = ^(GCExtendedGamepad *pad, GCControllerElement *element) {
        (void)element;
        dispatch_async(dispatch_get_main_queue(), ^{
            MeleePadGameViewController *strongSelf = weakSelf;
            GCController *strongController = weakController;
            if (strongSelf != nil && strongController != nil)
                [strongSelf publishInputFromController:strongController gamepad:pad];
        });
    };
    [self publishInputFromController:controller gamepad:gamepad];
}

// NSO GameCube controllers have no iOS driver; MeleePad connects up to four
// itself. The first is player one, the others take ports 2-4.
- (void)startNSOControllers {
    __weak MeleePadGameViewController *weakSelf = self;
    MeleePadNSOGCBridge *bridge = [MeleePadNSOGCBridge sharedBridge];
    bridge.connectionChangedHandler = ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf != nil)
            [strongSelf->_overlay refreshControllerVisibility];
    };
    bridge.playerOneInputHandler = ^{
        [weakSelf publishInputSoon];
    };
    bridge.portInputHandler = ^(NSInteger port, MeleePadInputState state) {
        if (MeleePadNativeHost.isSessionActive)
            [MeleePadNativeHost publishInput:state port:port];
        else
            [MeleePadCoreHost publishInput:state port:port];
    };
    bridge.portConnectionHandler = ^(NSInteger port, BOOL connected) {
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        // Online matches keep the port layout Slippi set up.
        if (connected && strongSelf->_slippiHost.isRunning) {
            MeleePadLog(@"nsogc player %ld not plugged in during an online match", (long)port + 1);
            return;
        }
        [strongSelf->_coreHost setControllerConnected:connected port:port];
    };
    [bridge start];
}

- (void)publishInputFromController:(GCController *)controller
                           gamepad:(GCExtendedGamepad *)gamepad {
    NSArray<GCController *> *currentControllers = GCController.controllers;
    if ([currentControllers indexOfObjectIdenticalTo:controller] == NSNotFound) {
        uintptr_t instance = MeleePadControllerInstanceID(controller);
        MeleePadLog(@"controller stale callback instance=%@ slot=%ld action=reconcile",
                  MeleePadControllerInstanceName(instance),
                  (long)(_controllerSlots.SlotFor(instance) + 1));
        [self reconcileControllersForReason:@"stale-callback"];
        return;
    }

    uintptr_t instance = MeleePadControllerInstanceID(controller);
    if (_controllerSlots.SlotFor(instance) != 0)
        return;
    // A connected NSO GameCube controller is player one.
    if ([MeleePadNSOGCBridge sharedBridge].playerOneConnected)
        return;

    // Every callback is a complete snapshot. Leaving buttons uninitialized
    // made random button edges overflow the old fixed-size pipe buffer.
    MeleePadInputState state = {};
    state.connected = 1;
    state.buttons |= MeleePadApplyControllerButtonMapping(
        [MeleePadControllerMappingStore mapping], MeleePadPressedFaceButtons(gamepad));
    if (gamepad.buttonMenu.isPressed) state.buttons |= MeleePadButtonStart;
    if (gamepad.dpad.up.isPressed) state.buttons |= MeleePadButtonDpadUp;
    if (gamepad.dpad.down.isPressed) state.buttons |= MeleePadButtonDpadDown;
    if (gamepad.dpad.left.isPressed) state.buttons |= MeleePadButtonDpadLeft;
    if (gamepad.dpad.right.isPressed) state.buttons |= MeleePadButtonDpadRight;
    state.stickX = (int8_t)std::lround(gamepad.leftThumbstick.xAxis.value * 127.0f);
    state.stickY = (int8_t)std::lround(gamepad.leftThumbstick.yAxis.value * 127.0f);
    state.cStickX = (int8_t)std::lround(gamepad.rightThumbstick.xAxis.value * 127.0f);
    state.cStickY = (int8_t)std::lround(gamepad.rightThumbstick.yAxis.value * 127.0f);
    state.triggerL = (uint8_t)std::lround(gamepad.leftTrigger.value * 255.0f);
    uint8_t physicalTriggerR =
        (uint8_t)std::lround(gamepad.rightTrigger.value * 255.0f);
    state.triggerR = MeleePadControllerRightTriggerPressure(
        physicalTriggerR, gamepad.rightShoulder.isPressed);
    if (state.triggerL > 30) state.buttons |= MeleePadButtonL;
    if (physicalTriggerR > 30) state.buttons |= MeleePadButtonR;
    [[MeleePadInputMixer sharedMixer] setInputState:state fromTouch:NO];
    [self publishInputSoon];
}

- (void)reconcileControllersForReason:(NSString *)reason {
    NSArray<GCController *> *currentControllers = GCController.controllers;
    std::vector<uintptr_t> currentInstances;
    for (GCController *controller in currentControllers) {
        if (controller.extendedGamepad != nil)
            currentInstances.push_back(MeleePadControllerInstanceID(controller));
    }

    MeleePadControllerReconcileResult result = _controllerSlots.Reconcile(currentInstances);
    for (const MeleePadControllerSlotChange &change : result.removed) {
        NSNumber *key = @(change.instance);
        GCController *staleController = _configuredControllers[key];
        staleController.extendedGamepad.valueChangedHandler = nil;
        staleController.playerIndex = GCControllerPlayerIndexUnset;
        [_configuredControllers removeObjectForKey:key];
        if (change.slot == 0)
            [[MeleePadInputMixer sharedMixer] clearInputFromTouch:NO];
        MeleePadLog(@"controller reconciled reason=%@ instance=%@ slot=%ld status=%@",
                  reason, MeleePadControllerInstanceName(change.instance),
                  (long)(change.slot + 1), @"removed");
    }

    if (!result.removed.empty() || !result.assigned.empty())
        [_overlay refreshControllerVisibility];

    BOOL logRetained = ![reason isEqualToString:@"periodic"];
    for (GCController *controller in currentControllers) {
        if (controller.extendedGamepad == nil)
            continue;
        uintptr_t instance = MeleePadControllerInstanceID(controller);
        NSInteger slot = _controllerSlots.SlotFor(instance);
        if (slot < 0) {
            if (logRetained) {
                MeleePadLog(@"controller reconciled reason=%@ instance=%@ slot=0 status=%@",
                          reason, MeleePadControllerInstanceName(instance), @"no-free-slot");
            }
            continue;
        }

        NSNumber *key = @(instance);
        BOOL newlyConfigured = _configuredControllers[key] != controller;
        controller.playerIndex = MeleePadPlayerIndexForSlot(slot);
        if (newlyConfigured) {
            _configuredControllers[key] = controller;
            [self configureController:controller playerSlot:slot];
        }
        if (newlyConfigured || logRetained) {
            MeleePadLog(@"controller reconciled reason=%@ instance=%@ slot=%ld status=%@",
                      reason, MeleePadControllerInstanceName(instance), (long)(slot + 1),
                      newlyConfigured ? @"assigned" : @"retained");
        }
    }

    GCController *playerOne = [self controllerForPlayerSlot:0];
    if (playerOne != nil)
        [self publishInputFromController:playerOne gamepad:playerOne.extendedGamepad];
}

- (nullable GCController *)controllerForPlayerSlot:(NSInteger)slot {
    if (slot < 0 || slot >= (NSInteger)MeleePadControllerSlots::kMaxPlayers)
        return nil;
    uintptr_t instance = _controllerSlots.InstanceAt((std::size_t)slot);
    return instance == 0 ? nil : _configuredControllers[@(instance)];
}

- (void)settingsChanged:(NSNotification *)notification {
    // NSUserDefaults notifications can originate on system background threads.
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self settingsChanged:notification]; });
        return;
    }
    if (_homeView != nil) _homeSettingsButton.menu = [_overlay startupMenu];
    (void)notification;
    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    [_coreHost setRenderScale:settings.renderScale];
    [_coreHost setAspectRatioMode:settings.aspectRatioMode];
    [_slippiHost setRenderScale:settings.renderScale];
    [_slippiHost setAspectRatioMode:settings.aspectRatioMode];
    [_coreHost setModernCStickHorizontal:settings.modernCStickHorizontal];
    [self updateFPSLabel];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CAMetalLayer *layer = (CAMetalLayer *)_gameView.layer;
    layer.drawableSize = CGSizeMake(CGRectGetWidth(_gameView.bounds) * MeleePadDrawableScale,
                                    CGRectGetHeight(_gameView.bounds) * MeleePadDrawableScale);
    if (!CGSizeEqualToSize(_lastLoggedDrawableSize, layer.drawableSize)) {
        _lastLoggedDrawableSize = layer.drawableSize;
        MeleePadLog(@"layout bounds=%@ game=%@ drawable=%@",
                  NSStringFromCGRect(self.view.bounds),
                  NSStringFromCGRect(_gameView.bounds),
                  NSStringFromCGSize(layer.drawableSize));
    }
    CGRect safe = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat statusWidth = MIN(420.0, CGRectGetWidth(safe) - 32.0);
    _bootActivityIndicator.center = CGPointMake(CGRectGetMidX(safe),
                                                CGRectGetMidY(safe) - 34.0);
    if (_gameDataImportButton.hidden) {
        _bootStatusLabel.frame = CGRectMake(CGRectGetMidX(safe) - statusWidth / 2.0,
                                            CGRectGetMidY(safe) - 4.0,
                                            statusWidth, 80.0);
    } else {
        _bootStatusLabel.frame = CGRectMake(CGRectGetMidX(safe) - statusWidth / 2.0,
                                            CGRectGetMidY(safe) - 104.0,
                                            statusWidth, 132.0);
    }
    CGFloat importWidth = MIN(240.0, CGRectGetWidth(safe) - 64.0);
    _gameDataImportButton.frame = CGRectMake(CGRectGetMidX(safe) - importWidth / 2.0,
                                             CGRectGetMidY(safe) + 44.0,
                                             importWidth, 50.0);
    _fpsLabel.frame = CGRectMake(CGRectGetMinX(safe) + 8.0,
                                 CGRectGetMinY(safe) + 8.0,
                                 140.0, 22.0);
    // Slippi's own performance warning uses the top-left; the match timer
    // occupies the top-center. Keep one compact warning below our menu button.
    CGFloat bannerWidth = MIN(260.0, MAX(0.0, CGRectGetWidth(safe) - 24.0));
    _connectionBanner.frame = CGRectMake(CGRectGetMaxX(safe) - bannerWidth - 8.0,
        CGRectGetMinY(safe) + 60.0, bannerWidth, 32.0);
    _connectionBannerText.frame = CGRectInset(_connectionBanner.bounds, 8.0, 2.0);
}

- (void)displayConfigurationChanged:(NSNotification *)notification {
    UIScreen *screen = [notification.object isKindOfClass:UIScreen.class]
        ? notification.object : UIScreen.mainScreen;
    MeleePadLog(@"display event=%@ bounds=%@ nativeBounds=%@ scale=%.2f nativeScale=%.2f maxFPS=%ld",
              notification.name,
              NSStringFromCGRect(screen.bounds), NSStringFromCGRect(screen.nativeBounds),
              screen.scale, screen.nativeScale, (long)screen.maximumFramesPerSecond);
}

- (void)slippiAudioRouteChanged:(NSNotification *)notification {
    (void)notification;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_homeView != nil)
            [self showHomeForRevision:MeleePadRevisionAtRoot(
                [MeleePadSettings sharedSettings].extractedGameRoot)];
    });
}

- (void)playFromHome {
    NSInteger revision = MeleePadRevisionAtRoot([MeleePadSettings sharedSettings].extractedGameRoot);
    if ([self availableDiscImagePathForRevision:revision].length == 0) {
        [self presentGameDataImport];
        return;
    }
    if (![self hasNativeModuleForRevision:revision slippi:NO]) {
        [self presentOriginalModuleSetup];
        return;
    }
    _slippiRequested = NO;
    _playRequested = YES;
    [_homeView removeFromSuperview];
    _homeView = nil;
    _homeShown.store(false);
    _overlay.hidden = NO;
    [self startGameIfProvisioned];
}

- (void)playSlippiFromHome {
    NSInteger revision = MeleePadRevisionAtRoot([MeleePadSettings sharedSettings].extractedGameRoot);
    if (![self checkSlippiInstallForRevision:revision])
        return;
    if (_slippiHost == nil)
        _slippiHost = [[MeleePadSlippiHost alloc]
            initWithLayer:(CAMetalLayer *)_gameView.layer];
    if (![_slippiHost hasImportedAccount]) {
        [self presentSlippiAccountImportAndStart:YES];
        return;
    }
    [self startSlippiFromCurrentGame];
}

- (void)startSlippiFromCurrentGame {
    if (_slippiHost.isRunning) {
        UIAlertController *status = [UIAlertController
            alertControllerWithTitle:@"Slippi Multiplayer"
            message:[NSString stringWithFormat:@"Status when opened:\n%@\n\nRanked, Unranked, Direct, Teams, and Party are enabled for testing. Account eligibility and mode availability are determined by Slippi.",
                     [_slippiHost matchmakingStatusSummary]]
            preferredStyle:UIAlertControllerStyleAlert];
        [status addAction:[UIAlertAction actionWithTitle:@"Return to Game"
            style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:status animated:YES completion:nil];
        return;
    }
    if (_slippiHost == nil)
        _slippiHost = [[MeleePadSlippiHost alloc]
            initWithLayer:(CAMetalLayer *)_gameView.layer];
    NSInteger revision = MeleePadRevisionAtRoot([MeleePadSettings sharedSettings].extractedGameRoot);
    if (![self checkSlippiInstallForRevision:revision])
        return;
    if (![_slippiHost hasImportedAccount]) {
        [self presentSlippiAccountImportAndStart:YES];
        return;
    }
    _slippiRequested = YES;
    _playRequested = YES;
    if (_coreHost != nil) {
        [_coreHost stop];
        [self dropCoreHost];
    }
    [self startGameIfProvisioned];
}

- (BOOL)hasNativeModuleForRevision:(NSInteger)revision slippi:(BOOL)slippi {
    // The resolver reads the selected revision from Settings. Check that the
    // Home revision matches it before claiming either module is available.
    if (revision < 0 || revision != [MeleePadSettings sharedSettings].gameRevision ||
        (slippi && revision != 2))
        return NO;
    // v1.02 Original Melee runs on the native engine when this build has it.
    if (!slippi && [MeleePadNativeHost canRunRevision:revision
                                       discImagePath:[self availableDiscImagePathForRevision:revision]])
        return YES;
    NSString *configPath = [NSBundle.mainBundle pathForResource:@"dev-config" ofType:@"plist"];
    NSDictionary *config = configPath ? [NSDictionary dictionaryWithContentsOfFile:configPath] : @{};
    NSString *modulePath = [self modulePathFromConfiguration:config forSlippi:slippi];
    if (modulePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:modulePath])
        return NO;
    if (revision != 2)
        return YES;
    NSString *identity = [NSString stringWithContentsOfFile:
        [modulePath stringByAppendingString:@".dol-sha256"]
        encoding:NSUTF8StringEncoding error:nil];
    identity = [identity stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [identity isEqualToString:MeleePadRevision(revision)[@"dol_sha256"]];
}

- (void)presentOriginalModuleSetup {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Finish Melee Setup"
        message:@"Your game data is ready, but this app has no matching game module. The published app contains no game code: on a Mac, PadMint makes it from your own disc and adds it to the app. Reimporting the disc here cannot add it."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"How to Get It"
        style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
            (void)action;
            NSURL *url = [NSURL URLWithString:@"https://github.com/chrissotraidis/meleepad#get-meleepad"];
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Close"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)availableDiscImagePathForRevision:(NSInteger)revision {
    NSString *supportRoot = [self meleePadSupportRoot];
    NSString *gameData = [supportRoot stringByAppendingPathComponent:
        revision == 2 ? @"GameData-r2" : @"GameData"];
    NSString *configPath = [NSBundle.mainBundle pathForResource:@"dev-config" ofType:@"plist"];
    NSDictionary *config = configPath ? [NSDictionary dictionaryWithContentsOfFile:configPath] : @{};
    NSString *bundledDisc = nil;
#if !TARGET_OS_SIMULATOR
    NSString *relative = config[@"DeviceBundledDiscImageRelativePath"];
    if (relative.length > 0)
        bundledDisc = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:relative];
#endif
    const auto found = MeleePadDiscAvailability::Find(
        MeleePadFilePath(gameData),
        MeleePadFilePath([MeleePadSettings sharedSettings].retainedGameDataPath),
        MeleePadFilePath(bundledDisc), TARGET_OS_SIMULATOR);
    return found.empty() ? @"" : [NSString stringWithUTF8String:found.c_str()] ?: @"";
}

- (BOOL)checkSlippiInstallForRevision:(NSInteger)revision {
    BOOL moduleReady = [self hasNativeModuleForRevision:revision slippi:YES];
    BOOL discReady = revision == 2 &&
        [self availableDiscImagePathForRevision:revision].length > 0;
    if (revision == 2 && moduleReady && discReady)
        return YES;
    BOOL needsGameData = revision < 0;
    BOOL needsRevision = revision >= 0 && revision != 2;
    BOOL needsDisc = revision == 2 && moduleReady && !discReady;
    NSString *message = nil;
    if (needsGameData) {
        message = @"Import your own supported Melee image first. Online play also needs a matching native Slippi module in a locally built, signed app; importing an image or account cannot add that module.";
    } else if (needsRevision) {
        message = @"Native Slippi needs USA Melee v1.02. Choose or import your own v1.02 image before starting online play. Your v1.00 data and saves remain separate.";
    } else if (needsDisc) {
        message = @"The extracted v1.02 files are present, but the retained disc image is missing. Reimport your own v1.02 image to restore it; your saves remain separate.";
    } else {
        message = @"This app has game data, but its native Slippi module is missing or does not match. The public IPA is a module-free shell. Importing an image or account cannot make it playable; build and sign a complete app on your Mac.";
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Finish Slippi Setup"
        message:message
        preferredStyle:UIAlertControllerStyleAlert];
    if (needsGameData || needsRevision || needsDisc) {
        [alert addAction:[UIAlertAction actionWithTitle:
            needsRevision ? @"Choose Version or Import" :
                needsDisc ? @"Reimport Game Data" : @"Import Game Data"
            style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
                (void)action;
                [self presentGameDataImport];
            }]];
    }
    if (!needsDisc) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Build Instructions"
            style:UIAlertActionStyleDefault handler:^(__kindof UIAlertAction *action) {
                (void)action;
                NSURL *url = [NSURL URLWithString:@"https://github.com/chrissotraidis/meleepad/blob/main/docs/SLIPPI-BUILD.md"];
                [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
            }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Close"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
    return NO;
}

- (void)showHomeForRevision:(NSInteger)revision {
    [_homeView removeFromSuperview];
    [_bootActivityIndicator stopAnimating];
    _bootStatusLabel.hidden = YES;
    _overlay.hidden = YES;
    BOOL gameFilesReady = revision >= 0;
    BOOL discReady = gameFilesReady &&
        [self availableDiscImagePathForRevision:revision].length > 0;
    BOOL gameDataReady = gameFilesReady && discReady;
    BOOL originalModuleReady = [self hasNativeModuleForRevision:revision slippi:NO];
    BOOL originalReady = gameDataReady && originalModuleReady;
    BOOL slippiModuleReady = [self hasNativeModuleForRevision:revision slippi:YES];
    BOOL compact = CGRectGetHeight(self.view.bounds) < 500;
    UIColor *amber = [UIColor colorWithRed:1 green:0.69 blue:0.20 alpha:1];
    UIColor *muted = [UIColor colorWithRed:0.66 green:0.72 blue:0.86 alpha:1];
    _homeView = [UIView new];
    _homeShown.store(true);
    _homeView.backgroundColor = [UIColor colorWithRed:0.025 green:0.035 blue:0.085 alpha:1];
    _homeView.frame = self.view.bounds;
    _homeView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_homeView];

    UIStackView *layout = [UIStackView new];
    layout.axis = UILayoutConstraintAxisHorizontal;
    layout.spacing = compact ? 24 : 48;
    layout.alignment = UIStackViewAlignmentCenter;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [_homeView addSubview:layout];

    UIStackView *identity = [UIStackView new];
    identity.axis = UILayoutConstraintAxisVertical;
    identity.spacing = compact ? 6 : 14;
    identity.alignment = UIStackViewAlignmentCenter;
    [layout addArrangedSubview:identity];
    UIImageView *emblem = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"HomeEmblem"]];
    emblem.contentMode = UIViewContentModeScaleAspectFit;
    emblem.isAccessibilityElement = NO;
    [identity addArrangedSubview:emblem];
    [emblem.widthAnchor constraintEqualToAnchor:identity.widthAnchor].active = YES;
    [emblem.heightAnchor constraintEqualToAnchor:emblem.widthAnchor].active = YES;
    UILabel *brand = [UILabel new];
    brand.text = @"MELEEPAD";
    UIFontDescriptor *heavy = [[UIFont systemFontOfSize:compact ? 30 : 48 weight:UIFontWeightBlack]
        .fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitItalic];
    brand.font = [UIFont fontWithDescriptor:heavy size:0];
    brand.textColor = UIColor.whiteColor;
    brand.adjustsFontSizeToFitWidth = YES;
    brand.minimumScaleFactor = 0.7;
    [identity addArrangedSubview:brand];

    UIView *panel = [UIView new];
    panel.backgroundColor = [UIColor colorWithRed:0.075 green:0.095 blue:0.20 alpha:1];
    panel.layer.cornerRadius = compact ? 20 : 28;
    panel.layer.borderWidth = 1;
    panel.layer.borderColor = [UIColor colorWithRed:0.23 green:0.29 blue:0.48 alpha:1].CGColor;
    [layout addArrangedSubview:panel];
    UIStackView *content = [UIStackView new];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = compact ? 8 : 20;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [panel addSubview:content];
    UILabel *title = [UILabel new];
    title.text = @"MeleePad";
    title.font = [UIFont systemFontOfSize:compact ? 24 : 38 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;
    [content addArrangedSubview:title];
    _homeStatusLabel = [UILabel new];
    _homeStatusLabel.text = gameDataReady
        ? [NSString stringWithFormat:@"%@  ·  Game data ready", MeleePadRevisionLabel(revision)]
        : gameFilesReady ? @"Game files found · retained disc image missing."
        : @"Bring your own USA v1.02 or v1.00 disc image.";
    _homeStatusLabel.font = [UIFont systemFontOfSize:compact ? 13 : 15 weight:UIFontWeightMedium];
    _homeStatusLabel.textColor = gameDataReady ? [UIColor colorWithRed:0.42 green:0.89 blue:0.75 alpha:1] : muted;
    _homeStatusLabel.numberOfLines = 0;
    [content addArrangedSubview:_homeStatusLabel];

    UIStackView *choices = [UIStackView new];
    // Side by side on every screen: stacked, the two cards overflow a phone.
    choices.axis = UILayoutConstraintAxisHorizontal;
    choices.spacing = compact ? 10 : 12;
    choices.alignment = UIStackViewAlignmentFill;
    choices.distribution = UIStackViewDistributionFillEqually;
    [content addArrangedSubview:choices];

    UIView *(^makeChoiceCard)(NSString *, NSString *, NSString *, UIImage *, UIColor *, SEL, NSString *) =
        ^UIView *(NSString *cardTitle, NSString *cardSubtitle, NSString *buttonTitle,
                  UIImage *buttonImage, UIColor *buttonColor, SEL action, NSString *identifier) {
        UIView *card = [UIView new];
        card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.045];
        card.layer.cornerRadius = compact ? 16 : 20;
        card.layer.borderWidth = 1;
        card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;

        UIStackView *cardContent = [UIStackView new];
        cardContent.axis = UILayoutConstraintAxisVertical;
        cardContent.spacing = compact ? 6 : 10;
        cardContent.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:cardContent];

        UILabel *heading = [UILabel new];
        heading.text = cardTitle;
        heading.font = [UIFont systemFontOfSize:compact ? 16 : 21 weight:UIFontWeightBold];
        heading.textColor = UIColor.whiteColor;
        heading.adjustsFontSizeToFitWidth = YES;
        heading.minimumScaleFactor = 0.8;
        [cardContent addArrangedSubview:heading];

        UILabel *detail = [UILabel new];
        detail.text = cardSubtitle;
        detail.font = [UIFont systemFontOfSize:compact ? 11 : 13 weight:UIFontWeightMedium];
        detail.textColor = muted;
        detail.numberOfLines = 0;
        [cardContent addArrangedSubview:detail];
        // Keep the two buttons level when one card's detail is longer.
        UIView *spacer = [UIView new];
        [spacer setContentHuggingPriority:UILayoutPriorityDefaultLow
                                  forAxis:UILayoutConstraintAxisVertical];
        [cardContent addArrangedSubview:spacer];

        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        UIButtonConfiguration *buttonConfiguration =
            [UIButtonConfiguration filledButtonConfiguration];
        buttonConfiguration.title = buttonTitle;
        buttonConfiguration.image = buttonImage;
        buttonConfiguration.imagePadding = 8;
        buttonConfiguration.baseBackgroundColor = buttonColor;
        buttonConfiguration.baseForegroundColor = [UIColor colorWithRed:0.10 green:0.07 blue:0.02 alpha:1];
        buttonConfiguration.contentInsets = NSDirectionalEdgeInsetsMake(compact ? 9 : 14, 8,
                                                                          compact ? 9 : 14, 8);
        if (compact) {
            buttonConfiguration.imagePadding = 6;
            buttonConfiguration.titleTextAttributesTransformer =
                ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *attributes) {
                    NSMutableDictionary *compactAttributes = [attributes mutableCopy];
                    compactAttributes[NSFontAttributeName] = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
                    return compactAttributes;
                };
            buttonConfiguration.preferredSymbolConfigurationForImage =
                [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold];
        }
        buttonConfiguration.cornerStyle = UIButtonConfigurationCornerStyleMedium;
        button.configuration = buttonConfiguration;
        button.accessibilityIdentifier = identifier;
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
        [cardContent addArrangedSubview:button];

        [NSLayoutConstraint activateConstraints:@[
            [cardContent.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:compact ? 12 : 18],
            [cardContent.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:compact ? -12 : -18],
            [cardContent.topAnchor constraintEqualToAnchor:card.topAnchor constant:compact ? 12 : 18],
            [cardContent.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:compact ? -12 : -18],
            [button.heightAnchor constraintGreaterThanOrEqualToConstant:compact ? 40 : 48],
            [card.heightAnchor constraintGreaterThanOrEqualToConstant:compact ? 0 : 168],
        ]];
        return card;
    };

    [choices addArrangedSubview:(makeChoiceCard(
        @"Original Melee",
        originalReady ? [NSString stringWithFormat:@"%@ ready · standalone play", MeleePadRevisionLabel(revision)]
              : gameDataReady ? @"Matching native game module missing · build a complete app."
              : gameFilesReady ? @"Reimport your disc image to restore local play."
              : @"Play the original game locally with your imported disc image.",
        originalReady ? @"PLAY MELEE" : gameDataReady ? @"BUILD TO PLAY" : @"IMPORT GAME DATA",
        [UIImage systemImageNamed:originalReady ? @"play.fill" :
            gameDataReady ? @"hammer.fill" : @"square.and.arrow.down"],
        amber,
        originalReady ? @selector(playFromHome) :
            gameDataReady ? @selector(presentOriginalModuleSetup) : @selector(presentGameDataImport),
        originalReady ? @"home.play" : gameDataReady ? @"home.build" : @"home.import"))];

    MeleePadSlippiHost *slippiHost = _slippiHost;
    if (slippiHost == nil)
        slippiHost = [[MeleePadSlippiHost alloc] initWithLayer:(CAMetalLayer *)_gameView.layer];
    BOOL slippiAccountReady = [slippiHost hasImportedAccount];
    NSString *slippiDetail = nil;
    if (!gameFilesReady)
        slippiDetail = @"Import game data, then install a build with a matching Slippi module.";
    else if (revision != 2)
        slippiDetail = @"Slippi needs USA v1.02 game data; v1.00 remains available offline.";
    else if (!slippiModuleReady)
        slippiDetail = @"Matching native Slippi module missing or incompatible.";
    else if (!discReady)
        slippiDetail = @"Retained v1.02 disc image missing · reimport your own image.";
    else if (!slippiAccountReady)
        slippiDetail = @"Game and matching module found · import your own Slippi user.json.";
    else
        slippiDetail = [NSString stringWithFormat:@"Game, module and account found · %ldF input delay",
            (long)[MeleePadSettings sharedSettings].slippiInputDelayFrames];
    if (slippiModuleReady && slippiAccountReady && revision == 2 && discReady) {
        NSString *advice = MeleePadSlippiReadinessAdvice(_slippiNetworkPath);
        if (advice.length > 0)
            slippiDetail = [slippiDetail stringByAppendingFormat:@"\n%@", advice];
    }
    [choices addArrangedSubview:(makeChoiceCard(
        @"Slippi Multiplayer", slippiDetail,
        revision == 2 && slippiModuleReady && slippiAccountReady && discReady
            ? @"PLAY SLIPPI" : @"SET UP SLIPPI",
        [UIImage systemImageNamed:@"person.2.wave.2"],
        [UIColor colorWithRed:0.40 green:0.82 blue:0.95 alpha:1],
        @selector(playSlippiFromHome), @"home.slippi"))];

    UIStackView *actions = [UIStackView new];
    actions.spacing = 10;
    actions.distribution = UIStackViewDistributionFillEqually;
    UIButtonConfiguration *configuration = nil;
    [content addArrangedSubview:actions];
    if (gameFilesReady) {
        UIButton *data = [UIButton buttonWithType:UIButtonTypeSystem];
        configuration = [UIButtonConfiguration filledButtonConfiguration];
        configuration.title = @"Game Data";
        configuration.image = [UIImage systemImageNamed:@"opticaldisc"];
        configuration.imagePadding = 7;
        configuration.baseBackgroundColor = [UIColor colorWithRed:0.16 green:0.20 blue:0.35 alpha:1];
        configuration.baseForegroundColor = UIColor.whiteColor;
        configuration.contentInsets = NSDirectionalEdgeInsetsMake(compact ? 9 : 12, 8, compact ? 9 : 12, 8);
        data.configuration = configuration;
        [data addTarget:self action:@selector(presentGameDataImport) forControlEvents:UIControlEventTouchUpInside];
        [actions addArrangedSubview:data];
    }
    _homeSettingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    configuration = [UIButtonConfiguration filledButtonConfiguration];
    configuration.title = @"Settings";
    configuration.image = [UIImage systemImageNamed:@"slider.horizontal.3"];
    configuration.imagePadding = 7;
    configuration.baseBackgroundColor = [UIColor colorWithRed:0.16 green:0.20 blue:0.35 alpha:1];
    configuration.baseForegroundColor = UIColor.whiteColor;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(compact ? 9 : 12, 8, compact ? 9 : 12, 8);
    _homeSettingsButton.configuration = configuration;
    _homeSettingsButton.showsMenuAsPrimaryAction = YES;
    _homeSettingsButton.menu = [_overlay startupMenu];
    [actions addArrangedSubview:_homeSettingsButton];
    UILabel *footer = [UILabel new];
    footer.text = [NSString stringWithFormat:@"MELEEPAD  /  BUILD %@", [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"]];
    footer.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightMedium];
    footer.textColor = muted;
    [content addArrangedSubview:footer];

    CGFloat padding = compact ? 16 : 32;
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:padding],
        [content.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-padding],
        [content.topAnchor constraintEqualToAnchor:panel.topAnchor constant:padding],
        [content.bottomAnchor constraintEqualToAnchor:panel.bottomAnchor constant:-padding],
        [identity.widthAnchor constraintEqualToAnchor:layout.widthAnchor multiplier:compact ? 0.30 : 0.38],
        [layout.centerXAnchor constraintEqualToAnchor:_homeView.safeAreaLayoutGuide.centerXAnchor],
        [layout.centerYAnchor constraintEqualToAnchor:_homeView.safeAreaLayoutGuide.centerYAnchor],
        [layout.leadingAnchor constraintGreaterThanOrEqualToAnchor:_homeView.safeAreaLayoutGuide.leadingAnchor constant:24],
        [layout.trailingAnchor constraintLessThanOrEqualToAnchor:_homeView.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [layout.widthAnchor constraintLessThanOrEqualToConstant:1080],
    ]];
    NSLayoutConstraint *preferredWidth = [layout.widthAnchor constraintEqualToAnchor:_homeView.safeAreaLayoutGuide.widthAnchor constant:-64];
    preferredWidth.priority = UILayoutPriorityDefaultHigh;
    preferredWidth.active = YES;
}

- (void)startGameIfProvisioned {
    if (_coreHost != nil || _slippiHost.isRunning)
        return;
    [_homeView removeFromSuperview];
    _homeView = nil;
    _homeShown.store(false);
    _overlay.hidden = NO;
    _gameDataImportButton.hidden = YES;
    _bootStatusLabel.hidden = NO;
    _bootStatusLabel.text = @"Preparing runtime…";
    _bootStatusLabel.accessibilityLabel = @"Preparing runtime";
    [_bootActivityIndicator startAnimating];
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *configPath = [bundle pathForResource:@"dev-config" ofType:@"plist"];
    NSDictionary *config = configPath ? [NSDictionary dictionaryWithContentsOfFile:configPath] : @{};
    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    [_overlay refreshMenuButton];
#if TARGET_OS_SIMULATOR
    // Native Slippi is pinned to USA Melee v1.02. Keep the simulator route
    // aligned with the matching extracted tree when a prior standalone run
    // left v1.00 selected.
    if (_slippiRequested && settings.gameRevision != 2) {
        settings.gameRevision = 2;
        [settings synchronize];
        MeleePadLog(@"Slippi route selected supported game revision=2");
    }
#endif
    // App updates can relocate the data-container UUID. On physical devices,
    // derive imported data from the current sandbox instead of trusting an
    // absolute path persisted by a previous installation.
    NSString *supportRoot = [self meleePadSupportRoot];
    NSUInteger abandonedAccounts = [MeleePadSlippiHost
        removeAbandonedAccountCopiesAtUserDirectory:
            [supportRoot stringByAppendingPathComponent:@"User-r2"]];
    if (abandonedAccounts > 0)
        MeleePadLog(@"removed abandoned Slippi account handoffs count=%lu",
                    (unsigned long)abandonedAccounts);
    NSFileManager *fileManager = [NSFileManager defaultManager];
#if !TARGET_OS_SIMULATOR
    // Private self-contained QA bundles declare the revision of their bundled
    // game root. If an older install still has the v1.00 default selected,
    // adopt that bundled revision only when the selected sandbox root is
    // absent. Public builds omit this manifest key and keep import selection
    // unchanged.
    NSNumber *bundledRevisionValue = config[@"DeviceBundledGameRevision"];
    NSString *bundledRootRelativePath = config[@"DeviceBundledGameRootRelativePath"];
    NSInteger bundledRevision = bundledRevisionValue != nil
        ? bundledRevisionValue.integerValue : -1;
    NSString *selectedRoot = [supportRoot stringByAppendingPathComponent:
        settings.gameRevision == 2 ? @"GameData-r2/GALE01" : @"GameData/GALE01"];
    NSString *bundledRoot = bundledRootRelativePath.length > 0
        ? [bundle.bundlePath stringByAppendingPathComponent:bundledRootRelativePath] : nil;
    if (bundledRevision >= 0 && ![fileManager fileExistsAtPath:selectedRoot] &&
        bundledRoot.length > 0 && [fileManager fileExistsAtPath:bundledRoot] &&
        MeleePadRevisionAtRoot(bundledRoot) == bundledRevision &&
        (bundledRevision == 0 || bundledRevision == 2)) {
        NSInteger previousRevision = settings.gameRevision;
        settings.gameRevision = bundledRevision;
        [settings synchronize];
        MeleePadLog(@"boot revision fallback source=bundle previous=%ld selected=%ld",
                  (long)previousRevision, (long)bundledRevision);
    }
#endif
    NSString *gameDataDirectory = [supportRoot stringByAppendingPathComponent:
        settings.gameRevision == 2 ? @"GameData-r2" : @"GameData"];

    // Side-by-side diagnostic builds may carry a known progressed save so a
    // performance run can begin in representative gameplay. Seed it exactly
    // once per identifier; production configurations omit these keys.
    NSString *bundledSaveRelativePath = config[@"DeviceBundledSaveRelativePath"];
    NSString *bundledSaveSeedID = config[@"DeviceBundledSaveSeedID"];
    NSString *saveSeedPreference = @"MeleePadDeviceBundledSaveSeedID";
    if (bundledSaveRelativePath.length > 0 && bundledSaveSeedID.length > 0 &&
        ![[[NSUserDefaults standardUserDefaults] stringForKey:saveSeedPreference]
            isEqualToString:bundledSaveSeedID]) {
        NSString *bundledSave =
            [bundle.bundlePath stringByAppendingPathComponent:bundledSaveRelativePath];
        NSString *saveDirectory = [supportRoot
            stringByAppendingPathComponent:@"GC/USA/Card A"];
        NSString *saveDestination = [saveDirectory
            stringByAppendingPathComponent:bundledSave.lastPathComponent];
        NSError *saveError = nil;
        [fileManager createDirectoryAtPath:saveDirectory
              withIntermediateDirectories:YES
                               attributes:nil
                                    error:&saveError];
        if (saveError == nil) {
            NSString *temporarySave = [saveDestination stringByAppendingString:@".seed"];
            [fileManager removeItemAtPath:temporarySave error:nil];
            if ([fileManager copyItemAtPath:bundledSave toPath:temporarySave error:&saveError]) {
                [fileManager removeItemAtPath:saveDestination error:nil];
                if ([fileManager moveItemAtPath:temporarySave
                                         toPath:saveDestination
                                          error:&saveError]) {
                    [[NSUserDefaults standardUserDefaults]
                        setObject:bundledSaveSeedID forKey:saveSeedPreference];
                    [[NSUserDefaults standardUserDefaults] synchronize];
                    MeleePadLog(@"diagnostic save seeded file=%@ id=%@",
                              saveDestination.lastPathComponent, bundledSaveSeedID);
                }
            }
        }
        if (saveError != nil)
            MeleePadLog(@"diagnostic save seed failed: %@", saveError);
    }

    NSString *currentContainerRoot = [gameDataDirectory stringByAppendingPathComponent:@"GALE01"];
    BOOL currentRootExists = [fileManager fileExistsAtPath:currentContainerRoot];
    NSString *gameRoot = currentContainerRoot;
#if TARGET_OS_SIMULATOR
    if (!currentRootExists) {
        NSString *developmentRoot = config[@"DevGameRootsByRevision"][[NSString stringWithFormat:@"r%ld", (long)settings.gameRevision]];
        if (developmentRoot.length == 0 && settings.gameRevision == 0)
            developmentRoot = config[@"DevGameRoot"];
        if (developmentRoot.length > 0)
            gameRoot = developmentRoot;
    }
#else
    // A side-by-side diagnostic build can be made self-contained when the
    // CoreDevice data-container transfer service is unavailable. Production
    // builds omit this key and continue to require imported sandbox data.
    if (!currentRootExists) {
        NSString *bundledRootRelativePath = config[@"DeviceBundledGameRootRelativePath"];
        NSString *bundledRoot = bundledRootRelativePath.length > 0
            ? [bundle.bundlePath stringByAppendingPathComponent:bundledRootRelativePath] : nil;
        if (bundledRoot.length > 0 && [fileManager fileExistsAtPath:bundledRoot])
            gameRoot = bundledRoot;
    }
#endif
    if (![settings.extractedGameRoot isEqualToString:gameRoot]) {
        settings.extractedGameRoot = gameRoot;
        [settings synchronize];
    }
    MeleePadLog(@"boot data supportReady=%d rootSource=%@ currentRootExists=%d persistedRoot=%d",
              supportRoot.length > 0,
              [gameRoot isEqualToString:currentContainerRoot] ? @"sandbox" : @"provisioned",
              currentRootExists, settings.extractedGameRoot.length > 0);

    BOOL gameRootIsDirectory = NO;
    BOOL gameRootExists =
        [fileManager fileExistsAtPath:gameRoot isDirectory:&gameRootIsDirectory];
    BOOL gameRootReadable = gameRootExists && gameRootIsDirectory &&
                            [fileManager isReadableFileAtPath:gameRoot];
    if (!gameRootReadable) {
        MeleePadLog(@"boot waiting for game data rootExists=%d directory=%d readable=%d",
                  gameRootExists, gameRootIsDirectory,
                  gameRootExists && [fileManager isReadableFileAtPath:gameRoot]);
        [self showGameDataSetupState];
        return;
    }

    NSInteger actualRevision = MeleePadRevisionAtRoot(gameRoot);
    if (actualRevision != settings.gameRevision) {
        [self presentBootError:@"The selected version does not match its game data. Import that version again."];
        return;
    }
    BOOL slippiModule = _slippiRequested;
    NSString *modulePath = [self modulePathFromConfiguration:config
                                                    forSlippi:slippiModule];
    const BOOL nativeEngine = !slippiModule &&
        [MeleePadNativeHost canRunRevision:actualRevision
                             discImagePath:[self availableDiscImagePathForRevision:actualRevision]];
    if (!nativeEngine && (modulePath.length == 0 || ![fileManager fileExistsAtPath:modulePath])) {
        [self showGameDataSetupState];
        NSString *moduleKind = slippiModule ? @"native Slippi module" : @"matching game module";
        _homeStatusLabel.text = [NSString stringWithFormat:@"%@ is installed. This build still needs its %@ before it can play.", MeleePadRevisionLabel(actualRevision), moduleKind];
        return;
    }
    if (actualRevision == 2 && !nativeEngine) {
        NSString *identity = [NSString stringWithContentsOfFile:[modulePath stringByAppendingString:@".dol-sha256"] encoding:NSUTF8StringEncoding error:nil];
        identity = [identity stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![identity isEqualToString:MeleePadRevision(actualRevision)[@"dol_sha256"]]) {
            [self presentBootError:@"The v1.02 module identity is missing or incompatible. Rebuild and provision its matching module."];
            return;
        }
    }
    if (gameRoot.length == 0 || (modulePath.length == 0 && !nativeEngine)) {
        MeleePadLog(@"boot skipped gameRoot=%d modulePath=%d",
                  gameRoot.length > 0, modulePath.length > 0);
        _bootStatusLabel.text = @"MeleePad could not find its local game data.";
        _bootStatusLabel.accessibilityLabel = _bootStatusLabel.text;
        [_bootActivityIndicator stopAnimating];
        return;
    }

    // Test routes retain direct boot; ordinary launches wait for an explicit Play.
    NSArray<NSString *> *launchArguments = NSProcessInfo.processInfo.arguments;
    NSDictionary<NSString *, NSString *> *launchEnvironment = NSProcessInfo.processInfo.environment;
    BOOL automatedLaunch = launchEnvironment[@"MELEEPAD_BENCHMARK_ROUTE"].length > 0 ||
        launchEnvironment[@"MELEEPAD_NETPLAY_AUTO_ROLE"].length > 0 ||
        [launchEnvironment[@"MELEEPAD_EXTERNAL_PIPE_INPUT"] boolValue];
    for (NSString *argument in launchArguments)
        if ([argument hasPrefix:@"-meleepad"]) automatedLaunch = YES;
    if (!_playRequested && !automatedLaunch) {
        [self showHomeForRevision:actualRevision];
        return;
    }

    // Refresh after rebasing and verifying the selected game root.
    [_overlay refreshMenuButton];
    NSString *userDirectory = settings.gameRevision == 2
        ? [supportRoot stringByAppendingPathComponent:@"User-r2"] : supportRoot;
    [[NSFileManager defaultManager] createDirectoryAtPath:userDirectory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    // Home and boot resolve the same retained image. An app update can change
    // the container UUID while preserving the imported file in GameData.
    NSString *discImagePath = [self availableDiscImagePathForRevision:settings.gameRevision];
    NSString *benchmarkRoute =
        NSProcessInfo.processInfo.environment[@"MELEEPAD_BENCHMARK_ROUTE"];
    const BOOL benchmarkUsesExtractedDOL =
        [benchmarkRoute isEqualToString:@"training-fod-v1"] &&
        [NSProcessInfo.processInfo.environment[@"MELEEPAD_BENCHMARK_EXTRACTED_DOL"] boolValue];
    if (benchmarkUsesExtractedDOL) {
        // A generated module verifies guest code by chunk. Benchmarking a
        // deliberately patched module therefore needs the matching extracted
        // DOL instead of the pristine executable inside the retained ISO.
        discImagePath = @"";
        MeleePadLog(@"benchmark boot source=extracted-dol");
    }
    if (discImagePath.length > 0 &&
        ![settings.retainedGameDataPath isEqualToString:discImagePath]) {
        settings.retainedGameDataPath = discImagePath;
        [settings synchronize];
    }
    MeleePadLog(@"boot verified game revision=%ld", (long)actualRevision);
    MeleePadLog(@"boot disc path=%@ exists=%d", discImagePath.length > 0
              ? discImagePath.lastPathComponent : @"none",
              discImagePath.length > 0 && [fileManager fileExistsAtPath:discImagePath]);

    CAMetalLayer *layer = (CAMetalLayer *)_gameView.layer;
    MeleePadLog(@"boot requested gameRootExists=%d discImage=%d moduleExists=%d drawable=%@",
              [fileManager fileExistsAtPath:gameRoot], discImagePath.length > 0,
              [fileManager fileExistsAtPath:modulePath], NSStringFromCGSize(layer.drawableSize));
    MeleePadLog(@"boot module kind=%@ file=%@", slippiModule ? @"slippi" : @"original",
              modulePath.lastPathComponent);

    if (_slippiRequested) {
        if (_slippiHost == nil)
            _slippiHost = [[MeleePadSlippiHost alloc] initWithLayer:layer];
        if (discImagePath.length == 0) {
            _slippiRequested = NO;
            _playRequested = NO;
            [self presentBootError:@"Slippi requires the retained Melee disc image in addition to the extracted game files."];
            return;
        }
        // Slippi still needs the same touch/controller surface as solo Melee.
        // Keep the overlay visible so a device can navigate the native game
        // and leave the run without relying on an external controller.
        _overlay.hidden = NO;
        [self startInputConsumer];
        _bootStatusLabel.text = @"Starting Slippi…";
        _bootStatusLabel.accessibilityLabel = @"Starting Slippi";
        [_bootActivityIndicator startAnimating];
        __weak MeleePadGameViewController *weakSelf = self;
        NSInteger slippiRevision = actualRevision;
        [_slippiHost startWithGameRoot:gameRoot
                         discImagePath:discImagePath
                            modulePath:modulePath
                         userDirectory:userDirectory
                               onStart:^ {
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf == nil)
                return;
            strongSelf->_bootStatusLabel.text = @"Slippi runtime active";
            MeleePadSettings *settings = [MeleePadSettings sharedSettings];
            [strongSelf->_slippiHost setRenderScale:settings.renderScale];
            [strongSelf->_slippiHost setAspectRatioMode:settings.aspectRatioMode];
            strongSelf->_bootStatusLabel.accessibilityLabel = @"Slippi runtime active";
            // Runtime readiness is useful in the diagnostic log, but this
            // startup label must not remain over the actual game surface.
            strongSelf->_bootStatusLabel.hidden = YES;
            [strongSelf->_bootActivityIndicator stopAnimating];
            MeleePadLog(@"native Slippi runtime ready revision=%ld", (long)slippiRevision);
        }
                              onError:^(NSString *message) {
            MeleePadGameViewController *strongSelf = weakSelf;
            MeleePadLog(@"native Slippi error=%@", message);
            if (strongSelf != nil)
                [strongSelf presentBootError:message];
        }
                           onFinished:^(NSInteger exitCode) {
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf == nil)
                return;
            [strongSelf->_bootActivityIndicator stopAnimating];
            strongSelf->_overlay.hidden = YES;
            strongSelf->_slippiRequested = NO;
            strongSelf->_playRequested = NO;
            MeleePadLog(@"native Slippi host finished exit=%ld", (long)exitCode);
            [strongSelf showHomeForRevision:slippiRevision];
        }];
        return;
    }

    // v1.02 Original Melee: the native engine. v1.00 and the developer
    // override keep the translated module; Online Play always does.
    _coreHost = nativeEngine ? [[MeleePadNativeHost alloc] initWithLayer:layer]
                             : [[MeleePadCoreHost alloc] initWithLayer:layer];
    MeleePadLog(@"boot engine=%@", nativeEngine ? @"native" : @"translated");
    [self startInputConsumer];
    __weak MeleePadGameViewController *weakSelf = self;
    _bootStatusLabel.text = @"Starting game…";
    _bootStatusLabel.accessibilityLabel = @"Starting game";
    [_coreHost startWithGameRoot:gameRoot
                   discImagePath:discImagePath ?: @""
                      modulePath:modulePath
                   userDirectory:userDirectory
                         onError:^(NSString *message) {
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        // The native engine reports here after its session has ended, so
        // leave the stopped game view for Home before explaining.
        if ([strongSelf->_coreHost isKindOfClass:MeleePadNativeHost.class] &&
            !strongSelf->_coreHost.isRunning)
            [strongSelf gameOverlayRequestsExitToHome:nil];
        [strongSelf presentBootError:message];
    }];
}

- (void)showGameDataSetupState {
    _gameDataImportButton.hidden = YES;
    [self showHomeForRevision:-1];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_pendingBootError != nil) {
        NSString *message = _pendingBootError;
        _pendingBootError = nil;
        [self presentBootError:message];
    }
}

- (void)presentBootError:(NSString *)message {
    _bootStatusLabel.text = @"MeleePad could not start.";
    _bootStatusLabel.accessibilityLabel = _bootStatusLabel.text;
    [_bootActivityIndicator stopAnimating];
    // A startup prerequisite can fail during viewDidLoad. UIKit drops alerts
    // presented before this controller enters the window hierarchy.
    if (self.view.window == nil) {
        _pendingBootError = [message copy];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"MeleePad could not start"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)startInputConsumer {
    // Feed the game thread the merged touch+controller snapshot at 120 Hz, on
    // a queue of its own so a busy main thread does not delay it. Controllers
    // also publish as soon as they report (publishInputSoon).
    // It also runs while the home screen is up, with no game host to feed, so
    // a controller's A or Start can do what Play does (publishMergedInput).
    // Private automation can own the same FIFO directly. Without this guard,
    // the normal publisher overwrites a scripted stick position with its
    // neutral snapshot on the next tick.
    if ([NSProcessInfo.processInfo.environment[@"MELEEPAD_EXTERNAL_PIPE_INPUT"] boolValue]) {
        MeleePadLog(@"input publisher disabled source=external-pipe");
        return;
    }
    if (_controllerTimer)
        return;
    _inputQueue = dispatch_queue_create(
        "meleepad.input",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    _controllerTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _inputQueue);
    dispatch_source_set_timer(_controllerTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 120, NSEC_PER_MSEC);
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_source_set_event_handler(_controllerTimer, ^{
        [weakSelf publishMergedInput];
    });
    dispatch_resume(_controllerTimer);
}

// Any thread. Publishes player one's input on the input queue now instead of
// at the next tick; calls while one is queued fold into it.
- (void)publishInputSoon {
    dispatch_queue_t queue = _inputQueue;
    if (queue == nil || _inputPublishPending.exchange(true))
        return;
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_async(queue, ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        strongSelf->_inputPublishPending.store(false);
        [strongSelf publishMergedInput];
    });
}

// Main thread. Clear a host under the input lock; it is released after.
- (void)dropCoreHost {
    os_unfair_lock_lock(&_inputHostLock);
    MeleePadCoreHost *host = _coreHost;
    _coreHost = nil;
    os_unfair_lock_unlock(&_inputHostLock);
    (void)host;
}

- (void)dropSlippiHost {
    os_unfair_lock_lock(&_inputHostLock);
    MeleePadSlippiHost *host = _slippiHost;
    _slippiHost = nil;
    os_unfair_lock_unlock(&_inputHostLock);
    (void)host;
}

// Runs on the input queue only, so the pipe writes stay in order.
- (void)publishMergedInput {
    MeleePadInputState merged = [[MeleePadInputMixer sharedMixer] consumeMergedState];
    // A controller plays from the home screen too: A or Start, as Play does.
    uint16_t pressed = merged.buttons & ~_homeButtons;
    _homeButtons = merged.buttons;
    if (_homeShown.load() && (pressed & (MeleePadButtonA | MeleePadButtonStart))) {
        __weak MeleePadGameViewController *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf != nil && strongSelf->_homeView != nil &&
                strongSelf.presentedViewController == nil)
                [strongSelf playFromHome];
        });
        return;
    }
    os_unfair_lock_lock(&_inputHostLock);
    MeleePadCoreHost *coreHost = _coreHost;
    MeleePadSlippiHost *slippiHost = _slippiHost;
    os_unfair_lock_unlock(&_inputHostLock);
    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    constexpr int kRightStickSmashThreshold = 82;
    BOOL cStickPastThreshold =
        std::max(std::abs((int)merged.cStickX), std::abs((int)merged.cStickY)) >=
        kRightStickSmashThreshold;
    BOOL gameplayScene = settings.rightStickSmashAttacks && cStickPastThreshold &&
        [coreHost isGameplayScene];
    // Apply at the shared touch/controller boundary. The earlier controller-
    // only placement left the on-screen C-stick working in menus but inert in
    // single-player battles, exactly the physical-device regression reported.
    merged = MeleePadApplyRightStickSmashMode(
        merged, settings.rightStickSmashAttacks, gameplayScene,
        settings.modernCStickHorizontal);
    if (coreHost != nil)
        [coreHost publishInput:merged];
    if (slippiHost.isRunning)
        [slippiHost publishInput:merged];
}

- (void)pauseRuntimeForApplicationLifecycle {
    _performanceLogSeconds = 0;
    _hasPerformanceUsageBaseline = NO;
    [_coreHost pauseRuntimeForSystemEvent];
}

- (void)resumeRuntimeForApplicationLifecycle {
    _performanceLogSeconds = 0;
    _hasPerformanceUsageBaseline = NO;
    [self reconcileControllersForReason:@"foreground"];
    [_overlay refreshControllerVisibility];
    [_coreHost resumeRuntimeAfterSystemEvent];
}

#pragma mark - MeleePadGameOverlayDelegate

- (BOOL)gameOverlayTouchPlayerHasController:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    return MeleePadTouchPlayerHasController(
        _controllerSlots, [MeleePadNSOGCBridge sharedBridge].playerOneConnected);
}

- (void)gameOverlayRequestsSlippiAccountImport:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    if (_slippiHost.isRunning) {
        [self presentBootError:@"Return to Home before changing the Slippi account."];
        return;
    }
    [self presentSlippiAccountImportAndStart:NO];
}

- (void)gameOverlayRequestsSlippiConnectionCheck:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    if (_slippiCheckAlert != nil)
        return;
    NSString *route = _slippiNetworkPath == MeleePadNetworkPathUnavailable ? @"No network path"
        : _slippiNetworkPath == MeleePadNetworkPathCellular ? @"Cellular"
        : _slippiNetworkPath == MeleePadNetworkPathOther ? @"Wi-Fi or wired network"
        : @"Network path unknown";
    NSString *peer = _connectionBanner.hidden ? @"No opponent connected."
        : _connectionBannerText.text;
    NSString *intro = [NSString stringWithFormat:
        @"Path: %@\nPeer: %@\n\nThis checks Slippi's website. It cannot predict matchmaking UDP or an opponent's ping.",
        route, peer];
    _slippiCheckAlert = [UIAlertController alertControllerWithTitle:@"Slippi Connection Check"
        message:_slippiNetworkPath == MeleePadNetworkPathUnavailable
            ? [intro stringByAppendingString:@"\n\nConnect to a network and try again."]
            : [intro stringByAppendingString:@"\n\nChecking website response…"]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak MeleePadGameViewController *weakSelf = self;
    [_slippiCheckAlert addAction:[UIAlertAction actionWithTitle:@"Done"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        (void)action;
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        [strongSelf->_slippiCheckSession invalidateAndCancel];
        strongSelf->_slippiCheckSession = nil;
        strongSelf->_slippiCheckAlert = nil;
    }]];
    [self presentViewController:_slippiCheckAlert animated:YES completion:nil];
    if (_slippiNetworkPath == MeleePadNetworkPathUnavailable)
        return;
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest = 4.0;
    configuration.timeoutIntervalForResource = 5.0;
    _slippiCheckSession = [NSURLSession sessionWithConfiguration:configuration];
    [self runSlippiWebProbe:0 samples:[NSMutableArray new] failures:0
                   session:_slippiCheckSession];
}

- (void)runSlippiWebProbe:(NSUInteger)index
                  samples:(NSMutableArray<NSNumber *> *)samples
                 failures:(NSUInteger)failures
                  session:(NSURLSession *)session {
    if (_slippiCheckSession != session || _slippiCheckAlert == nil)
        return;
    if (index == 3) {
        NSString *summary = nil;
        if (samples.count == 0) {
            summary = @"Slippi website did not respond. Check your network and try again.";
        } else {
            NSArray<NSNumber *> *sorted = [samples sortedArrayUsingSelector:@selector(compare:)];
            NSUInteger middle = sorted.count / 2;
            summary = [NSString stringWithFormat:
                @"Slippi website responded in %.0f ms median (%lu of 3 checks).%@",
                sorted[middle].doubleValue, (unsigned long)sorted.count,
                failures ? @" Some checks failed; your connection may be unstable." : @""];
        }
        NSString *prefix = [_slippiCheckAlert.message
            componentsSeparatedByString:@"\n\nChecking website response…"].firstObject;
        _slippiCheckAlert.message = [prefix stringByAppendingFormat:@"\n\n%@", summary];
        MeleePadLog(@"Slippi web check responses=%lu failures=%lu medianMs=%.0f",
            (unsigned long)samples.count, (unsigned long)failures,
            samples.count ? [[samples sortedArrayUsingSelector:@selector(compare:)][samples.count / 2] doubleValue] : 0.0);
        [session finishTasksAndInvalidate];
        _slippiCheckSession = nil;
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:@"https://slippi.gg/"]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:4.0];
    request.HTTPMethod = @"HEAD";
    NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
    __weak MeleePadGameViewController *weakSelf = self;
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data,
        NSURLResponse *response, NSError *error) {
        (void)data;
        dispatch_async(dispatch_get_main_queue(), ^{
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf == nil || strongSelf->_slippiCheckSession != session)
                return;
            NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class]
                ? (NSHTTPURLResponse *)response : nil;
            BOOL received = error == nil && http != nil && http.statusCode < 500;
            if (received) {
                NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - started;
                [samples addObject:@(elapsed * 1000.0)];
            }
            [strongSelf runSlippiWebProbe:index + 1 samples:samples
                failures:failures + (received ? 0 : 1) session:session];
        });
    }] resume];
}

- (void)gameOverlayRequestsRecentReplays:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    if (_slippiHost.isRunning) {
        UIAlertController *active = [UIAlertController
            alertControllerWithTitle:@"Finish This Run First"
                            message:@"Return to Home before sharing a replay so the file is no longer being written."
                     preferredStyle:UIAlertControllerStyleAlert];
        [active addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault
                                              handler:nil]];
        [self presentViewController:active animated:YES completion:nil];
        return;
    }

    NSString *userDirectory = [[self meleePadSupportRoot]
        stringByAppendingPathComponent:@"User-r2"];
    const auto replays = SlippiReplayLibrary::Recent(
        std::filesystem::path(userDirectory.fileSystemRepresentation));
    UIAlertController *picker = [UIAlertController
        alertControllerWithTitle:@"Recent Slippi Replays"
                        message:replays.empty()
            ? @"No saved Slippi replays yet. Play a match, then return here to share its replay."
            : @"Choose one saved replay to share. Replays may include player names and connect codes. An interrupted run may leave an incomplete file. Nothing is uploaded automatically."
                 preferredStyle:UIAlertControllerStyleAlert];
    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    dateFormatter.dateStyle = NSDateFormatterMediumStyle;
    dateFormatter.timeStyle = NSDateFormatterShortStyle;
    for (const auto& replay : replays) {
        NSString *path = [NSString stringWithUTF8String:replay.path.c_str()];
        if (path == nil) continue;
        NSDate *modified = [[NSFileManager defaultManager]
            attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        NSString *label = modified == nil ? path.lastPathComponent
            : [dateFormatter stringFromDate:modified];
        NSString *title = [NSString stringWithFormat:@"%@ · %.1f MB", label,
            static_cast<double>(replay.bytes) / (1024.0 * 1024.0)];
        [picker addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                (void)action;
                if (!SlippiReplayLibrary::IsStillShareable(replay)) {
                    UIAlertController *changed = [UIAlertController
                        alertControllerWithTitle:@"Replay Changed"
                                        message:@"This replay changed or is no longer available. Open Recent Slippi Replays again."
                                 preferredStyle:UIAlertControllerStyleAlert];
                    [changed addAction:[UIAlertAction actionWithTitle:@"OK"
                        style:UIAlertActionStyleDefault handler:nil]];
                    [self presentViewController:changed animated:YES completion:nil];
                    return;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                UIActivityViewController *share = [[UIActivityViewController alloc]
                    initWithActivityItems:@[url] applicationActivities:nil];
                UIPopoverPresentationController *popover = share.popoverPresentationController;
                popover.sourceView = self.view;
                popover.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds),
                    CGRectGetMidY(self.view.bounds), 1, 1);
                [self presentViewController:share animated:YES completion:nil];
            }]];
    }
    [picker addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)gameOverlaySlippiDelayDidChange:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    if (_homeView != nil) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_homeView != nil)
                [self showHomeForRevision:MeleePadRevisionAtRoot(
                    [MeleePadSettings sharedSettings].extractedGameRoot)];
        });
    }
}

- (void)gameOverlayRequestsGameDataChange:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    // Document-picker game-data import flow is wired in the app delegate; the
    // overlay requests a change/reimport here.
    [self presentGameDataImport];
}

- (void)gameOverlayRequestsOfflineCheatReload:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    MeleePadLog(@"offline cheat configuration changed restart=requested");
    if (_coreHost != nil) {
        [_coreHost stop];
        [self dropCoreHost];
    }
    [self startGameIfProvisioned];
}

- (void)gameOverlayRequestsGameDataFolderImport:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    [self presentGameDataFolderImport];
}

- (void)gameOverlayRequestsGameDataRemoval:(MeleePadGameOverlay *)overlay {
    if (_onlinePlaySessionRequested || _slippiHost.isRunning) {
        [self presentBootError:@"Leave Online Play before changing game data or versions."];
        return;
    }
    (void)overlay;
    if (_coreHost != nil) {
        [_coreHost stop];
        [self dropCoreHost];
    }

    NSString *dataDirectory = [[self meleePadSupportRoot]
        stringByAppendingPathComponent:[MeleePadSettings sharedSettings].gameRevision == 2 ? @"GameData-r2" : @"GameData"];
    NSError *error = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:dataDirectory] &&
        ![[NSFileManager defaultManager] removeItemAtPath:dataDirectory error:&error]) {
        [self startGameIfProvisioned];
        [self presentBootError:[NSString stringWithFormat:
            @"Could not remove stored game data: %@", error.localizedDescription]];
        return;
    }

    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    settings.retainedGameDataPath = nil;
    settings.extractedGameRoot = nil;
    [settings synchronize];
    [self showGameDataSetupState];
    MeleePadLog(@"stored game data removed");
}

- (void)gameOverlayRequestsControllerMapping:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    [self presentControllerMapping];
}

- (void)gameOverlayRequestsExitToHome:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    if (_onlinePlayPollTimer != nil) {
        dispatch_source_cancel(_onlinePlayPollTimer);
        _onlinePlayPollTimer = nil;
    }
    _onlinePlaySessionRequested = NO;
    [self stopPublicGameplayHeartbeatReturningToLobby:NO];
    if (_slippiHost.isRunning) {
        [_slippiHost stop];
        [self dropSlippiHost];
    }
    if (_coreHost != nil) {
        [_coreHost stop];
        [self dropCoreHost];
    }
    _slippiRequested = NO;
    _playRequested = NO;
    _overlay.hidden = YES;
    [self showHomeForRevision:MeleePadRevisionAtRoot([MeleePadSettings sharedSettings].extractedGameRoot)];
}

- (void)gameOverlayRequestsOnlinePlay:(MeleePadGameOverlay *)overlay {
    if (_slippiRequested || _slippiHost.isRunning) {
        [self startSlippiFromCurrentGame];
        return;
    }
    (void)overlay;
    [[MeleePadInputMixer sharedMixer] clearInputFromTouch:YES];
    [[MeleePadInputMixer sharedMixer] clearInputFromTouch:NO];
#if TARGET_OS_SIMULATOR
    if (_publicLobbyClient == nil)
        _publicLobbyClient = [MeleePadPublicLobbyClient new];
    MeleePadOnlinePlayViewController *onlinePlay =
        [[MeleePadOnlinePlayViewController alloc]
            initWithPublicLobbyClient:_publicLobbyClient];
    onlinePlay.delegate = self;
    _onlinePlayController = onlinePlay;
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:onlinePlay];
    navigation.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak MeleePadGameViewController *weakSelf = self;
    _coreHost.onNetplayMatchStarted = ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        [strongSelf startPublicGameplayHeartbeat];
        if (strongSelf->_onlinePlayPollTimer != nil) {
            dispatch_source_cancel(strongSelf->_onlinePlayPollTimer);
            strongSelf->_onlinePlayPollTimer = nil;
        }
        [strongSelf->_onlinePlayController dismissViewControllerAnimated:YES completion:nil];
        strongSelf->_onlinePlayController = nil;
    };
    _coreHost.onNetplayMatchEnded = ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        [strongSelf stopPublicGameplayHeartbeatReturningToLobby:YES];
        if (!strongSelf->_onlinePlaySessionRequested ||
            strongSelf->_onlinePlayController != nil)
            return;
        [strongSelf gameOverlayRequestsOnlinePlay:strongSelf->_overlay];
        [strongSelf startOnlinePlayPolling];
    };
    [self presentViewController:navigation animated:YES completion:^{
        if (self->_onlinePlaySessionRequested)
            [self startOnlinePlayPolling];
    }];
#else
    /* The device route is native Slippi Direct. The older MeleePad lobby is
     * retained only for simulator automation and does not claim Slippi
     * compatibility or crossplay. */
    [self startSlippiFromCurrentGame];
#endif
}

- (void)startPublicGameplayHeartbeat {
    if (_publicLobbyClient.activeRoomID.length == 0 ||
        _publicGameplayHeartbeatTimer != nil)
        return;
    MeleePadLog(@"online public presence gameplay-heartbeat started");
    [_publicLobbyClient heartbeatInGame:YES completion:nil];
    _publicGameplayHeartbeatTimer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_publicGameplayHeartbeatTimer,
        dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
        15 * NSEC_PER_SEC, NSEC_PER_SEC);
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_source_set_event_handler(_publicGameplayHeartbeatTimer, ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_publicLobbyClient.activeRoomID.length == 0) {
            [strongSelf stopPublicGameplayHeartbeatReturningToLobby:NO];
            return;
        }
        [strongSelf->_publicLobbyClient heartbeatInGame:YES completion:nil];
    });
    dispatch_resume(_publicGameplayHeartbeatTimer);
}

- (void)stopPublicGameplayHeartbeatReturningToLobby:(BOOL)returningToLobby {
    BOOL wasRunning = _publicGameplayHeartbeatTimer != nil;
    if (_publicGameplayHeartbeatTimer != nil) {
        dispatch_source_cancel(_publicGameplayHeartbeatTimer);
        _publicGameplayHeartbeatTimer = nil;
    }
    if (returningToLobby && _publicLobbyClient.activeRoomID.length > 0)
        [_publicLobbyClient heartbeatInGame:NO completion:nil];
    if (wasRunning)
        MeleePadLog(@"online public presence gameplay-heartbeat stopped return_to_lobby=%d",
            returningToLobby);
}

- (void)startOnlinePlayPolling {
    if (_onlinePlayPollTimer != nil)
        return;
    _onlinePlayPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                  dispatch_get_main_queue());
    dispatch_source_set_timer(_onlinePlayPollTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                              250 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_source_set_event_handler(_onlinePlayPollTimer, ^{
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil ||
            (strongSelf->_onlinePlayController == nil && !strongSelf->_automatedNetplay))
            return;
        [strongSelf->_coreHost pollNetplayWithCompletion:^(NSDictionary<NSString *,id> *snapshot) {
            MeleePadOnlinePlayViewController *lobby = strongSelf->_onlinePlayController;
            if (strongSelf->_automatedNetplay) {
                NSString *error = snapshot[@"error"];
                if (error.length > 0)
                    MeleePadLog(@"netplay automation session error: %@", error);
                NSString *roomCode = snapshot[@"roomCode"];
                BOOL traceRoomCode = [NSProcessInfo.processInfo.environment[
                    @"MELEEPAD_NETPLAY_TRACE_ROOM_CODE"] boolValue];
                if (traceRoomCode && !strongSelf->_automatedNetplayRoomCodeReported &&
                    roomCode.length > 0) {
                    strongSelf->_automatedNetplayRoomCodeReported = YES;
                    MeleePadLog(@"netplay automation room-code received length=%lu",
                        (unsigned long)roomCode.length);
                }
                if ([snapshot[@"role"] isEqualToString:@"host"] &&
                    [snapshot[@"canStart"] boolValue] &&
                    !strongSelf->_automatedNetplayStartRequested) {
                    strongSelf->_automatedNetplayStartRequested = YES;
                    MeleePadLog(@"netplay automation starting synchronized match");
                    [strongSelf->_coreHost requestNetplayStart];
                }
            }
            if (lobby == nil)
                return;
            NSString *error = snapshot[@"error"];
            if (error.length > 0) {
                [lobby showError:error];
                return;
            }
            NSString *state = snapshot[@"state"];
            if ([state isEqualToString:@"idle"])
                return;
            MeleePadOnlinePlayRole role = [snapshot[@"role"] isEqualToString:@"host"]
                ? MeleePadOnlinePlayRoleHost : MeleePadOnlinePlayRoleJoin;
            [lobby showLobbyForRole:role
                            players:snapshot[@"players"] ?: @[]
                       bufferFrames:[snapshot[@"buffer"] unsignedIntegerValue]
                    automaticBuffer:[snapshot[@"automaticBuffer"] boolValue]
                           canStart:[snapshot[@"canStart"] boolValue]
                     sessionRunning:[state isEqualToString:@"running"]
                           roomCode:snapshot[@"roomCode"]
                           messages:snapshot[@"messages"] ?: @[]
                             status:snapshot[@"status"]];
        }];
    });
    dispatch_resume(_onlinePlayPollTimer);
}

- (void)onlinePlayViewController:(MeleePadOnlinePlayViewController *)controller
                     requestsHostWithNickname:(NSString *)nickname
                                         port:(uint16_t)port
                                 internetRoom:(BOOL)internetRoom
                              automaticBuffer:(BOOL)automaticBuffer
                                 bufferFrames:(NSUInteger)bufferFrames {
    if (_coreHost == nil) {
        [controller showError:@"Import supported game data before starting Online Play."];
        return;
    }
    _onlinePlaySessionRequested = YES;
    [controller showConnectingWithMessage:@"Creating lobby…"];
    __weak MeleePadGameViewController *weakSelf = self;
    [_coreHost beginNetplayHostingWithNickname:nickname port:port
                                usingTraversal:internetRoom
                               automaticBuffer:automaticBuffer
                                  bufferFrames:bufferFrames
                                    completion:^(NSString *error) {
        if (error.length > 0) {
            [controller showError:error];
            return;
        }
        [weakSelf startOnlinePlayPolling];
    }];
}

- (void)onlinePlayViewController:(MeleePadOnlinePlayViewController *)controller
                     requestsJoinWithNickname:(NSString *)nickname
                                      address:(NSString *)address
                                         port:(uint16_t)port
                                 internetRoom:(BOOL)internetRoom
                              automaticBuffer:(BOOL)automaticBuffer
                                 bufferFrames:(NSUInteger)bufferFrames {
    if (_coreHost == nil) {
        [controller showError:@"Import supported game data before starting Online Play."];
        return;
    }
    _onlinePlaySessionRequested = YES;
    [controller showConnectingWithMessage:@"Connecting to host…"];
    __weak MeleePadGameViewController *weakSelf = self;
    [_coreHost beginNetplayJoiningAddress:address nickname:nickname port:port
                           usingTraversal:internetRoom
                          automaticBuffer:automaticBuffer
                             bufferFrames:bufferFrames
                               completion:^(NSString *error) {
        if (error.length > 0) {
            [controller showError:error];
            return;
        }
        [weakSelf startOnlinePlayPolling];
    }];
}

- (void)onlinePlayViewController:(MeleePadOnlinePlayViewController *)controller
                requestsReady:(BOOL)ready {
    (void)controller;
    [_coreHost setNetplayReady:ready];
}

- (void)onlinePlayViewController:(MeleePadOnlinePlayViewController *)controller
    requestsSendPeerChatMessage:(NSString *)message
                     completion:(void (^)(NSString *_Nullable error))completion {
    (void)controller;
    [_coreHost sendNetplayChatMessage:message completion:completion];
}

- (void)onlinePlayViewControllerRequestsStart:(MeleePadOnlinePlayViewController *)controller {
    (void)controller;
    [_coreHost requestNetplayStart];
}

- (void)onlinePlayViewControllerRequestsReturnToGame:(MeleePadOnlinePlayViewController *)controller {
    if (_onlinePlayPollTimer != nil) {
        dispatch_source_cancel(_onlinePlayPollTimer);
        _onlinePlayPollTimer = nil;
    }
    _onlinePlayController = nil;
    [controller dismissViewControllerAnimated:YES completion:nil];
}

- (void)onlinePlayViewControllerRequestsCancel:(MeleePadOnlinePlayViewController *)controller {
    [[MeleePadInputMixer sharedMixer] clearInputFromTouch:YES];
    [[MeleePadInputMixer sharedMixer] clearInputFromTouch:NO];
    [self stopPublicGameplayHeartbeatReturningToLobby:NO];
    if (_onlinePlayPollTimer != nil) {
        dispatch_source_cancel(_onlinePlayPollTimer);
        _onlinePlayPollTimer = nil;
    }
    _onlinePlayController = nil;
    if (!_onlinePlaySessionRequested) {
        [controller dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    _onlinePlaySessionRequested = NO;
    __weak MeleePadGameViewController *weakSelf = self;
    [_coreHost endNetplayWithCompletion:^{
        [controller dismissViewControllerAnimated:YES completion:^{
            MeleePadGameViewController *strongSelf = weakSelf;
            strongSelf->_coreHost.onNetplayMatchStarted = nil;
            strongSelf->_coreHost.onNetplayMatchEnded = nil;
            [strongSelf dropCoreHost];
            [strongSelf startGameIfProvisioned];
        }];
    }];
}

- (NSString *)gameOverlayDiagnosticContext:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    NSBundle *bundle = NSBundle.mainBundle;
    MeleePadSettings *settings = [MeleePadSettings sharedSettings];
    NSMutableArray<NSString *> *controllers = [NSMutableArray array];
    for (GCController *controller in GCController.controllers) {
        if (controller.extendedGamepad != nil) {
            [controllers addObject:controller.vendorName ?: controller.productCategory ?: @"unknown"];
        }
    }
    NSString *screenshot = @"none";
    if (_lastScreenshotMarker != nil) {
        screenshot = [NSString stringWithFormat:@"%.1f-seconds-ago",
            MAX(0.0, -[_lastScreenshotMarker timeIntervalSinceNow])];
    }
    NSString *performance = _lastPerformanceSummary;
    if (performance.length == 0) {
        performance = [NSString stringWithFormat:
            @"fps=%.1f vps=%.1f speedRatio=%.3f efb=%@",
            [_coreHost currentFPS], [_coreHost currentVPS], [_coreHost currentSpeed],
            [_coreHost efbResolution].length > 0 ? [_coreHost efbResolution] : @"unavailable"];
    }
    return [NSString stringWithFormat:
        @"appVersion=%@ build=%@\n"
         @"platform=%@ os=%@\n"
         @"screen=%@ native=%@ drawable=%@\n"
         @"settings renderScale=%ld aspect=%ld frameMode=native-60-fps rightStickSmash=%d offlineUnlockAll=%d\n"
         @"controllers count=%lu names=%@\n"
         @"recentScreenshot=%@\n"
         @"performance %@\n%@",
        [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown",
        [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown",
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? @"iPad" : @"iPhone",
        NSProcessInfo.processInfo.operatingSystemVersionString,
        NSStringFromCGRect(UIScreen.mainScreen.bounds),
        NSStringFromCGRect(UIScreen.mainScreen.nativeBounds),
        NSStringFromCGSize(((CAMetalLayer *)_gameView.layer).drawableSize),
        (long)settings.renderScale, (long)settings.aspectRatioMode,
        settings.rightStickSmashAttacks, settings.unlockAllCharactersAndStages,
        (unsigned long)controllers.count,
        controllers.count > 0 ? [controllers componentsJoinedByString:@", "] : @"none",
        screenshot, performance, [_coreHost diagnosticSummary]];
}

- (NSString *)gameOverlayPerformanceProfile:(MeleePadGameOverlay *)overlay {
    (void)overlay;
    return [_coreHost currentPerformanceProfile];
}

- (GCController *)firstExtendedController {
    GCController *playerOne = [self controllerForPlayerSlot:0];
    if (playerOne != nil)
        return playerOne;
    for (GCController *controller in GCController.controllers) {
        if (controller.extendedGamepad != nil)
            return controller;
    }
    return nil;
}

- (void)presentControllerMapping {
    GCController *controller = [self firstExtendedController];
    MeleePadControllerButtonMapping mapping = [MeleePadControllerMappingStore mapping];
    NSString *controllerName = controller.vendorName ?: controller.productCategory;
    NSString *message = controllerName.length > 0
        ? [NSString stringWithFormat:@"Connected: %@\nA, B, X, Y, and Z can be remapped. Right Stick Smash performs chargeable C-stick attacks during combat without changing menu input; turn it off for Melee's original C-stick behavior.", controllerName]
        : @"No extended controller is connected. You can review or reset the saved mapping; connect a controller to test it.";
    if (controller.physicalInputProfile.hasRemappedElements) {
        message = [message stringByAppendingString:
            @"\n\niOS controller customization is also active, so Apple applies that remap before MeleePad."];
    }

    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"Controller Button Mapping"
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    const uint16_t gameButtons[] = {
        MeleePadButtonA, MeleePadButtonB, MeleePadButtonX, MeleePadButtonY, MeleePadButtonZ,
    };
    __weak MeleePadGameViewController *weakSelf = self;
    for (uint16_t gameButton : gameButtons) {
        NSString *title = [NSString stringWithFormat:@"%@ — %@",
            MeleePadGameButtonName(gameButton),
            MeleePadPhysicalControllerButtonName(
                MeleePadMappedPhysicalButton(mapping, gameButton))];
        [alert addAction:[UIAlertAction actionWithTitle:title
                                                style:UIAlertActionStyleDefault
                                              handler:^(__kindof UIAlertAction *action) {
            (void)action;
            [weakSelf presentPhysicalButtonChoicesForGameButton:gameButton];
        }]];
    }
    BOOL rightStickSmash = [MeleePadSettings sharedSettings].rightStickSmashAttacks;
    NSString *rightStickTitle = [NSString stringWithFormat:@"Right Stick Smash — %@",
        rightStickSmash ? @"On" : @"Off"];
    [alert addAction:[UIAlertAction actionWithTitle:rightStickTitle
                                            style:UIAlertActionStyleDefault
                                          handler:^(__kindof UIAlertAction *action) {
        (void)action;
        MeleePadSettings *settings = [MeleePadSettings sharedSettings];
        settings.rightStickSmashAttacks = !settings.rightStickSmashAttacks;
        [settings synchronize];
        [[MeleePadInputMixer sharedMixer] clearInputFromTouch:NO];
        MeleePadLog(@"controller right-stick smash changed enabled=%d",
                  settings.rightStickSmashAttacks);
        [weakSelf presentControllerMapping];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset to Default"
                                            style:UIAlertActionStyleDestructive
                                          handler:^(__kindof UIAlertAction *action) {
        (void)action;
        [MeleePadControllerMappingStore reset];
        [[MeleePadInputMixer sharedMixer] clearInputFromTouch:NO];
        MeleePadLog(@"controller mapping reset to default");
        [weakSelf presentControllerMapping];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Done"
                                            style:UIAlertActionStyleCancel
                                          handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentPhysicalButtonChoicesForGameButton:(uint16_t)gameButton {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:MeleePadGameButtonName(gameButton)
                         message:@"Choose the physical controller button. If it is already assigned, the two assignments swap."
                  preferredStyle:UIAlertControllerStyleAlert];
    const MeleePadPhysicalControllerButton physicalButtons[] = {
        MeleePadPhysicalControllerButtonA,
        MeleePadPhysicalControllerButtonB,
        MeleePadPhysicalControllerButtonX,
        MeleePadPhysicalControllerButtonY,
        MeleePadPhysicalControllerButtonLeftShoulder,
    };
    __weak MeleePadGameViewController *weakSelf = self;
    for (MeleePadPhysicalControllerButton physicalButton : physicalButtons) {
        [alert addAction:[UIAlertAction
            actionWithTitle:MeleePadPhysicalControllerButtonName(physicalButton)
                      style:UIAlertActionStyleDefault
                    handler:^(__kindof UIAlertAction *action) {
            (void)action;
            MeleePadControllerButtonMapping mapping = [MeleePadControllerMappingStore mapping];
            mapping = MeleePadControllerButtonMappingByAssigning(
                mapping, physicalButton, gameButton);
            [MeleePadControllerMappingStore setMapping:mapping];
            [[MeleePadInputMixer sharedMixer] clearInputFromTouch:NO];
            MeleePadLog(@"controller mapping changed game=%@ physical=%@",
                      MeleePadGameButtonName(gameButton),
                      MeleePadPhysicalControllerButtonName(physicalButton));
            [weakSelf presentControllerMapping];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                            style:UIAlertActionStyleCancel
                                          handler:^(__kindof UIAlertAction *action) {
        (void)action;
        [weakSelf presentControllerMapping];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentSlippiAccountImportAndStart:(BOOL)startAfterImport {
    if (_slippiHost == nil)
        _slippiHost = [[MeleePadSlippiHost alloc]
            initWithLayer:(CAMetalLayer *)_gameView.layer];
    BOOL replacing = [_slippiHost hasImportedAccount];
    UIAlertController *choice =
        [UIAlertController alertControllerWithTitle:@"Slippi Multiplayer"
                                            message:replacing
            ? @"Replace the private Slippi account used by this device? The account stays in this device's Keychain and is never bundled with game data."
            : @"Import your own Slippi user.json export. It is normalized and stored only in this device's Keychain before native Slippi starts."
                                     preferredStyle:UIAlertControllerStyleAlert];
    __weak MeleePadGameViewController *weakSelf = self;
    [choice addAction:[UIAlertAction actionWithTitle:replacing ? @"Replace Account" : @"Import Account"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__kindof UIAlertAction *action) {
        (void)action;
        MeleePadGameViewController *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        strongSelf->_slippiAccountImportPending = YES;
        strongSelf->_slippiAccountImportStartsGame = startAfterImport;
        UIDocumentPickerViewController *picker =
            [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeJSON]
                                                                           asCopy:NO];
        picker.delegate = strongSelf;
        picker.allowsMultipleSelection = NO;
        picker.shouldShowFileExtensions = YES;
        [strongSelf presentViewController:picker animated:YES completion:nil];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
    [self presentViewController:choice animated:YES completion:nil];
}

- (void)presentGameDataImport {
    if (_onlinePlaySessionRequested) {
        [self presentBootError:@"Leave Online Play before changing game data or versions."];
        return;
    }
    UIAlertController *choice = [UIAlertController alertControllerWithTitle:@"Melee Versions"
        message:[NSString stringWithFormat:@"Current game: %@\n\n%@",
            MeleePadRevisionLabel(MeleePadRevisionAtRoot([MeleePadSettings sharedSettings].extractedGameRoot)),
            MeleePadRevisionGuidance()] preferredStyle:UIAlertControllerStyleAlert];
    __weak MeleePadGameViewController *weakSelf = self;
    for (NSNumber *value in @[@2, @0]) {
        NSInteger revision = value.integerValue;
        NSString *directory = [[self meleePadSupportRoot] stringByAppendingPathComponent:
            revision == 2 ? @"GameData-r2/GALE01" : @"GameData/GALE01"];
        if (MeleePadRevisionAtRoot(directory) != revision)
            continue;
        BOOL discReady = [self availableDiscImagePathForRevision:revision].length > 0;
        NSString *title = [NSString stringWithFormat:@"%@ %@",
            discReady ? @"Select" : @"Reimport",
            MeleePadRevisionLabel(revision)];
        [choice addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (!discReady) {
                [strongSelf presentGameDataPicker];
                return;
            }
            [strongSelf->_coreHost stop];
            [strongSelf dropCoreHost];
            [MeleePadSettings sharedSettings].gameRevision = revision;
            [strongSelf startGameIfProvisioned];
        }]];
    }
    [choice addAction:[UIAlertAction actionWithTitle:@"Import a Disc Image" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf presentGameDataPicker];
    }]];
    [choice addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:choice animated:YES completion:nil];
}

- (void)presentGameDataPicker {
    NSArray<UTType *> *types = @[
        [UTType typeWithFilenameExtension:@"iso"],
        [UTType typeWithFilenameExtension:@"gcm"],
        [UTType typeWithFilenameExtension:@"ciso"],
        UTTypeData,
    ];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types
                                                               asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    picker.shouldShowFileExtensions = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (NSArray<NSURL *> *)gameImagesInDocumentsDirectory {
    NSURL *documentsURL = [[[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] firstObject];
    if (documentsURL == nil)
        return @[];

    NSArray<NSURL *> *entries = [[NSFileManager defaultManager]
        contentsOfDirectoryAtURL:documentsURL
      includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                         options:NSDirectoryEnumerationSkipsHiddenFiles
                           error:nil];
    NSMutableArray<NSURL *> *images = [NSMutableArray array];
    NSSet<NSString *> *extensions = [NSSet setWithArray:@[@"iso", @"gcm"]];
    for (NSURL *entry in entries) {
        NSNumber *isRegularFile = nil;
        [entry getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:nil];
        if (isRegularFile.boolValue &&
            [extensions containsObject:entry.pathExtension.lowercaseString]) {
            [images addObject:entry];
        }
    }
    [images sortUsingComparator:^NSComparisonResult(NSURL *left, NSURL *right) {
        return [left.lastPathComponent localizedStandardCompare:right.lastPathComponent];
    }];
    return images;
}

- (void)presentGameDataFolderImport {
    if (_onlinePlaySessionRequested) {
        [self presentBootError:@"Leave Online Play before changing game data or versions."];
        return;
    }
    NSArray<NSURL *> *images = [self gameImagesInDocumentsDirectory];
    if (images.count == 1) {
        [self importGameDataFromURL:images.firstObject];
        return;
    }

    NSString *message = images.count == 0
        ? @"No ISO or GCM was found. In Files, place the image directly in On My iPhone → MeleePad, then try again."
        : @"Choose an image from On My iPhone → MeleePad.";
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"MeleePad Folder"
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    __weak MeleePadGameViewController *weakSelf = self;
    for (NSURL *imageURL in images) {
        [alert addAction:[UIAlertAction actionWithTitle:imageURL.lastPathComponent
                                                  style:UIAlertActionStyleDefault
                                                handler:^(__kindof UIAlertAction *action) {
            (void)action;
            [weakSelf importGameDataFromURL:imageURL];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *url = urls.firstObject;
    if (url == nil) {
        _slippiAccountImportPending = NO;
        _slippiAccountImportStartsGame = NO;
        return;
    }
    if (_slippiAccountImportPending) {
        _slippiAccountImportPending = NO;
        BOOL startAfterImport = _slippiAccountImportStartsGame;
        _slippiAccountImportStartsGame = NO;
        BOOL securityScoped = [url startAccessingSecurityScopedResource];
        NSNumber *isRegular = nil;
        NSNumber *fileSize = nil;
        [url getResourceValue:&isRegular forKey:NSURLIsRegularFileKey error:nil];
        [url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
        NSData *data = isRegular.boolValue && fileSize.unsignedLongLongValue > 0 &&
            fileSize.unsignedLongLongValue <= 16 * 1024
            ? [NSData dataWithContentsOfURL:url] : nil;
        if (securityScoped)
            [url stopAccessingSecurityScopedResource];
        if (_slippiHost == nil)
            _slippiHost = [[MeleePadSlippiHost alloc]
                initWithLayer:(CAMetalLayer *)_gameView.layer];
        NSString *error = nil;
        if (![_slippiHost storeAccountData:data error:&error]) {
            [self presentBootError:error ?: @"The Slippi account file could not be imported."];
            return;
        }
        MeleePadLog(@"Slippi account imported into device-only Keychain");
        if (startAfterImport) {
            [self playSlippiFromHome];
        } else {
            if (_homeView != nil)
                [self showHomeForRevision:MeleePadRevisionAtRoot(
                    [MeleePadSettings sharedSettings].extractedGameRoot)];
            UIAlertController *updated = [UIAlertController
                alertControllerWithTitle:@"Slippi Account Ready"
                                message:@"The account on this device was updated. Choose Play Slippi when you're ready."
                         preferredStyle:UIAlertControllerStyleAlert];
            [updated addAction:[UIAlertAction actionWithTitle:@"OK"
                style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:updated animated:YES completion:nil];
        }
        return;
    }
    [self importGameDataFromURL:url];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    (void)controller;
    _slippiAccountImportPending = NO;
    _slippiAccountImportStartsGame = NO;
}

- (void)importGameDataFromURL:(NSURL *)url {
    if (_onlinePlaySessionRequested) {
        [self presentBootError:@"Leave Online Play before changing game data or versions."];
        return;
    }
    UIAlertController *progressAlert =
        [UIAlertController alertControllerWithTitle:@"Importing Game Data"
                                            message:@"Validating and copying the disc…"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:progressAlert animated:YES completion:nil];

    NSString *supportRoot = [self meleePadSupportRoot];
    NSString *stagingDirectory = [supportRoot stringByAppendingPathComponent:
        [NSString stringWithFormat:@"GameData.import-%@", NSUUID.UUID.UUIDString]];
    NSString *stagedImage = [stagingDirectory stringByAppendingPathComponent:@"GALE01.iso"];
    NSString *stagedRoot = [stagingDirectory stringByAppendingPathComponent:@"GALE01"];
    __weak MeleePadGameViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSString *> *supportEntries = [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:supportRoot error:nil];
        for (NSString *entry in supportEntries) {
            if ([entry hasPrefix:@"GameData.import-"] &&
                ![[supportRoot stringByAppendingPathComponent:entry]
                    isEqualToString:stagingDirectory]) {
                [[NSFileManager defaultManager]
                    removeItemAtPath:[supportRoot stringByAppendingPathComponent:entry]
                              error:nil];
            }
        }

        BOOL securityScoped = [url startAccessingSecurityScopedResource];
        NSString *validationError = [weakSelf validateGameDataAtURL:url];
        NSError *copyError = nil;
        __block NSDictionary *importedRevision = nil;
        if (validationError == nil) {
            [[NSFileManager defaultManager] createDirectoryAtPath:stagingDirectory
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&copyError];
        }
        if (validationError == nil && copyError == nil) {
            [[NSFileManager defaultManager] copyItemAtURL:url
                                                    toURL:[NSURL fileURLWithPath:stagedImage]
                                                    error:&copyError];
        }
        if (validationError == nil && copyError == nil) {
            NSString *md5 = nil;
            NSString *hash = MeleePadSHA256ForFile(stagedImage, &copyError, &md5);
            for (NSDictionary *revision in MeleePadRevisions())
                for (NSDictionary *image in revision[@"images"])
                    if ([hash isEqualToString:image[@"sha256"]] || [md5 isEqualToString:image[@"md5"]])
                        importedRevision = revision;
            if (copyError == nil && importedRevision == nil)
                validationError = @"This image does not match a verified USA v1.00 or v1.02 image. No installed game was changed.";
        }
        if (securityScoped)
            [url stopAccessingSecurityScopedResource];

        dispatch_async(dispatch_get_main_queue(), ^{
            MeleePadGameViewController *strongSelf = weakSelf;
            if (strongSelf == nil)
                return;
            if (validationError != nil || copyError != nil) {
                [[NSFileManager defaultManager] removeItemAtPath:stagingDirectory error:nil];
                [progressAlert dismissViewControllerAnimated:YES completion:^{
                    [strongSelf presentBootError:validationError ?: [NSString stringWithFormat:
                        @"Could not retain the game image: %@", copyError.localizedDescription]];
                }];
                return;
            }

            progressAlert.message = @"Extracting the disc…";
            [MeleePadDiscExtractor extractImageAtPath:stagedImage
                                       toDirectory:stagedRoot
                                           progress:^(NSString *status, double fraction) {
                progressAlert.message = [NSString stringWithFormat:@"%@ (%.0f%%)",
                                         status, fraction * 100.0];
            }
                                         completion:^(BOOL ok, NSString *error) {
                MeleePadGameViewController *completedSelf = weakSelf;
                if (completedSelf == nil)
                    return;
                if (!ok) {
                    [[NSFileManager defaultManager] removeItemAtPath:stagingDirectory error:nil];
                    [progressAlert dismissViewControllerAnimated:YES completion:^{
                        [completedSelf presentBootError:error ?: @"Extraction failed."];
                    }];
                    return;
                }

                NSInteger revision = [importedRevision[@"revision"] integerValue];
                NSString *dolHash = MeleePadSHA256ForFile([stagedRoot stringByAppendingPathComponent:@"sys/main.dol"], nil);
                if (MeleePadRevisionAtRoot(stagedRoot) != revision ||
                    ![dolHash isEqualToString:importedRevision[@"dol_sha256"]]) {
                    [[NSFileManager defaultManager] removeItemAtPath:stagingDirectory error:nil];
                    [progressAlert dismissViewControllerAnimated:YES completion:^{
                        [completedSelf presentBootError:@"The extracted executable does not match this Melee version."];
                    }];
                    return;
                }
                NSArray<NSString *> *required = @[
                    @"sys/boot.bin", @"sys/bi2.bin", @"sys/apploader.img",
                    @"sys/fst.bin", @"sys/main.dol", @"files/opening.bnr",
                    @"files/GmRegEnd.dat", @"files/MnSlChr.dat",
                    @"files/MnSlMap.dat", @"files/PlFx.dat",
                    @"files/GrNBa.dat",
                ];
                for (NSString *relative in required) {
                    if (![[NSFileManager defaultManager] fileExistsAtPath:
                          [stagedRoot stringByAppendingPathComponent:relative]]) {
                        [[NSFileManager defaultManager] removeItemAtPath:stagingDirectory error:nil];
                        [progressAlert dismissViewControllerAnimated:YES completion:^{
                            [completedSelf presentBootError:@"The extracted game data is incomplete."];
                        }];
                        return;
                    }
                }
                if (MeleePadRegularFileCount([stagedRoot stringByAppendingPathComponent:@"files"]) != 1209) {
                    [[NSFileManager defaultManager] removeItemAtPath:stagingDirectory error:nil];
                    [progressAlert dismissViewControllerAnimated:YES completion:^{
                        [completedSelf presentBootError:@"The extracted game file count is incomplete."];
                    }];
                    return;
                }

                if (completedSelf->_coreHost != nil) {
                    [completedSelf->_coreHost stop];
                    [completedSelf dropCoreHost];
                }
                NSString *dataDirectory = [supportRoot stringByAppendingPathComponent:
                    revision == 2 ? @"GameData-r2" : @"GameData"];
                NSFileManager *fileManager = [NSFileManager defaultManager];
                NSError *swapError = nil;
                if ([fileManager fileExistsAtPath:dataDirectory]) {
                    NSURL *resultURL = nil;
                    [fileManager replaceItemAtURL:[NSURL fileURLWithPath:dataDirectory]
                                    withItemAtURL:[NSURL fileURLWithPath:stagingDirectory]
                                   backupItemName:nil options:0
                                 resultingItemURL:&resultURL error:&swapError];
                } else {
                    [fileManager moveItemAtPath:stagingDirectory
                                         toPath:dataDirectory error:&swapError];
                }
                if (swapError != nil) {
                    [completedSelf startGameIfProvisioned];
                    [progressAlert dismissViewControllerAnimated:YES completion:^{
                        [completedSelf presentBootError:[NSString stringWithFormat:
                            @"Could not activate the imported game data: %@",
                            swapError.localizedDescription]];
                    }];
                    return;
                }

                NSString *destination = [dataDirectory stringByAppendingPathComponent:@"GALE01.iso"];
                NSString *extractRoot = [dataDirectory stringByAppendingPathComponent:@"GALE01"];
                MeleePadSettings *settings = [MeleePadSettings sharedSettings];
                settings.gameRevision = revision;
                settings.retainedGameDataPath = destination;
                settings.extractedGameRoot = extractRoot;
                [settings synchronize];
                MeleePadLog(@"game data import activated filename=%@", destination.lastPathComponent);
                [progressAlert dismissViewControllerAnimated:YES completion:^{
                    UIAlertController *notice = [UIAlertController alertControllerWithTitle:MeleePadRevisionLabel(revision)
                        message:[NSString stringWithFormat:@"Import complete. Your other installed version and its saves are preserved.\n\n%@", MeleePadRevisionGuidance()]
                        preferredStyle:UIAlertControllerStyleAlert];
                    [notice addAction:[UIAlertAction actionWithTitle:@"Continue" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                        [completedSelf startGameIfProvisioned];
                    }]];
                    [completedSelf presentViewController:notice animated:YES completion:nil];
                }];
            }];
        });
    });
}

- (nullable NSString *)validateGameDataAtURL:(NSURL *)url {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:url.path];
    if (handle == nil)
        return @"The selected file could not be opened.";
    NSData *header = [handle readDataOfLength:0x100];
    [handle closeFile];
    if (header.length < 0x100)
        return @"The file is too small to be a GameCube image.";

    NSNumber *fileSize = [[[NSFileManager defaultManager]
        attributesOfItemAtPath:url.path error:nil] objectForKey:NSFileSize];
    BOOL supportedSize = NO;
    for (NSDictionary *revision in MeleePadRevisions())
        for (NSDictionary *image in revision[@"images"])
            if ([image[@"size"] unsignedLongLongValue] == fileSize.unsignedLongLongValue)
                supportedSize = YES;
    if (!supportedSize)
        return @"Unsupported image size. Import a verified Melee USA v1.00 or v1.02 ISO/GCM or supported CISO.";
    // Full-file hash and extracted executable identity are checked before activation.

    return nil;
}

- (NSString *)meleePadSupportRoot {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *applicationSupportRoot =
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    NSString *currentRoot = [applicationSupportRoot stringByAppendingPathComponent:@"MeleePad"];
    NSString *currentImage =
        [currentRoot stringByAppendingPathComponent:@"GameData/GALE01.iso"];
    NSString *currentExecutable =
        [currentRoot stringByAppendingPathComponent:@"GameData/GALE01/sys/main.dol"];
    if ([fileManager fileExistsAtPath:currentImage] &&
        [fileManager fileExistsAtPath:currentExecutable]) {
        return currentRoot;
    }

    // Product renames must not strand a user's imported image or saves. When
    // this app container has exactly one earlier support folder containing a
    // complete GALE01 import, move its non-conflicting contents before boot.
    // Diagnostics may already have created the current Logs directory.
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSArray<NSString *> *entries =
        [fileManager contentsOfDirectoryAtPath:applicationSupportRoot error:nil];
    for (NSString *entry in entries) {
        NSString *candidate = [applicationSupportRoot stringByAppendingPathComponent:entry];
        if ([candidate isEqualToString:currentRoot])
            continue;
        NSString *candidateImage =
            [candidate stringByAppendingPathComponent:@"GameData/GALE01.iso"];
        NSString *candidateExecutable =
            [candidate stringByAppendingPathComponent:@"GameData/GALE01/sys/main.dol"];
        if ([fileManager fileExistsAtPath:candidateImage] &&
            [fileManager fileExistsAtPath:candidateExecutable]) {
            [candidates addObject:candidate];
        }
    }

    if (candidates.count == 1) {
        [fileManager createDirectoryAtPath:currentRoot
               withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *candidate = candidates.firstObject;
        NSArray<NSString *> *candidateEntries =
            [fileManager contentsOfDirectoryAtPath:candidate error:nil];
        for (NSString *entry in candidateEntries) {
            NSString *source = [candidate stringByAppendingPathComponent:entry];
            NSString *destination = [currentRoot stringByAppendingPathComponent:entry];
            if ([fileManager fileExistsAtPath:destination])
                continue;
            NSError *migrationError = nil;
            if (![fileManager moveItemAtPath:source
                                      toPath:destination
                                       error:&migrationError]) {
                MeleePadLog(@"support data migration failed entry=%@: %@", entry,
                            migrationError.localizedDescription);
            }
        }
        if ([fileManager fileExistsAtPath:currentImage] &&
            [fileManager fileExistsAtPath:currentExecutable]) {
            MeleePadLog(@"support data migrated to current product directory");
        } else {
            MeleePadLog(@"support data migration incomplete");
        }
    } else if (candidates.count > 1) {
        MeleePadLog(@"support data migration skipped reason=ambiguous candidates=%lu",
                    (unsigned long)candidates.count);
    }
    return currentRoot;
}

- (void)dealloc {
    [_slippiCheckSession invalidateAndCancel];
    if (_slippiNetworkMonitor != nil)
        nw_path_monitor_cancel(_slippiNetworkMonitor);
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
