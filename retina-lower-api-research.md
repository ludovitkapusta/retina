# Lower display APIs: read-only research

2026-11-01. No display mutation performed; main Swift utility untouched.

## Concrete conclusion

The next meaningful layer is a **DCP color-mode ID plus physical timing-mode ID**, not another global HDR flag. Asahi's driver defines `struct dcp_set_digital_out_mode_req { u32 color_mode_id; u32 timing_mode_id; }` and sends both to firmware. Its parser reads each timing's `ColorModes`, including Depth, Colorimetry, DynamicRange, EOTF, ID, PixelEncoding, IsVirtual, Score; it skips virtual/negative-score entries. Therefore a global PQ color element does not establish that PQ is available for the 144 Hz physical timing. Compare that timing's own ColorModes against the known-working 95 Hz timing first.

Primary source (pinned revision):
- https://github.com/AsahiLinux/linux/blob/a7c69b66c79296a8b51e1555ac887fa6de2d07be/drivers/gpu/drm/apple/iomfb.h#L186
- https://github.com/AsahiLinux/linux/blob/a7c69b66c79296a8b51e1555ac887fa6de2d07be/drivers/gpu/drm/apple/parser.c#L322
- https://github.com/AsahiLinux/linux/blob/a7c69b66c79296a8b51e1555ac887fa6de2d07be/drivers/gpu/drm/apple/iomfb_template.c#L1207

These are independently reverse-engineered firmware interfaces, not an Apple guarantee for macOS 27. A color/timing pair is lower than SkyLight output descriptors, but still subject to firmware validation. No verified API was found that makes an arbitrary 144 Hz timing accept an unsupported HDR format.

## IOAV ABI verified from this Mac's disassembly

Evidence: `/tmp/retina-iokit-asm.txt` (IOKit arm64e), symbols beginning 0x184D8F360. The following signatures describe register/data widths; unknown semantic names are deliberately omitted.

```c
typedef CFTypeRef IOAVVideoInterfaceRef;
typedef CFTypeRef IOAVServiceRef;
CFArrayRef IOAVVideoInterfaceCopyTimingElements(IOAVVideoInterfaceRef);
CFArrayRef IOAVVideoInterfaceCopyColorElements(IOAVVideoInterfaceRef);
CFDictionaryRef IOAVVideoInterfaceCopyDisplayAttributes(IOAVVideoInterfaceRef);
uint32_t IOAVVideoInterfaceGetLocation(IOAVVideoInterfaceRef);
CFTypeRef IOAVServiceCopyProperty(IOAVServiceRef, CFStringRef);
IOReturn IOAVVideoInterfaceGetLinkData(IOAVVideoInterfaceRef, void *out256Bytes);
IOReturn IOAVServiceGetLinkData(IOAVServiceRef, uint32_t source, void *out272Bytes);
IOReturn IOAVVideoInterfaceStartLinkWithModes(IOAVVideoInterfaceRef,
    uint32_t arg1, uint32_t arg2, uint64_t arg3, uint64_t arg4);
```

`CopyTimingElements`, `CopyColorElements`, `CopyDisplayAttributes` issue copy-method selectors 11,12,13 respectively and return retained CF objects. GetLinkData sends selector2 with a 256-byte output buffer, while IOAVServiceGetLinkData sends selector6 with two scalar inputs (source,0), 272-byte output. Do not interchange these signatures.

StartLinkWithModes at 0x184D8F798 zero-extends arguments1/2 from w1/w2; copies x3/x4 unmodified; submits four scalar inputs to selector5 with no structure input/output. The widths and arity are verified, but the meanings/order of these four scalars are **not verified**. No public primary source call site was found. Calling it with guessed flags or guessed timing/color ordering is not justified. It is a link mutation.

Important corrections to DisplayFixer's research/readfmt.m declarations: GetLocation returns a 32-bit value, **not CFStringRef**. IOAVServiceCopyProperty returns a CF object directly via IORegistryEntryCreateCFProperty, **not IOReturn with an out parameter**. That file also contains unfinished variables/functions and should not be compiled/run as supplied.

## Correct service classes

