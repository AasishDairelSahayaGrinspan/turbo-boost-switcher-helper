//
//  HelperClient.h
//  Turbo Boost Switcher
//
//  Client side of the privileged helper. Talks to the root daemon that is
//  installed once (with a single authorization prompt) and never asks for the
//  admin password again.
//
//  This file is part of the GPL-2.0 Turbo Boost Switcher fork.
//

#import <Foundation/Foundation.h>
#import <Security/Authorization.h>

// Must match HELPER_VERSION in Helper/tbswitcher-helper.c. When it changes,
// an older helper is reinstalled by the app.
#define TBS_HELPER_VERSION "1.0"

@interface HelperClient : NSObject

// YES when a helper of the expected version, pointing at this exact kext,
// is running and answering on its socket.
+ (BOOL) isInstalledAndCurrentForKext:(NSString *) kextPath;

// YES when the helper binary and the installer script are inside this bundle.
+ (BOOL) hasPayload;

// Installs/reinstalls the helper. This is the only place that asks for admin
// rights. Returns YES when the helper answers afterwards.
+ (BOOL) installWithAuthRef:(AuthorizationRef) authRef kextPath:(NSString *) kextPath;

// Loads / unloads the DisableTurboBoost kext through the helper.
+ (BOOL) loadModuleAtPath:(NSString *) kextPath;
+ (BOOL) unloadModuleAtPath:(NSString *) kextPath;

// Current CPU frequency in GHz. Returns NAN when the helper is not available
// (so callers can fall back to the old authorization based code path).
+ (float) cpuFrequency;

// Raw protocol helper, exposed for testing.
+ (NSString *) sendRequest:(NSString *) request timeout:(NSTimeInterval) timeout;

@end
