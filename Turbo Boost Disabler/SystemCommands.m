//
//  SystemCommands.m
//  Turbo Boost Switcher
//
//  Created by Rubén García Pérez on 20/07/13.
//  Copyright (c) 2013 Rubén García Pérez.
//  rugarciap.com
//
/*
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
 */

#import "SystemCommands.h"
#import "HelperClient.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <math.h>

#include <IOKit/IOKitLib.h>
#include <IOKit/Kext/Kextmanager.h>

#include "smc.h"

#import <ServiceManagement/ServiceManagement.h>
#import <Security/Authorization.h>

static io_connect_t conn;
#define KEY_INFO_CACHE_SIZE 100
struct {
    UInt32 key;
    SMCKeyData_keyInfo_t keyInfo;
} g_keyInfoCache[KEY_INFO_CACHE_SIZE];

int g_keyInfoCacheCount = 0;
OSSpinLock g_keyInfoSpinLock = 0;
static NSArray *allSensors = nil;
static NSString *currentSensor = nil;
static NSArray *arrayWithBundleId = nil;

kern_return_t SMCCall2(int index, SMCKeyData_t *inputStructure, SMCKeyData_t *outputStructure, io_connect_t conn);


UInt32 _strtoul(char *str, int size, int base)
{
    UInt32 total = 0;
    int i;
    
    for (i = 0; i < size; i++)
    {
        if (base == 16)
            total += str[i] << (size - 1 - i) * 8;
        else
            total += ((unsigned char) (str[i]) << (size - 1 - i) * 8);
    }
    return total;
}

void _ultostr(char *str, UInt32 val)
{
    str[0] = '\0';
    sprintf(str, "%c%c%c%c",
            (unsigned int) val >> 24,
            (unsigned int) val >> 16,
            (unsigned int) val >> 8,
            (unsigned int) val);
}

kern_return_t SMCOpen(io_connect_t *conn)
{
    kern_return_t result;
    mach_port_t   masterPort;
    io_iterator_t iterator;
    io_object_t   device;
    
	IOMasterPort(MACH_PORT_NULL, &masterPort);
    
    CFMutableDictionaryRef matchingDictionary = IOServiceMatching("AppleSMC");
    result = IOServiceGetMatchingServices(masterPort, matchingDictionary, &iterator);
    if (result != kIOReturnSuccess)
    {
        printf("Error: IOServiceGetMatchingServices() = %08x\n", result);
        return 1;
    }
    
    device = IOIteratorNext(iterator);
    IOObjectRelease(iterator);
    if (device == 0)
    {
        printf("Error: no SMC found\n");
        return 1;
    }
    
    result = IOServiceOpen(device, mach_task_self(), 0, conn);
    IOObjectRelease(device);
    if (result != kIOReturnSuccess)
    {
        printf("Error: IOServiceOpen() = %08x\n", result);
        return 1;
    }
    
    return kIOReturnSuccess;
}

kern_return_t SMCClose(io_connect_t conn)
{
    return IOServiceClose(conn);
}

kern_return_t SMCCall2(int index, SMCKeyData_t *inputStructure, SMCKeyData_t *outputStructure,io_connect_t conn)
{
    size_t   structureInputSize;
    size_t   structureOutputSize;
    structureInputSize = sizeof(SMCKeyData_t);
    structureOutputSize = sizeof(SMCKeyData_t);
    
    return IOConnectCallStructMethod(conn, index, inputStructure, structureInputSize, outputStructure, &structureOutputSize);
}

