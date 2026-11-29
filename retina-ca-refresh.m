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
int main(int argc,const char **argv){@autoreleasepool{
 if(argc<3){fprintf(stderr,"Usage: retina-ca-refresh status|list|try144|set144|set95|try-hdr144|set-hdr144|set-sdr144 DISPLAY_ID\n       retina-ca-refresh status-target VENDOR MODEL SERIAL\n");return 1;}
 BOOL statusTarget=!strcmp(argv[1],"status-target");
 BOOL statusOnly=!strcmp(argv[1],"status")||statusTarget;
 BOOL listing=!strcmp(argv[1],"list"),trial=(!strcmp(argv[1],"try144")||!strcmp(argv[1],"try-hdr144")||!strcmp(argv[1],"try-hdr144-12")),setting=(!strcmp(argv[1],"set144")||!strcmp(argv[1],"set95")||!strcmp(argv[1],"set-hdr144")||!strcmp(argv[1],"set-sdr144")),restore=!strcmp(argv[1],"restore");
 if((!statusOnly&&!listing&&!trial&&!setting&&!restore)||(statusTarget?argc!=5:(restore?argc!=6:argc!=3)))return 1;
 char *end=NULL;unsigned long n=strtoul(argv[2],&end,10);if(!end||*end||n==0||n>UINT32_MAX)return 1;
 uint32_t displayID=(uint32_t)n;
 if(statusTarget){
  uint32_t identity[3];
  for(int i=0;i<3;i++){unsigned long value=strtoul(argv[i+2],&end,10);if(!end||*end||value>UINT32_MAX)return 1;identity[i]=(uint32_t)value;}
  if(!identity[2])return 1;
  uint32_t count=0;if(CGGetOnlineDisplayList(0,NULL,&count)!=kCGErrorSuccess)return 1;
  NSMutableData *storage=[NSMutableData dataWithLength:count*sizeof(CGDirectDisplayID)];CGDirectDisplayID *ids=storage.mutableBytes;
  if(CGGetOnlineDisplayList(count,ids,&count)!=kCGErrorSuccess)return 1;
  unsigned matches=0;
  for(uint32_t i=0;i<count;i++)if(!CGDisplayIsBuiltin(ids[i])&&CGDisplayVendorNumber(ids[i])==identity[0]&&CGDisplayModelNumber(ids[i])==identity[1]&&CGDisplaySerialNumber(ids[i])==identity[2]){displayID=ids[i];matches++;}
  if(matches!=1)return 1;
 }
 if(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=27||!CGDisplayIsOnline(displayID)||CGDisplayIsBuiltin(displayID))return 1;
 // Read-only probes must report readiness, even during a mirror/activation transition.
 if(!statusOnly&&(CGDisplayIsInMirrorSet(displayID)||!CGDisplayIsActive(displayID)))return 1;
 Class cls=NSClassFromString(@"CADisplay");if(!cls||![cls respondsToSelector:NSSelectorFromString(@"displays")])return 1;
 id display=nil;
 for(id d in obj(cls,@"displays"))if(val(d,@"displayId")==displayID)display=d;
 if(!display||![display respondsToSelector:NSSelectorFromString(@"setCurrentMode:")])return 1;
 id original=obj(display,@"currentMode");NSArray *modes=obj(display,@"availableModes");
 if(statusOnly){
  void *sky=dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",RTLD_LAZY);
  bool (*isHDR)(uint32_t)=sky?(bool(*)(uint32_t))dlsym(sky,"SLSDisplayIsHDRModeEnabled"):NULL;
  CGDisplayModeRef cg=CGDisplayCopyDisplayMode(displayID);if(!cg||!isHDR)return 1;
  NSDictionary *info=@{@"active":@((BOOL)(CGDisplayIsActive(displayID)!=0)),@"mirrored":@((BOOL)(CGDisplayIsInMirrorSet(displayID)!=0)),@"connectionSeed":@(val(display,@"connectionSeed")),@"displayID":@(displayID),@"width":@(CGDisplayModeGetWidth(cg)),@"height":@(CGDisplayModeGetHeight(cg)),@"pixelWidth":@(CGDisplayModeGetPixelWidth(cg)),@"pixelHeight":@(CGDisplayModeGetPixelHeight(cg)),@"physicalWidth":@(val(original,@"width")),@"physicalHeight":@(val(original,@"height")),@"refreshRate":@(dbl(original,@"refreshRate")),@"bitDepth":@(val(original,@"bitDepth")),@"hdrMode":obj(original,@"hdrMode")?:@"unknown",@"colorMode":obj(original,@"colorMode")?:@"unknown",@"framebufferHDR":@(isHDR(displayID))};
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
