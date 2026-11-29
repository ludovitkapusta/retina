// Private CADisplay API, macOS 27. Independently implemented connection-mode switch.
// Build: xcrun clang -Wall -Wextra -fobjc-arc -fmodules -framework Foundation -framework QuartzCore -framework CoreGraphics ~/dev/retina/retina-ca-refresh.m -o ~/dev/retina/retina-ca-refresh
// list DISPLAY | try144 DISPLAY | set144 DISPLAY | set95 DISPLAY
// try-hdr144 DISPLAY | set-hdr144 DISPLAY | set-sdr144 DISPLAY
// status DISPLAY | status-target VENDOR MODEL SERIAL: read-only JSON probe
// try-hdr144-12 DISPLAY: compare a12-bit HDR connection without saving
// try144 restores the original physical mode using a separate process after 15s.
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <spawn.h>
#import <unistd.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <sys/file.h>
#import <sys/wait.h>
extern char **environ;
static id obj(id x,NSString *s){return ((id(*)(id,SEL))objc_msgSend)(x,NSSelectorFromString(s));}
static uint64_t val(id x,NSString *s){return ((uint64_t(*)(id,SEL))objc_msgSend)(x,NSSelectorFromString(s));}
static double dbl(id x,NSString *s){return ((double(*)(id,SEL))objc_msgSend)(x,NSSelectorFromString(s));}
static BOOL flag(id x,NSString *s){return ((BOOL(*)(id,SEL))objc_msgSend)(x,NSSelectorFromString(s));}
static void setMode(id display,id mode){((void(*)(id,SEL,id))objc_msgSend)(display,NSSelectorFromString(@"setCurrentMode:"),mode);}
static void report(id m){printf("physical=%llux%llu %.5f Hz %llu-bit HDR=%s VRR=%d id=%llu\n",(unsigned long long)val(m,@"width"),(unsigned long long)val(m,@"height"),dbl(m,@"refreshRate"),(unsigned long long)val(m,@"bitDepth"),[[obj(m,@"hdrMode") description] UTF8String],flag(m,@"isVRR"),(unsigned long long)val(m,@"internalRepresentation"));fflush(stdout);}
static CGError configureCG(CGDirectDisplayID display,CGDisplayModeRef mode){
 CGDisplayConfigRef c=NULL;CGError e=CGBeginDisplayConfiguration(&c);if(e)return e;
 e=CGConfigureDisplayWithDisplayMode(c,display,mode,NULL);if(e){CGCancelDisplayConfiguration(c);return e;}
 return CGCompleteDisplayConfiguration(c,kCGConfigureForSession);
}

static NSArray *desktopModes(CGDirectDisplayID displayID) {
    NSDictionary *options = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    return CFBridgingRelease(CGDisplayCopyAllDisplayModes(displayID, (__bridge CFDictionaryRef)options)) ?: @[];
}

static NSDictionary *desktopDescription(CGDisplayModeRef mode) {
    if (!mode) return @{};
    return @{@"width": @(CGDisplayModeGetWidth(mode)), @"height": @(CGDisplayModeGetHeight(mode)),
             @"pixelWidth": @(CGDisplayModeGetPixelWidth(mode)), @"pixelHeight": @(CGDisplayModeGetPixelHeight(mode))};
}

static NSDictionary *outputDescription(id mode) {
    if (!mode) return @{};
    return @{@"physicalWidth": @(val(mode, @"width")), @"physicalHeight": @(val(mode, @"height")),
             @"refreshRate": @(dbl(mode, @"refreshRate")), @"bitDepth": @(val(mode, @"bitDepth")),
             @"hdrMode": obj(mode, @"hdrMode") ?: @"unknown", @"colorMode": obj(mode, @"colorMode") ?: @"unknown",
             @"variableRefresh": @(flag(mode, @"isVRR"))};
}

static BOOL supportedOutput(id mode) {
    if (!mode || flag(mode, @"isVirtual")) return NO;
    double rate = dbl(mode, @"refreshRate");
    if (!isfinite(rate) || rate <= 0) return NO;
    NSString *hdr = obj(mode, @"hdrMode"), *color = obj(mode, @"colorMode");
    uint64_t depth = val(mode, @"bitDepth");
    return [color isKindOfClass:NSString.class] && color.length > 0
        && (([hdr isEqual:@"HDR10"] && depth >= 10) || ([hdr isEqual:@"SDR"] && depth > 0));
}