// Provides key info, using a cache to dramatically improve the energy impact of smcFanControl
kern_return_t SMCGetKeyInfo(UInt32 key, SMCKeyData_keyInfo_t* keyInfo, io_connect_t conn)
{
    SMCKeyData_t inputStructure;
    SMCKeyData_t outputStructure;
    kern_return_t result = kIOReturnSuccess;
    int i = 0;
    
    OSSpinLockLock(&g_keyInfoSpinLock);
    
    for (; i < g_keyInfoCacheCount; ++i)
    {
        if (key == g_keyInfoCache[i].key)
        {
            *keyInfo = g_keyInfoCache[i].keyInfo;
            break;
        }
    }
    
    if (i == g_keyInfoCacheCount)
    {
        // Not in cache, must look it up.
        memset(&inputStructure, 0, sizeof(inputStructure));
        memset(&outputStructure, 0, sizeof(outputStructure));
        
        inputStructure.key = key;
        inputStructure.data8 = SMC_CMD_READ_KEYINFO;
        
        result = SMCCall2(KERNEL_INDEX_SMC, &inputStructure, &outputStructure, conn);
        if (result == kIOReturnSuccess)
        {
            *keyInfo = outputStructure.keyInfo;
            if (g_keyInfoCacheCount < KEY_INFO_CACHE_SIZE)
            {
                g_keyInfoCache[g_keyInfoCacheCount].key = key;
                g_keyInfoCache[g_keyInfoCacheCount].keyInfo = outputStructure.keyInfo;
                ++g_keyInfoCacheCount;
            }
        }
    }
    
    OSSpinLockUnlock(&g_keyInfoSpinLock);
    
    return result;
}

kern_return_t SMCReadKey2(UInt32Char_t key, SMCVal_t *val,io_connect_t conn)
{
    kern_return_t result;
    SMCKeyData_t  inputStructure;
    SMCKeyData_t  outputStructure;
    
    memset(&inputStructure, 0, sizeof(SMCKeyData_t));
    memset(&outputStructure, 0, sizeof(SMCKeyData_t));
    memset(val, 0, sizeof(SMCVal_t));
    
    inputStructure.key = _strtoul(key, 4, 16);
    sprintf(val->key, key);
    
    result = SMCGetKeyInfo(inputStructure.key, &outputStructure.keyInfo, conn);
    if (result != kIOReturnSuccess)
    {
        return result;
    }
    
    val->dataSize = outputStructure.keyInfo.dataSize;
    _ultostr(val->dataType, outputStructure.keyInfo.dataType);
    inputStructure.keyInfo.dataSize = val->dataSize;
    inputStructure.data8 = SMC_CMD_READ_BYTES;
    
    result = SMCCall2(KERNEL_INDEX_SMC, &inputStructure, &outputStructure,conn);
    if (result != kIOReturnSuccess)
    {
        return result;
    }
    
    memcpy(val->bytes, outputStructure.bytes, sizeof(outputStructure.bytes));
    
    return kIOReturnSuccess;
}


/* Open the SMC connection once and reuse it: sensor polling runs every
 * few seconds for the app's whole uptime, and opening/closing a Mach
 * connection per read is needless churn (and a failed open left callers
 * reading through a stale/zero connection). */
static BOOL SMCEnsureOpen(void)
{
    static BOOL smcOpen = NO;
    @synchronized ([SystemCommands class]) {
        if (!smcOpen) {
            smcOpen = (SMCOpen(&conn) == kIOReturnSuccess);
        }
    }
    return smcOpen;
}

double SMCGetTemperature()
{
    float c_temp = 0;
    if (allSensors == nil) {
        /* TC0F is the package/heatsink sensor present on MacBookPro16,1
         * (i7-9750H); TC0D/TCA* exist on older models. TC0C is the
         * classic die sensor on many others. */
        allSensors = [[NSArray alloc] initWithObjects:@"TC0F",@"TC0C",@"TC0D",@"TCAH",@"TC0H",@"TCBH",@"TC0P",nil];
    }

    SMCVal_t val;

    /* Preferred on the 9750H (MacBookPro16,1): per-core sensors
     * TC1C..TC6C. Their average is the CPU package temperature and,
     * unlike the single legacy sensor, is present on this hardware.
     * Sensors reporting the -127 sentinel / out-of-range values are
     * ignored. */
    double coreSum = 0;
    int coreCount = 0;
    for (int core = 1; core <= 9; core++) {
        char key[5];
        snprintf(key, sizeof(key), "TC%dC", core);
        if (SMCReadKey2(key, &val, conn) == kIOReturnSuccess
            && strcmp(val.dataType, DATATYPE_SP78) == 0) {
            double t = ((val.bytes[0] * 256 + val.bytes[1]) >> 2) / 64.0;
            if (t >= 20.0 && t <= 120.0) {
                coreSum += t;
                coreCount++;
            }
        }
    }
    if (coreCount >= 2) {
        return coreSum / coreCount;
    }

    if (currentSensor != nil) {
        SMCReadKey2((char*)[currentSensor UTF8String], &val,conn);
        c_temp= ((val.bytes[0] * 256 + val.bytes[1]) >> 2)/64;
        if (c_temp>0) {
            return c_temp;
        }
    }

    for (NSString *sensor in allSensors) {
        SMCReadKey2((char*)[sensor UTF8String], &val,conn);
        c_temp= ((val.bytes[0] * 256 + val.bytes[1]) >> 2)/64;
        if (c_temp>0) {
            currentSensor = sensor;
            break;
        }
    }


	return c_temp;
}

