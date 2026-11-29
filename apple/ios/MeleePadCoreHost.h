#pragma once

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include "MeleePadInputState.h"
#import "MeleePadSettings.h"

NS_ASSUME_NONNULL_BEGIN

/* Hosts the ModernGekko / Dolphin-derived compatibility runtime inside the
 * MeleePad iOS/iPadOS app. Owns the game thread, the CAMetalLayer render
 * surface handed to the Metal video backend, and the pipe-input bridge. */
@interface MeleePadCoreHost : NSObject

- (instancetype)initWithLayer:(CAMetalLayer *)layer NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/* Boots the game on a background thread. Returns immediately; the game runs
 * until -stop is called. Reports errors through onError. */
- (void)startWithGameRoot:(NSString *)gameRoot
            discImagePath:(NSString *)discImagePath
              modulePath:(NSString *)modulePath
              userDirectory:(NSString *)userDirectory
                  onError:(void (^)(NSString *message))onError;

- (void)stop;

/* For hosts that run the game another way (MeleePadNativeHost): records the
 * session's paths so Online Play, which always boots the translated module,
 * can start from this host. */
- (void)rememberGameRoot:(NSString *)gameRoot
           discImagePath:(NSString *)discImagePath
              modulePath:(NSString *)modulePath
           userDirectory:(NSString *)userDirectory;

/* Stops solo play and creates the platform-neutral direct-IP session. All
 * callbacks arrive on the main queue. The match callback fires only after
 * synchronized boot data is installed and the netplay runtime has started. */
- (void)beginNetplayHostingWithNickname:(NSString *)nickname
                                   port:(uint16_t)port
                         usingTraversal:(BOOL)usingTraversal
                        automaticBuffer:(BOOL)automaticBuffer
                           bufferFrames:(NSUInteger)bufferFrames
                             completion:(void (^)(NSString *_Nullable error))completion;
- (void)beginNetplayJoiningAddress:(NSString *)address
                          nickname:(NSString *)nickname
                              port:(uint16_t)port
                    usingTraversal:(BOOL)usingTraversal
                   automaticBuffer:(BOOL)automaticBuffer
                      bufferFrames:(NSUInteger)bufferFrames
                        completion:(void (^)(NSString *_Nullable error))completion;
- (void)pollNetplayWithCompletion:(void (^)(NSDictionary<NSString *, id> *snapshot))completion;
- (void)setNetplayReady:(BOOL)ready;
- (void)sendNetplayChatMessage:(NSString *)message
                    completion:(void (^)(NSString *_Nullable error))completion;
- (void)requestNetplayStart;
- (void)endNetplayWithCompletion:(dispatch_block_t)completion;

@property(nonatomic, copy, nullable) dispatch_block_t onNetplayMatchStarted;
@property(nonatomic, copy, nullable) dispatch_block_t onNetplayMatchEnded;

/* Pauses/resumes emulation around iOS lifecycle and audio interruptions.
 * Resume also reactivates the app's AVAudioSession. */
- (void)pauseRuntimeForSystemEvent;
- (void)resumeRuntimeAfterSystemEvent;

/* Stops the current runtime (if any) and boots the game at gameRoot with the
 * given module. Used after an imported image is extracted. */
- (void)restartWithGameRoot:(NSString *)gameRoot
               discImagePath:(NSString *)discImagePath
                 modulePath:(NSString *)modulePath;

/* Publishes the normalized input snapshot to the game through the pipe
 * device. Safe to call from any thread at ~60 Hz. */
- (void)publishInput:(MeleePadInputState)input;

/* Players 2 to 4: GameCube ports 1-3 (0-based), each with its own pipe, fed by
 * NSO GameCube controllers. Writes to the running core host's pipe for that
 * port; call from one thread per port. */
+ (void)publishInput:(MeleePadInputState)input port:(NSInteger)port;

/* Plugs a standard controller into GameCube port 1-3 (players 2-4) or unplugs
 * it, as a cable would. A port plugged before boot is applied at boot. Main
 * thread. */
- (void)setControllerConnected:(BOOL)connected port:(NSInteger)port;

/* Applies the render-resolution scale (1 = native GameCube EFB, 2..4 = scale)
 * to the running runtime. Safe to call from any thread. */
- (void)setRenderScale:(NSInteger)scale;

/* Applies the output aspect ratio without resizing the Metal view or touch
 * overlay. Safe to call from any thread. */
- (void)setAspectRatioMode:(MeleePadAspectRatioMode)mode;

/* Updates the cached C-stick orientation used by the 60 Hz input publisher.
 * Preference reads stay on the settings/UI path rather than the hot path. */
- (void)setModernCStickHorizontal:(BOOL)enabled;

/* Current emulated FPS from the runtime (0 if not booted). */
- (double)currentFPS;

/* Emulation speed ratio relative to real time (1.0 = full speed). */
- (double)currentSpeed;

/* Video-interface updates per second, useful when FPS alone looks healthy. */
- (double)currentVPS;

/* True only while Melee's current scene is active combat. Used to keep
 * controller conveniences from changing menu, CSS, results, or cutscene input. */
- (BOOL)isGameplayScene;

/* The profile actually selected for this runtime, independent of a setting
 * changed after launch. */
- (NSString *)currentPerformanceProfile;

/* Internal (EFB) render resolution, e.g. "640x528". */
- (NSString *)efbResolution;

/* What the host is doing before its first frame, for the boot label; nil when
 * there is nothing more specific than waiting for that frame. */
- (nullable NSString *)startupStatus;

/* Bounded, privacy-safe runtime and graphics state for a user-generated
 * diagnostic report. */
- (NSString *)diagnosticSummary;
- (NSString *)takeGameplayTimingSummary;

@property(nonatomic, readonly, getter=isRunning) BOOL running;

@end

NS_ASSUME_NONNULL_END
