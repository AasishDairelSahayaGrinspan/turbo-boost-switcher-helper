//
//  HelperClient.m
//  Turbo Boost Switcher
//
//  This file is part of the GPL-2.0 Turbo Boost Switcher fork.
//

#import "HelperClient.h"

#import <Security/Security.h>
#import <errno.h>
#import <math.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/wait.h>
#import <unistd.h>

static NSString * const kHelperSocketPath = @"/var/run/com.github.tbswitcher.helper.sock";
static NSString * const kHelperLabel = @"com.github.tbswitcher.helper";
static NSString * const kHelperKextDirectory = @"/Library/Application Support/Turbo Boost Switcher";

static NSString * installedKextPathForSource(NSString *sourcePath) {
    return [kHelperKextDirectory stringByAppendingPathComponent:
            [sourcePath lastPathComponent]];
}

@implementation HelperClient

// MARK: - Socket plumbing

+ (NSString *) sendRequest:(NSString *) request timeout:(NSTimeInterval) timeout {

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return nil;
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", [kHelperSocketPath fileSystemRepresentation]);

    struct timeval tv;
    tv.tv_sec = (time_t)timeout;
    tv.tv_usec = (suseconds_t)((timeout - floor(timeout)) * 1000000.0);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    NSString *response = nil;

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {

        NSString *line = [request stringByAppendingString:@"\n"];
        const char *bytes = [line UTF8String];
        size_t total = strlen(bytes);
        size_t sent = 0;

        while (sent < total) {
            ssize_t n = write(fd, bytes + sent, total - sent);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) {
                break;
            }
            sent += (size_t)n;
        }

        shutdown(fd, SHUT_WR);

        /* Read until EOF: a single read() may return a partial response. */
        NSMutableData *data = [NSMutableData data];
        char buffer[1024];
        ssize_t n;
        while ((n = read(fd, buffer, sizeof(buffer))) > 0) {
            [data appendBytes:buffer length:(NSUInteger)n];
        }
        if ([data length] > 0) {
            response = [[NSString alloc] initWithData:data
                                             encoding:NSUTF8StringEncoding];
            response = [response stringByTrimmingCharactersInSet:
                        [NSCharacterSet newlineCharacterSet]];
        }
    }

    close(fd);
    return response;
}

+ (NSArray *) pingComponents {
    /* A busy helper (e.g. powermetrics for a FREQ in flight) may be slow
     * to answer once; retry before concluding it is not there. Treating a
     * single slow PING as "not installed" used to trigger a reinstall
     * (admin prompt) in the middle of a toggle, which then failed
     * silently and left Turbo Boost in the previous state. */
    for (int attempt = 0; attempt < 2; attempt++) {
        NSString *response = [self sendRequest:@"PING" timeout:1.0];
        if ([response hasPrefix:@"OK\t"]) {
            return [response componentsSeparatedByString:@"\t"];
        }
        if (attempt < 1) {
            [NSThread sleepForTimeInterval:0.2];
        }
    }
    return nil;
}

+ (BOOL) isHelperResponding {
    return [self pingComponents] != nil;
}

+ (NSString *) installedKextPath {
    NSArray *parts = [self pingComponents];
    if ([parts count] != 3) {
        return nil;
    }
    return [parts objectAtIndex:2];
}

// MARK: - Installation

+ (BOOL) isInstalledAndCurrentForKext:(NSString *) kextPath helperStatus:(NSArray *) parts {
    if ([parts count] != 3) {
        return NO;
    }

    if (![[parts objectAtIndex:1] isEqualToString:@TBS_HELPER_VERSION]) {
        return NO;
    }

    NSString *installedPath = [parts objectAtIndex:2];
    NSString *expectedPath = installedKextPathForSource(kextPath);
    return [[installedPath stringByResolvingSymlinksInPath]
            isEqualToString:[expectedPath stringByResolvingSymlinksInPath]];
}

+ (BOOL) isInstalledAndCurrentForKext:(NSString *) kextPath {
    return [self isInstalledAndCurrentForKext:kextPath helperStatus:[self pingComponents]];
}

+ (BOOL) hasPayload {

    return [[NSBundle mainBundle] pathForResource:@"install-helper" ofType:@"sh"] != nil
        && [[NSBundle mainBundle] pathForResource:@"tbswitcher-helper" ofType:nil] != nil;
}