int SMCGetFanSpeed(char *key)
{
    SMCVal_t val;
    kern_return_t result;
    
    result = SMCReadKey2(key, &val, conn);
    if (result == kIOReturnSuccess) {
        // read succeeded - check returned value
        if (val.dataSize > 0) {
            if (strcmp(val.dataType, DATATYPE_FPE2) == 0) {
                int intValue = (val.bytes[0] * 256 + val.bytes[1]) >> 2;
                return intValue;
            // New Macbooks 2018 uses float values
            } else if (strcmp(val.dataType, DATATYPE_FLOAT) == 0) {
                float floatValue;
                memcpy(&floatValue, val.bytes, sizeof(float));
                return (int) floatValue;
            }
        }
    }
    // read failed
    return 0;
}

@implementation SystemCommands

// New method to run task as root. Authref stored on appdelegate, created once and reused each time this
// method is called
+ (BOOL) runTaskAsAdmin:(NSString *) path withAuthRef:(AuthorizationRef) authRef andArgs:(NSArray *) args {

    FILE *myCommunicationsPipe = NULL;

    int count = (int)[args count];

    char *myArguments[count+1];

    for (int i=0; i<[args count]; i++) {
        myArguments[i] = (char *)[(NSString *)[args objectAtIndex:i] UTF8String];
    }
    myArguments[count] = NULL;

    OSStatus resultStatus = AuthorizationExecuteWithPrivileges (authRef,
                                                   [path UTF8String], kAuthorizationFlagDefaults, myArguments,
                                                   &myCommunicationsPipe);
    if (resultStatus != errAuthorizationSuccess) {
        NSLog(@"runTaskAsAdmin %@ failed to start: %d", path, (int)resultStatus);
        return NO;
    }

    /* Drain the pipe before wait()ing: waiting first deadlocks when the
     * child fills the pipe buffer, and always returning YES made every
     * caller report success for a command that never ran. */
    if (myCommunicationsPipe != NULL) {
        char buf[512];
        while (fread(buf, 1, sizeof(buf), myCommunicationsPipe) > 0) { /* drain */ }
        fclose(myCommunicationsPipe);
    }

    int status = 0;
    while (wait(&status) < 0 && errno == EINTR) { /* retry */ }

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status) == 0;
    }
    return NO;
}