static BOOL sameOutput(NSDictionary *actual, NSDictionary *requested) {
    for (NSString *key in @[@"physicalWidth", @"physicalHeight", @"bitDepth", @"hdrMode", @"colorMode"]) {
        if (![actual[key] isEqual:requested[key]]) return NO;
    }
    // Profiles saved before VRR support specified a fixed-rate mode.
    return [actual[@"variableRefresh"] isEqual:(requested[@"variableRefresh"] ?: @NO)]
        && [requested[@"refreshRate"] isKindOfClass:NSNumber.class]
        && fabs([actual[@"refreshRate"] doubleValue] - [requested[@"refreshRate"] doubleValue]) < 0.005;
}

static id matchingOutput(id display, NSDictionary *requested) {
    for (id mode in obj(display, @"availableModes")) {
        if (supportedOutput(mode) && sameOutput(outputDescription(mode), requested)) return mode;
    }
    return nil;
}

static int printCatalog(CGDirectDisplayID displayID, id display) {
    NSMutableArray *desktops = [NSMutableArray array], *outputs = [NSMutableArray array];
    for (id item in desktopModes(displayID)) {
        CGDisplayModeRef mode = (__bridge CGDisplayModeRef)item;
        if (CGDisplayModeIsUsableForDesktopGUI(mode)) [desktops addObject:desktopDescription(mode)];
    }
    CGDisplayModeRef currentDesktop = CGDisplayCopyDisplayMode(displayID);
    if (!currentDesktop) return 1;
    NSDictionary *current = desktopDescription(currentDesktop);
    CGDisplayModeRelease(currentDesktop);
    [desktops addObject:current];
    id currentOutput = obj(display, @"currentMode");
    for (id mode in obj(display, @"availableModes")) {
        if (supportedOutput(mode)) [outputs addObject:outputDescription(mode)];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:
        @{@"currentDesktop": current, @"currentOutput": outputDescription(currentOutput),
          @"desktops": desktops, @"outputs": outputs} options:0 error:NULL];
    if (!json) return 1;
    fwrite(json.bytes, 1, json.length, stdout);
    return 0;
}

static BOOL displayMatches(CGDirectDisplayID displayID, const uint32_t identity[3]) {
    return CGDisplayIsOnline(displayID) && !CGDisplayIsBuiltin(displayID)
        && CGDisplayVendorNumber(displayID) == identity[0] && CGDisplayModelNumber(displayID) == identity[1]
        && CGDisplaySerialNumber(displayID) == identity[2];
}

static id findCADisplay(CGDirectDisplayID displayID) {
    Class cls = NSClassFromString(@"CADisplay");
    if (![cls respondsToSelector:NSSelectorFromString(@"displays")]) return nil;
    for (id display in obj(cls, @"displays")) {
        if (val(display, @"displayId") == displayID
            && [display respondsToSelector:NSSelectorFromString(@"setCurrentMode:")]) return display;
    }
    return nil;
}

static void *skyLight(void) {
    return dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
}

static BOOL rollbackReady(NSString *token) {
    return [[NSString stringWithContentsOfFile:token encoding:NSUTF8StringEncoding error:NULL] isEqual:@"ready"];
}

typedef enum { PreviewFailed, PreviewRestore, PreviewKeep } PreviewDecision;

static PreviewDecision waitForPreviewDecision(NSString *directory, NSString *token, double deadline) {
    if (NSProcessInfo.processInfo.systemUptime >= deadline) return PreviewFailed;
    NSString *notice = [directory stringByAppendingPathComponent:@"deadline"];
    NSString *choice = [directory stringByAppendingPathComponent:@"decision"];
    if (![[NSString stringWithFormat:@"%.6f", deadline] writeToFile:notice atomically:YES encoding:NSUTF8StringEncoding error:NULL])
        return PreviewFailed;
    while (NSProcessInfo.processInfo.systemUptime < deadline && rollbackReady(token)) {
        NSString *decision = [NSString stringWithContentsOfFile:choice encoding:NSUTF8StringEncoding error:NULL];
        if (decision) return [decision isEqual:@"keep"] ? PreviewKeep : PreviewRestore;
        usleep(50000);
    }
    return PreviewRestore;
}

static int spawnProfileRollback(pid_t *child, const char *executable, char *const arguments[]) {
    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (error) return error;
    // A terminal interrupt must leave the rollback process running.
    error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP);
    if (!error) error = posix_spawnattr_setpgroup(&attributes, 0);
    if (!error) error = posix_spawn(child, executable, NULL, &attributes, arguments, environ);
    posix_spawnattr_destroy(&attributes);
    return error;
}

