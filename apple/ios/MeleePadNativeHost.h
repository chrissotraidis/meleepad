#pragma once

#import "MeleePadCoreHost.h"

NS_ASSUME_NONNULL_BEGIN

/* Runs Melee v1.02 on the native engine (melee-pc, built from the completed
 * decompilation; ref/melee-pc) instead of the translated PowerPC module.
 * It is a drop-in MeleePadCoreHost: the same screens drive it through the
 * same calls. Online Play is inherited from MeleePadCoreHost, so those
 * sessions keep running on the translated module. */
@interface MeleePadNativeHost : MeleePadCoreHost

/* True when this build carries the native engine, the selected game is v1.02,
 * its retained disc image is available, and no developer override asks for
 * the translated module. */
+ (BOOL)canRunRevision:(NSInteger)revision discImagePath:(nullable NSString *)discImagePath;

/* True while a native session owns the GameCube ports. */
+ (BOOL)isSessionActive;

@end

NS_ASSUME_NONNULL_END