// Deprecated. TODO: To be removed on next version.
+ (BOOL) runProcess:(NSString*)scriptPath
                     withArguments:(NSArray *)arguments
                            output:(NSString **)output
                  errorDescription:(NSString **)errorDescription
                   asAdministrator:(BOOL) isAdministrator{
    
    
    NSString * allArgs = [arguments componentsJoinedByString:@" "];
    NSString * fullScript = [NSString stringWithFormat:@"%@ %@", scriptPath, allArgs];
    
    NSDictionary *errorInfo = [NSDictionary new];
    NSString *script;
    if (isAdministrator) {
        script = [NSString stringWithFormat:@"do shell script \"%@\" with administrator privileges", fullScript];
    } else {
        script = [NSString stringWithFormat:@"do shell script \"%@\"", fullScript];
    }
    NSAppleScript *appleScript = [[NSAppleScript new] initWithSource:script];
    NSAppleEventDescriptor * eventResult = [appleScript executeAndReturnError:&errorInfo];
    
    // Check errorInfo
    if (! eventResult)
    {
        // Describe common errors
        *errorDescription = nil;
        if ([errorInfo valueForKey:NSAppleScriptErrorNumber])
        {
            NSNumber * errorNumber = (NSNumber *)[errorInfo valueForKey:NSAppleScriptErrorNumber];
            if ([errorNumber intValue] == -128)
                *errorDescription = @"The administrator password is required to do this.";
        }
        
        // Set error message from provided message
        if (*errorDescription == nil)
        {
            if ([errorInfo valueForKey:NSAppleScriptErrorMessage])
                *errorDescription =  (NSString *)[errorInfo valueForKey:NSAppleScriptErrorMessage];
        }
        
        return NO;
    }
    else
    {
        // Set output to the AppleScript's output
        *output = [eventResult stringValue];
        
        return YES;
    }
}

+ (BOOL) is32bits {

    /* The old version sniffing matched "10.10".."13" substrings and fell
     * through to an AppleScript `uname -m` on everything else - i.e. on
     * macOS 14/15 (this fork's target, e.g. a 2019 MacBook Pro on
     * Sequoia) whether we picked the 64-bit kext depended on AppleScript
     * succeeding. `uname -m` via NSTask works on every version; on any
     * 64-bit-capable macOS (10.7+) the answer is x86_64/NO. */
    return [SystemCommands is32bitsNewOS];
}

+ (BOOL) isModuleLoaded {
    
    NSMutableArray *arrayTmp = [[NSMutableArray alloc] init];
    [arrayTmp addObject:@"com.rugarciap.DisableTurboBoost"];
    
    CFArrayRef arrayRef = (__bridge CFArrayRef)arrayTmp;
 
    CFDictionaryRef kextsFound = KextManagerCopyLoadedKextInfo(arrayRef, NULL);
    /* CFDictionaryGetCount(NULL) is not safe to call before the check. */
    long count = kextsFound ? (long)CFDictionaryGetCount(kextsFound) : 0;

    if (kextsFound) {
        CFRelease(kextsFound);
    }
    
    arrayTmp = nil;
    
    return count > 0;
    
}


// Gets OSX Version
+ (NSString *) getOSVersion {
    
    NSProcessInfo *pInfo = [NSProcessInfo processInfo];
    NSString *version = [pInfo operatingSystemVersionString];
    return version;
    
}

// Check if is 32 bits or not
+ (BOOL) is32bitsNewOS {
    
    NSPipe *pipe = [NSPipe pipe];
    NSFileHandle *file = pipe.fileHandleForReading;
    
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/sh";
    task.arguments = @[@"-c", @"uname -m"];
    task.standardOutput = pipe;
    
    [task launch];
    
    NSData *data = [file readDataToEndOfFile];
    [file closeFile];
    
    NSString *output = [[NSString alloc] initWithData: data encoding: NSUTF8StringEncoding];
    
    if ([output rangeOfString:@"x86_64"].location != NSNotFound) {
        return NO;
    }
    
    return YES;
    
}


// Check if is 32 bits or not
+ (BOOL) is32bitsOldOS {
    
    NSString * output = nil;
    NSString * processErrorDescription = nil;
    
    // kextstat |grep com.rugarciap.DisableTurboBoost
    
    [self runProcess:@"uname -m"
       withArguments:[NSArray arrayWithObjects:@"", nil]
              output:&output
    errorDescription:&processErrorDescription asAdministrator:NO];
    
    if ([output isEqualToString:@"x86_64"]) {
        return NO;
    }
    
    return YES;
}