static BOOL restoreProfile(CGDirectDisplayID displayID, uint64_t physicalID,
                           int32_t desktopID, BOOL hdr, const uint32_t identity[3]) {
    if (!displayMatches(displayID, identity) || !CGDisplayIsActive(displayID) || CGDisplayIsInMirrorSet(displayID)) return NO;
    void *sky = skyLight();
    bool (*getHDR)(uint32_t) = sky ? dlsym(sky, "SLSDisplayIsHDRModeEnabled") : NULL;
    void (*setHDR)(uint32_t, bool) = sky ? dlsym(sky, "SLSDisplaySetHDRModeEnabled") : NULL;
    if (!getHDR || !setHDR) return NO;
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(displayID);
    BOOL desktopOK = current && CGDisplayModeGetIODisplayModeID(current) == desktopID;
    if (current) CGDisplayModeRelease(current);
    if (!desktopOK) {
        for (id item in desktopModes(displayID)) {
            CGDisplayModeRef mode = (__bridge CGDisplayModeRef)item;
            if (CGDisplayModeGetIODisplayModeID(mode) == desktopID) {
                desktopOK = configureCG(displayID, mode) == kCGErrorSuccess;
                break;
            }
        }
    }
    if (getHDR(displayID) != hdr) { setHDR(displayID, hdr); sleep(1); }
    id display = findCADisplay(displayID);
    if (val(obj(display, @"currentMode"), @"internalRepresentation") != physicalID) {
        for (id mode in obj(display, @"availableModes")) {
            if (val(mode, @"internalRepresentation") == physicalID) {
                setMode(display, mode);
                sleep(1);
                break;
            }
        }
    }
    current = CGDisplayCopyDisplayMode(displayID);
    id restoredOutput = obj(findCADisplay(displayID), @"currentMode");
    BOOL restored = desktopOK && current && CGDisplayModeGetIODisplayModeID(current) == desktopID
        && restoredOutput && val(restoredOutput, @"internalRepresentation") == physicalID && getHDR(displayID) == hdr;
    if (current) CGDisplayModeRelease(current);
    return restored;
}

static BOOL profileIsActive(CGDirectDisplayID displayID, const uint32_t identity[3],
                            NSDictionary *desktop, NSDictionary *output, bool (*getHDR)(uint32_t)) {
    if (!displayMatches(displayID, identity) || !CGDisplayIsActive(displayID) || CGDisplayIsInMirrorSet(displayID))
        return NO;
    CGDisplayModeRef actualDesktop = CGDisplayCopyDisplayMode(displayID);
    NSDictionary *actualSize = desktopDescription(actualDesktop);
    if (actualDesktop) CGDisplayModeRelease(actualDesktop);
    id actualOutput = obj(findCADisplay(displayID), @"currentMode");
    return [actualSize isEqual:desktop] && supportedOutput(actualOutput)
        && getHDR(displayID) == [output[@"hdrMode"] isEqual:@"HDR10"]
        && sameOutput(outputDescription(actualOutput), output);
}

