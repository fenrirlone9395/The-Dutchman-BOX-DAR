#ifdef DAR_ENABLE_VST3
#include "plugins/VST3Host.hpp"
#endif
#import <Cocoa/Cocoa.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreMedia/CoreMedia.h>
#include "Output.hpp"
#include "ProcessTap.hpp"
#include "ApplicationAudio.hpp"
#include <algorithm>
#include <memory>
#import "MeterView.h"
#import "Theme.h"
#import "SpatialView.h"
#import "RackControls.h"
#import "plugins/AURackUI.h"

@interface DARDocument : NSView
@property(copy) void (^arrange)(NSSize);
@end
@implementation DARDocument
- (BOOL)isFlipped { return YES; }
- (void)layout { [super layout];if(self.arrange)self.arrange(self.bounds.size); }
- (void)drawRect:(NSRect)rect {
    [DARDeep() setFill];NSRectFill(self.bounds);
    NSBezierPath* red=[NSBezierPath bezierPath];[red moveToPoint:NSMakePoint(490,0)];[red lineToPoint:NSMakePoint(510,0)];[red lineToPoint:NSMakePoint(490,30)];[red lineToPoint:NSMakePoint(470,30)];[red closePath];[DARRed() setFill];[red fill];
    NSBezierPath* amber=[NSBezierPath bezierPath];[amber moveToPoint:NSMakePoint(515,0)];[amber lineToPoint:NSMakePoint(525,0)];[amber lineToPoint:NSMakePoint(505,30)];[amber lineToPoint:NSMakePoint(495,30)];[amber closePath];[DARAmber() setFill];[amber fill];
}
@end

