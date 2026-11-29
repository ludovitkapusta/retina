// Read/try an advertised physical refresh rate while preserving the logical desktop.
// macOS 27 private IOMobileFramebuffer API; no invented timing or color IDs.
// try144 is a temporary experiment, restores the original digital-out tuple after 15s.
// Driver can require root or additional privileges; root is not a guarantee.
// Build: xcrun clang -Wall -Wextra -fobjc-arc -fmodules -framework Foundation -framework IOKit -framework CoreGraphics ~/dev/retina/retina-refresh.m -o /tmp/retina-refresh
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <spawn.h>
#import <unistd.h>
#import <signal.h>
extern char **environ;

typedef void *FBRef;
typedef IOReturn (*OpenFn)(io_service_t,task_port_t,uint32_t,FBRef *);
typedef IOReturn (*SetFn)(FBRef,uint32_t,uint32_t);
typedef IOReturn (*GetFn)(FBRef,uint32_t *,uint32_t *);
typedef IOReturn (*ModesFn)(FBRef,CFArrayRef *,CFArrayRef *);

int main(int argc,const char **argv){@autoreleasepool{
    BOOL trial=argc==3 && !strcmp(argv[2],"try144");
    BOOL restore=argc==6 && !strcmp(argv[2],"restore");
    if(argc==2 && (!strcmp(argv[1],"help")||!strcmp(argv[1],"--help"))){
        printf("Usage: retina-refresh DISPLAY_ID [try144]\nNo argument after display ID: read-only current tuple and advertised modes.\ntry144: keep current logical/backing dimensions and SDR color; request advertised 144Hz physical timing.\nA separate child restores original timing after 15 seconds. No persistent settings are saved.\nPrivate API experiment; may fail, blank output or cause instability. Root may be required.\n");return 0;
    }
    if(argc!=2 && !trial && !restore){fprintf(stderr,"Usage: retina-refresh DISPLAY_ID [try144]\n");return 1;}
    char *end=NULL;unsigned long arg=strtoul(argv[1],&end,10);
    if(!end || *end || arg==0 || arg>UINT32_MAX)return 1;
    CGDirectDisplayID display=(uint32_t)arg;
    if(!CGDisplayIsOnline(display)||CGDisplayIsBuiltin(display)){fprintf(stderr,"Use an online external display\n");return 1;}
    if(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=27)return 1;
    void *h=dlopen("/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer",RTLD_LAZY);
    if(!h)return 1;
    OpenFn openFB=(OpenFn)dlsym(h,"IOMobileFramebufferOpen");
    GetFn get=(GetFn)dlsym(h,"IOMobileFramebufferGetDigitalOutMode");
    SetFn set=(SetFn)dlsym(h,"IOMobileFramebufferSetDigitalOutMode");
    ModesFn modes=(ModesFn)dlsym(h,"IOMobileFramebufferGetSupportedDigitalOutModes");
    if(!openFB||!get||!modes||!set)return 1;
    io_iterator_t it=0;
    if(IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOMobileFramebuffer"),&it))return 1;
    io_service_t s,found=0;unsigned matches=0;
    while((s=IOIteratorNext(it))){
        CFMutableDictionaryRef p=NULL;
        if(IORegistryEntryCreateCFProperties(s,&p,kCFAllocatorDefault,0)==0 && p){
            NSDictionary *d=(__bridge NSDictionary *)p;
            NSDictionary *a=d[@"DisplayAttributes"][@"ProductAttributes"];
            if([d[@"external"] boolValue] && a && [a[@"ProductID"] unsignedIntValue]==CGDisplayModelNumber(display) && (!CGDisplaySerialNumber(display)||[a[@"SerialNumber"] unsignedIntValue]==CGDisplaySerialNumber(display))){
                matches++;if(!found){found=s;IOObjectRetain(found);}
            }
            CFRelease(p);
        }
        IOObjectRelease(s);
    }
    IOObjectRelease(it);
    if(matches!=1){fprintf(stderr,"Expected one matching framebuffer, found %u\n",matches);if(found)IOObjectRelease(found);return 1;}
    FBRef fb=NULL;IOReturn r=openFB(found,mach_task_self(),0,&fb);
    if(r||!fb){fprintf(stderr,"Framebuffer open failed 0x%x\n",r);return 1;}
    uint32_t color=0,timing=0;r=get(fb,&color,&timing);
    if(r){fprintf(stderr,"GetDigitalOutMode failed 0x%x\n",r);return 1;}
    printf("Current digital-out: color=%u timing=%u\n",color,timing);
    CFArrayRef c=NULL,t=NULL;r=modes(fb,&c,&t);
    // M1's AppleCLCD2 does not expose the legacy supported-mode wrapper.
    // Its live ColorElements and TimingElements registry properties are used instead.
    if(r||!c||!t){
        CFTypeRef cc=IORegistryEntryCreateCFProperty(found,CFSTR("ColorElements"),kCFAllocatorDefault,0);
        CFTypeRef tt=IORegistryEntryCreateCFProperty(found,CFSTR("TimingElements"),kCFAllocatorDefault,0);
        if(!cc||!tt||CFGetTypeID(cc)!=CFArrayGetTypeID()||CFGetTypeID(tt)!=CFArrayGetTypeID()){
            fprintf(stderr,"No live supported mode arrays; nothing changed\n");return 1;
        }
        c=(CFArrayRef)cc;t=(CFArrayRef)tt;
    }
    IOObjectRelease(found);
    NSArray *colorModes=(__bridge NSArray *)c,*timingModes=(__bridge NSArray *)t;
    BOOL (^validPair)(uint32_t,uint32_t)=^BOOL(uint32_t co,uint32_t ti){
        for(NSDictionary *entry in timingModes){
            if([entry[@"ID"] unsignedIntValue]!=ti||[entry[@"IsVirtual"] boolValue])continue;
            for(NSDictionary *format in entry[@"ColorModes"]){
                if([format[@"ID"] unsignedIntValue]==co && ![format[@"IsVirtual"] boolValue])return YES;
            }
        }
        return NO;
    };
    if(restore){
        uint32_t oldColor=(uint32_t)strtoul(argv[3],NULL,10),oldTiming=(uint32_t)strtoul(argv[4],NULL,10);
        NSString *path=@(argv[5]);
        if(![path hasPrefix:@"/tmp/retina-refresh-"]||!validPair(oldColor,oldTiming))return 1;
        // Capture original tuple and own framebuffer handle before declaring readiness.
        [@"ready" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        sleep(15);
        uint32_t nowColor=0,nowTiming=0;
        IOReturn query=get(fb,&nowColor,&nowTiming);
        IOReturn result=(query==0 && nowColor==oldColor && nowTiming==oldTiming)?0:set(fb,oldColor,oldTiming);
        NSString *message=[NSString stringWithFormat:@"restored:0x%x",result];
        [message writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        return result?1:0;
    }
    if(trial){
        if(CGDisplayIsInMirrorSet(display)){fprintf(stderr,"Mirroring is not supported\n");return 1;}
        NSDictionary *originalTiming=nil,*originalColor=nil,*targetTiming=nil;
        for(NSDictionary *entry in timingModes)if([entry[@"ID"] unsignedIntValue]==timing)originalTiming=entry;
        for(NSDictionary *entry in colorModes)if([entry[@"ID"] unsignedIntValue]==color)originalColor=entry;
        if(!originalTiming||!originalColor||!validPair(color,timing)||[originalColor[@"EOTF"] unsignedIntValue]!=0){fprintf(stderr,"Require a known advertised SDR starting tuple\n");return 1;}
        for(NSDictionary *entry in timingModes){
            NSDictionary *ha=entry[@"HorizontalAttributes"],*va=entry[@"VerticalAttributes"];
            if([entry[@"IsVirtual"] boolValue]||[ha[@"Active"] unsignedIntValue]!=[originalTiming[@"HorizontalAttributes"][@"Active"] unsignedIntValue]||[va[@"Active"] unsignedIntValue]!=[originalTiming[@"VerticalAttributes"][@"Active"] unsignedIntValue])continue;
            double hz=[va[@"PreciseSyncRate"] doubleValue]/65536;
            if(fabs(hz-144)<0.2 && validPair(color,[entry[@"ID"] unsignedIntValue]))targetTiming=entry;
        }
        if(!targetTiming){fprintf(stderr,"No advertised 144Hz timing supporting current color; nothing changed\n");return 1;}
        uint32_t nextTiming=[targetTiming[@"ID"] unsignedIntValue];
        if(nextTiming==timing){printf("Already at 144Hz physical timing\n");return 0;}
        NSString *token=[@"/tmp/retina-refresh-" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSString *co=[NSString stringWithFormat:@"%u",color],*ti=[NSString stringWithFormat:@"%u",timing];
        char *childArgs[]={(char *)argv[0],(char *)argv[1],"restore",(char *)co.UTF8String,(char *)ti.UTF8String,(char *)token.UTF8String,NULL};
        pid_t child=0;
        int spawnError=posix_spawn(&child,argv[0],NULL,NULL,childArgs,environ);
        if(spawnError){fprintf(stderr,"Cannot start rollback process: %d\n",spawnError);return 1;}
        for(int i=0;i<30 && ![[NSFileManager defaultManager] fileExistsAtPath:token];i++)usleep(100000);
        if(![[NSFileManager defaultManager] fileExistsAtPath:token]){fprintf(stderr,"Rollback process not ready; nothing changed\n");return 1;}
        CGDisplayModeRef before=CGDisplayCopyDisplayMode(display);
        printf("Trial: current color %u, physical timing %u -> %u (%.5f Hz). Automatic restore in 15 seconds.\n",color,timing,nextTiming,[targetTiming[@"VerticalAttributes"][@"PreciseSyncRate"] doubleValue]/65536);
        fflush(stdout);
        IOReturn changed=set(fb,color,nextTiming);
        printf("Direct timing setter result: 0x%x\n",changed);
        if(changed==kIOReturnNotPrivileged)printf("Driver denied permission. Root or an entitlement may be required; resolution was not switched.\n");
        fflush(stdout);
        sleep(2);
        uint32_t readColor=0,readTiming=0;IOReturn readResult=get(fb,&readColor,&readTiming);
        CGDisplayModeRef after=CGDisplayCopyDisplayMode(display);
        BOOL same=before&&after&&CGDisplayModeGetWidth(before)==CGDisplayModeGetWidth(after)&&CGDisplayModeGetHeight(before)==CGDisplayModeGetHeight(after)&&CGDisplayModeGetPixelWidth(before)==CGDisplayModeGetPixelWidth(after)&&CGDisplayModeGetPixelHeight(before)==CGDisplayModeGetPixelHeight(after);
        printf("Read-back digital-out result=0x%x color=%u timing=%u; logical/backing dimensions unchanged=%s\n",readResult,readColor,readTiming,same?"YES":"NO");
        if(after)printf("CoreGraphics reports %zux%zu backing=%zux%zu Hz=%.3f (may retain old nominal rate)\n",CGDisplayModeGetWidth(after),CGDisplayModeGetHeight(after),CGDisplayModeGetPixelWidth(after),CGDisplayModeGetPixelHeight(after),CGDisplayModeGetRefreshRate(after));
        fflush(stdout);
        if(before)CGDisplayModeRelease(before);if(after)CGDisplayModeRelease(after);
        // Wait for the independent rollback's result, including if the parent setter failed.
        NSString *status=nil;
        for(int i=0;i<200;i++){
            status=[NSString stringWithContentsOfFile:token encoding:NSUTF8StringEncoding error:NULL];
            if([status hasPrefix:@"restored:"])break;
            usleep(100000);
        }
        printf("Rollback process: %s\n",status.UTF8String?:"no result");fflush(stdout);
        if([status isEqualToString:@"restored:0x0"])[[NSFileManager defaultManager] removeItemAtPath:token error:NULL];
        return changed==0&&readResult==0&&readTiming==nextTiming&&same&&[status isEqualToString:@"restored:0x0"]?0:1;
    }
    for(NSDictionary *e in (__bridge NSArray *)c){
        printf("COLOR id=%u depth=%u encoding=%u eotf=%u virtual=%d\n",[e[@"ID"] unsignedIntValue],[e[@"Depth"] unsignedIntValue],[e[@"PixelEncoding"] unsignedIntValue],[e[@"EOTF"] unsignedIntValue],[e[@"IsVirtual"] boolValue]);
    }
    for(NSDictionary *e in (__bridge NSArray *)t){
        NSDictionary *ha=e[@"HorizontalAttributes"],*va=e[@"VerticalAttributes"];
        if([ha[@"Active"] intValue]!=3840||[va[@"Active"] intValue]!=2160)continue;
        printf("TIMING id=%u %ux%u Hz=%.5f virtual=%d\n",[e[@"ID"] unsignedIntValue],[ha[@"Active"] unsignedIntValue],[va[@"Active"] unsignedIntValue],[va[@"PreciseSyncRate"] doubleValue]/65536,[e[@"IsVirtual"] boolValue]);
    }
    // Framework owns returned arrays; process exit releases its user client.
    return 0;
}}