// Check if the module is loaded (TBS disabled) or not (TBS Enabled)
+ (BOOL) isModuleLoadedNewOS  {
    
    NSPipe *pipe = [NSPipe pipe];
    NSFileHandle *file = pipe.fileHandleForReading;
    
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/sh";
    task.arguments = @[@"-c", @"kextstat | grep com.rugarciap.DisableTurboBoost"];
    task.standardOutput = pipe;
    
    [task launch];
    
    NSData *data = [file readDataToEndOfFile];
    [file closeFile];
    
    NSString *grepOutput = [[NSString alloc] initWithData: data encoding: NSUTF8StringEncoding];
    
    if ((grepOutput == nil) || ([grepOutput length] == 0)){
        return NO;
    }
    return YES;
}

// Check if the module is loaded (TBS disabled) or not (TBS Enabled)
+ (BOOL) isModuleLoadedOldOS  {
    
    NSString * output = nil;
    NSString * processErrorDescription = nil;
    
    // kextstat |grep com.rugarciap.DisableTurboBoost
    
    [self runProcess:@"kextstat | grep com.rugarciap.DisableTurboBoost"
       withArguments:[NSArray arrayWithObjects:@"", nil]
              output:&output
    errorDescription:&processErrorDescription asAdministrator:NO];
    
    NSLog(@"kextstat output: %@", output);
    
    if (output == nil) {
        return NO;
    } else {
        return YES;
    }
    
}

// Get the module path depending on arch
+ (NSString *) getModulePath:(BOOL) is32bits {

    NSString *kextName = is32bits ? @"DisableTurboBoost.32bits.kext"
                                  : @"DisableTurboBoost.64bits.kext";
    NSFileManager *fileManager = [NSFileManager defaultManager];

    /* Candidate resource folders, in preference order. Every copy of the
     * app (installed, build/, dist/) must resolve to the SAME kext, or a
     * copy launched from build/dist re-pins the helper to its own folder
     * and the installed copy then sees a path mismatch, tries to
     * reinstall the helper (password prompt) mid-toggle and gives up.
     *
     * 1. The path the running helper is pinned to (canonical install).
     * 2. Inside the bundle (self-contained build).
     * 3. Next to the .app (classic layout).
     * 4. /Applications (the layout this Mac has used since the helper
     *    was first installed), so a bare .app dropped in /Applications
     *    keeps working. */
    NSMutableArray *candidates = [NSMutableArray array];

    NSString *installedPath = [HelperClient installedKextPath];
    if (installedPath != nil) {
        [candidates addObject:[installedPath stringByDeletingLastPathComponent]];
    }
    [candidates addObject:[[[NSBundle mainBundle] resourcePath]
                           stringByAppendingPathComponent:@"tbswitcher_resources"]];
    [candidates addObject:[[[[[NSBundle mainBundle] bundlePath]
                             stringByDeletingLastPathComponent]
                            stringByAppendingPathComponent:@"tbswitcher_resources"] copy]];
    [candidates addObject:@"/Applications/tbswitcher_resources"];

    NSString *resourcesDir = nil;
    for (NSString *candidate in candidates) {
        NSString *kextPath = [candidate stringByAppendingPathComponent:kextName];
        if ([fileManager fileExistsAtPath:kextPath]) {
            resourcesDir = candidate;
            break;
        }
        if (resourcesDir == nil && [candidate isEqualToString:[candidates objectAtIndex:0]]) {
            resourcesDir = candidate; /* fallback: first candidate */
        }
    }
    if (resourcesDir == nil) {
        resourcesDir = [candidates objectAtIndex:0];
    }

    return [resourcesDir stringByAppendingPathComponent:kextName];
}

// Path of the kext matching the current architecture
+ (NSString *) modulePath {
    return [self getModulePath:[self is32bits]];
}

