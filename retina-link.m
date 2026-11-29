// Read-only Apple Silicon DCP connection probe. macOS 27 private ABI.
// Build: xcrun clang -fobjc-arc -fmodules -framework Foundation -framework IOKit -framework CoreGraphics ~/dev/retina/retina-link.m -o /tmp/retina-link
// Run: /tmp/retina-link > ~/dev/retina/retina-link.json
// No link-start, link-stop, DDC write, framebuffer write or mode-setting calls.
// GetLinkData ABI verified from local IOKit disassembly: IOReturn (ref, buffer[256]).
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dlfcn.h>

typedef CFTypeRef VIRef;
typedef VIRef (*CreateFn)(CFAllocatorRef, io_service_t);
typedef IOReturn (*LinkFn)(VIRef, void *);
typedef CFTypeRef (*CopyFn)(VIRef);

static id JSONValue(id value) {
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        for (id key in value) result[[key description]] = JSONValue(value[key]);
        return result;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *result = [NSMutableArray array];
        for (id item in value) [result addObject:JSONValue(item)];
        return result;
    }
    if ([value isKindOfClass:NSData.class]) return [value base64EncodedStringWithOptions:0];
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) return value;
    return [value description] ?: @"<null>";
}
static NSString *Hex(const uint8_t *data, size_t size) {
    NSMutableString *s = [NSMutableString string];
    for (size_t i=0;i<size;i++) [s appendFormat:@"%02x",data[i]];
    return s;
}
int main(void) { @autoreleasepool {
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 27) { fprintf(stderr,"Private ABI restricted to macOS 27\n"); return 1; }
    void *handle=dlopen("/System/Library/Frameworks/IOKit.framework/IOKit",RTLD_LAZY);
    if(!handle){fprintf(stderr,"Cannot load IOKit\n");return 1;}
    CreateFn create=(CreateFn)dlsym(handle,"IOAVVideoInterfaceCreateWithService");
    LinkFn link=(LinkFn)dlsym(handle,"IOAVVideoInterfaceGetLinkData");
    CopyFn colors=(CopyFn)dlsym(handle,"IOAVVideoInterfaceCopyColorElements");
    CopyFn timings=(CopyFn)dlsym(handle,"IOAVVideoInterfaceCopyTimingElements");
    CopyFn attributes=(CopyFn)dlsym(handle,"IOAVVideoInterfaceCopyDisplayAttributes");
    if(!create || !link || !colors || !timings || !attributes) { fprintf(stderr,"Missing IOAV API\n"); return 1; }
    NSMutableArray *interfaces=[NSMutableArray array];
    io_iterator_t iterator=0;
    IOReturn err=IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("DCPAVVideoInterfaceProxy"),&iterator);
    if(err) {fprintf(stderr,"Cannot enumerate IOAV interfaces: 0x%x\n",err);return 1;}
    io_service_t service;
    while((service=IOIteratorNext(iterator))) {
        CFTypeRef location=IORegistryEntrySearchCFProperty(service,kIOServicePlane,CFSTR("Location"),kCFAllocatorDefault,kIORegistryIterateRecursively);
        BOOL external=location && CFGetTypeID(location)==CFStringGetTypeID() && CFEqual(location,CFSTR("External"));
        if(location)CFRelease(location);
        if(!external){IOObjectRelease(service);continue;}
        VIRef vi=create(kCFAllocatorDefault,service);
        if(!vi){IOObjectRelease(service);continue;}
        io_string_t path={0};IORegistryEntryGetPath(service,kIOServicePlane,path);
        uint8_t data[512]={0};IOReturn status=link(vi,data);
        NSMutableDictionary *item=[@{@"registryPath":@(path),@"readStatus":@(status)} mutableCopy];
        if(status==0){
            item[@"linkDataHex256"]=Hex(data,256);
            // Candidate layout from DisplayFixer's source, retained alongside raw bytes.
            // Timing/DSC details must be corroborated with dictionaries and PPS parsing.
            uint32_t depth=0,width=0,height=0;
            memcpy(&depth,data+8,4);memcpy(&width,data+0x30,4);memcpy(&height,data+0x50,4);
            item[@"candidateFields"]=@{@"depth":@(depth),@"width":@(width),@"height":@(height),@"refreshByte":@(data[0x62]),@"ppsHex128":Hex(data+0x80,128)};
            CFTypeRef value=colors(vi);if(value){item[@"colorElements"]=JSONValue((__bridge id)value);CFRelease(value);}
            value=timings(vi);if(value){item[@"timingElements"]=JSONValue((__bridge id)value);CFRelease(value);}
            value=attributes(vi);if(value){item[@"displayAttributes"]=JSONValue((__bridge id)value);CFRelease(value);}
        }
        [interfaces addObject:item];CFRelease(vi);IOObjectRelease(service);
    }
    IOObjectRelease(iterator);
    NSMutableArray *framebuffers=[NSMutableArray array];
    io_iterator_t fbit=0;
    if(IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOMobileFramebuffer"),&fbit)==0){
        io_service_t fb;
        while((fb=IOIteratorNext(fbit))){
            CFMutableDictionaryRef properties=NULL;
            if(IORegistryEntryCreateCFProperties(fb,&properties,kCFAllocatorDefault,0)==0 && properties){
                NSDictionary *props=(__bridge NSDictionary *)properties;
                if([props[@"external"] boolValue] && props[@"DisplayAttributes"]){
                    NSMutableDictionary *selected=[NSMutableDictionary dictionary];
                    for(NSString *key in @[@"GPBandwidth",@"IOMFBMaxSrcPixels",@"IOMFBScalingLimits",@"DPTimingModeId",@"NormalModeActive",@"maxAverageBpp",@"maxPeakBpp"]){
                        if(props[key])selected[key]=JSONValue(props[key]);
                    }
                    io_string_t p={0};IORegistryEntryGetPath(fb,kIOServicePlane,p);
                    selected[@"registryPath"]=@(p);
                    [framebuffers addObject:selected];
                }
                CFRelease(properties);
            }
            IOObjectRelease(fb);
        }
        IOObjectRelease(fbit);
    }
    NSDictionary *report=@{@"readOnly":@YES,@"os":NSProcessInfo.processInfo.operatingSystemVersionString,@"interfaces":interfaces,@"externalFramebuffers":framebuffers};
    NSError *error=nil;NSData *json=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted|NSJSONWritingSortedKeys error:&error];
    if(!json){fprintf(stderr,"JSON error: %s\n",error.description.UTF8String);return 1;}
    fwrite(json.bytes,1,json.length,stdout);fputc('\n',stdout);
    return interfaces.count?0:2;
}}