static int applyProfile(const char *executable, CGDirectDisplayID displayID, id display,
                        NSDictionary *profile, const uint32_t identity[3], BOOL preview,
                        NSString *decisionDirectory) {
    if (![profile isKindOfClass:NSDictionary.class]) return 1;
    NSDictionary *desktop = profile[@"desktop"], *output = profile[@"output"];
    if (![desktop isKindOfClass:NSDictionary.class] || ![output isKindOfClass:NSDictionary.class]) return 1;
    void *sky = skyLight();
    bool (*getHDR)(uint32_t) = sky ? dlsym(sky, "SLSDisplayIsHDRModeEnabled") : NULL;
    void (*setHDR)(uint32_t, bool) = sky ? dlsym(sky, "SLSDisplaySetHDRModeEnabled") : NULL;
    if (!getHDR || !setHDR) return 1;

    // The rollback process inherits this lock, so a second apply cannot race recovery.
    NSString *lockPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"retina-profile-%u-%u-%u.lock", identity[0], identity[1], identity[2]]];
    int lock = open(lockPath.fileSystemRepresentation, O_CREAT | O_NOFOLLOW | O_RDWR, 0600);
    if (lock < 0) return 1;
    if (flock(lock, LOCK_EX | LOCK_NB)) { close(lock); fprintf(stderr, "A profile change is in progress\n"); return 1; }

    CGDisplayModeRef originalDesktop = CGDisplayCopyDisplayMode(displayID);
    id originalOutput = obj(display, @"currentMode");
    if (!originalDesktop || !originalOutput) {
        if (originalDesktop) CGDisplayModeRelease(originalDesktop);
        close(lock);
        return 1;
    }
    NSDictionary *originalSize = desktopDescription(originalDesktop);
    int32_t originalDesktopID = CGDisplayModeGetIODisplayModeID(originalDesktop);
    CGDisplayModeRelease(originalDesktop);
    BOOL originalHDR = getHDR(displayID), wantHDR = [output[@"hdrMode"] isEqual:@"HDR10"];
    NSDictionary *originalSignal = outputDescription(originalOutput);
    if ([originalSize isEqual:desktop] && originalHDR == wantHDR
        && supportedOutput(originalOutput) && sameOutput(originalSignal, output)) {
        close(lock);
        puts("Already using the saved mode");
        return 0;
    }
    id target = matchingOutput(display, output);
    if (!target) { close(lock); fprintf(stderr, "The saved output mode is unavailable\n"); return 1; }

    // A matching 60 Hz desktop mode is the known HDR preparation path. Otherwise use
    // the closest advertised base mode, then verify the actual link after switching.
    BOOL changeDesktop = ![originalSize isEqual:desktop];
    BOOL changeSignal = ![originalSignal[@"physicalWidth"] isEqual:output[@"physicalWidth"]]
        || ![originalSignal[@"physicalHeight"] isEqual:output[@"physicalHeight"]];
    BOOL prepareHDR = wantHDR && (!originalHDR || changeDesktop);
    NSArray *availableDesktopModes = desktopModes(displayID);
    CGDisplayModeRef base = NULL;
    double nominalRate = prepareHDR ? 60.0 : [output[@"refreshRate"] doubleValue];
    double best = INFINITY;
    if (changeDesktop || prepareHDR || changeSignal) {
        for (id item in availableDesktopModes) {
            CGDisplayModeRef mode = (__bridge CGDisplayModeRef)item;
            if (!CGDisplayModeIsUsableForDesktopGUI(mode) || ![desktopDescription(mode) isEqual:desktop]) continue;
            double rate = CGDisplayModeGetRefreshRate(mode);
            double distance = rate > 0 ? fabs(rate - nominalRate) : DBL_MAX;
            if (!base || distance < best) { base = mode; best = distance; }
        }
        if (!base && changeDesktop) { close(lock); fprintf(stderr, "The saved desktop size is unavailable\n"); return 1; }
    }

    NSString *token = [@"/tmp/retina-ca-" stringByAppendingString:NSUUID.UUID.UUIDString];
    NSString *displayArg = [NSString stringWithFormat:@"%u", displayID];
    NSString *physicalArg = [NSString stringWithFormat:@"%llu", (unsigned long long)val(originalOutput, @"internalRepresentation")];
    NSString *desktopArg = [NSString stringWithFormat:@"%d", originalDesktopID];
    NSString *vendor = [NSString stringWithFormat:@"%u", identity[0]];
    NSString *model = [NSString stringWithFormat:@"%u", identity[1]];
    NSString *serial = [NSString stringWithFormat:@"%u", identity[2]];
    char *rollback[] = {(char *)executable, "restore-profile", (char *)displayArg.UTF8String,
        (char *)physicalArg.UTF8String, (char *)desktopArg.UTF8String, (char *)token.UTF8String,
        originalHDR ? "1" : "0", (char *)vendor.UTF8String, (char *)model.UTF8String, (char *)serial.UTF8String,
        decisionDirectory ? "30" : "15", NULL};
    pid_t child = 0;
    double watchdogDeadline = NSProcessInfo.processInfo.systemUptime + 30;
    if (spawnProfileRollback(&child, executable, rollback)) {
        close(lock);
        fprintf(stderr, "Could not start the rollback process\n");
        return 1;
    }
    for (int i = 0; i < 30 && !rollbackReady(token); i++) usleep(100000);
    if (!rollbackReady(token)) {
        kill(child, SIGTERM);
        waitpid(child, NULL, 0);
        close(lock);
        fprintf(stderr, "Rollback process was not ready\n");
        return 1;
    }

    NSString *decisionPath = [decisionDirectory stringByAppendingPathComponent:@"decision"];
    BOOL cancelled = decisionPath && [[NSFileManager defaultManager] fileExistsAtPath:decisionPath];
    BOOL ready = !cancelled && (!base || configureCG(displayID, base) == kCGErrorSuccess);
    ready = ready && rollbackReady(token) && displayMatches(displayID, identity);
    if (ready && getHDR(displayID) != wantHDR) { setHDR(displayID, wantHDR); sleep(1); }
    display = ready ? findCADisplay(displayID) : nil;
    target = matchingOutput(display, output);
    BOOL switched = target && rollbackReady(token) && displayMatches(displayID, identity);
    if (switched) { setMode(display, target); sleep(2); }
    BOOL success = switched && profileIsActive(displayID, identity, desktop, output, getHDR) && rollbackReady(token);
    BOOL kept = NO;
    if (success && decisionDirectory) {
        double deadline = fmin(NSProcessInfo.processInfo.systemUptime + 15, watchdogDeadline - 1);
        PreviewDecision decision = waitForPreviewDecision(decisionDirectory, token, deadline);
        success = decision != PreviewFailed;
        if (decision == PreviewKeep && profileIsActive(displayID, identity, desktop, output, getHDR)
            && NSProcessInfo.processInfo.systemUptime < deadline && rollbackReady(token))
            kept = [@"keep" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        if (!kept && rollbackReady(token))
            [@"rollback" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } else if (success && !preview) {
        success = [@"keep" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
    if (!success && rollbackReady(token))
        [@"rollback" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    int childStatus = 0;
    pid_t waited;
    do { waited = waitpid(child, &childStatus, 0); } while (waited < 0 && errno == EINTR);
    close(lock);
    BOOL childOK = waited == child && WIFEXITED(childStatus) && WEXITSTATUS(childStatus) == 0;
    if (childOK && (success || cancelled)) {
        if (decisionDirectory) puts(kept ? "kept" : "restored");
        else puts(preview ? "Preview mode verified; previous mode restored." : "Saved mode verified");
        return 0;
    }
    fprintf(stderr, "Could not confirm the saved mode. %s\n",
        childOK && !success ? "Previous mode restored." : "Check the display settings.");
    return 1;
}
int main(int argc,const char **argv){@autoreleasepool{
 if(argc<3){fprintf(stderr,"Usage: retina-ca-refresh status|list|profile-modes|try144|set144|set95|try-hdr144|set-hdr144|set-sdr144 DISPLAY_ID\n       retina-ca-refresh status-target VENDOR MODEL SERIAL\n       retina-ca-refresh set-profile|try-profile VENDOR MODEL SERIAL MODE_JSON\n");return 1;}
 BOOL statusTarget=!strcmp(argv[1],"status-target");
 BOOL confirm=!strcmp(argv[1],"confirm-profile");
 BOOL preview=!strcmp(argv[1],"try-profile");
 BOOL catalog=!strcmp(argv[1],"profile-modes"), profile=confirm||preview||!strcmp(argv[1],"set-profile");
 BOOL profileRestore=!strcmp(argv[1],"restore-profile");
 BOOL statusOnly=!strcmp(argv[1],"status")||statusTarget;
 BOOL listing=!strcmp(argv[1],"list"),trial=(!strcmp(argv[1],"try144")||!strcmp(argv[1],"try-hdr144")||!strcmp(argv[1],"try-hdr144-12")),setting=(!strcmp(argv[1],"set144")||!strcmp(argv[1],"set95")||!strcmp(argv[1],"set-hdr144")||!strcmp(argv[1],"set-sdr144")),restore=!strcmp(argv[1],"restore");
 if(!statusOnly&&!listing&&!trial&&!setting&&!restore&&!catalog&&!profile&&!profileRestore)return 1;
 int required=profileRestore?11:(confirm?7:(restore||profile?6:(statusTarget?5:3)));
 if(argc!=required)return 1;
 char *end=NULL;unsigned long n=strtoul(argv[2],&end,10);if(!end||*end||n==0||n>UINT32_MAX)return 1;
 uint32_t displayID=(uint32_t)n;
 uint32_t identity[3]={0};
 if(statusTarget||profile||profileRestore){
  int first=profileRestore?7:2;
  for(int i=0;i<3;i++){
   const char *argument=argv[first+i];
   unsigned long value=strtoul(argument,&end,10);
   if(end==argument||*end||value>UINT32_MAX)return 1;
   identity[i]=(uint32_t)value;
  }
  if(!identity[2])return 1;
 }
 if(statusTarget||profile){
  uint32_t count=0;if(CGGetOnlineDisplayList(0,NULL,&count)!=kCGErrorSuccess)return 1;
  NSMutableData *storage=[NSMutableData dataWithLength:count*sizeof(CGDirectDisplayID)];CGDirectDisplayID *ids=storage.mutableBytes;
  if(CGGetOnlineDisplayList(count,ids,&count)!=kCGErrorSuccess)return 1;
  unsigned matches=0;
  for(uint32_t i=0;i<count;i++)if(displayMatches(ids[i],identity)){displayID=ids[i];matches++;}
  if(matches!=1)return 1;
 }
 if(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=27||!CGDisplayIsOnline(displayID)||CGDisplayIsBuiltin(displayID))return 1;
 // Read-only probes must report readiness, even during a mirror/activation transition.
 if(!statusOnly&&(CGDisplayIsInMirrorSet(displayID)||!CGDisplayIsActive(displayID)))return 1;
 id display=findCADisplay(displayID);
 if(!display)return 1;
 if(catalog) return printCatalog(displayID, display);
 if(profile){
  NSData *data=[@(argv[5]) dataUsingEncoding:NSUTF8StringEncoding];
  NSString *decisionDirectory=confirm?@(argv[6]):nil;
  if(confirm){
   BOOL directory=NO;
   if(![[NSFileManager defaultManager] fileExistsAtPath:decisionDirectory isDirectory:&directory]||!directory)return 1;
  }
  return applyProfile(argv[0], displayID, display, [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL],
                      identity, preview, decisionDirectory);
 }
 if(profileRestore){
  uint64_t physical=strtoull(argv[3],&end,10);if(end==argv[3]||*end)return 1;
  long desktop=strtol(argv[4],&end,10);if(end==argv[4]||*end||desktop<INT32_MIN||desktop>INT32_MAX)return 1;
  NSString *token=@(argv[5]);
  if(![token hasPrefix:@"/tmp/retina-ca-"]||(strcmp(argv[6],"1")&&strcmp(argv[6],"0")))return 1;
  if(strcmp(argv[10],"15")&&strcmp(argv[10],"30"))return 1;
  int waitTicks=atoi(argv[10])*10;
  if(!displayMatches(displayID,identity)||![@"ready" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL])return 1;
  BOOL keep=NO;
  for(int i=0;i<waitTicks;i++){
   usleep(100000);
   NSString *state=[NSString stringWithContentsOfFile:token encoding:NSUTF8StringEncoding error:NULL];
   if([state isEqual:@"keep"]){keep=YES;break;}
   if([state isEqual:@"rollback"])break;
  }
  BOOL ok=keep||restoreProfile(displayID,physical,(int32_t)desktop,!strcmp(argv[6],"1"),identity);
  [[NSFileManager defaultManager] removeItemAtPath:token error:NULL];
  return ok?0:1;
 }
 id original=obj(display,@"currentMode");NSArray *modes=obj(display,@"availableModes");
 if(statusOnly){
  void *sky=skyLight();
  bool (*isHDR)(uint32_t)=sky?(bool(*)(uint32_t))dlsym(sky,"SLSDisplayIsHDRModeEnabled"):NULL;
  if(!isHDR||!original)return 1;
  CGDisplayModeRef cg=CGDisplayCopyDisplayMode(displayID);if(!cg)return 1;
  NSMutableDictionary *info=[@{@"active":@((BOOL)(CGDisplayIsActive(displayID)!=0)),
   @"mirrored":@((BOOL)(CGDisplayIsInMirrorSet(displayID)!=0)),@"connectionSeed":@(val(display,@"connectionSeed")),
   @"displayID":@(displayID),@"framebufferHDR":@(isHDR(displayID))} mutableCopy];
  [info addEntriesFromDictionary:desktopDescription(cg)];
  [info addEntriesFromDictionary:outputDescription(original)];
  NSData *json=[NSJSONSerialization dataWithJSONObject:info options:NSJSONWritingSortedKeys error:NULL];
  if(!json){CGDisplayModeRelease(cg);return 1;}fwrite(json.bytes,1,json.length,stdout);fputc('\n',stdout);CGDisplayModeRelease(cg);return 0;
 }
 if(listing){printf("CURRENT ");report(original);for(id m in modes)if(val(m,@"width")==val(original,@"width")&&val(m,@"height")==val(original,@"height"))report(m);return 0;}
 if(restore){
  uint64_t saved=strtoull(argv[3],&end,10);if(!end||*end)return 1;
  int32_t savedCG=(int32_t)strtol(argv[4],&end,10);if(!end||*end)return 1;
  NSString *token=@(argv[5]);if(![token hasPrefix:@"/tmp/retina-ca-"])return 1;
  id mode=nil;for(id m in modes)if(val(m,@"internalRepresentation")==saved)mode=m;
  if(!mode)return 1;
  [@"ready" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
  for(int i=0;i<150;i++){
   usleep(100000);
   NSString *state=[NSString stringWithContentsOfFile:token encoding:NSUTF8StringEncoding error:NULL];
   if([state isEqualToString:@"keep"]){[[NSFileManager defaultManager] removeItemAtPath:token error:NULL];return 0;}
  }
  CGDisplayModeRef now=CGDisplayCopyDisplayMode(displayID);
  if(!now||CGDisplayModeGetIODisplayModeID(now)!=savedCG){
   NSDictionary *opt=@{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes:@YES};
   CFArrayRef all=CGDisplayCopyAllDisplayModes(displayID,(__bridge CFDictionaryRef)opt);
   for(id item in (__bridge NSArray *)all){CGDisplayModeRef m=(__bridge CGDisplayModeRef)item;if(CGDisplayModeGetIODisplayModeID(m)==savedCG){configureCG(displayID,m);break;}}
   if(all)CFRelease(all);
  }
  if(now)CGDisplayModeRelease(now);
  setMode(display,mode);sleep(1);
  BOOL ok=val(obj(display,@"currentMode"),@"internalRepresentation")==saved;
  [(ok?@"restored":@"restore-failed") writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
  return ok?0:1;
 }
 // Ordinary refresh switches preserve format. Explicit HDR/SDR commands select
 // a real RGB full-range mode (HDR10 at12bit, SDR at8bit). No invented mode IDs.
 BOOL requestHDR=(!strcmp(argv[1],"try-hdr144")||!strcmp(argv[1],"set-hdr144")||!strcmp(argv[1],"try-hdr144-12"));
 uint64_t hdrDepth=12; // Match normal macOS HDR output; 10-bit selection changed wire colorimetry.
 BOOL requestSDR=!strcmp(argv[1],"set-sdr144");
 double requested=!strcmp(argv[1],"set95")?95:144;
 id target=nil;
 for(id mode in modes){
  if(flag(mode,@"isVirtual")||flag(mode,@"isVRR")||val(mode,@"width")!=val(original,@"width")||val(mode,@"height")!=val(original,@"height"))continue;
  if(requestHDR){
   if(val(mode,@"bitDepth")!=hdrDepth||![obj(mode,@"hdrMode") isEqual:@"HDR10"]||![obj(mode,@"colorMode") isEqual:@"HDR10_RGBFullRange"])continue;
  }else if(requestSDR){
   if(val(mode,@"bitDepth")!=8||![obj(mode,@"hdrMode") isEqual:@"SDR"]||![obj(mode,@"colorMode") isEqual:@"RGBFullRange"])continue;
  }else if(val(mode,@"bitDepth")!=val(original,@"bitDepth")||![obj(mode,@"hdrMode") isEqual:obj(original,@"hdrMode")]||![obj(mode,@"colorMode") isEqual:obj(original,@"colorMode")])continue;
  if(fabs(dbl(mode,@"refreshRate")-requested)<0.2){target=mode;break;}
 }
 if(!target){fprintf(stderr,"No matching advertised physical mode; nothing changed\n");return 1;}
 printf("BEFORE ");report(original);printf("TARGET ");report(target);
 if(!requestHDR&&val(original,@"internalRepresentation")==val(target,@"internalRepresentation")){printf("Already active\n");return 0;}
 NSString *token=nil;
 if(trial||setting){
  token=[@"/tmp/retina-ca-" stringByAppendingString:NSUUID.UUID.UUIDString];
  NSString *old=[NSString stringWithFormat:@"%llu",(unsigned long long)val(original,@"internalRepresentation")];
  CGDisplayModeRef captured=CGDisplayCopyDisplayMode(displayID);if(!captured)return 1;
  NSString *oldCG=[NSString stringWithFormat:@"%d",CGDisplayModeGetIODisplayModeID(captured)];CGDisplayModeRelease(captured);
  char *childArgs[]={(char *)argv[0],"restore",(char *)argv[2],(char *)old.UTF8String,(char *)oldCG.UTF8String,(char *)token.UTF8String,NULL};pid_t child=0;
  if(posix_spawn(&child,argv[0],NULL,NULL,childArgs,environ)){fprintf(stderr,"Cannot start rollback process\n");return 1;}
  for(int i=0;i<30&&![[NSFileManager defaultManager] fileExistsAtPath:token];i++)usleep(100000);
  if(![[NSFileManager defaultManager] fileExistsAtPath:token]){fprintf(stderr,"Rollback not ready; nothing changed\n");return 1;}
 }
 CGDisplayModeRef before=CGDisplayCopyDisplayMode(displayID);
 if(requestHDR){
  void *sky=dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",RTLD_LAZY);
  bool (*isHDR)(uint32_t)=sky?(bool(*)(uint32_t))dlsym(sky,"SLSDisplayIsHDRModeEnabled"):NULL;
  void (*setHDR)(uint32_t,bool)=sky?(void(*)(uint32_t,bool))dlsym(sky,"SLSDisplaySetHDRModeEnabled"):NULL;
  if(!isHDR||!setHDR){fprintf(stderr,"HDR API missing; leaving rollback active\n");return 1;}
  if(!isHDR(displayID)){
   NSDictionary *opt=@{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes:@YES};
   CFArrayRef all=CGDisplayCopyAllDisplayModes(displayID,(__bridge CFDictionaryRef)opt);
   CGDisplayModeRef base=NULL;
   for(id item in (__bridge NSArray *)all){CGDisplayModeRef m=(__bridge CGDisplayModeRef)item;
    if(before&&CGDisplayModeGetWidth(m)==CGDisplayModeGetWidth(before)&&CGDisplayModeGetHeight(m)==CGDisplayModeGetHeight(before)&&CGDisplayModeGetPixelWidth(m)==CGDisplayModeGetPixelWidth(before)&&CGDisplayModeGetPixelHeight(m)==CGDisplayModeGetPixelHeight(before)&&fabs(CGDisplayModeGetRefreshRate(m)-60)<0.2){base=m;break;}
   }
   if(!base||configureCG(displayID,base)){if(all)CFRelease(all);fprintf(stderr,"No matching HDR preparation mode; rollback active\n");return 1;}
   if(all)CFRelease(all);
   setHDR(displayID,true);sleep(1);
   printf("HDR framebuffer preparation enabled=%s\n",isHDR(displayID)?"YES":"NO");fflush(stdout);
   if(!isHDR(displayID)){fprintf(stderr,"HDR preparation failed; rollback active\n");return 1;}
  }
 }
 setMode(display,target);sleep(2);
 id actual=obj(display,@"currentMode");printf("AFTER ");report(actual);
 CGDisplayModeRef after=CGDisplayCopyDisplayMode(displayID);
 BOOL same=before&&after&&CGDisplayModeGetWidth(before)==CGDisplayModeGetWidth(after)&&CGDisplayModeGetHeight(before)==CGDisplayModeGetHeight(after)&&CGDisplayModeGetPixelWidth(before)==CGDisplayModeGetPixelWidth(after)&&CGDisplayModeGetPixelHeight(before)==CGDisplayModeGetPixelHeight(after);
 BOOL ok=same&&val(actual,@"internalRepresentation")==val(target,@"internalRepresentation");
 if(requestHDR){
  void *sky=dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",RTLD_LAZY);
  bool (*isHDR)(uint32_t)=sky?(bool(*)(uint32_t))dlsym(sky,"SLSDisplayIsHDRModeEnabled"):NULL;
  BOOL confirmed=isHDR&&isHDR(displayID);printf("Framebuffer HDR confirmed=%s\n",confirmed?"YES":"NO");ok=ok&&confirmed;
 }
 if(after)printf("Desktop=%zux%zu backing=%zux%zu nominalHz=%.3f unchanged=%s\n",CGDisplayModeGetWidth(after),CGDisplayModeGetHeight(after),CGDisplayModeGetPixelWidth(after),CGDisplayModeGetPixelHeight(after),CGDisplayModeGetRefreshRate(after),same?"YES":"NO");
 fflush(stdout);if(before)CGDisplayModeRelease(before);if(after)CGDisplayModeRelease(after);
 if(!ok)setMode(display,original);
 if(trial){NSString *status=nil;for(int i=0;i<200;i++){status=[NSString stringWithContentsOfFile:token encoding:NSUTF8StringEncoding error:NULL];if(![status isEqualToString:@"ready"])break;usleep(100000);}printf("Rollback=%s\n",status.UTF8String?:"unknown");if([status isEqualToString:@"restored"])[[NSFileManager defaultManager] removeItemAtPath:token error:NULL];else ok=NO;}
 else if(ok){
  [@"keep" writeToFile:token atomically:YES encoding:NSUTF8StringEncoding error:NULL];
  printf("%.5f Hz remains active until another mode change. Original physical rate %.5f Hz.\n",dbl(target,@"refreshRate"),dbl(original,@"refreshRate"));
 }
 return ok?0:1;
}}