+ (BOOL) installWithAuthRef:(AuthorizationRef) authRef kextPath:(NSString *) kextPath {

    NSString *script = [[NSBundle mainBundle] pathForResource:@"install-helper" ofType:@"sh"];
    NSString *binary = [[NSBundle mainBundle] pathForResource:@"tbswitcher-helper" ofType:nil];

    if (script == nil || binary == nil || kextPath == nil) {
        NSLog(@"HelperClient: helper payload missing from the app bundle");
        return NO;
    }

    AuthorizationRef localRef = authRef;
    if (localRef == NULL) {
        if (AuthorizationCreate(NULL, kAuthorizationEmptyEnvironment,
                                kAuthorizationFlagDefaults, &localRef) != errAuthorizationSuccess) {
            return NO;
        }
    }

    char *arguments[] = {
        (char *)[script fileSystemRepresentation],
        (char *)[binary fileSystemRepresentation],
        (char *)[kextPath fileSystemRepresentation],
        NULL
    };

    FILE *pipe = NULL;
    OSStatus status = AuthorizationExecuteWithPrivileges(localRef, "/bin/sh",
                                                         kAuthorizationFlagDefaults,
                                                         arguments, &pipe);
    if (status != errAuthorizationSuccess) {
        NSLog(@"HelperClient: authorization failed (%d)", (int)status);
        if (authRef == NULL) {
            AuthorizationFree(localRef, kAuthorizationFlagDefaults);
        }
        return NO;
    }

    int waitStatus = 0;
    wait(&waitStatus);
    if (pipe != NULL) {
        fclose(pipe);
    }

    if (authRef == NULL) {
        AuthorizationFree(localRef, kAuthorizationFlagDefaults);
    }

    // launchd needs a moment to bring the daemon up. Poll with single
    // short PINGs (not pingComponents, whose retries would make a dead
    // helper block this loop for minutes).
    for (int attempt = 0; attempt < 40; attempt++) {
        NSString *response = [self sendRequest:@"PING" timeout:1.5];
        if ([response hasPrefix:@"OK\t"]) {
            NSArray *parts = [response componentsSeparatedByString:@"\t"];
            if ([parts count] == 3
                && [[parts objectAtIndex:1] isEqualToString:@TBS_HELPER_VERSION]
                && [[parts objectAtIndex:2] isEqualToString:
                    installedKextPathForSource(kextPath)]) {
                NSLog(@"HelperClient: helper installed and running");
                return YES;
            }
        }
        [NSThread sleepForTimeInterval:0.2];
    }

    NSLog(@"HelperClient: helper did not come up");
    return NO;
}

// MARK: - Operations

+ (BOOL) loadModuleAtPath:(NSString *) kextPath {

    /* The helper verifies against kernel state and retries internally;
     * retry once more here in case it was momentarily unreachable
     * (e.g. mid-restart after wake). */
    for (int attempt = 0; attempt < 2; attempt++) {
        NSString *response = [self sendRequest:@"LOAD" timeout:30.0];
        if ([response hasPrefix:@"OK"]) {
            return YES;
        }
        NSLog(@"HelperClient: LOAD failed (attempt %d): %@", attempt + 1, response);
        if (attempt == 0) {
            [NSThread sleepForTimeInterval:0.5];
        }
    }
    return NO;
}

+ (BOOL) unloadModuleAtPath:(NSString *) kextPath {

    for (int attempt = 0; attempt < 2; attempt++) {
        NSString *response = [self sendRequest:@"UNLOAD" timeout:30.0];
        if ([response hasPrefix:@"OK"]) {
            return YES;
        }
        NSLog(@"HelperClient: UNLOAD failed (attempt %d): %@", attempt + 1, response);
        if (attempt == 0) {
            [NSThread sleepForTimeInterval:0.5];
        }
    }
    return NO;
}

+ (float) cpuFrequency {

    NSString *response = [self sendRequest:@"FREQ" timeout:20.0];
    if (response == nil) {
        // Helper is not there at all - caller may use the fallback path.
        return NAN;
    }

    if (![response hasPrefix:@"OK\t"]) {
        // Helper answered but has no value: report 0 instead of NAN so the
        // caller does not fall back to the password prompting code path.
        return 0.0f;
    }

    NSArray *parts = [response componentsSeparatedByString:@"\t"];
    if ([parts count] < 2) {
        return 0.0f;
    }

    return [[parts objectAtIndex:1] floatValue];
}

@end