AllRez's source explicitly maps IOAVService to DCPAVServiceProxy and IOAVVideoInterface to DCPAVVideoInterfaceProxy. Use the matching class, then match the target external display through registry ancestry/attributes. Trying to wrap DCPAVServiceProxy as a video interface is not the correct object model.

- https://github.com/joevt/AllRez/blob/main/AllRez/main.cpp#L5087

## IOMobileFramebuffer digital-out API

DisplayFixer has an actual source implementation declaring:

```c
typedef struct __IOMFB *IOMobileFramebufferRef;
kern_return_t IOMobileFramebufferOpen(io_service_t, task_port_t,
    uint32_t, IOMobileFramebufferRef *);
kern_return_t IOMobileFramebufferGetDigitalOutMode(IOMobileFramebufferRef,
    uint32_t *, uint32_t *);
kern_return_t IOMobileFramebufferSetDigitalOutMode(IOMobileFramebufferRef,
    uint32_t, uint32_t);
```

- https://github.com/Vextil/DisplayFixer/blob/main/research/digitaloutmode.m
- https://github.com/Vextil/DisplayFixer/blob/main/research/direct-set-digitaloutmode.md

The source documents successful color selection and a kernel panic when selecting an unavailable ID. Its interpretation of the second ID as a constant base is not established: Asahi's matching firmware interface identifies the second field as timing_mode_id. It would naturally remain constant while testing several colors at one timing. Verify the local framework wrapper before relying on argument semantics. Never reuse the Samsung-specific IDs in that repository on this LG.

A read-only next probe can open the explicitly matched external IOMobileFramebufferShim and call GetDigitalOutMode. Record its two IDs at existing SDR144 and HDR95 states, without changing states in the probe. Match each ID to IOAV TimingElements/ColorModes. If no matching IDs appear, do not guess offsets.

## Legacy connection attributes

AllRez's `IofbSetControllerColorModeAndDepth` writes kConnectionControllerColorDepth, kConnectionColorMode, flushes parameters, and explicitly describes testing on Intel/NVIDIA hardware. This is not evidence of Apple Silicon support or an EOTF/PQ override. Color encoding/depth selection alone does not imply HDR.

- https://github.com/joevt/AllRez/blob/main/AllRez/iofbdebuguser.cpp#L175
- https://github.com/joevt/AllRez/blob/main/AllRez/IOGraphics/IOGraphicsFamily/IOKit/graphics/IOGraphicsTypesPrivate.h#L188

## Safe next steps

1. Correct declarations above in a separate read-only probe.
2. Enumerate DCPAVVideoInterfaceProxy, dump complete TimingElements, preserving per-timing ColorModes rather than flattening global color entries.
3. Read current digital-out IDs and raw link-data buffers with correct sizes; preserve raw fields until their layout is verified.
4. Relate 144 Hz physical timing to 95 Hz physical timing by pixel clock, active dimensions, DSC fields, allowed PQ colors, virtual flags and score. HiDPI logical size is not the wire timing.
5. Only after a valid same-timing PQ ID is established would lower direct selection be a concrete experiment; this research has not established that precondition or authorized/performed a write.

## Follow-up: current timing and ownership

Parent probe reports timing74 (3840×2160 at 144.0503 Hz) does advertise PQ10 IDs91/92 and PQ12 IDs96/97, requiring DSC. This clears the simple absence-of-PQ hypothesis; it still does not verify StartLinkWithModes argument semantics or persistence while WindowServer controls the display.

Local `IOAVVideoInterfaceCreateWithService` disassembly at 0x184E13454 retains the IOService and calls `IOServiceOpen(service, currentTask, 0, &connection)`. There is no separate exclusive-open call or ownership-acquisition step in this wrapper. A successful read probe proves this user-client can coexist for reads; it does not prove its mutation selectors are safe concurrently with WindowServer, or that a direct write participates in WindowServer's configuration transaction. No primary source examined establishes such synchronization or an independent refresh setter preserving a logical HiDPI mode.

Asahi iomfb_template.c exposes this pair selection inside `iomfb_modeset`, chooses from `crtc_state->mode`, marks `during_modeset = true`, sends the firmware RPC and waits for completion (firmware timeout approximately8 seconds). That establishes a coordinated modeset workflow in the open driver, not an independent link-refresh knob. On macOS a direct pair write may be overwritten by the display owner or desynchronize its state; those are unresolved risks/inferences, not observed outcomes here.