@interface RackApp : NSObject <NSApplicationDelegate,SCStreamOutput,SCStreamDelegate,SCContentSharingPickerObserver> {
    AudioBridge bridge;
    AURack auRack;
    BOOL automaticRackRestoreFailed;
    std::unique_ptr<ProcessTap> processTap;
    BOOL systemTapSelected;
    NSPanel* aboutPanel;
    NSPanel* diagnosticsPanel;
    NSTextView* diagnosticsText;
    NSMutableArray<NSString*>* recoveryHistory;
    BOOL legacyRateRequested;
    std::string clockSummary;
    ClockDescription sourceClockDescription,aggregateClockDescription,outputClockDescription;
    ClockEstimator captureClockEstimate,outputClockEstimate;
    double clockSecondsPerTick;
    AURackUI* auUI;
    DARGainKnob *savedInputKnob,*savedOutputKnob;
    NSButton *savedEQBypass,*savedLimiterBypass;
    NSSegmentedControl* spatialMode;
    NSTextField* spatialStatus;
    std::unique_ptr<Output> output;
    dispatch_queue_t captureQueue;
    SCStream* stream;
    SCContentFilter* selectedFilter;
    NSRunningApplication* selectedApplication;
    std::vector<AudioObjectID> applicationTapTargets;
    NSWindow* window;
    NSPopUpButton* devices;
    NSButton *startButton,*selectButton,*systemButton,*muteButton,*refreshButton;
    NSTextField *status,*meters,*sourceLabel;
    NSTimer* timer;
    DARMeterView *inputView,*outputView;
    NSMutableArray<NSTextField*>* parameterLabels;
    NSMutableArray<NSSlider*>* parameterSliders;
    NSTextField* reductionLabel;
    DARGraphicEQ* geq;
    DARGraphicEQ* eqMini;
    NSPanel* eqPanel;
    NSPanel* spatialPanel;
    DARSpatialView* spatialView;
    NSButton* spatialSummary;
    NSButton* eqSummary;
    double lastDeviceCheck,lastPresetCheck;
    NSString* applicationTapFailure;
    BOOL editWasRunning;
    BOOL busy,running;
    AudioDeviceID activeDevice;
    std::atomic<bool> accepting;
}
@end
@implementation RackApp
- (NSButton*)button:(NSString*)title action:(SEL)action {
    DARButton* b=[DARButton buttonWithTitle:title target:self action:action];return b;
}
- (void)applicationDidFinishLaunching:(NSNotification*)note {
    (void)note;
    NSString* iconPath=[NSBundle.mainBundle pathForResource:@"AppIcon" ofType:@"icns"];
    if(iconPath){NSImage* icon=[[NSImage alloc] initWithContentsOfFile:iconPath];if(icon)NSApp.applicationIconImage=icon;}
    recoveryHistory=[NSMutableArray new];
    legacyRateRequested=NO; // Auto adapter is the startup default; unknown clock relationships use ASRC.
    processTap=std::make_unique<ProcessTap>(bridge);
    bridge.rack=&auRack;
    auUI=[[AURackUI alloc] initWithRack:&auRack];
    output=std::make_unique<Output>(bridge);
    __weak RackApp* weakSelf=self;
    auUI.beforeEdit=^BOOL{ return [weakSelf beginRackEdit]; };
    auUI.afterEdit=^{ [weakSelf endRackEdit]; };
    [auUI setDSPParameters:&bridge.parameters spatialParameters:&bridge.spatialParameters];
    auUI.settingsDidLoad=^{ [weakSelf refreshSavedControls]; };
    auUI.rackFileDidLoad=^{
        RackApp* app=weakSelf;
        if(app)app->automaticRackRestoreFailed=NO;
    };
    captureQueue=dispatch_queue_create("audio.rack.capture",DISPATCH_QUEUE_SERIAL);
    mach_timebase_info_data_t clockBase{};mach_timebase_info(&clockBase);clockSecondsPerTick=double(clockBase.numer)/clockBase.denom/1e9;
    NSMenu* appMenu=[NSMenu new];NSMenuItem* appItem=[NSMenuItem new];[appMenu addItem:appItem];NSMenu* commands=[NSMenu new];appItem.submenu=commands;
    NSMenuItem* about=[[NSMenuItem alloc] initWithTitle:@"About The Dutchman BOX/DAR…" action:@selector(showAbout:) keyEquivalent:@""];about.target=self;[commands addItem:about];[commands addItem:NSMenuItem.separatorItem];
    NSMenuItem* diagnostics=[[NSMenuItem alloc] initWithTitle:@"Audio Engine Diagnostics…" action:@selector(showDiagnostics:) keyEquivalent:@"d"];diagnostics.keyEquivalentModifierMask=NSEventModifierFlagCommand|NSEventModifierFlagOption;diagnostics.target=self;[commands addItem:diagnostics];
    NSMenuItem* legacy=[[NSMenuItem alloc] initWithTitle:@"Legacy Linear (fallback; applies on next Start)" action:@selector(selectLegacy:) keyEquivalent:@""];legacy.target=self;legacy.state=NSControlStateValueOff;[commands addItem:legacy];[commands addItem:NSMenuItem.separatorItem];
    [commands addItemWithTitle:@"Quit The Dutchman" action:@selector(terminate:) keyEquivalent:@"q"];NSApp.mainMenu=appMenu;

    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,1160,760) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];
    window.title=@"The Dutchman BOX/DAR — Listening Rack";
    window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    window.backgroundColor=DARDeep();
    window.contentMinSize=NSMakeSize(1080,700);
    DARDocument* canvas=[[DARDocument alloc] initWithFrame:window.contentView.bounds]; canvas.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable; window.contentView=canvas;
    void (^add)(NSView*)=^(NSView* v){v.translatesAutoresizingMaskIntoConstraints=YES;[canvas addSubview:v];};
    NSTextField* title=[NSTextField labelWithString:@"THE DUTCHMAN  /  BOX·DAR"];title.font=[NSFont boldSystemFontOfSize:17];add(title);
    selectButton=[self button:@"Application…" action:@selector(selectSource:)];add(selectButton);
    systemButton=[self button:@"System Audio" action:@selector(systemSource:)];add(systemButton);
    devices=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];devices.target=self;devices.action=@selector(deviceChanged:);add(devices);
    refreshButton=[self button:@"↻" action:@selector(refresh:)];add(refreshButton);
    startButton=[self button:@"Start" action:@selector(toggle:)];add(startButton);
    muteButton=[self button:@"出力を有効にする" action:@selector(mute:)];((DARButton*)muteButton).primary=YES;add(muteButton);
    sourceLabel=[NSTextField labelWithString:@"入力：未選択 / Stereo"];sourceLabel.font=[NSFont systemFontOfSize:10];sourceLabel.textColor=DARColor(0x9CAEC5);add(sourceLabel);
    NSView* rackView=[auUI embeddedView];add(rackView);
    DARFaceplate* inputPanel=[DARFaceplate new];DARFaceplate* outputPanel=[DARFaceplate new];DARFaceplate* limiterPanel=[DARFaceplate new];DARFaceplate* eqCard=[DARFaceplate new];add(inputPanel);add(outputPanel);add(limiterPanel);add(eqCard);
    inputView=[[DARMeterView alloc] initWithTitle:@"INPUT"];inputView.vertical=YES;[inputPanel addSubview:inputView];
    outputView=[[DARMeterView alloc] initWithTitle:@"OUTPUT"];outputView.vertical=YES;[outputPanel addSubview:outputView];
    DARGainKnob* inKnob=[DARGainKnob new];inKnob.minimum=-24;inKnob.maximum=12;inKnob.caption=@"INPUT GAIN";inKnob.target=self;inKnob.action=@selector(gainKnob:);inKnob.tag=0;[inputPanel addSubview:inKnob];
    DARGainKnob* outKnob=[DARGainKnob new];outKnob.minimum=-60;outKnob.maximum=6;outKnob.caption=@"MASTER GAIN";outKnob.target=self;outKnob.action=@selector(gainKnob:);outKnob.tag=1;[outputPanel addSubview:outKnob];
    NSTextField* limiterTitle=[NSTextField labelWithString:@"MASTER LIMITER"];limiterTitle.textColor=DARAmber();[limiterPanel addSubview:limiterTitle];
    NSButton* limiter=[NSButton checkboxWithTitle:@"Bypass" target:self action:@selector(bypass:)];limiter.tag=3;[limiterPanel addSubview:limiter];
    reductionLabel=[NSTextField labelWithString:@"−1.0 dBFS / GR 0.0 dB"];reductionLabel.font=[NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];[limiterPanel addSubview:reductionLabel];
    eqSummary=[self button:@"MASTER EQ  ▸" action:@selector(showEQ:)];[eqCard addSubview:eqSummary];
    NSTextField* eqCaption=[NSTextField labelWithString:@"15 bands · click to edit"];eqCaption.font=[NSFont systemFontOfSize:11];eqCaption.textColor=DARAmber();[eqCard addSubview:eqCaption];
    eqMini=[[DARGraphicEQ alloc] initWithParameters:&bridge.parameters];eqMini.compact=YES;eqMini.cell=[NSActionCell new];eqMini.target=self;eqMini.action=@selector(showEQ:);[eqCard addSubview:eqMini];
    geq=[[DARGraphicEQ alloc] initWithParameters:&bridge.parameters];
    eqPanel=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,940,280) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];eqPanel.releasedWhenClosed=NO;eqPanel.title=@"The Dutchman — Master EQ";eqPanel.level=NSFloatingWindowLevel;eqPanel.hidesOnDeactivate=YES;eqPanel.backgroundColor=DARDeep();eqPanel.appearance=window.appearance;
    DARDocument* eqCanvas=[[DARDocument alloc] initWithFrame:eqPanel.contentView.bounds];eqPanel.contentView=eqCanvas;geq.frame=NSMakeRect(10,34,920,240);[eqCanvas addSubview:geq];
    NSButton* eqBypass=[NSButton checkboxWithTitle:@"Bypass" target:self action:@selector(bypass:)];eqBypass.tag=1;eqBypass.frame=NSMakeRect(14,6,90,24);[eqCanvas addSubview:eqBypass];
    NSButton* flat=[self button:@"Flat" action:@selector(flatEQ:)];flat.frame=NSMakeRect(114,4,70,26);[eqCanvas addSubview:flat];
    spatialSummary=[self button:@"SPATIAL · OFF  ▸" action:@selector(showSpatial:)];[eqCard addSubview:spatialSummary];
    spatialPanel=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,760,520) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];spatialPanel.releasedWhenClosed=NO;spatialPanel.title=@"The Dutchman — Spatial Listening";spatialPanel.level=NSFloatingWindowLevel;spatialPanel.hidesOnDeactivate=YES;spatialPanel.backgroundColor=DARDeep();spatialPanel.appearance=window.appearance;
    DARDocument* spatialCanvas=[[DARDocument alloc] initWithFrame:spatialPanel.contentView.bounds];spatialPanel.contentView=spatialCanvas;
    spatialView=[[DARSpatialView alloc] initWithParameters:&bridge.spatialParameters];spatialView.frame=NSMakeRect(0,40,760,480);[spatialCanvas addSubview:spatialView];
    spatialMode=[NSSegmentedControl segmentedControlWithLabels:@[@"OFF",@"Crossfeed",@"HRTF"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(selectSpatialMode:)];
    spatialMode.selectedSegment=0;spatialMode.frame=NSMakeRect(18,6,240,28);[spatialCanvas addSubview:spatialMode];
    NSButton* resetField=[self button:@"Reset Field" action:@selector(resetSpatial:)];resetField.frame=NSMakeRect(270,6,124,28);[spatialCanvas addSubview:resetField];
    spatialStatus=[NSTextField labelWithString:@""];spatialStatus.frame=NSMakeRect(405,10,345,20);[spatialCanvas addSubview:spatialStatus];
    savedInputKnob=inKnob;savedOutputKnob=outKnob;savedEQBypass=eqBypass;savedLimiterBypass=limiter;
    meters=[NSTextField labelWithString:@"Stopped"];meters.font=[NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];meters.textColor=DARColor(0x9CAEC5);add(meters);
    status=[NSTextField labelWithString:@"停止中"];status.font=[NSFont systemFontOfSize:10];status.textColor=DARAmber();add(status);
    __weak DARDocument* weakCanvas=canvas;
    canvas.arrange=^(NSSize size){
        CGFloat w=size.width,h=size.height,side=260,x=w-side-14,top=94,available=h-top-42,panel=(available-244)/2;
        title.frame=NSMakeRect(16,8,600,25);selectButton.frame=NSMakeRect(16,42,112,30);systemButton.frame=NSMakeRect(136,42,118,30);devices.frame=NSMakeRect(270,42,280,30);refreshButton.frame=NSMakeRect(558,42,34,30);
        startButton.frame=NSMakeRect(w-390,40,88,32);muteButton.frame=NSMakeRect(w-292,40,278,32);sourceLabel.frame=NSMakeRect(18,76,w-32,14);
        rackView.frame=NSMakeRect(14,top,x-26,available);
        inputPanel.frame=NSMakeRect(x,top,side,panel);outputPanel.frame=NSMakeRect(x,top+panel+10,side,panel);
        for(NSView* meter in @[inputView,outputView])meter.frame=NSMakeRect(8,8,102,panel-16);
        inKnob.frame=outKnob.frame=NSMakeRect(132,12,118,112);
        CGFloat y=top+2*panel+20;limiterPanel.frame=NSMakeRect(x,y,side,82);limiterTitle.frame=NSMakeRect(12,10,170,20);limiter.frame=NSMakeRect(174,8,80,24);reductionLabel.frame=NSMakeRect(12,46,240,20);
        eqCard.frame=NSMakeRect(x,y+92,side,142);spatialSummary.frame=NSMakeRect(12,104,side-24,28);eqSummary.frame=NSMakeRect(12,10,side-24,32);eqCaption.frame=NSMakeRect(18,80,side-30,16);eqMini.frame=NSMakeRect(12,46,side-24,30);
        meters.frame=NSMakeRect(16,h-26,w-280,18);status.frame=NSMakeRect(w-260,h-26,246,18);
        [weakCanvas setNeedsDisplay:YES];
    };
    canvas.arrange(canvas.bounds.size);
    [self refresh:nil];
    if(NSProcessInfo.processInfo.arguments.count==3 && ([NSProcessInfo.processInfo.arguments[1] isEqualToString:@"--about-preview"] || [NSProcessInfo.processInfo.arguments[1] isEqualToString:@"--preview"] || [NSProcessInfo.processInfo.arguments[1] isEqualToString:@"--spatial-preview"])) {
        for(int i=0;i<4;++i){auto unit=std::make_unique<AUEffect>(AUChoice{{kAudioUnitType_Effect,kAudioUnitSubType_HighPassFilter,kAudioUnitManufacturer_Apple,0,0},"Apple · AUHipass"});unit->prepare(48000);unit->markPreset("preview","Default");auRack.slots.push_back(std::move(unit));}
        [auUI rebuild];
        [window center];[window makeKeyAndOrderFront:nil];[NSApp activateIgnoringOtherApps:YES];
        NSWindow* previewWindow=window;
        if([NSProcessInfo.processInfo.arguments[1] isEqualToString:@"--spatial-preview"]){[self showSpatial:nil];previewWindow=spatialPanel;}
        if([NSProcessInfo.processInfo.arguments[1] isEqualToString:@"--about-preview"]){[self showAbout:nil];previewWindow=aboutPanel;}
        NSLog(@"Rendering UI preview");
        {
            [previewWindow.contentView layoutSubtreeIfNeeded];
            __block BOOL saved=NO;
            [previewWindow.effectiveAppearance performAsCurrentDrawingAppearance:^{
                NSBitmapImageRep* image=[previewWindow.contentView bitmapImageRepForCachingDisplayInRect:previewWindow.contentView.bounds];
                [previewWindow.contentView cacheDisplayInRect:previewWindow.contentView.bounds toBitmapImageRep:image];
                saved=[[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:NSProcessInfo.processInfo.arguments[2] atomically:YES];
            }];std::exit(saved?0:1);
        }return;
    }
    if(@available(macOS 14.2,*)) {
        // The audio-only path uses the Core Audio process list.
    }else{
        SCContentSharingPicker* picker=SCContentSharingPicker.sharedPicker;
        SCContentSharingPickerConfiguration* config=[SCContentSharingPickerConfiguration new];
        config.allowedPickerModes=SCContentSharingPickerModeSingleApplication;
        config.excludedBundleIDs=NSBundle.mainBundle.bundleIdentifier?@[NSBundle.mainBundle.bundleIdentifier]:@[];
        config.allowsChangingSelectedContent=NO;
        picker.defaultConfiguration=config;[picker addObserver:self];picker.active=YES;
    }
    NSData* previousRack=[[self sessionDefaults] dataForKey:@"LastRackDocument"];
    if(previousRack){
        id document=[NSPropertyListSerialization propertyListWithData:previousRack options:NSPropertyListImmutable format:nullptr error:nil];
        automaticRackRestoreFailed=![auUI restoreRackDocument:document];
        if(automaticRackRestoreFailed)status.stringValue=@"前回のRackを復元できませんでした。保存データは保持しています。";
    }
    timer=[NSTimer scheduledTimerWithTimeInterval:1.0/30.0 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [window center]; [window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES];
}
- (NSUserDefaults*)sessionDefaults { return NSUserDefaults.standardUserDefaults; }
- (void)showSpatial:(id)sender { [spatialPanel center];[spatialPanel makeKeyAndOrderFront:nil]; }
- (void)showAbout:(id)sender {
    if(!aboutPanel){
        NSDictionary* bundle=NSBundle.mainBundle.infoDictionary;
        NSString* version=bundle[@"CFBundleShortVersionString"]?:@"Development";
        NSString* build=bundle[@"CFBundleVersion"]?:@"—";
        aboutPanel=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,450,235) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        aboutPanel.releasedWhenClosed=NO;aboutPanel.title=@"About The Dutchman BOX/DAR";aboutPanel.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];aboutPanel.backgroundColor=DARDeep();
        NSImageView* icon=[[NSImageView alloc] initWithFrame:NSMakeRect(185,132,80,80)];icon.image=NSApp.applicationIconImage;[aboutPanel.contentView addSubview:icon];
        NSTextField* name=[NSTextField labelWithString:@"The Dutchman BOX/DAR"];name.font=[NSFont boldSystemFontOfSize:20];name.textColor=NSColor.whiteColor;name.alignment=NSTextAlignmentCenter;name.frame=NSMakeRect(12,94,426,28);[aboutPanel.contentView addSubview:name];
        NSTextField* versionLabel=[NSTextField labelWithString:[NSString stringWithFormat:@"Version %@ (Build %@)",version,build]];versionLabel.identifier=@"about-version";versionLabel.textColor=DARAmber();versionLabel.alignment=NSTextAlignmentCenter;versionLabel.frame=NSMakeRect(12,62,426,24);[aboutPanel.contentView addSubview:versionLabel];
        NSTextField* description=[NSTextField labelWithString:@"Desktop Audio Rack · AU / VST3"];description.textColor=NSColor.secondaryLabelColor;description.alignment=NSTextAlignmentCenter;description.frame=NSMakeRect(12,28,426,22);[aboutPanel.contentView addSubview:description];
        [aboutPanel center];
    }
    [aboutPanel makeKeyAndOrderFront:nil];
}
- (void)refreshSavedControls {
    savedInputKnob.floatValue=bridge.parameters.inputDB;savedOutputKnob.floatValue=bridge.parameters.masterDB;
    savedEQBypass.state=bridge.parameters.eqBypass?NSControlStateValueOn:NSControlStateValueOff;
    savedLimiterBypass.state=bridge.parameters.limiterBypass?NSControlStateValueOn:NSControlStateValueOff;
    spatialMode.selectedSegment=bridge.spatialParameters.enabled?(bridge.spatialParameters.hrtf?2:1):0;
    geq.needsDisplay=YES;eqMini.needsDisplay=YES;spatialView.needsDisplay=YES;
    eqSummary.title=bridge.parameters.eqBypass?@"MASTER EQ · BYPASS  ▸":@"MASTER EQ  ▸";
    [self updateSpatialStatus];
}
- (void)updateSpatialStatus {
    auto& p=bridge.spatialParameters;
    const int error=bridge.hrtfError;
    spatialSummary.title=!p.enabled?@"SPATIAL · OFF  ▸":!p.hrtf?@"SPATIAL · CROSSFEED  ▸":error?@"SPATIAL · HRTF ERROR  ▸":@"SPATIAL · HRTF  ▸";
    spatialStatus.stringValue=p.enabled&&p.hrtf&&error?[NSString stringWithFormat:@"HRTFを利用できません（%d）。原音を出力中。",error]:@"";
}
- (void)selectSpatialMode:(NSSegmentedControl*)sender {
    bridge.spatialParameters.hrtf=sender.selectedSegment==2;
    bridge.spatialParameters.enabled=sender.selectedSegment>0;
    spatialView.needsDisplay=YES;
    [self updateSpatialStatus];
}
- (void)resetSpatial:(id)sender { [spatialView resetField]; }
- (void)showEQ:(id)sender { [eqPanel center];[eqPanel makeKeyAndOrderFront:nil]; }
- (void)gainKnob:(DARGainKnob*)knob { if(knob.tag==0)bridge.parameters.inputDB=knob.floatValue;else bridge.parameters.masterDB=knob.floatValue; }
- (void)bypass:(NSButton*)sender {
    bool value=sender.state==NSControlStateValueOn;
    switch(sender.tag) {
        case 1: bridge.parameters.eqBypass=value; geq.needsDisplay=YES; break;
        case 3: bridge.parameters.limiterBypass=value; break;
    }
}
- (void)flatEQ:(id)sender { [geq flatten]; }
- (BOOL)beginRackEdit {
    if(running && output->pause()!=noErr)return NO;
    editWasRunning=running;
    return YES;
}
- (void)endRackEdit {
    if(editWasRunning) { OSStatus error=output->resume(); if(error) [self stopWithMessage:@"出力の再開に失敗しました。"]; }
    editWasRunning=NO;
}
- (void)showAURack:(id)sender { [auUI show]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)sender { return YES; }
- (void)applicationWillTerminate:(NSNotification*)note { accepting=false; bridge.muted=true; output->stop(); processTap->stop(); running=NO; busy=NO;
    [auUI setEditingAllowed:YES];
    const bool hasEffect=std::any_of(auRack.slots.begin(),auRack.slots.end(),[](const auto& slot){return slot!=nullptr;});
    if(!automaticRackRestoreFailed || hasEffect){
        NSDictionary* document=[auUI rackDocument];
        NSData* data=document?[NSPropertyListSerialization dataWithPropertyList:document format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil]:nil;
        if(data){[[self sessionDefaults] setObject:data forKey:@"LastRackDocument"];[[self sessionDefaults] synchronize];}
    }
    [auUI closeEditors]; [stream stopCaptureWithCompletionHandler:nil]; }