+ (BOOL) loadModuleWithAuthRef:(AuthorizationRef) authRef {

    BOOL is32bits = [self is32bits];
    NSString *modulePath = [self getModulePath:is32bits];

    /* Fast path: any responding helper can do the work - LOAD loads the
     * kext the helper is pinned to, which is the same DisableTurboBoost
     * kext this app would load. Reinstalling (the only password prompt)
     * is an upgrade path, never a prerequisite for toggling: the old
     * code demanded version+path to match exactly, and on any mismatch
     * or slow PING it went to install, and when that prompt was
     * cancelled/failed returned NO - the toggle silently did nothing
     * and Turbo Boost stayed in its previous state. */
    BOOL helperResponding = [HelperClient isHelperResponding];
    if (helperResponding && [HelperClient isInstalledAndCurrentForKext:modulePath]) {
        return [HelperClient loadModuleAtPath:modulePath];
    }

    if ([HelperClient hasPayload]) {
        BOOL installed = [HelperClient installWithAuthRef:authRef kextPath:modulePath];
        if (installed && [HelperClient loadModuleAtPath:modulePath]) {
            return YES;
        }
        if (helperResponding) {
            /* Reinstall cancelled/failed: the old helper is still there,
             * use it rather than abandoning the toggle. */
            if ([HelperClient loadModuleAtPath:modulePath]) {
                return YES;
            }
        } else if (!installed) {
            return NO;
        }
    } else if (helperResponding) {
        if ([HelperClient loadModuleAtPath:modulePath]) {
            return YES;
        }
    }

    // Plain build without the helper payload: original behaviour, but
    // only reached when no helper could do the job.
    return [self loadModuleWithPath:modulePath andAuthRef:authRef];
}


+ (BOOL) unLoadModuleWithAuthRef:(AuthorizationRef) authRef {

    BOOL is32bits = [self is32bits];
    NSString *modulePath = [self getModulePath:is32bits];

    /* UNLOAD works by bundle id in the helper and does not depend on the
     * kext path at all, so any responding helper can re-enable Turbo
     * Boost - even an older one, and even if this app copy resolves its
     * kext path differently. Never gate this on a path/version match. */
    if ([HelperClient isHelperResponding]) {
        if ([HelperClient unloadModuleAtPath:modulePath]) {
            return YES;
        }
    }

    if ([HelperClient hasPayload]) {
        if ([HelperClient installWithAuthRef:authRef kextPath:modulePath]) {
            return [HelperClient unloadModuleAtPath:modulePath];
        }
    }

    return [self unloadModuleWithPath:modulePath andAuthRef:authRef];
}

+ (BOOL) loadModuleWithPath:(NSString *) pathToModule andAuthRef:(AuthorizationRef) authRef {

    // sudo chown -R root:wheel %pathToModule; sudo kextutil -v %pathToModule
    // Report the real result (kernel state), not unconditional YES: the
    // toggle UI relies on this to tell the user when switching failed.

    BOOL chownOk = [self runTaskAsAdmin:@"/usr/sbin/chown" withAuthRef:authRef andArgs:[NSArray arrayWithObjects:@"-R", @"root:wheel",[NSString stringWithFormat:@"%@", pathToModule], nil]];
    if (!chownOk) {
        NSLog(@"Error loading module: chown failed for %@", pathToModule);
        return [self isModuleLoaded];
    }

    BOOL loadOk = [self runTaskAsAdmin:@"/usr/bin/kextutil" withAuthRef:authRef andArgs:[NSArray arrayWithObjects:@"-v", [NSString stringWithFormat:@"%@", pathToModule], nil]];
    if (!loadOk) {
        NSLog(@"Error loading module: kextutil failed for %@", pathToModule);
    }
    return [self isModuleLoaded];
}

+ (BOOL) unloadModuleWithPath:(NSString *) pathToModule andAuthRef:(AuthorizationRef) authRef {

    // sudo kextunload -b <bundle id> (path-independent), path as fallback
    BOOL ok = [self runTaskAsAdmin:@"/sbin/kextunload" withAuthRef:authRef andArgs:[NSArray arrayWithObjects:@"-v", @"-b", @"com.rugarciap.DisableTurboBoost", nil]];
    if (!ok || [self isModuleLoaded]) {
        ok = [self runTaskAsAdmin:@"/sbin/kextunload" withAuthRef:authRef andArgs:[NSArray arrayWithObjects:@"-v",[NSString stringWithFormat:@"%@", pathToModule], nil]];
    }
    if (!ok) {
        NSLog(@"Error unloading module: kextunload failed");
    }
    return ![self isModuleLoaded];
}