## GPBandwidth and 16-bit HDR surface hypothesis

The parent observed external AppleCLCD2 `GPBandwidth = 12800`. No indexed primary source defining this exact property's units or enforcement semantics was found; it is **not established** that it means12800 decimal MB/s or a hard scanout limit. IOMFBMaxSrcPixels.PixelClock=0 likewise has no verified meaning here and must not be interpreted as unlimited capacity.

Primary source confirms DCP supports a four-channel half-float surface: Asahi `plane.c` maps `DRM_FORMAT_ABGR16161616F` to `DCP_FORMAT_AhGR`; `iomfb_plane.h` explicitly describes AhGR as16-bit half-float ABGR. This is8 bytes per pixel, distinct from a10/12-bit DP output link. Apple recommends `rgba16Float` plus extended dynamic range content for macOS HDR views. These sources establish a plausible HDR rendering format, **not that WindowServer uses a64-bit full-size backing surface for this exact mode**.

- https://github.com/AsahiLinux/linux/blob/a7c69b66c79296a8b51e1555ac887fa6de2d07be/drivers/gpu/drm/apple/plane.c#L225
- https://github.com/AsahiLinux/linux/blob/a7c69b66c79296a8b51e1555ac887fa6de2d07be/drivers/gpu/drm/apple/iomfb_plane.h#L18
- https://developer.apple.com/videos/play/wwdc2020/10008/
- https://developer.apple.com/videos/play/wwdc2021/10161/

Assuming12.8 decimal GB/s and one uncompressed8-byte backing-pixel fetch per refresh, the observations fit:

| Backing pixels | Hz | Calculated GB/s | Parent observation |
|---|---:|---:|---|
|5120×2880|144|16.9869|HDR fails|
|5120×2880|95|11.2067|HDR works|
|4608×2592|144|13.7594|HDR not offered (enumeration only)|
|6720×3780|60|12.1928|HDR offered (enumeration only)|

Model ceilings are108.507Hz for5120×2880,133.959Hz for4608×2592, and62.988Hz for6720×3780. These are idealized bounds, not promised usable refresh rates. Compression, tiling, alignment, multiple planes, scaling, additional fetches and reserved bandwidth could change real accounting. DSC only reduces link transport bandwidth; this model concerns source surface traffic before transport, so advertised144Hz PQ+DSC wire modes need not imply that a larger HiDPI HDR backing surface fits the compositor/scanout path.

Asahi has `allocate_bandwidth` and `rt_bandwidth` callbacks, but their structs retain unknown fields and the allocate callback simply echoes two request fields with success. This does not define GPBandwidth or corroborate a12.8GB/s cap:
https://github.com/AsahiLinux/linux/blob/a7c69b66c79296a8b51e1555ac887fa6de2d07be/drivers/gpu/drm/apple/iomfb_template.c#L663

The defensible conclusion is a **source-side bandwidth hypothesis strongly consistent with the tested threshold**, with property units and actual macOS surface format still requiring local evidence. A mode table showing bits-per-pixel64 / bits-per-component16 or actual scanout IOSurface format in HDR would strengthen it; a symbol/string cross-reference in local CoreDisplay/SkyLight/AppleCLCD2 could establish the key's semantics.


## Additional local check

Read-only SLSGetDisplayModeDescriptionOfLength(212) reports 32 bits per pixel,
10 bits per component and a 10-bit RGB channel map for both mode96 (HiDPI144)
and mode100 (HiDPI95), including while current HDR95 is active. The mode's
reported row bytes are 20480, consistent with 5120 pixels at 4 bytes/pixel.
Therefore the mode descriptor does not verify the hypothesized 8-byte surface.
An intermediate compositor/EDR surface could differ, but this was not measured.
Do not present the 12.8GB/s explanation as a proven hardware limit.

Created and verified `retina-link.m`: a read-only probe that dumps proper
256-byte live link data, per-timing color modes, and selected external framebuffer
registry properties to `retina-link.json`. Compiled with `-Wall -Wextra` without
warnings. No link start/stop or framebuffer setter was called. End-of-research
state read-back: 2560×1440 HiDPI95, HDR enabled, 12-bit PQ.