- (void)controls {
    [auUI setEditingAllowed:!busy];
    startButton.enabled=!busy && (running || ((selectedFilter || [self usesProcessTap]) && devices.numberOfItems));
    startButton.title=running?@"Stop":@"Start";
    selectButton.enabled=systemButton.enabled=refreshButton.enabled=!busy&&!running;
    devices.enabled=!busy; muteButton.enabled=running&&!busy;
    muteButton.title=bridge.muted?@"出力を有効にする":@"Emergency Mute";
    if(running&&!busy) {
        if(selectedApplication && !processTap->inputBlockCount())status.stringValue=@"Application Tap — 音声入力待ち";
        else status.stringValue=bridge.muted?@"● MUTED — 出力ミュート中":@"● LIVE — 音声処理・出力中";
    }
}
- (void)refresh:(id)sender {
    NSNumber* old=devices.selectedItem.representedObject;
    [devices removeAllItems];
    for(auto& d:outputDevices()) { [devices addItemWithTitle:[NSString stringWithUTF8String:d.name.c_str()]]; devices.lastItem.representedObject=@(d.id); if([old isEqual:@(d.id)]) [devices selectItem:devices.lastItem]; }
    [self controls];
}
- (BOOL)usesProcessTap {return systemTapSelected||selectedApplication!=nil;}
- (NSMenu*)webkitSourceMenu {
    NSMenu* menu=[NSMenu new];
    [menu addItemWithTitle:@"音声を出すプロセスを選択" action:nil keyEquivalent:@""];
    for(NSRunningApplication* helper in webkitAudioApplications()){
        auto audio=applicationAudioProcesses(helper);
        NSString* title=[NSString stringWithFormat:@"%@%@",helper.localizedName?:@"WebKit Audio",audio.active?@"（再生中）":@""];
        NSMenuItem* item=[[NSMenuItem alloc] initWithTitle:title action:@selector(selectApplication:) keyEquivalent:@""];
        item.target=self;item.representedObject=helper;
        if([helper isEqual:selectedApplication])item.state=NSControlStateValueOn;
        [menu addItem:item];
    }
    if(menu.numberOfItems==1)[menu addItemWithTitle:@"Safariで再生を始めてから開き直してください" action:nil keyEquivalent:@""];
    return menu;
}
- (NSMenu*)applicationSourceMenu {
    NSMenu* menu=[NSMenu new];
    NSArray<NSRunningApplication*>* runningApps=[NSWorkspace.sharedWorkspace.runningApplications sortedArrayUsingComparator:^NSComparisonResult(NSRunningApplication* a,NSRunningApplication* b){
        return [(a.localizedName?:@"") localizedStandardCompare:(b.localizedName?:@"")];
    }];
    for(NSRunningApplication* application in runningApps){
        if(application.terminated || application.processIdentifier==getpid() ||
           application.activationPolicy!=NSApplicationActivationPolicyRegular || !application.localizedName.length)continue;
        NSMenuItem* item=[[NSMenuItem alloc] initWithTitle:application.localizedName action:@selector(selectApplication:) keyEquivalent:@""];
        item.target=self;item.representedObject=application;
        if([application.bundleIdentifier isEqualToString:@"com.apple.Safari"]){
            item.action=nil;item.submenu=[self webkitSourceMenu];
        }
        if([application isEqual:selectedApplication])item.state=NSControlStateValueOn;
        [menu addItem:item];
    }
    if(!menu.numberOfItems)[menu addItemWithTitle:@"選択できるアプリがありません" action:nil keyEquivalent:@""];
    return menu;
}
- (void)selectApplication:(NSMenuItem*)sender {
    if(busy||running)return;
    NSRunningApplication* application=sender.representedObject;
    if(![application isKindOfClass:NSRunningApplication.class] || application.terminated || application.processIdentifier==getpid())return;
    systemTapSelected=NO;selectedFilter=nil;selectedApplication=application;
    NSRunningApplication* owner=applicationAudioOwner(application);
    if(chromiumPWAParent(application.bundleIdentifier))
        sourceLabel.stringValue=[NSString stringWithFormat:@"入力：%@ → %@全体 / Application Tap（ブラウザ全体の原音をミュート）",application.localizedName?:@"Web App",owner.localizedName?:@"Browser"];
    else sourceLabel.stringValue=[NSString stringWithFormat:@"入力：%@ / Application Tap（Start中は選択したアプリの原音をミュート）",application.localizedName?:@"Application"];
    [self controls];
}
- (void)selectSource:(NSButton*)sender {
    if(busy||running)return;
    if(@available(macOS 14.2,*)) {
        [[self applicationSourceMenu] popUpMenuPositioningItem:nil atLocation:NSMakePoint(0,NSHeight(sender.bounds)) inView:sender];
    }else [SCContentSharingPicker.sharedPicker present];
}
- (void)systemSource:(id)sender {
    if(@available(macOS 14.2,*)) {
        systemTapSelected=YES;selectedApplication=nil;selectedFilter=nil;
        sourceLabel.stringValue=@"入力：System Audio / 通常出力のch 1/2・Direct Tap（Start中は元音声ミュート）";
        [self controls];
    } else status.stringValue=@"元音声のミュートにはmacOS 14.2以降が必要です。";
}