+ (float) readCurrentCpuTemp {
    if (!SMCEnsureOpen()) {
        return 0;
    }
    return SMCGetTemperature();
}

+ (int) readCurrentFanSpeed {
    if (!SMCEnsureOpen()) {
        return -1;
    }

    /* MacBookPro16,1 has two fans (F0Ac/F1Ac, "flt " on this model);
     * SMCGetFanSpeed already handles both fpe2 and flt. Report the
     * higher of the two rather than fan 0 alone: the second fan is the
     * one that spins up under sustained 9750H load on many units. */
    int fan0 = SMCGetFanSpeed(SMC_KEY_FAN0_RPM_CUR);
    int fan1 = SMCGetFanSpeed(SMC_KEY_FAN1_RPM_CUR);
    int fanSpeed = MAX(fan0, fan1);

    if (fanSpeed < 1) {
        fanSpeed = -1;
    }

    return fanSpeed;
}

// 2.12.0 - Reac CPU Frequency
+ (float) readCurrentCpuFreqWithAuthRef:(AuthorizationRef) authRef {
    
    // Helper available: read the frequency without any dialog.
    // NAN means "helper not there", -1/0 means "helper answered but no value".
    float helperValue = [HelperClient cpuFrequency];
    if (!isnan(helperValue)) {
        return helperValue;
    }

    // sudo powermetrics -n 1 -i 10 | grep "System Average"
    NSArray *args = [NSArray arrayWithObjects:@"-c", @"powermetrics -n 1 -i 10 |grep 'System Average'", nil];
    
    FILE *myCommunicationsPipe = NULL;
    
    int count = (int)[args count];
    
    char *myArguments[count+1];
    
    for (int i=0; i<[args count]; i++) {
        myArguments[i] = (char *)[(NSString *)[args objectAtIndex:i] UTF8String];
    }
    myArguments[count] = NULL;
    
    OSStatus resultStatus = AuthorizationExecuteWithPrivileges (authRef,
                                                   [@"/bin/sh" UTF8String], kAuthorizationFlagDefaults, myArguments,
                                                   &myCommunicationsPipe);
    int status;
    wait(&status);
    
    if (resultStatus != errAuthorizationSuccess) {
        NSLog(@"Error: %d", resultStatus);
        return -1.0f;
        
    } else {
        
        NSFileHandle *fHandle = [[NSFileHandle alloc] initWithFileDescriptor:fileno(myCommunicationsPipe)];
        
        NSData *data = [fHandle readDataToEndOfFile];
        
        [fHandle closeFile];
        
        NSString *dataAsStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];

        NSRange startRange = [dataAsStr rangeOfString:@"("];
        NSRange endRange = [dataAsStr rangeOfString:@")"];
        
        if (startRange.location != NSNotFound && endRange.location != NSNotFound) {
            
            NSRange finalRange = NSMakeRange(startRange.location+1, endRange.location - startRange.location - 1);
            
            NSString *substr = [dataAsStr substringWithRange:finalRange];

            NSString *finalValueStr = [substr componentsSeparatedByString:@" "][0];
            
            return [finalValueStr floatValue] / 1000.0f;
        }
        return 0.0f;
    }
    
}

// Get base frequency as GHz
+ (float) getBaseFreq {
    
    NSPipe *pipe = [NSPipe pipe];
    NSFileHandle *file = pipe.fileHandleForReading;
    
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/sh";
    task.arguments = @[@"-c", @"sysctl hw.cpufrequency"];
    task.standardOutput = pipe;
    
    [task launch];
    
    NSData *data = [file readDataToEndOfFile];
    [file closeFile];
    
    NSString *output = [[NSString alloc] initWithData: data encoding: NSUTF8StringEncoding];
    
    if ([output rangeOfString:@"hw.cpufrequency:"].location != NSNotFound) {
        NSString *freqHzAsString = [[output componentsSeparatedByString:@": "] objectAtIndex:1];
        float freqGHz = [freqHzAsString floatValue] / 1000000000.0f;
        return freqGHz;
    }
    
    return 0.0f;
}



@end
