#define main DutchmanApplicationMain
#include "../src/Main.mm"
#undef main
#include <cassert>
@interface AURackUI (SessionTests)
- (BOOL)installEffect:(std::unique_ptr<RackEffect>)slot atIndex:(NSInteger)index;
- (void)remove:(NSButton*)sender;
@end
static NSUserDefaults* isolatedDefaults;
@interface SessionTestApp : RackApp
@end
@implementation SessionTestApp
- (NSUserDefaults*)sessionDefaults { return isolatedDefaults; }
@end
int main(){@autoreleasepool{
    [NSApplication sharedApplication];
    NSString* domain=[@"audio.dutchman.tests.session." stringByAppendingString:NSUUID.UUID.UUIDString];
    isolatedDefaults=[[NSUserDefaults alloc] initWithSuiteName:domain];
    auto launch=[](){SessionTestApp* app=[SessionTestApp new];[app applicationDidFinishLaunching:[NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification object:NSApp]];return app;};
    auto close=[](SessionTestApp* app){[(NSTimer*)[app valueForKey:@"timer"] invalidate];[app applicationWillTerminate:[NSNotification notificationWithName:NSApplicationWillTerminateNotification object:NSApp]];};
    SessionTestApp* first=launch();
    AURackUI* ui=[first valueForKey:@"auUI"];
    NSDictionary* initialDocument=[ui rackDocument];
    NSMutableDictionary* document=[initialDocument mutableCopy];
    AUEffect fixture (AUChoice{{kAudioUnitType_Effect,kAudioUnitSubType_HighPassFilter,kAudioUnitManufacturer_Apple,0,0},"Apple High Pass"});
    OSStatus status=fixture.prepare(48000);
    if(status)fprintf(stderr,"Apple High Pass fixture failed (%d / %s)\n",int(status),fixture.errorDetail());
    assert(!status);
    auto description=fixture.choice.description;
    document[@"slots"]=@[@{@"type":@(description.componentType),@"subtype":@(description.componentSubType),@"manufacturer":@(description.componentManufacturer),@"name":@"Apple High Pass",@"bypass":@YES,@"state":CFBridgingRelease(fixture.copyState())}];
    // An empty rack must also survive termination rather than resurrecting old slots.
    assert([ui restoreRackDocument:document]);close(first);
    NSData* saved=[isolatedDefaults dataForKey:@"LastRackDocument"];assert(saved.length>0);
    SessionTestApp* second=launch();
    NSDictionary* restored=[[second valueForKey:@"auUI"] rackDocument];
    assert([restored[@"slots"] count]==1);
    assert([restored[@"slots"][0][@"bypass"] boolValue]);
    assert([restored[@"slots"][0][@"state"] isEqual:document[@"slots"][0][@"state"]]);
    NSMutableDictionary* cleared=[restored mutableCopy];cleared[@"slots"]=@[];
    assert([[second valueForKey:@"auUI"] restoreRackDocument:cleared]);close(second);
    SessionTestApp* empty=launch();assert([[[empty valueForKey:@"auUI"] rackDocument][@"slots"] count]==0);close(empty);
    NSData* corrupt=[@"invalid rack" dataUsingEncoding:NSUTF8StringEncoding];
    [isolatedDefaults setObject:corrupt forKey:@"LastRackDocument"];
    SessionTestApp* third=launch();close(third);
    assert([[isolatedDefaults dataForKey:@"LastRackDocument"] isEqual:corrupt]);

    SessionTestApp* edited=launch();
    AURackUI* editedUI=[edited valueForKey:@"auUI"];
    assert([editedUI installEffect:std::make_unique<AUEffect>(fixture.choice) atIndex:3]);
    NSButton* remove=[NSButton new];remove.tag=3;
    [editedUI remove:remove];
    NSArray* slots=[editedUI rackDocument][@"slots"];
    assert(slots.count==4);
    for(NSDictionary* entry in slots)assert([entry[@"empty"] boolValue]);
    close(edited);
    assert([[isolatedDefaults dataForKey:@"LastRackDocument"] isEqual:corrupt]);

    SessionTestApp* replacement=launch();
    assert([((AURackUI*)[replacement valueForKey:@"auUI"]) installEffect:std::make_unique<AUEffect>(fixture.choice) atIndex:3]);
    close(replacement);
    SessionTestApp* reopened=launch();
    NSArray* reopenedSlots=[((AURackUI*)[reopened valueForKey:@"auUI"]) rackDocument][@"slots"];
    assert(reopenedSlots.count==4 && [reopenedSlots[3][@"subtype"] unsignedIntValue]==description.componentSubType);
    close(reopened);

    NSURL* rackFile=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:domain]];
    [isolatedDefaults setObject:corrupt forKey:@"LastRackDocument"];
    SessionTestApp* invalidLoad=launch();
    assert([corrupt writeToURL:rackFile atomically:YES]);
    assert(![[invalidLoad valueForKey:@"auUI"] loadRackFromURL:rackFile]);
    close(invalidLoad);
    assert([[isolatedDefaults dataForKey:@"LastRackDocument"] isEqual:corrupt]);

    NSMutableDictionary* emptyDocument=[initialDocument mutableCopy];
    NSMutableDictionary* settings=[emptyDocument[@"settings"] mutableCopy];
    settings[@"inputDB"]=@4.5;
    emptyDocument[@"settings"]=settings;
    NSData* emptyData=[NSPropertyListSerialization dataWithPropertyList:emptyDocument format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    assert(emptyData && [emptyData writeToURL:rackFile atomically:YES]);
    SessionTestApp* manualLoad=launch();
    assert([[manualLoad valueForKey:@"auUI"] loadRackFromURL:rackFile]);
    close(manualLoad);
    SessionTestApp* manualRestored=launch();
    NSDictionary* manualRack=[[manualRestored valueForKey:@"auUI"] rackDocument];
    assert([manualRack[@"slots"] count]==0);
    assert([manualRack[@"settings"][@"inputDB"] floatValue]==4.5f);
    close(manualRestored);
    [NSFileManager.defaultManager removeItemAtURL:rackFile error:nil];
    [isolatedDefaults removePersistentDomainForName:domain];
    puts("Session quit/relaunch and failed-restore preservation passed.");
}}