- (void)contentSharingPicker:(SCContentSharingPicker*)picker didUpdateWithFilter:(SCContentFilter*)filter forStream:(SCStream*)s {
    dispatch_async(dispatch_get_main_queue(),^{ if(!running&&!busy) { systemTapSelected=NO; selectedApplication=nil; selectedFilter=filter; sourceLabel.stringValue=@"入力：標準ピッカー / 48,000 Hz / Stereo（原音はミュートされません）"; [self controls]; } });
}
- (void)contentSharingPicker:(SCContentSharingPicker*)picker didCancelForStream:(SCStream*)s {}
- (void)contentSharingPickerStartDidFailWithError:(NSError*)error { dispatch_async(dispatch_get_main_queue(),^{ status.stringValue=error.localizedDescription; }); }
- (void)selectLegacy:(NSMenuItem*)sender {legacyRateRequested=!legacyRateRequested;sender.state=legacyRateRequested?NSControlStateValueOn:NSControlStateValueOff;}
- (void)showDiagnostics:(id)sender {
    if(!diagnosticsPanel){diagnosticsPanel=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,920,560) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO];diagnosticsPanel.title=@"The Dutchman — Audio Engine Diagnostics";diagnosticsPanel.releasedWhenClosed=NO;
        NSScrollView* scroll=[[NSScrollView alloc] initWithFrame:diagnosticsPanel.contentView.bounds];scroll.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;scroll.hasVerticalScroller=YES;
        diagnosticsText=[[NSTextView alloc] initWithFrame:scroll.bounds];diagnosticsText.editable=NO;diagnosticsText.font=[NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];diagnosticsText.autoresizingMask=NSViewWidthSizable;scroll.documentView=diagnosticsText;[diagnosticsPanel.contentView addSubview:scroll];}
    if(!running)diagnosticsText.string=@"Stopped. Clock snapshots are collected on Start.\nAuto Clock / Rate Adapter is the default (unknown clocks use ASRC).\nCheck Legacy Linear in the app menu to use the fallback on the next Start.\nNo automatic Direct selection without proven clock synchronization.";
    if(!running && applicationTapFailure)diagnosticsText.string=[diagnosticsText.string stringByAppendingFormat:@"\n\n%@",applicationTapFailure];
    [diagnosticsPanel center];[diagnosticsPanel makeKeyAndOrderFront:nil];
}
- (BOOL)prepareRateAdapter {
    captureClockEstimate.reset();outputClockEstimate.reset();
    auto out=describeClock(activeDevice);outputClockDescription=out;
    clockSummary="OUTPUT: "+out.details+"\n";
    ClockEvidence evidence;
    if([self usesProcessTap]){
        sourceClockDescription=describeClock(processTap->sourceID());
        clockSummary+="SOURCE: "+sourceClockDescription.details+"\nCapture mapping: native device stream 0, channels 1/2, no mixdown\n";
        aggregateClockDescription=describeClock(processTap->aggregateID());
        clockSummary+="CAPTURE AGGREGATE: "+aggregateClockDescription.details+"\nTap drift compensation requested: YES\n";
        clockSummary+=selectedApplication?"Capture mode: Application Tap\n":"Capture mode: System Tap\n";
        evidence.reason="Aggregate/tap clock synchronization is not proven end-to-end (drift compensation requested); conservative ASRC";
    }else{
        clockSummary+="Capture mode: ScreenCaptureKit (original playback active)\n";
        evidence.reason="ScreenCaptureKit 48k clock relationship unknown; conservative ASRC";
    }
    try{bridge.rateAdapter.prepare(bridge.captureRate.load(),output->rate,evidence,legacyRateRequested);}
    catch(const std::exception& e){try{bridge.rateAdapter.prepare(bridge.captureRate.load(),output->rate,evidence,true);bridge.rateAdapter.reason=std::string("Prepare failed; explicit startup fallback: ")+e.what();}catch(...){return NO;}}
    clockSummary+="Mode reason: "+bridge.rateAdapter.reason+"\n";
    return YES;
}
- (void)mute:(id)sender { bridge.muted=!bridge.muted.load(); [self controls]; }
- (void)deviceChanged:(id)sender { if(running) [self stopWithMessage:@"出力先を変更しました。Startで再開してください（ミュート）。"]; }
- (void)toggle:(id)sender {
    if(running) { [self stopWithMessage:@"停止中"]; return; }
    if(busy || (!selectedFilter && ![self usesProcessTap]) || !devices.selectedItem) return;
    applicationTapFailure=nil;
    auto targets=applicationAudioProcesses(selectedApplication);
    if(selectedApplication && !targets.resolved){
        status.stringValue=selectedApplication.terminated?@"選択したアプリが終了しました。Application…から選び直してください。":@"音声を出すアプリを特定できません。Application…から選び直してください。";
        applicationTapFailure=[NSString stringWithFormat:@"Application Tap: owner resolved=%d / %zu matched processes / %zu actively outputting at Start",targets.resolved,targets.matched,targets.active];
        return;
    }
    busy=YES; [recoveryHistory removeAllObjects];bridge.reset(); [inputView clearHold]; [outputView clearHold]; [self controls];
    activeDevice=[devices.selectedItem.representedObject unsignedIntValue];
    OSStatus result=output->start(activeDevice);
    if(result) { busy=NO; status.stringValue=[NSString stringWithFormat:@"出力開始失敗: %d",(int)result]; [self controls]; return; }
    auUI.processingRate=output->rate; geq.sampleRate=output->rate; geq.needsDisplay=YES;
    if([self usesProcessTap]) {
        result=selectedApplication?processTap->startApplication(targets.processes,false):processTap->start(false);
        applicationTapTargets=targets.processes;
        busy=NO;
        if(result){
            output->stop();
            status.stringValue=[NSString stringWithFormat:@"Audio Tap開始失敗: %d（音声収録権限を確認）",(int)result];
        }else{
            if(![self prepareRateAdapter]){[self stopWithMessage:@"Invalid rate adapter configuration"];return;}
            if(selectedApplication)clockSummary+="Application Tap targets: "+std::to_string(targets.matched)+
                " matched / "+std::to_string(targets.active)+" actively outputting / "+
                std::to_string(targets.processes.size())+" targeted at Start\nApplication aggregate start: immediate (tap auto-start disabled)\n";
            result=processTap->resume();
            if(!result)result=output->resume();
            if(result){processTap->stop();output->stop();status.stringValue=@"出力再開失敗";}
            else running=YES;
        }
        [self controls];return;
    }
    bridge.captureRate=48000;
    SCStreamConfiguration* config=[SCStreamConfiguration new];
    config.capturesAudio=YES; config.excludesCurrentProcessAudio=YES; config.sampleRate=48000; config.channelCount=2;
    config.width=2; config.height=2; config.minimumFrameInterval=CMTimeMake(1,1);
    stream=[[SCStream alloc] initWithFilter:selectedFilter configuration:config delegate:self];
    NSError* error=nil;
    if(![stream addStreamOutput:self type:SCStreamOutputTypeAudio sampleHandlerQueue:captureQueue error:&error]) {
        output->stop(); stream=nil; busy=NO; status.stringValue=error.localizedDescription; [self controls]; return;
    }
    if(![self prepareRateAdapter]){[self stopWithMessage:@"Invalid rate adapter configuration"];return;}
    accepting=true;
    [stream startCaptureWithCompletionHandler:^(NSError* error) {
        dispatch_async(dispatch_get_main_queue(),^{
            if(error) { [self stopWithMessage:error.localizedDescription]; }
            else { OSStatus result=output->resume();if(result){[self stopWithMessage:@"出力再開失敗"];return;}busy=NO; running=YES; [self controls]; }
        });
    }];
}
- (void)stopWithMessage:(NSString*)message {
    accepting=false; busy=YES; running=NO; output->stop(); [self controls];
    processTap->stop();
    if(!stream) { busy=NO; status.stringValue=message; [self controls]; return; }
    SCStream* old=stream;
    [old stopCaptureWithCompletionHandler:^(NSError* error) {
        dispatch_async(captureQueue,^{ dispatch_async(dispatch_get_main_queue(),^{
            stream=nil; busy=NO; status.stringValue=error ? [message stringByAppendingFormat:@" (停止: %@)",error.localizedDescription] : message; [self controls];
        }); });
    }];
}
- (void)stream:(SCStream*)s didStopWithError:(NSError*)error {
    dispatch_async(dispatch_get_main_queue(),^{ if(s==stream && !busy) [self stopWithMessage:error.localizedDescription]; });
}
- (void)stream:(SCStream*)s didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if(!accepting.load() || type!=SCStreamOutputTypeAudio || !CMSampleBufferDataIsReady(sample)) return;
    const AudioStreamBasicDescription* format=CMAudioFormatDescriptionGetStreamBasicDescription(CMSampleBufferGetFormatDescription(sample));
    if(!format || format->mFormatID!=kAudioFormatLinearPCM || !(format->mFormatFlags&kAudioFormatFlagIsFloat) || format->mBitsPerChannel!=32 || format->mChannelsPerFrame!=2 || format->mSampleRate!=48000) { ++bridge.invalid; return; }
    struct { AudioBufferList list; AudioBuffer extra; } storage{};
    CMBlockBufferRef block=nullptr; size_t required=0;
    OSStatus code=CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample,&required,&storage.list,sizeof(storage),nullptr,nullptr,0,&block);
    if(code) { ++bridge.invalid; if(block) CFRelease(block); return; }
    auto& list=storage.list; size_t frames=CMSampleBufferGetNumSamples(sample);
    if(list.mNumberBuffers==2 && list.mBuffers[0].mData && list.mBuffers[1].mData && list.mBuffers[0].mDataByteSize>=frames*4 && list.mBuffers[1].mDataByteSize>=frames*4)
        bridge.push((float*)list.mBuffers[0].mData,(float*)list.mBuffers[1].mData,frames,1);
    else if(list.mNumberBuffers==1 && list.mBuffers[0].mData && list.mBuffers[0].mDataByteSize>=frames*8)
        bridge.push((float*)list.mBuffers[0].mData,(float*)list.mBuffers[0].mData+1,frames,2);
    else ++bridge.invalid;
    if(block) CFRelease(block);
}
- (void)tick:(NSTimer*)t {
    double now=NSProcessInfo.processInfo.systemUptime;
    float il=bridge.inputMeter.peaks[0].exchange(0),ir=bridge.inputMeter.peaks[1].exchange(0);
    float ol=bridge.outputMeter.peaks[0].exchange(0),orr=bridge.outputMeter.peaks[1].exchange(0);
    [inputView updateLeft:il right:ir time:now]; [outputView updateLeft:ol right:orr time:now];
    reductionLabel.stringValue=[NSString stringWithFormat:@"−1.0 dBFS / GR %.1f dB%@",bridge.gainReduction.exchange(0),bridge.parameters.limiterBypass?@"  (BYPASS)":@""];
    meters.stringValue=[NSString stringWithFormat:@"Queue %.1f ms  |  Underrun %llu / Overrun %llu / Invalid %llu  |  Output %.0f Hz · %u frames",bridge.queued()*1000/bridge.captureRate.load(),bridge.underruns.load(),bridge.overruns.load(),bridge.invalid.load(),output->rate,output->bufferFrames];
    [self updateSpatialStatus];
    eqMini.sampleRate=geq.sampleRate;eqMini.needsDisplay=YES;
    eqSummary.title=bridge.parameters.eqBypass?@"MASTER EQ · BYPASS  ▸":@"MASTER EQ  ▸";
    if(running&&!busy) [self controls];
    if(!busy && now-lastPresetCheck>=0.2) { lastPresetCheck=now; [auUI refreshStatus]; }
    if(running&&!busy && now-lastDeviceCheck>=0.2) {
        lastDeviceCheck=now;
        if(selectedApplication.terminated){[self stopWithMessage:@"選択したアプリが終了したため停止しました。"];return;}
        if(selectedApplication){
            auto current=applicationAudioProcesses(selectedApplication);
            if(!current.resolved){[self stopWithMessage:@"音声を出力するアプリを特定できなくなったため停止しました。"];return;}
            if(current.processes!=applicationTapTargets){
                OSStatus changed=processTap->updateApplication(current.processes);
                if(changed){[self stopWithMessage:@"アプリの音声プロセス更新に失敗したため停止しました。"];return;}
                applicationTapTargets=std::move(current.processes);
            }
        }
        if(!clockConfigurationMatches(outputClockDescription)||([self usesProcessTap]&&!clockConfigurationMatches(sourceClockDescription))||
           ([self usesProcessTap]&&!clockConfigurationMatches(aggregateClockDescription))){[self stopWithMessage:@"Clock/rate configuration changed; Start to re-prepare adapter."];return;}
        captureClockEstimate.update(bridge.captureTimestamp,clockSecondsPerTick);outputClockEstimate.update(bridge.outputTimestamp,clockSecondsPerTick);
        if(captureClockEstimate.estimatedRate && outputClockEstimate.estimatedRate){double ppm=(captureClockEstimate.estimatedRate/outputClockEstimate.estimatedRate/(bridge.captureRate.load()/output->rate)-1)*1e6;if(std::isfinite(ppm)&&std::abs(ppm)<1000)bridge.feedForwardPPM=ppm;}
        RecoveryEvent event;
        for(int drained=0;drained<128 && bridge.recoveryEvents.pop(event);++drained){
            const char* kind=event.reason==RecoveryReason::InputLookaheadShortage?"INPUT_LOOKAHEAD_SHORTAGE":event.reason==RecoveryReason::ExcessBacklog?"EXCESS_BACKLOG":"REPRIMED";
            uint64_t snapshotAvailable=event.snapshotWrite>=event.cursor?event.snapshotWrite-event.cursor:0,liveAvailable=event.liveWrite>=event.cursor?event.liveWrite-event.cursor:0;
            NSString* row=[NSString stringWithFormat:@"%s host=%llu block=%llu frame=%u/%u entryFill=%.3f cursor=%llu+%.6f frozenAvailable=%llu liveAvailable=%llu required=%u zeroInputRemaining=%u\n  ratio=%.12f ppm(end)=%+.3f ff=%+.3f P=%+.3f I=%+.3f desired=%+.3f filteredFill=%.3f\n  captureAge=%.3fms lastCaptureGap=%.3fms lastOutputGap=%.3fms renderThis=%.3fms prevCallback=%.3fms sourceSampleJumps=%llu outputSampleJumps=%llu sincePlannedResume=%.3fs",kind,event.host,event.outputBlock,event.frameInBlock,event.frames,event.fillAtEntry,event.cursor,event.phase,snapshotAvailable,liveAvailable,event.neededInput,event.zeroInputFrames,event.ratio,event.correctionPPM,event.feedForwardPPM,event.proportionalPPM,event.integralPPM,event.desiredPPM,event.filteredFill,event.captureAgeTicks*clockSecondsPerTick*1000,event.captureGapTicks*clockSecondsPerTick*1000,event.outputGapTicks*clockSecondsPerTick*1000,event.currentRenderNS/1e6,event.previousRenderNS/1e6,event.captureSampleJumps,event.outputSampleJumps,event.lastPlannedResume?(event.host-event.lastPlannedResume)*clockSecondsPerTick:-1.];
            [recoveryHistory addObject:row];if(recoveryHistory.count>64)[recoveryHistory removeObjectAtIndex:0];
        }
        if(diagnosticsPanel.visible){auto& d=bridge.rateAdapter.telemetry;auto& t=bridge.callbackTiming;uint64_t count=t.count.load();
            diagnosticsText.string=[NSString stringWithFormat:@"%s\nCapture nominal %.2f Hz / Output %.2f Hz\nTimestamp estimated %.5f / %.5f Hz (0 = unavailable or warming up)\nMode %s / ratio %.12f input frames per output frame / correction %+.4f ppm\nRing effective fill %.2f / target %zu (retained history included in raw queued: %llu)\nFill range %.2f .. %.2f\nSRC kernel latency %.4f ms / lookahead-priming %zu input frames / %zu taps\nUnderrun %llu / Overrun %llu / recoveries %llu\nCallback count %llu / mean %.3f us / max %.3f us\nHistogram upper-bound p95 %.3f / p99 %.3f / p99.9 %.3f us\n\nNo audio-thread file I/O. Legacy selection applies on next Start.\nReported device clocks above are startup snapshots.\n",clockSummary.c_str(),bridge.captureRate.load(),output->rate,captureClockEstimate.estimatedRate,outputClockEstimate.estimatedRate,rateModeName(bridge.rateAdapter.mode()),d.ratio.load(),d.ppm.load(),d.fill.load(),bridge.rateAdapter.targetFill(),bridge.queued(),d.minFill.load(),d.maxFill.load(),d.latencyMS.load(),bridge.rateAdapter.lookahead(),bridge.rateAdapter.taps(),bridge.underruns.load(),bridge.overruns.load(),d.recoveries.load(),count,count?t.totalNS.load()/double(count)/1000:0,t.maxNS.load()/1000.,t.percentileUS(.95),t.percentileUS(.99),t.percentileUS(.999)];
            NSString* observations=[NSString stringWithFormat:@"\nObservation only (SRC/controller decisions unchanged)\nActive minimum entry fill %.3f (original Fill range above includes startup)\nController ff %+.3f / P %+.3f / I %+.3f / desired %+.3f ppm / filtered fill %.3f\nCapture entry gap last/max %.3f / %.3fms; long-gap candidates %llu; sampleTime jumps %llu\nOutput entry gap last/max %.3f / %.3fms; long-gap candidates %llu; sampleTime jumps %llu\nSource zero-input frames before AU: startup %llu / after recovery %llu\nEvent records retained %lu / discarded by RT queue %llu\nEntry gaps include scheduling and planned pauses; not OS XRun counters.\nRecent events (oldest first; copy this text after a new event):\n%@",d.activeMinFill.load(),d.feedForwardPPM.load(),d.proportionalPPM.load(),d.integralPPM.load(),d.desiredPPM.load(),d.filteredFill.load(),bridge.captureActivity.lastGapTicks.load()*clockSecondsPerTick*1000,bridge.captureActivity.maxGapTicks.load()*clockSecondsPerTick*1000,bridge.captureActivity.longGaps.load(),bridge.captureActivity.sampleJumps.load(),bridge.outputActivity.lastGapTicks.load()*clockSecondsPerTick*1000,bridge.outputActivity.maxGapTicks.load()*clockSecondsPerTick*1000,bridge.outputActivity.longGaps.load(),bridge.outputActivity.sampleJumps.load(),bridge.initialZeroInputFrames.load(),bridge.recoveryZeroInputFrames.load(),(unsigned long)recoveryHistory.count,bridge.recoveryEvents.dropped.load(),[recoveryHistory componentsJoinedByString:@"\n\n"]];
            diagnosticsText.string=[diagnosticsText.string stringByAppendingString:observations];
            if([self usesProcessTap])diagnosticsText.string=[diagnosticsText.string stringByAppendingFormat:@"\nTap IO callbacks %llu / valid input blocks %llu\n",processTap->callbackCount(),processTap->inputBlockCount()];
        }

        AudioObjectPropertyAddress a{kAudioDevicePropertyDeviceIsAlive,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain}; UInt32 alive=0,size=sizeof(alive);
        OSStatus err=AudioObjectGetPropertyData(activeDevice,&a,0,nullptr,&size,&alive);
        double rate=0; a.mSelector=kAudioDevicePropertyNominalSampleRate; size=sizeof(rate);
        OSStatus rateErr=AudioObjectGetPropertyData(activeDevice,&a,0,nullptr,&size,&rate);
        if([self usesProcessTap] && !processTap->sourceIsCurrent()) { [self stopWithMessage:@"macOSの通常出力先が変わりました。Startで取り込み直してください。"]; return; }
        if(err||!alive||rateErr||rate!=output->rate) [self stopWithMessage:@"出力デバイス切断またはレート変更を検出して停止しました。"];
    }
}
@end
int main(int argc,char** argv) {
#ifdef DAR_ENABLE_VST3
    if(argc==3 && !strcmp(argv[1],"--vst3-probe")) return runVST3Probe(argv[2]);
#endif
 @autoreleasepool { NSApplication* app=NSApplication.sharedApplication; app.activationPolicy=NSApplicationActivationPolicyRegular; RackApp* delegate=[RackApp new]; app.delegate=delegate; [app run]; return 0; } }
